# syntax=docker/dockerfile:1.7

# Multi-stage OCI image for stury.
#
# Modes:
#   1. Source build (default target `runtime`):
#        docker build -t stury .
#   2. Prebuilt static musl binary (fast multi-arch release target `release`):
#        docker buildx build --target release --platform linux/amd64,linux/arm64 \
#          --build-arg VERSION=0.4.4 --build-arg BINARY_DIR=dist-docker .

ARG VERSION=0.4.4
ARG REVISION=""
ARG CREATED=""
ARG ODIN_COMMIT=bf8d7f8930418a4dffa2c93ef05a3a5fa37869c6
ARG LLVM_VERSION=22

# ---------------------------------------------------------------------------
# Stage 1: Build a fully static musl binary from source with Odin + LLVM 22
# ---------------------------------------------------------------------------
FROM ubuntu:22.04 AS builder

ARG VERSION
ARG ODIN_COMMIT
ARG LLVM_VERSION

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends \
       ca-certificates curl git gnupg binutils gcc musl-tools \
    && curl -fsSL -o /tmp/llvm.asc https://apt.llvm.org/llvm-snapshot.gpg.key \
    && got="$(gpg --show-keys --with-colons /tmp/llvm.asc | awk -F: '$1 == "pub" { p = 1; next } $1 == "fpr" && p { print $10; p = 0 }')" \
    && test "$got" = "6084F3CF814B57C1CF12EFD515CF4D18AF4F7421" \
    && install -d -m 0755 /etc/apt/keyrings \
    && gpg --dearmor < /tmp/llvm.asc > /etc/apt/keyrings/apt.llvm.org.gpg \
    && rm -f /tmp/llvm.asc \
    && echo "deb [signed-by=/etc/apt/keyrings/apt.llvm.org.gpg] https://apt.llvm.org/jammy/ llvm-toolchain-jammy-${LLVM_VERSION} main" \
       > /etc/apt/sources.list.d/apt.llvm.org.list \
    && apt-get update -qq \
    && apt-get install -y --no-install-recommends \
       "clang-${LLVM_VERSION}" "lld-${LLVM_VERSION}" "llvm-${LLVM_VERSION}" "llvm-${LLVM_VERSION}-dev" \
    && rm -rf /var/lib/apt/lists/*

ENV PATH="/usr/lib/llvm-${LLVM_VERSION}/bin:/opt/odin:${PATH}"

RUN git init -q /opt/odin \
    && cd /opt/odin \
    && git fetch -q --depth 1 https://github.com/odin-lang/Odin.git "${ODIN_COMMIT}" \
    && git checkout -q FETCH_HEAD \
    && LLVM_CONFIG="/usr/lib/llvm-${LLVM_VERSION}/bin/llvm-config" ./build_odin.sh release \
    && rm -rf .git src tests examples proposals *.o

WORKDIR /src
COPY . .

RUN mkdir -p build/musl-obj \
    && odin build src/cli -build-mode:obj -collection:stury=src -out:build/musl-obj/stury.o \
       -o:speed -source-code-locations:none -define:STURY_VERSION="${VERSION}" -strict-style -warnings-as-errors \
    && musl-gcc -static -Wl,--as-needed -Wl,--gc-sections -s build/musl-obj/*.o -o build/stury -lm -lpthread \
    && ! readelf -l build/stury | grep -q 'INTERP' \
    && ./build/stury --version

# ---------------------------------------------------------------------------
# Stage 2: Fast release image from prebuilt static musl binaries (scratch)
# ---------------------------------------------------------------------------
FROM scratch AS release

ARG TARGETARCH
ARG BINARY_DIR=dist-docker
ARG VERSION=0.4.4
ARG REVISION=""
ARG CREATED=""

LABEL org.opencontainers.image.title="stury" \
      org.opencontainers.image.description="Query, schema, and lossless edit tool for 15+ formats (jq, SQL, JSONPath)" \
      org.opencontainers.image.url="https://github.com/filip-41/stury" \
      org.opencontainers.image.source="https://github.com/filip-41/stury" \
      org.opencontainers.image.documentation="https://github.com/filip-41/stury/blob/main/docs/cli.md" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}"

COPY ${BINARY_DIR}/linux-${TARGETARCH}/stury /usr/local/bin/stury
COPY LICENSE THIRD_PARTY_NOTICES /usr/share/licenses/stury/

ENTRYPOINT ["/usr/local/bin/stury"]

# ---------------------------------------------------------------------------
# Stage 3: Default minimal scratch image from Stage 1 source build
# ---------------------------------------------------------------------------
FROM scratch AS runtime

ARG VERSION=0.4.4
ARG REVISION=""
ARG CREATED=""

LABEL org.opencontainers.image.title="stury" \
      org.opencontainers.image.description="Query, schema, and lossless edit tool for 15+ formats (jq, SQL, JSONPath)" \
      org.opencontainers.image.url="https://github.com/filip-41/stury" \
      org.opencontainers.image.source="https://github.com/filip-41/stury" \
      org.opencontainers.image.documentation="https://github.com/filip-41/stury/blob/main/docs/cli.md" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}"

COPY --from=builder /src/build/stury /usr/local/bin/stury
COPY --from=builder /src/LICENSE /src/THIRD_PARTY_NOTICES /usr/share/licenses/stury/

ENTRYPOINT ["/usr/local/bin/stury"]
