FROM debian:bookworm-slim AS runtime-base

LABEL org.opencontainers.image.title="RustDeskX Server" \
      org.opencontainers.image.description="Self-hosted RustDeskX ID/Rendezvous (hbbs) and Relay (hbbr) server"

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    libssl3 \
    tzdata \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /root
EXPOSE 21115 21116 21116/udp 21117 21118 21119
STOPSIGNAL SIGTERM

FROM runtime-base AS release-prebuilt

COPY server/prebuilt/hbbs /usr/bin/hbbs
COPY server/prebuilt/hbbr /usr/bin/hbbr
COPY server/prebuilt/rustdesk-utils /usr/bin/rustdesk-utils

RUN chmod 0755 /usr/bin/hbbs /usr/bin/hbbr /usr/bin/rustdesk-utils

CMD ["hbbs"]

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

FROM runtime-base AS release

COPY --from=builder /build/server/target/release/hbbs /usr/bin/hbbs
COPY --from=builder /build/server/target/release/hbbr /usr/bin/hbbr
COPY --from=builder /build/server/target/release/rustdesk-utils /usr/bin/rustdesk-utils

RUN chmod 0755 /usr/bin/hbbs /usr/bin/hbbr /usr/bin/rustdesk-utils

CMD ["hbbs"]
