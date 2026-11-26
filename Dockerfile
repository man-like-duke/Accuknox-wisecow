# Debian slim is required (not Alpine) because Wisecow depends on the OpenBSD
# variant of netcat: the script uses `nc -lN <port>`, and BusyBox netcat does
# not implement -N. fortune/cowsay are also packaged for Debian.
# Pinned by digest for reproducible builds. Refresh the digest deliberately on
# a schedule (and rescan), rather than letting the tag drift silently.
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

# Build-time only; not persisted in the runtime environment.
ARG DEBIAN_FRONTEND=noninteractive

ENV LANG=C.UTF-8

# Debian installs cowsay and fortune under /usr/games, which is not part of the
# default container PATH. wisecow.sh resolves both via `command -v`, so without
# this the script would exit with "Install prerequisites.".
ENV PATH="/usr/games:${PATH}"

# Exactly the tools wisecow.sh invokes, plus what they need at runtime:
#   fortune      -> random quote        (fortune-mod is only the binary; the
#                                         fortune database comes from
#                                         fortunes-min, which is merely a
#                                         Recommends and must be explicit)
#   cowsay       -> ASCII cow rendering (pulls perl)
#   nc           -> TCP listener on 4499 (netcat-openbsd, provides -N)
# Package versions are intentionally not pinned: Debian removes superseded point
# releases, which would break rebuilds, and pinning freezes security updates. The
# base image digest above is the reproducibility control instead.
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        cowsay \
        fortune-mod \
        fortunes-min \
        netcat-openbsd \
    && rm -rf /var/lib/apt/lists/*

# Unprivileged runtime account. Port 4499 is above 1024, so root is never
# required; no home directory or login shell is needed.
RUN groupadd --gid 10001 wisecow \
    && useradd --uid 10001 --gid 10001 --no-create-home \
               --home-dir /app --shell /usr/sbin/nologin wisecow

WORKDIR /app

COPY wisecow.sh /app/wisecow.sh

# The repository is developed on Windows with core.autocrlf=true, so the build
# context may contain CRLF line endings (fatal to the shebang in Linux).
# Normalise them, then mark the script executable and hand /app to the app user.
RUN sed -i 's/\r$//' /app/wisecow.sh \
    && chmod 0755 /app/wisecow.sh \
    && chown -R wisecow:wisecow /app

# Numeric UID:GID on purpose: Kubernetes' runAsNonRoot admission check cannot
# verify a non-numeric USER name and will refuse to start the pod.
USER 10001:10001

EXPOSE 4499

# wisecow.sh creates its `response` FIFO in the working directory, so /app must
# remain writable at runtime (under Kubernetes, mount an emptyDir here).
# The shell form is deliberate: the probe needs bash builtins (/dev/tcp, [[ ]]),
# which the exec form cannot provide without an extra shell wrapper anyway.
# hadolint ignore=DL3025
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/4499; printf "GET / HTTP/1.0\r\n\r\n" >&3; IFS= read -r status <&3; [[ $status == "HTTP/1.1 200" ]]'

# Absolute path so the container still starts if an orchestrator overrides the
# working directory (needed when /app is read-only and the FIFO must live on an
# emptyDir). Exec form keeps the script as PID 1 with no shell wrapper.
CMD ["/app/wisecow.sh"]
