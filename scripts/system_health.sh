#!/usr/bin/env bash
#
# system_health.sh - one-shot health check for CPU, memory, disk and processes.
#
# Exit codes:
#   0  every metric is below its WARNING threshold
#   1  at least one metric reached its WARNING threshold (no ALERT)
#   2  at least one metric reached its ALERT (critical) threshold
#   3  usage error, invalid configuration, or a metric could not be collected
#      (returned only when no threshold was breached)
#
# Runs as an unprivileged user. Reads /proc (Linux) and uses df, ps and awk.

set -u
set -o pipefail

# ---------------------------------------------------------------------------
# Configuration. Environment variables set the defaults; command-line flags
# override them.
# ---------------------------------------------------------------------------
: "${CPU_THRESHOLD:=80}"        # WARNING at or above this CPU %
: "${MEM_THRESHOLD:=80}"        # WARNING at or above this memory %
: "${DISK_THRESHOLD:=80}"       # WARNING at or above this disk %
: "${CRITICAL_THRESHOLD:=90}"   # ALERT at or above this % (cpu, memory, disk)
: "${PROC_THRESHOLD:=}"         # optional process-count WARNING (empty = disabled)
: "${DISK_PATH:=/}"             # filesystem checked for disk usage
: "${LOG_FILE:=}"               # append results to this file when set
: "${SAMPLE_SECONDS:=1}"        # CPU sampling window in seconds

readonly EXIT_OK=0 EXIT_WARN=1 EXIT_ALERT=2 EXIT_ERROR=3

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  -c PCT   CPU WARNING threshold            (default: ${CPU_THRESHOLD})
  -m PCT   Memory WARNING threshold         (default: ${MEM_THRESHOLD})
  -d PCT   Disk WARNING threshold           (default: ${DISK_THRESHOLD})
  -C PCT   ALERT threshold for CPU/mem/disk (default: ${CRITICAL_THRESHOLD})
  -p N     Process-count WARNING threshold  (default: disabled)
  -P PATH  Filesystem to check for disk use (default: ${DISK_PATH})
  -l FILE  Also append results to FILE
  -h       Show this help

The same settings can be given as environment variables (CPU_THRESHOLD,
MEM_THRESHOLD, DISK_THRESHOLD, CRITICAL_THRESHOLD, PROC_THRESHOLD, DISK_PATH,
LOG_FILE). Command-line flags take precedence.

Exit codes: 0 OK, 1 WARNING, 2 ALERT, 3 usage or collection error.
EOF
}

die() {
  echo "error: $*" >&2
  exit "${EXIT_ERROR}"
}

# Integer percentage from 1 to 100.
is_percent() {
  [[ "$1" =~ ^[0-9]{1,3}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 100 ))
}

# Non-negative decimal number, e.g. 12 or 12.5.
is_number() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

# classify VALUE WARN CRIT -> prints OK, WARNING or ALERT.
# An empty CRIT disables the ALERT tier.
classify() {
  awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN {
    if (c != "" && v + 0 >= c + 0) print "ALERT";
    else if (v + 0 >= w + 0) print "WARNING";
    else print "OK";
  }'
}

# Each collector sets <NAME>_VALUE, <NAME>_STATUS and <NAME>_DETAIL.
# Status is OK, WARNING, ALERT, INFO or UNKNOWN (metric could not be read).

# Aggregate CPU counters from /proc/stat: "<total jiffies> <idle+iowait>".
cpu_counters() {
  awk '/^cpu / { total = 0; for (i = 2; i <= NF; i++) total += $i; print total, $5 + $6 }' /proc/stat
}

collect_cpu() {
  CPU_DETAIL="warn>=${CPU_THRESHOLD} alert>=${CRITICAL_THRESHOLD}"
  if [[ ! -r /proc/stat ]]; then
    CPU_VALUE="n/a"; CPU_STATUS="UNKNOWN"; CPU_DETAIL="/proc/stat not readable"
    return
  fi
  # Sample twice and compute the busy share of the interval.
  local before after
  before="$(cpu_counters)"
  sleep "${SAMPLE_SECONDS}"
  after="$(cpu_counters)"
  CPU_VALUE="$(awk -v a="${before}" -v b="${after}" 'BEGIN {
    split(a, A, " "); split(b, B, " ");
    dt = B[1] - A[1]; di = B[2] - A[2];
    if (dt > 0) printf "%.1f", (dt - di) * 100 / dt;
  }')"
  if is_number "${CPU_VALUE}"; then
    CPU_STATUS="$(classify "${CPU_VALUE}" "${CPU_THRESHOLD}" "${CRITICAL_THRESHOLD}")"
  else
    CPU_VALUE="n/a"; CPU_STATUS="UNKNOWN"; CPU_DETAIL="could not sample /proc/stat"
  fi
}

