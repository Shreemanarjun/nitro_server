#!/usr/bin/env bash
# Profiles an HttpArena entry under load with perf, in the Linux VM. Server on
# cores 0-1, generator on 2-3. The load runs 14 s; perf samples 8 s of it.
#   perf.sh <HttpArena checkout> <entry> h2  [url]      h2load, h2c, 64 conns, -m 100
#   perf.sh <HttpArena checkout> <entry> h1  [url] [p]  gcannon, 256 conns, pipeline p
set -euo pipefail
ARENA="$1"; ENTRY="$2"; KIND="${3:-h2}"
docker rm -f perf-server >/dev/null 2>&1 || true
docker run -d --name perf-server --network host --cpuset-cpus=0-1 \
  --security-opt seccomp=unconfined --ulimit nofile=65536:65536 \
  -v "$ARENA/data/dataset.json:/data/dataset.json:ro" -v "$ARENA/data/static:/data/static:ro" \
  -v "$ARENA/certs:/certs:ro" "httparena-$ENTRY" >/dev/null
sleep 3
if [ "$KIND" = h2 ]; then
  docker run --rm --network host --cpuset-cpus=2-3 h2load:1.69.0 \
    "${4:-http://localhost:8082/baseline2?a=1&b=1}" -p h2c -c 64 -m 100 -t 2 -D 14 >/tmp/load.out 2>&1 &
else
  docker run --rm --network host --cpuset-cpus=2-3 --security-opt seccomp=unconfined \
    --ulimit memlock=-1:-1 --ulimit nofile=65536:65536 gcannon:latest \
    "${4:-http://localhost:8080/pipeline}" -c 256 -t 2 -d 14s -p "${5:-16}" >/tmp/load.out 2>&1 &
fi
sleep 4
sudo perf record -q -a -C 0,1 -g -F 999 -o /tmp/perf.data -- sleep 8 >/dev/null 2>&1
wait
grep -E "finished in|Throughput|Bandwidth" /tmp/load.out
sudo perf report -i /tmp/perf.data --no-children --sort dso,symbol --stdio 2>/dev/null | grep -v "^$\|^#" | grep "%" | head -400
docker rm -f perf-server >/dev/null
