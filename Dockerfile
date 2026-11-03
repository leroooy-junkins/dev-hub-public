# Multi-stage Dockerfile for Dev Hub
# Stage 1: Build binary with GHC & Cabal
FROM haskell:9.10-slim-bookworm AS builder

WORKDIR /build

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    libgmp-dev \
    libsqlite3-dev \
    pkg-config \
    zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*

# Cache dependencies
COPY hub/cabal.project hub/dev-hub.cabal /build/hub/
WORKDIR /build/hub
RUN cabal update && cabal build --only-dependencies -j

# Copy source and build executable
COPY hub/ /build/hub/
RUN cabal build -O2 -j && \
    cp $(cabal list-bin -O2 dev-hub) /build/dev-hub && \
    strip /build/dev-hub

# Stage 2: Minimal runtime image
FROM debian:bookworm-slim AS runner

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    libgmp10 \
    libsqlite3-0 \
    tzdata \
    zlib1g \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY --from=builder /build/dev-hub /app/dev-hub
COPY hub/static /app/static
COPY config/pricing.json /app/config/pricing.json
COPY config/projects.json /app/config/projects.json

ENV HUB_DB=/data/dev-hub.db \
    HUB_CONFIG=/app/config \
    HUB_TOKENS=/app/config/tokens.json \
    HUB_STATIC=/app/static \
    HUB_BIND=0.0.0.0 \
    HUB_PORT=8000 \
    HUB_HOSTS=workstation

EXPOSE 8000

VOLUME ["/data"]

ENTRYPOINT ["/app/dev-hub"]
