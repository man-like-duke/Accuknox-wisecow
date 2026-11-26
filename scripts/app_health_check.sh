#!/usr/bin/env bash
#
# app_health_check.sh - HTTP(S) health check for a single URL.
#
# Usage:
#   app_health_check.sh [-t SECONDS] [-r RETRIES] [-d SECONDS] URL
#
# Exit codes:
#   0  UP        HTTP 2xx (redirects are followed; the final response is judged)
#   1  DOWN      HTTP 4xx
#   2  DOWN      HTTP 5xx
#   3  DOWN      DNS resolution failed
#   4  DOWN      connection failed (refused, reset, empty reply, TLS/certificate error)
#   5  DOWN      timed out
#   6  usage or configuration error (nothing was checked)
#   7  DOWN      other failure (too many redirects, unexpected status or curl error)
#
# TLS certificates are always verified. This script never passes -k/--insecure.
# Runs as an unprivileged user and needs only curl and awk.

set -u
set -o pipefail

# Defaults. Each can be overridden by environment variable or flag.
: "${TIMEOUT:=10}"      # seconds for each attempt (connect plus transfer)
: "${RETRIES:=0}"       # extra attempts after a failed check
: "${RETRY_DELAY:=2}"   # seconds to wait between attempts

readonly MAX_REDIRECTS=5
readonly EXIT_UP=0 EXIT_4XX=1 EXIT_5XX=2 EXIT_DNS=3 EXIT_CONN=4 EXIT_TIMEOUT=5 \
         EXIT_USAGE=6 EXIT_OTHER=7

# Results of the most recent probe and classification.
HTTP_CODE="000"
RESP_TIME="0"
CURL_RC=0
STATE="DOWN"
EXIT_CODE="${EXIT_OTHER}"
REASON=""
ERR_FILE=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] URL

Checks that URL answers with an HTTP 2xx status and prints UP or DOWN.

Options:
  -t SECONDS  timeout per attempt        (default: ${TIMEOUT})
  -r RETRIES  extra attempts on failure  (default: ${RETRIES})
  -d SECONDS  delay between attempts     (default: ${RETRY_DELAY})
  -h          show this help

Environment variables TIMEOUT, RETRIES and RETRY_DELAY set the defaults.

Exit codes:
  0 UP | 1 HTTP 4xx | 2 HTTP 5xx | 3 DNS failure | 4 connection failure
  5 timeout | 6 usage error | 7 other failure
EOF
}

die() {
  echo "error: $*" >&2
  exit "${EXIT_USAGE}"
}

# Non-negative integer (or positive when $2 is "positive").
is_int() {
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  [[ "${2:-}" != "positive" ]] || (( 10#$1 >= 1 ))
}

# Perform one HTTP GET. Sets HTTP_CODE, RESP_TIME and CURL_RC.
# Response body is discarded; curl's stderr is kept in ERR_FILE for diagnostics.
probe() {
  local out
  out="$(curl --silent --show-error \
      --location --max-redirs "${MAX_REDIRECTS}" \
      --connect-timeout "${TIMEOUT}" --max-time "${TIMEOUT}" \
      --output /dev/null \
      --write-out '%{http_code} %{time_total}' \
      "$1" 2>"${ERR_FILE}")"
  CURL_RC=$?
  read -r HTTP_CODE RESP_TIME <<< "${out:-000 0}"
}

# Turn the probe result into STATE, EXIT_CODE and REASON.
classify() {
  STATE="DOWN"
  # curl-level failures happen before any HTTP status exists, so check them first.
  if (( CURL_RC != 0 )); then
    case "${CURL_RC}" in
      6)  EXIT_CODE="${EXIT_DNS}";     REASON="DNS resolution failed (host not found)" ;;
      28) EXIT_CODE="${EXIT_TIMEOUT}"; REASON="timed out after ${TIMEOUT}s" ;;
      7)  EXIT_CODE="${EXIT_CONN}";    REASON="connection refused or host unreachable" ;;
      52|55|56) EXIT_CODE="${EXIT_CONN}"; REASON="connection dropped (empty or reset reply)" ;;
      35|51|58|60|77|83) EXIT_CODE="${EXIT_CONN}"; REASON="TLS/certificate error (certificate not trusted or mismatched)" ;;
      47) EXIT_CODE="${EXIT_OTHER}";   REASON="too many redirects (more than ${MAX_REDIRECTS})" ;;
      *)  EXIT_CODE="${EXIT_OTHER}";   REASON="request failed (curl exit ${CURL_RC})" ;;
    esac
    return
  fi

  # The request completed, so judge the HTTP status.
  case "${HTTP_CODE}" in
    2[0-9][0-9]) STATE="UP";   EXIT_CODE="${EXIT_UP}";  REASON="HTTP ${HTTP_CODE} OK" ;;
    4[0-9][0-9]) EXIT_CODE="${EXIT_4XX}"; REASON="HTTP ${HTTP_CODE}: client error (4xx)" ;;
    5[0-9][0-9]) EXIT_CODE="${EXIT_5XX}"; REASON="HTTP ${HTTP_CODE}: server error (5xx)" ;;
    *)           EXIT_CODE="${EXIT_OTHER}"; REASON="unexpected HTTP status ${HTTP_CODE}" ;;
  esac
}

