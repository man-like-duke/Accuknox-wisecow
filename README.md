# Cow wisdom web server

## Prerequisites

```
sudo apt install fortune-mod cowsay -y
```

## How to use?

1. Run `./wisecow.sh`
2. Point the browser to server port (default 4499)

## What to expect?
![wisecow](https://github.com/nyrahul/wisecow/assets/9133227/8d6bfde3-4a5a-480e-8d55-3fef60300d98)

# Problem Statement
Deploy the wisecow application as a k8s app

## Requirement
1. Create Dockerfile for the image and corresponding k8s manifest to deploy in k8s env. The wisecow service should be exposed as k8s service.
2. Github action for creating new image when changes are made to this repo
3. [Challenge goal]: Enable secure TLS communication for the wisecow app.

## Expected Artifacts
1. Github repo containing the app with corresponding dockerfile, k8s manifest, any other artifacts needed.
2. Github repo with corresponding github action.
3. Github repo should be kept private and the access should be enabled for following github IDs: nyrahul

# Deployment

The container image, Kubernetes manifests and pipelines for this assessment.

## Repository layout

| Path | Purpose |
|------|---------|
| `Dockerfile`, `.dockerignore` | Container image (Debian slim, non-root UID 10001, port 4499) |
| `k8s/` | Namespace, Deployment, Service, Ingress |
| `k8s/cert-manager/` | ClusterIssuers for Let's Encrypt (staging and production) |
| `k8s/traefik/` | Traefik Middleware that redirects HTTP to HTTPS |
| `.github/workflows/ci.yml` | Build, smoke test, Trivy scan, push to GHCR |
| `.github/workflows/cd.yml` | Deploy the `sha-<commit>` image after a successful CI run on `main` |
| `docs/tls.md` | TLS setup runbook: DNS, install order, issuance and renewal |
| `scripts/` | System health monitor and application health checker |

## Build and run the image locally

```bash
docker build -t wisecow:local .
docker run --rm -p 127.0.0.1:4499:4499 wisecow:local
curl -i http://127.0.0.1:4499/
```

## Continuous integration

`ci.yml` runs on pushes and pull requests to `main`. On pushes it publishes
`ghcr.io/<owner>/<repo>` with two tags:

- `sha-<full commit SHA>` for every push
- `latest` for pushes to the default branch

Authentication uses the workflow's `GITHUB_TOKEN` with `packages: write`. No
registry password is stored anywhere. Pull requests are built, tested and
scanned, but never pushed.

## Continuous deployment

`cd.yml` runs after a successful CI run on `main`. It updates the Deployment
image to the exact `sha-` tag CI published, waits for the rollout, and rolls back
only if that rollout fails.

Configure once in GitHub (**Settings → Environments → New environment**):

1. Create an environment named `production`.
2. Add the environment secret `KUBE_CONFIG`: the base64-encoded kubeconfig for a
   least-privilege ServiceAccount.
3. Optionally enable **Required reviewers** for manual approval before each deploy.

Create the cluster identity once (cluster admin):

1. Create the `wisecow` namespace (`k8s/namespace.yaml`).
2. Create a ServiceAccount `wisecow-deployer`, a Role that allows only
   `get`, `list`, `watch` and `patch` on Deployments and `get`, `list`, `watch`
   on ReplicaSets and Pods in `wisecow`, and a RoleBinding to it.
3. Create a `kubernetes.io/service-account-token` Secret for it, then build a
   kubeconfig that contains only that token. Never commit it.

The job refuses to deploy if the credential is cluster-admin or can read Secrets.

## Placeholders to replace before a manual apply

| File | Placeholder | Replace with |
|------|-------------|--------------|
| `k8s/ingress.yaml` | `WISECOW_HOSTNAME` | Your public DNS name |
| `k8s/cert-manager/clusterissuer-*.yaml` | `ACME_EMAIL` | Your contact email |

Pipelines fill the image automatically. A manual apply of `k8s/deployment.yaml`
uses `ghcr.io/man-like-duke/accuknox-wisecow:latest`, which must exist in GHCR
(or have an image pull secret configured).

## Apply manually

```bash
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/cert-manager/clusterissuer-letsencrypt-staging.yaml   # after cert-manager is installed
kubectl apply -f k8s/service.yaml -f k8s/deployment.yaml
kubectl apply -f k8s/traefik/redirect-https.yaml                          # after Traefik is installed (Helm)
kubectl apply -f k8s/ingress.yaml                                         # after Traefik is installed (Helm)
```

The ingress uses Traefik (`ingressClassName: traefik`). Install it with Helm
first, as described in `docs/tls.md`.

Apply the production ClusterIssuer only after staging succeeds. See
`docs/tls.md` for DNS, issuance, verification and renewal.

# System Health Monitoring Script

`scripts/system_health.sh` is a Bash script that reports CPU, memory, disk and
process-count metrics and flags WARNING or ALERT conditions. It runs as an
unprivileged user and needs only `awk`, `df` and `date` (plus `/proc`, which
every Linux system has).

## How to run

```bash
./scripts/system_health.sh                    # defaults: warn at 80%, alert at 90%
./scripts/system_health.sh -l /var/log/health.log   # also append to a log file
./scripts/system_health.sh -h                 # show all options
```

Each run takes about one second, because CPU usage is sampled over that interval.

## How to change thresholds

Use a flag, or set the matching environment variable (flags win):

| Flag | Variable | Meaning | Default |
|------|----------|---------|---------|
| `-c PCT` | `CPU_THRESHOLD` | CPU WARNING threshold | 80 |
| `-m PCT` | `MEM_THRESHOLD` | Memory WARNING threshold | 80 |
| `-d PCT` | `DISK_THRESHOLD` | Disk WARNING threshold | 80 |
| `-C PCT` | `CRITICAL_THRESHOLD` | ALERT threshold for CPU, memory and disk | 90 |
| `-p N` | `PROC_THRESHOLD` | Optional process-count WARNING | disabled |
| `-P PATH` | `DISK_PATH` | Filesystem checked for disk usage | `/` |
| `-l FILE` | `LOG_FILE` | Append results to this file | off |
| | `SAMPLE_SECONDS` | CPU sampling window | 1 |

Percentages must be integers from 1 to 100, and `CRITICAL_THRESHOLD` must be
at least as high as each WARNING threshold. Invalid values exit with code 3.

```bash
./scripts/system_health.sh -c 70 -m 75 -d 85 -C 95   # custom thresholds
CPU_THRESHOLD=70 ./scripts/system_health.sh            # via environment
```

## Example output

Normal operation:

```
System health check at 2026-11-26T14:30:06Z
2026-11-26T14:30:06Z METRIC     VALUE     [STATUS]   DETAIL
2026-11-26T14:30:06Z CPU        0.7%      [OK]       warn>=80 alert>=90
2026-11-26T14:30:06Z MEMORY     18.4%     [OK]       708 of 3855 MiB used; warn>=80 alert>=90
2026-11-26T14:30:06Z DISK       1%        [OK]       /; warn>=80 alert>=90
2026-11-26T14:30:06Z PROCESSES  3         [INFO]     no threshold set
OVERALL: OK (exit 0)
```

With thresholds lowered so that every metric is breached (`-c 1 -m 1 -d 1 -C 1 -p 1`):

```
System health check at 2026-11-26T14:31:13Z
2026-11-26T14:31:13Z METRIC     VALUE     [STATUS]   DETAIL
2026-11-26T14:31:13Z CPU        12.8%     [ALERT]    warn>=1 alert>=1
2026-11-26T14:31:13Z MEMORY     18.9%     [ALERT]    727 of 3855 MiB used; warn>=1 alert>=1
2026-11-26T14:31:13Z DISK       1%        [ALERT]    /; warn>=1 alert>=1
2026-11-26T14:31:13Z PROCESSES  2         [WARNING]  warn>=1
OVERALL: ALERT (exit 2)
```

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Every metric is below its WARNING threshold |
| 1 | At least one metric reached its WARNING threshold, and none reached ALERT |
| 2 | At least one metric reached its ALERT (critical) threshold |
| 3 | Usage error, invalid configuration, or a metric could not be read (with no threshold breach) |

If both a breach and an unreadable metric occur, the breach code wins, so
automation still sees the breach. The metric that failed is shown as `[UNKNOWN]`.

## Testing

Tested in a Debian container (Linux) with 21 checks covering exit codes, invalid
input, log output, a missing `df` binary, an unreadable disk path, environment
overrides and running as UID 10001. ShellCheck reports no issues.

Metrics inside a container reflect the container's view of `/proc` and the host
kernel, so CPU and memory numbers are host-wide values.

# Application Health Checker

`scripts/app_health_check.sh` performs an HTTP(S) GET against one URL and reports
it as UP or DOWN, with the status code, response time, and the reason for any
failure. It needs only `curl` and `awk`, and runs as an unprivileged user.

## How to run

```bash
./scripts/app_health_check.sh https://example.com
./scripts/app_health_check.sh -t 5 -r 2 -d 3 https://wisecow.example.org/
./scripts/app_health_check.sh -h
```

Options:

| Flag | Meaning | Default |
|------|---------|---------|
| `-t SECONDS` | Timeout for each attempt (connect plus transfer) | 10 |
| `-r RETRIES` | Extra attempts after a failed check | 0 |
| `-d SECONDS` | Delay between attempts | 2 |

The same values can be set with the environment variables `TIMEOUT`,
`RETRIES` and `RETRY_DELAY`. Flags take precedence.

## Behaviour

- **Success:** any HTTP 2xx final response is UP. Redirects are followed (up to 5),
  and the final response is judged.
- **TLS:** certificates are always verified. The script never passes `-k` or
  `--insecure`. A self-signed or expired certificate is reported as DOWN.
- **Retries:** with `-r N`, a failed check is repeated up to N times, and the
  first UP result stops the loop.

## Example output

Healthy endpoint:

```
[2026-11-26T14:41:26Z] UP
  url:        http://host.docker.internal:8090/status/200
  status:     200
  response:   19 ms
  attempts:   1
  reason:     HTTP 200 OK
  exit code:  0
```

HTTP 503 from a server:

```
[2026-11-26T14:41:26Z] DOWN
  url:        http://host.docker.internal:8090/status/503
  status:     503
  response:   19 ms
  attempts:   1
  reason:     HTTP 503: server error (5xx)
  exit code:  2
```

DNS failure:

```
[2026-11-26T14:43:03Z] DOWN
  url:        https://nonexistent-host.invalid/
  status:     none
  response:   42 ms
  attempts:   1
  reason:     DNS resolution failed (host not found)
  detail:     curl: (6) Could not resolve host: nonexistent-host.invalid
  exit code:  3
```

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | UP: HTTP 2xx |
| 1 | DOWN: HTTP 4xx |
| 2 | DOWN: HTTP 5xx |
| 3 | DOWN: DNS resolution failed |
| 4 | DOWN: connection failed (refused, reset, empty reply, or TLS/certificate error) |
| 5 | DOWN: timed out |
| 6 | Usage or configuration error (nothing was checked) |
| 7 | DOWN: other failure (too many redirects, unexpected status, or other curl error) |

## Testing

Tested in a Debian container with curl 7.88.1, with 26 checks:

- **Healthy:** public HTTPS (`example.com`), an httpbin 200, a redirect followed to 200, and the wisecow app.
- **Errors:** HTTP 404 (exit 1), HTTP 503 and 500 (exit 2), timeout (exit 5), connection refused (exit 4), DNS failure (exit 3), self-signed and expired certificates (exit 4, not bypassed), and too many redirects (exit 7).
- **Usage:** missing or extra URL, non-HTTP scheme, invalid timeout, and unknown option (exit 6).
- **Other:** retries (3 attempts on a persistent 500), an unprivileged run (UID 10001), and a scan for `-k` or `--insecure` (none present). ShellCheck reports no issues.

Known behaviour: the wisecow app closes its listener briefly between requests.
Without retries, 2 of 10 back-to-back checks reported DOWN (connection dropped).
Use `-r 2 -d 1` against the app to ride through the gap.
