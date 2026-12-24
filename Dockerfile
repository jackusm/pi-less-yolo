# syntax=docker/dockerfile:1

FROM cgr.dev/chainguard/node:latest-dev@sha256:f09827f0f82991e657bbc4017674a104604a5bb42690e1977315c57713b84ef2

# openssh-client: ssh binary for git-over-SSH (PI_SSH_AGENT=1) and ssh-add.
USER root
RUN apk add --no-cache \
        curl \
        ca-certificates \
        git \
        openssh-client \
        tmux

# Install mise (GPG-verified via mise-release.asc; secret mount avoids a rootless-Podman/SELinux AVC denial, #99).
RUN --mount=type=secret,id=mise_asc,target=/tmp/mise-release.asc,required=true \
set -e \
&& apk add --no-cache gpg gpg-agent \
&& gpg --import /tmp/mise-release.asc \
&& curl -fsSL https://mise.jdx.dev/install.sh.sig -o /tmp/mise-install.sh.sig \
&& gpg --decrypt /tmp/mise-install.sh.sig > /tmp/mise-install.sh \
&& MISE_VERSION=2026.9.5 MISE_INSTALL_PATH=/usr/local/bin/mise sh /tmp/mise-install.sh \
&& rm /tmp/mise-install.sh.sig /tmp/mise-install.sh \
&& apk del gpg gpg-agent

# ARG (not ENV): available during build, not baked in. At runtime mise defaults
# to ~/.local/share/mise, which the container user can write to.
ARG MISE_DATA_DIR=/usr/local/share/mise

# Install uv via mise and expose uv and uvx on PATH.
RUN set -e \
&& mise install uv@0.12.13 \
&& ln -s "$(mise exec uv@0.12.13 -- which uv)" /usr/local/bin/uv \
&& ln -s "$(mise exec uv@0.12.13 -- which uvx)" /usr/local/bin/uvx

ENV UV_PYTHON_INSTALL_DIR=/usr/local/share/uv/python

# Install Python via uv and expose it on PATH
RUN uv python install 3.14.7 \
    && ln -s "$(uv python find 3.14.7)" /usr/local/bin/python3

# Install Pi-Bolt — Pi compiled ahead of time to one native executable
# (https://github.com/opensec-git/Pi-Bolt). No Node/Bun JIT needed at runtime;
# extensions load as usual (jiti) from the mounted ~/.pi/agent.
#
# openssl: the installer verifies the release signature with OpenSSL 3
# (ssh-keygen is the fallback; neither exists in the base image). Removed
# afterwards — pi-bolt itself needs only libstdc++, already present in Wolfi.
# TARGETARCH maps the build platform to Pi-Bolt's variant; x64-baseline runs
# on any x86-64 CPU (the default x64 build needs AVX2, detected on the build
# machine — wrong thing to bake into an image). Wolfi is glibc, so the plain
# (not -musl) variants apply. Node/npm stay: the base image provides them, and
# pi's package installs and npm-global tools still use them at runtime.
#
# The installer links /usr/local/bin/pi-bolt itself (PIBOLT_BIN_DIR); the
# entrypoint execs pi-bolt directly — nothing extra is aliased on top.
# PIBOLT_EXTENSIONS=no skips the optional extension-pack prompt;
# PIBOLT_NO_START=1 skips the remote-control service startup prompt.
ARG TARGETARCH
RUN set -e \
&& apk add --no-cache openssl \
&& case "${TARGETARCH}" in \
       arm64) _PIBOLT_VARIANT=arm64 ;; \
       amd64) _PIBOLT_VARIANT=x64-baseline ;; \
       *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
   esac \
