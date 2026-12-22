# deepcut on Linux: a podcast archive that keeps itself.
# Build from the package's folder:  docker build -f Docker/Dockerfile -t deepcut .

FROM swift:6.4-noble AS build
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev libcurl4-openssl-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Package.swift ./
COPY Sources ./Sources
# The manifest names the tests' folder, so it has to be there; nothing in it is built.
COPY Tests ./Tests
# Stripped of its symbols, the program is about a third smaller.
RUN swift build -c release --product deepcut --static-swift-stdlib \
    && cp "$(swift build -c release --show-bin-path)/deepcut" /deepcut \
    && strip /deepcut

FROM ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends \
        libsqlite3-0 libcurl4 libxml2 ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 10001 --create-home deepcut \
    && mkdir -p /data /archive && chown deepcut:deepcut /data /archive
COPY --from=build /deepcut /usr/local/bin/deepcut
COPY Docker/entrypoint.sh /usr/local/bin/deepcut-archive
USER deepcut
ENV DEEPCUT_LIBRARY=/data/deepcut.sqlite \
    DEEPCUT_ARCHIVE=/archive \
    DEEPCUT_INTERVAL=6h
VOLUME ["/data", "/archive"]
ENTRYPOINT ["deepcut-archive"]
