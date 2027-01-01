FROM swift:6.3-noble@sha256:cd45c27b3abc42310c33cfaf3008b18156cbdc9187834c9617e8f43a26d2675c AS build
WORKDIR /build
COPY Package.swift Package.resolved ./
RUN swift package resolve
COPY Sources ./Sources
COPY Tests ./Tests
RUN swift build -c release

FROM swift:6.3-noble@sha256:cd45c27b3abc42310c33cfaf3008b18156cbdc9187834c9617e8f43a26d2675c
WORKDIR /app
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /build/.build/release/NexaWalRates /app/NexaWalRates
RUN mkdir -p /data
ENV PORT=8080 RATE_SNAPSHOT_PATH=/data/rates.json
EXPOSE 8080
CMD ["/app/NexaWalRates", "serve", "--env", "production"]
