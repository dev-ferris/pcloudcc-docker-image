# syntax=docker/dockerfile:1.7
# =============================================================================
# pcloudcc Docker Image - lneely/pcloudcc-lneely fork
# Base: debian:trixie-slim (Debian 13 - mbedTLS 3.x native)
#
# The base image is pinned by digest; Dependabot proposes updates as PRs.
# =============================================================================

# ===== Stage 1: Build =====
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS builder

# Upstream commit to build. Pinned so every build of this repository compiles
# reviewed code; .github/workflows/check-upstream.yml opens a PR to move it
# when upstream changes. Override with --build-arg (branch, tag or SHA) to
# build something else. Keep it on one line: the workflow rewrites it.
ARG PCLOUDCC_REF=93a99cd6add26ffc403113d1a8f7fca34274fa02

# Make pcloudcc skip pCloud's digest login and use the plain `login` method.
#
# As of November 2026 pCloud no longer evaluates digest authentication: a
# `userinfo` call carrying a freshly issued `digest` plus a correctly computed
# `passworddigest` is answered exactly like a call carrying no credentials at
# all (error 1000, "Log in required"), while `login` with username/password at
# the same endpoint still verifies them (2000 for bad ones). pcloudcc tries the
# digest path first (`digest = 1` in pdiff.c) and maps the refusal to
# PSTATUS_AUTH_BADLOGIN, because the `result == 2000` branch is evaluated
# before the `result == 2237` branch that would have set `digest = 0` and
# retried with `login`. Correct credentials are therefore reported as
# BAD_LOGIN_DATA and the working method is never attempted.
#
# Default 1, which is a deliberate departure from this project's usual rule of
# building upstream unchanged: with the digest path pCloud refuses every login,
# so an image faithful to upstream here is an image that cannot log in at all.
# Confirmed by testing - the same credentials that produced BAD_LOGIN_DATA
# succeed as soon as this is 1.
#
# The trade-off is that the password itself is sent inside the `login` call -
# over TLS, exactly as the web login does it - instead of a hash of it. In
# practice that happens once: pcloudcc saves an auth token and later starts use
# that instead. Set to 0 to build upstream's code unchanged, for instance to
# check whether pCloud has restored digest authentication.
# See README.md "Why this image patches the login method".
ARG PCLOUDCC_PLAIN_LOGIN=1

# Dependencies per upstream doc/BUILD.md. No Boost: upstream uses the vendored
# CLI11.hpp since lneely#396.
#
# pkg-config: the Makefile locates fuse3 and mbedtls with it, as the Alpine
# variant already notes. Without it every lookup falls back to a hardcoded
# guess, and the mbedtls one guesses wrong - it links `-L/usr/local/lib`, which
# is empty here, and only works because the linker's default paths happen to
# hold the libraries. `-D_FILE_OFFSET_BITS=64` does not depend on it: the
# Makefile sets that separately for both CFLAGS and CXXFLAGS.
RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    ca-certificates \
    build-essential \
    pkg-config \
    libfuse3-dev \
    libudev-dev \
    libmbedtls-dev \
    libreadline-dev \
    libsqlite3-dev \
    zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
# `git fetch` rather than `clone --branch`, so PCLOUDCC_REF may also be a SHA.
RUN git init -q \
    && git fetch --depth 1 \
        https://github.com/lneely/pcloudcc-lneely.git "${PCLOUDCC_REF}" \
    && git checkout -q FETCH_HEAD \
    && git rev-parse HEAD > /build/pcloudcc.commit \
    && if [ "${PCLOUDCC_PLAIN_LOGIN}" = "1" ]; then \
         [ "$(grep -c '^  digest = 1;$' pclsync/pdiff.c)" = "1" ] \
         && sed -i 's/^  digest = 1;$/  digest = 0;/' pclsync/pdiff.c \
         && grep -q '^  digest = 0;$' pclsync/pdiff.c \
         && echo plain > /build/login-method \
         && echo "PCLOUDCC_PLAIN_LOGIN=1: digest login disabled, using plain login"; \
       else echo digest > /build/login-method; \
       fi \
    && make -j"$(nproc)" \
    && strip pcloudcc

