# ---------------------------------------------------------------- zsign --
FROM python:3.13-slim AS zsign
ARG ZSIGN_VERSION=v1.1.3
# GPU code (Metal pipeline archives) has the Mach-O format too; stock zsign tries to sign it and fails
COPY patches/zsign-gpu-macho.patch /src/
RUN apt-get update \
 && apt-get install -y --no-install-recommends g++ make pkg-config libssl-dev git ca-certificates \
 && git clone --depth 1 --branch "$ZSIGN_VERSION" https://github.com/zhlynn/zsign.git /src/zsign \
 && git -C /src/zsign apply /src/zsign-gpu-macho.patch \
 && make -C /src/zsign/build/linux -j"$(nproc)" VERSION="${ZSIGN_VERSION#v}" \
 && /src/zsign/bin/zsign -v

# ------------------------------------------------------- Rust helpers --
# ipas-pair (pairing files), ipas-sideload (Apple-ID sideloading), ipas-tweak (signing options).
# Cross-compiled on the build
# platform so the arm64 image does not need a slow emulated cargo build.
FROM --platform=$BUILDPLATFORM rust:1-slim-bookworm AS ipaspair
ARG TARGETARCH
RUN apt-get update \
 && apt-get install -y --no-install-recommends gcc-aarch64-linux-gnu libc6-dev-arm64-cross pkg-config \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY helpers ./
RUN set -eux; \
    case "$TARGETARCH" in \
      arm64) T=aarch64-unknown-linux-gnu; \
             export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc \
                    CC_aarch64_unknown_linux_gnu=aarch64-linux-gnu-gcc ;; \
      *)     T=x86_64-unknown-linux-gnu ;; \
    esac; \
    rustup target add "$T"; \
    for c in ipas-pair ipas-sideload ipas-tweak; do \
      (cd "$c" && cargo build --release --target "$T" && cp "target/$T/release/$c" "/$c"); \
    done

# ------------------------------------------------------------------ app --
FROM python:3.13-slim

# libimobiledevice: USB installation to an iPhone attached to the host
RUN apt-get update \
 && apt-get install -y --no-install-recommends libimobiledevice-utils ideviceinstaller usbmuxd \
 && rm -rf /var/lib/apt/lists/*
COPY --from=zsign /src/zsign/bin/zsign /usr/local/bin/zsign
COPY --from=ipaspair /ipas-pair /ipas-sideload /ipas-tweak /usr/local/bin/

WORKDIR /srv
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app ./app
COPY docs ./docs
COPY fixes/bin ./fixes/bin
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

ENV DATA_DIR=/data \
    PYTHONUNBUFFERED=1
VOLUME /data
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s \
  CMD python -c "import os, urllib.request; urllib.request.urlopen('http://127.0.0.1:%s/healthz' % os.environ.get('LISTEN_PORT', '8080'), timeout=4)"

ENTRYPOINT ["docker-entrypoint.sh"]