collect_mem() {
  MEM_DETAIL="warn>=${MEM_THRESHOLD} alert>=${CRITICAL_THRESHOLD}"
  local total avail
  total="$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null)"
  avail="$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null)"
  if ! is_number "${total}" || ! is_number "${avail}" || (( total == 0 )); then
    MEM_VALUE="n/a"; MEM_STATUS="UNKNOWN"; MEM_DETAIL="MemTotal/MemAvailable not readable"
    return
  fi
  # MemAvailable is the kernel's estimate of memory usable without swapping,
  # so it is a better "pressure" signal than MemFree.
  local used=$(( total - avail ))
  MEM_VALUE="$(awk -v u="${used}" -v t="${total}" 'BEGIN { printf "%.1f", u * 100 / t }')"
  MEM_STATUS="$(classify "${MEM_VALUE}" "${MEM_THRESHOLD}" "${CRITICAL_THRESHOLD}")"
  MEM_DETAIL="$(( used / 1024 )) of $(( total / 1024 )) MiB used; ${MEM_DETAIL}"
}

collect_disk() {
  DISK_DETAIL="${DISK_PATH}; warn>=${DISK_THRESHOLD} alert>=${CRITICAL_THRESHOLD}"
  if ! command -v df >/dev/null 2>&1; then
    DISK_VALUE="n/a"; DISK_STATUS="UNKNOWN"; DISK_DETAIL="df not installed"
    return
  fi
  # POSIX df -P gives one line per filesystem; column 5 is the Use% figure.
  local use
  use="$(df -P -k -- "${DISK_PATH}" 2>/dev/null | awk 'NR == 2 { print $5 }')"
  DISK_VALUE="${use%\%}"
  if is_number "${DISK_VALUE}"; then
    DISK_STATUS="$(classify "${DISK_VALUE}" "${DISK_THRESHOLD}" "${CRITICAL_THRESHOLD}")"
  else
    DISK_VALUE="n/a"; DISK_STATUS="UNKNOWN"; DISK_DETAIL="cannot read usage for ${DISK_PATH}"
  fi
}

collect_procs() {
  local count=""
  if [[ -d /proc/self ]]; then
    # Each numeric directory under /proc is one process. No extra tools needed.
    local pids=( /proc/[0-9]* )
    count="${#pids[@]}"
  elif command -v ps >/dev/null 2>&1; then
    count="$(ps -e 2>/dev/null | awk 'NR > 1 { n++ } END { print n + 0 }')"
  fi

  if ! is_number "${count}"; then
    PROC_VALUE="n/a"; PROC_STATUS="UNKNOWN"; PROC_DETAIL="no /proc or ps available"
    return
  fi
  PROC_VALUE="${count}"
  if [[ -n "${PROC_THRESHOLD}" ]]; then
    PROC_STATUS="$(classify "${count}" "${PROC_THRESHOLD}" "")"
    PROC_DETAIL="warn>=${PROC_THRESHOLD}"
  else
    PROC_STATUS="INFO"; PROC_DETAIL="no threshold set"
  fi
}

# Print one line to stdout and, if configured, to the log file.
emit() {
  printf '%s\n' "$1"
  if [[ -n "${LOG_FILE}" ]]; then
    printf '%s\n' "$1" >> "${LOG_FILE}"
  fi
}

# row TIMESTAMP NAME VALUE STATUS DETAIL
row() {
  local line
  printf -v line '%-20s %-10s %-9s %-10s %s' "$1" "$2" "$3" "[$4]" "$5"
  emit "${line}"
}

# Append % to a numeric value; leave "n/a" alone.
pct() {
  if is_number "$1"; then printf '%s%%' "$1"; else printf '%s' "$1"; fi
}