report() {
  local ts status ms
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  status="${HTTP_CODE}"
  [[ "${status}" == "000" ]] && status="none"
  ms="$(awk -v t="${RESP_TIME}" 'BEGIN { printf "%d", t * 1000 }')"

  printf '[%s] %s\n' "${ts}" "${STATE}"
  printf '  url:        %s\n' "${URL}"
  printf '  status:     %s\n' "${status}"
  printf '  response:   %s ms\n' "${ms}"
  printf '  attempts:   %s\n' "${ATTEMPTS}"
  printf '  reason:     %s\n' "${REASON}"
  if [[ -s "${ERR_FILE}" ]]; then
    printf '  detail:     %s\n' "$(head -n 1 "${ERR_FILE}")"
  fi
  printf '  exit code:  %s\n' "${EXIT_CODE}"
}

main() {
  local opt
  while getopts ":t:r:d:h" opt; do
    case "${opt}" in
      t) TIMEOUT="${OPTARG}" ;;
      r) RETRIES="${OPTARG}" ;;
      d) RETRY_DELAY="${OPTARG}" ;;
      h) usage; exit "${EXIT_UP}" ;;
      :) echo "error: option -${OPTARG} needs a value" >&2; usage >&2; exit "${EXIT_USAGE}" ;;
      *) echo "error: unknown option -${OPTARG}" >&2; usage >&2; exit "${EXIT_USAGE}" ;;
    esac
  done
  shift $(( OPTIND - 1 ))

  if (( $# != 1 )); then
    echo "error: exactly one URL is required" >&2
    usage >&2
    exit "${EXIT_USAGE}"
  fi
  URL="$1"

  # Only http(s) URLs with no whitespace. Anything else is a usage error.
  [[ "${URL}" =~ ^https?://[^[:space:]]+$ ]] || die "URL must start with http:// or https:// (got '${URL}')"
  is_int "${TIMEOUT}" positive || die "TIMEOUT must be a positive integer (got '${TIMEOUT}')"
  is_int "${RETRIES}" || die "RETRIES must be a non-negative integer (got '${RETRIES}')"
  is_int "${RETRY_DELAY}" || die "RETRY_DELAY must be a non-negative integer (got '${RETRY_DELAY}')"
  command -v curl >/dev/null 2>&1 || die "curl is required but not installed"
  command -v awk >/dev/null 2>&1 || die "awk is required but not installed"

  ERR_FILE="$(mktemp)" || die "cannot create a temporary file"
  trap 'rm -f "${ERR_FILE}"' EXIT

  ATTEMPTS=0
  while :; do
    ATTEMPTS=$(( ATTEMPTS + 1 ))
    probe "${URL}"
    classify
    if [[ "${STATE}" == "UP" ]] || (( ATTEMPTS > RETRIES )); then
      break
    fi
    sleep "${RETRY_DELAY}"
  done

  report
  exit "${EXIT_CODE}"
}

main "$@"