# ===== Stage 2: Runtime =====
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# licenses/source describe this image (the packaging layer, MIT). The bundled
# pcloudcc binary itself is BSD-3-Clause; its origin is recorded separately.
LABEL org.opencontainers.image.title="pcloudcc" \
      org.opencontainers.image.description="pCloud console client (lneely fork)" \
      org.opencontainers.image.source="https://github.com/dev-ferris/pcloudcc-docker-image" \
      org.opencontainers.image.licenses="MIT" \
      pcloudcc.upstream.source="https://github.com/lneely/pcloudcc-lneely" \
      pcloudcc.upstream.licenses="BSD-3-Clause"

# Intentionally not installed:
#   ca-certificates - pulls in openssl/libssl3. pcloudcc uses mbedTLS with
#                     pinned certificate fingerprints; the CA bundle is copied
#                     from the builder below as a plain file instead.
#   util-linux      - provides `mountpoint`, but is Essential and already in
#                     the base image (the CI smoke test checks for it).
#   bindfs          - replaced by pcloudcc's own uid=/gid= FUSE options.
#
# /pcloud is the default mount point; created here so it exists even with
# read_only: true and no bind mount.
#
# /usr/local/lib/pcloudcc must exist before the COPY --chmod=644 below:
# BuildKit applies --chmod to parent directories it creates as well, which
# leaves a directory without the search bit. With cap_drop: ALL, root has no
# CAP_DAC_OVERRIDE and then cannot open common.sh.
#
# `apt-get upgrade` pulls in Debian security fixes for packages of the base
# image that were published after its digest was pinned (e.g. apt, zlib1g).
# Without it the Trivy gate fails until Dependabot moves the digest.
RUN apt-get update && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends \
    fuse3 \
    libfuse3-4 \
    libudev1 \
    libmbedtls21 \
    libmbedcrypto16 \
    libreadline8t64 \
    libsqlite3-0 \
    zlib1g \
    oathtool \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /pcloud /usr/local/lib/pcloudcc

COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=builder /build/pcloudcc /usr/local/bin/pcloudcc
# The upstream commit the binary was actually built from.
COPY --from=builder /build/pcloudcc.commit /usr/local/share/pcloudcc/upstream-commit

# Which login method the binary was built with (see PCLOUDCC_PLAIN_LOGIN
# above). The entrypoint prints it at startup, so it can be read off
# `docker logs` instead of being inferred from pcloudcc's debug.log.
COPY --from=builder /build/login-method /usr/local/share/pcloudcc/login-method
COPY --chmod=644 common.sh /usr/local/lib/pcloudcc/common.sh
COPY --chmod=755 entrypoint.sh /entrypoint.sh
COPY --chmod=755 healthcheck.sh /healthcheck.sh

# Only non-credential settings get a default here. Credentials are supplied at
# runtime (preferably as secret files) and never baked into image metadata.
# ENABLE_BINDFS, BINDFS_TARGET, UID and GID are deprecated aliases, see
# apply_bindfs_compat() in entrypoint.sh.
ENV PCLOUD_MOUNT="/pcloud" \
    ENABLE_BINDFS="0" \
    BINDFS_TARGET="/pcloud" \
    UID="1000" \
    GID="1000" \
    MOUNT_TIMEOUT="60"

# Each probe reads the pCloud root (plus the Crypto Folder when configured),
# which pcloudcc may serve over the network, so probe once a minute.
HEALTHCHECK --interval=60s --timeout=10s --start-period=60s --retries=3 \
    CMD ["/healthcheck.sh"]

ENTRYPOINT ["/entrypoint.sh"]