main() {
  # --- Parse command-line flags -------------------------------------------
  local opt
  while getopts ":c:m:d:C:p:P:l:h" opt; do
    case "${opt}" in
      c) CPU_THRESHOLD="${OPTARG}" ;;
      m) MEM_THRESHOLD="${OPTARG}" ;;
      d) DISK_THRESHOLD="${OPTARG}" ;;
      C) CRITICAL_THRESHOLD="${OPTARG}" ;;
      p) PROC_THRESHOLD="${OPTARG}" ;;
      P) DISK_PATH="${OPTARG}" ;;
      l) LOG_FILE="${OPTARG}" ;;
      h) usage; exit "${EXIT_OK}" ;;
      :) echo "error: option -${OPTARG} needs a value" >&2; usage >&2; exit "${EXIT_ERROR}" ;;
      *) echo "error: unknown option -${OPTARG}" >&2; usage >&2; exit "${EXIT_ERROR}" ;;
    esac
  done
  shift $(( OPTIND - 1 ))
  if (( $# > 0 )); then
    echo "error: unexpected argument '$1'" >&2
    usage >&2
    exit "${EXIT_ERROR}"
  fi

  # --- Validate configuration ----------------------------------------------
  local name
  for name in CPU_THRESHOLD MEM_THRESHOLD DISK_THRESHOLD CRITICAL_THRESHOLD; do
    is_percent "${!name}" || die "${name} must be an integer from 1 to 100 (got '${!name}')"
  done
  for name in CPU_THRESHOLD MEM_THRESHOLD DISK_THRESHOLD; do
    if (( 10#${CRITICAL_THRESHOLD} < 10#${!name} )); then
      die "CRITICAL_THRESHOLD (${CRITICAL_THRESHOLD}) must be >= ${name} (${!name})"
    fi
  done
  if [[ -n "${PROC_THRESHOLD}" ]] && ! [[ "${PROC_THRESHOLD}" =~ ^[0-9]+$ ]]; then
    die "PROC_THRESHOLD must be a non-negative integer (got '${PROC_THRESHOLD}')"
  fi
  is_number "${SAMPLE_SECONDS}" || die "SAMPLE_SECONDS must be a number (got '${SAMPLE_SECONDS}')"

  # awk does the floating-point maths and is required for every metric.
  command -v awk >/dev/null 2>&1 || die "awk is required but not installed"

  if [[ -n "${LOG_FILE}" ]] && ! { : >> "${LOG_FILE}"; } 2>/dev/null; then
    die "cannot write to log file '${LOG_FILE}'"
  fi

  # --- Collect metrics ----------------------------------------------------
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  collect_cpu
  collect_mem
  collect_disk
  collect_procs

  emit "System health check at ${ts}"
  row "${ts}" "METRIC" "VALUE" "STATUS" "DETAIL"
  row "${ts}" "CPU" "$(pct "${CPU_VALUE}")" "${CPU_STATUS}" "${CPU_DETAIL}"
  row "${ts}" "MEMORY" "$(pct "${MEM_VALUE}")" "${MEM_STATUS}" "${MEM_DETAIL}"
  row "${ts}" "DISK" "$(pct "${DISK_VALUE}")" "${DISK_STATUS}" "${DISK_DETAIL}"
  row "${ts}" "PROCESSES" "${PROC_VALUE}" "${PROC_STATUS}" "${PROC_DETAIL}"

  # --- Decide overall result ----------------------------------------------
  local has_alert=0 has_warn=0 has_unknown=0 status
  for status in "${CPU_STATUS}" "${MEM_STATUS}" "${DISK_STATUS}" "${PROC_STATUS}"; do
    case "${status}" in
      ALERT) has_alert=1 ;;
      WARNING) has_warn=1 ;;
      UNKNOWN) has_unknown=1 ;;
    esac
  done

  local rc overall
  if (( has_alert )); then
    rc="${EXIT_ALERT}"; overall="ALERT"
  elif (( has_warn )); then
    rc="${EXIT_WARN}"; overall="WARNING"
  elif (( has_unknown )); then
    rc="${EXIT_ERROR}"; overall="UNKNOWN (metric not collected)"
  else
    rc="${EXIT_OK}"; overall="OK"
  fi

  emit "OVERALL: ${overall} (exit ${rc})"
  exit "${rc}"
}

main "$@"
