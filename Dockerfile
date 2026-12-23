# docker buildx build --platform linux/amd64 --load -t cln-sphinx .
#
# Layers:
#   builder  -> compiles the HTLC interceptor plugin (gateway-cln-extension)
#   final    -> official Core Lightning image + that plugin
#
# CLN itself is NOT built here. It comes from the official image. Pin by digest:
# the v26.06.7 tag served an unpatched image between 28 Aug and 1 Sep 2026.
# Upstream's CI compiles the image, so check that its provenance names the
# release tag's commit (see "Publish" in the readme).

ARG CLN_IMAGE=elementsproject/lightningd:v26.06.12@sha256:daa3a08a04924683de4c523037d56c2ff58bd6b664171f964e83dba76fbb05b1

# Builder must match the runtime image's Debian release (glibc).
FROM debian:bookworm-slim AS builder

RUN apt-get update -qq && \
    apt-get install -qq -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    git \
    pkg-config \
    protobuf-compiler \
    libssl-dev \
    libclang-dev

ENV RUST_PROFILE=release
ENV PATH=$PATH:/root/.cargo/bin/
# Pinned: the fedimint branch is from April 2024; newer stable may not compile it.
ARG RUST_VERSION=1.84.0
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain ${RUST_VERSION} --profile minimal

# HTLC interceptor: fedimint's gateway-cln-extension with the sphinx patch
# (intercept every HTLC and forward the raw onion), from its intercept-onion-4
# branch. Pinned by commit: with a branch name, a cached build keeps the old code.
ARG FEDIMINT_COMMIT=728773b342a3c2284bd8424b0352921a001ea191
RUN git init -q /tmp/fedimint && \
    git -C /tmp/fedimint fetch -q --depth 1 https://github.com/stakwork/fedimint.git ${FEDIMINT_COMMIT} && \
    git -C /tmp/fedimint checkout -q FETCH_HEAD
RUN cargo build --release \
    --manifest-path /tmp/fedimint/Cargo.toml \
    --config /tmp/fedimint/.cargo/config.toml \
    --bin gateway-cln-extension

FROM ${CLN_IMAGE}

# /usr/local/libexec/c-lightning is where CLN lives in the official image, or a
# symlink to it (v26.06.7), so this one path works for both. It is also the path
# sphinx-swarm and deploy/v2 pass to --plugin.
COPY --from=builder /tmp/fedimint/target/release/gateway-cln-extension /usr/local/libexec/c-lightning/plugins/gateway-cln-extension