&& curl -fsSL https://pi-bolt.opensec.in/install.sh -o /tmp/pi-bolt-install.sh \
&& PIBOLT_VERSION=bolt-v1.7.2 \
   PIBOLT_VARIANT="${_PIBOLT_VARIANT}" \
   PIBOLT_INSTALL=/usr/local/lib/pi-bolt \
   PIBOLT_BIN_DIR=/usr/local/bin \
   PIBOLT_YES=1 \
   PIBOLT_EXTENSIONS=no \
   PIBOLT_NO_START=1 \
   sh /tmp/pi-bolt-install.sh \
&& rm /tmp/pi-bolt-install.sh \
&& apk del openssl

# No in-container self-update: the install is root-owned and the container
# runs as the caller's UID. Upgrades go through `mise run pi:upgrade` (image
# rebuild); this belt-and-suspenders also keeps background auto-update off.
ENV PIBOLT_NO_AUTO_UPDATE=1

# Install worktrunk (wt) — git worktree manager
# (https://github.com/max-sixty/worktrunk). Static musl builds, so nothing
# runtime-side is needed in Wolfi, and busybox tar's built-in unxz handles
# the archive — no packages to add or remove.
RUN set -e \
&& case "${TARGETARCH}" in \
       arm64) _WT_ASSET=worktrunk-aarch64-unknown-linux-musl.tar.xz ;; \
       amd64) _WT_ASSET=worktrunk-x86_64-unknown-linux-musl.tar.xz ;; \
       *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
   esac \
&& WORKTRUNK_VERSION=v0.85.1 \
&& curl -fsSL "https://github.com/max-sixty/worktrunk/releases/download/${WORKTRUNK_VERSION}/${_WT_ASSET}" -o "/tmp/${_WT_ASSET}" \
&& curl -fsSL "https://github.com/max-sixty/worktrunk/releases/download/${WORKTRUNK_VERSION}/${_WT_ASSET}.sha256" -o "/tmp/${_WT_ASSET}.sha256" \
&& _WT_SHA=$(cat "/tmp/${_WT_ASSET}.sha256") \
&& _WT_CALC=$(sha256sum "/tmp/${_WT_ASSET}") \
&& test "${_WT_SHA%% *}" = "${_WT_CALC%% *}" \
&& echo "sha256 verified: ${_WT_ASSET}" \
&& mkdir /tmp/worktrunk \
&& tar -xJf "/tmp/${_WT_ASSET}" -C /tmp/worktrunk --strip-components=1 \
&& cp /tmp/worktrunk/wt /usr/local/bin/wt \
&& chmod 755 /usr/local/bin/wt \
&& rm -rf /tmp/worktrunk "/tmp/${_WT_ASSET}" "/tmp/${_WT_ASSET}.sha256"

# Prepend extension binaries (host-mounted via /pi-agent). Security: binaries
# here can shadow any command; no privilege escalation (--cap-drop=ALL,
# --no-new-privileges), but review ~/.pi/agent/npm-global/bin/ after installs.
ENV PATH="/pi-agent/npm-global/bin:${PATH}"

# /home/piuser: world-writable (1777) so any runtime UID can write here.
# /home/piuser/.ssh: root-owned 755; SSH accepts it and the runtime user can
#   read mounts inside it (700 would block a non-matching UID).
# /etc/passwd: world-writable so the entrypoint can add the runtime UID.
#   SSH calls getpwuid(3) and hard-fails without a passwd entry. Safe here
#   because --cap-drop=ALL and --no-new-privileges block privilege escalation.
# .npmrc sets prefix=/pi-agent/npm-global so extensions persist across restarts.
# Written as a literal file because ENV HOME is not yet set to /home/piuser.
RUN mkdir -p /home/piuser /home/piuser/.ssh \
    && chmod 1777 /home/piuser \
    && chmod 755 /home/piuser/.ssh \
    && chmod a+w /etc/passwd \
    && touch /home/piuser/.ssh/known_hosts \
    && chmod 666 /home/piuser/.ssh/known_hosts \
    && echo "prefix=/pi-agent/npm-global" > /home/piuser/.npmrc

ENV HOME=/home/piuser

COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
