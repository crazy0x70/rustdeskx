FROM rust:1-bookworm AS builder

RUN apt-get update && apt-get install -y --no-install-recommends \
    pkg-config \
    libssl-dev \
    libclang-dev \
    cmake \
    protobuf-compiler \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY libs/hbb_common /build/libs/hbb_common
COPY server /build/server

RUN cargo build --locked --release --manifest-path server/Cargo.toml --bins

FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    libssl3 \
    tzdata \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /build/server/target/release/hbbs /usr/bin/hbbs
COPY --from=builder /build/server/target/release/hbbr /usr/bin/hbbr
COPY --from=builder /build/server/target/release/rustdesk-utils /usr/bin/rustdesk-utils

WORKDIR /root
EXPOSE 21115 21116 21116/udp 21117 21118 21119
CMD ["hbbs"]
