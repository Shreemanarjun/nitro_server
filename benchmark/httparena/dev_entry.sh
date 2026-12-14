#!/usr/bin/env bash
# Makes the HttpArena entry `nitro-dev`: the `nitro-server` entry of an
# HttpArena checkout, built against THIS working tree (engine from source)
# instead of the release on pub.dev. For measuring a change before a release;
# never an entry to send upstream.
#
#   benchmark/httparena/dev_entry.sh <HttpArena checkout>
#   (in the checkout, on Linux)  ./scripts/benchmark.sh nitro-dev [profiles]
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
ARENA="${1:?usage: dev_entry.sh <HttpArena checkout>}"
SRC="$ARENA/frameworks/nitro-server"
DEV="$ARENA/frameworks/nitro-dev"
mkdir -p "$DEV/bin" "$DEV/pkg"
# The tracked files as they are now in the working tree.
(cd "$REPO" && git ls-files -z | rsync -a --delete --from0 --files-from=- . "$DEV/pkg/")
cp "$SRC/bin/server.dart" "$DEV/bin/server.dart"
sed 's/"display_name": "nitro_server"/"display_name": "nitro_server (dev)"/' "$SRC/meta.json" >"$DEV/meta.json"
cat >"$DEV/pubspec.yaml" <<'YAML'
name: httparena_nitro_dev
publish_to: 'none'

environment:
  sdk: ^3.13.0

dependencies:
  nitro_server:
    path: pkg
YAML
cat >"$DEV/Dockerfile" <<'DOCKER'
FROM dart:3.14
RUN apt-get update && apt-get install -y --no-install-recommends \
      cmake clang make pkg-config libssl-dev libuv1-dev libbrotli-dev libnghttp2-dev zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY pkg pkg
COPY pubspec.yaml ./
RUN dart pub get
COPY bin bin
# The build hook takes the engine the package built at build/lib (hooks do not
# see this environment, so NITRO_SERVER_BUILD_FROM_SOURCE would not reach it).
RUN cmake -S pkg/src -B pkg/build/lib -DCMAKE_BUILD_TYPE=Release -DNITRO_SERVER_HTTP2=ON \
    && cmake --build pkg/build/lib --parallel
RUN dart build cli --target bin/server.dart --output /app/build \
    && cmp pkg/build/lib/libnitro_server.so build/bundle/lib/libnitro_server.so
EXPOSE 8080 8081 8082 8443
ENTRYPOINT ["/app/build/bundle/bin/server"]
DOCKER
printf '*\n' >"$DEV/.gitignore"
echo "nitro-dev entry ready in $DEV"
