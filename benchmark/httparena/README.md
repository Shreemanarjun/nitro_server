# HttpArena

[HttpArena](https://github.com/http-arena/HttpArena) runs every framework as
a Docker image through the same profiles: HTTP/1.1, pipelining, JSON, TLS,
HTTP/2, static files, WebSocket. It is Linux-only; on macOS run its scripts
inside the colima VM.

The nitro_server entry lives in an HttpArena checkout under
`frameworks/nitro-server/` (the release on pub.dev). To measure a change
before a release, `dev_entry.sh` makes a second entry, `nitro-dev`, that is
the same server built against this working tree with the engine compiled from
source:

```sh
benchmark/httparena/dev_entry.sh ../HttpArena          # after every change
colima ssh -- bash -lc 'cd <checkout> && ./scripts/validate.sh nitro-dev'
colima ssh -- bash -lc 'cd <checkout> && HOST_PROFILE=rpi \
  ./scripts/benchmark.sh nitro-dev baseline-h2c,json-tls --save'
```

`perf.sh <checkout> <entry> h2|h1` profiles an entry with `perf` under the
HTTP/2 baseline load (h2load) or the pipelined HTTP/1.1 load (gcannon). Run
it in the VM.

`benchmark.sh` retunes the VM (sysctl, loopback MTU, docker restart): restart
colima afterwards. Do not build on the host while it runs. Compare only
entries run back to back in one VM session; a claim about a nitro change
still needs the blackbox A/B of [BENCHMARKING.md](../BENCHMARKING.md).

## Results, 2026-12-09

`HOST_PROFILE=rpi`: server on two cores, load generators on two others, best
of 3 runs of 5 s. Apple Silicon, colima VM, Linux 6.8. Requests per second.
"1.1.0" is the release on pub.dev with `ResponseContext.jsonBody` on the JSON
route; "1.1.1" is this tree with `ResponseContext.jsonWriter` there. The runs
were spread over one day: read a ratio under 1.1x as a tie.

| profile (connections) | 1.1.0 | 1.1.1 | dox 3.2.9 |
|---|--:|--:|--:|
| baseline (256) | 227,142 | 252,547 | 245,258 |
| pipelined (256) | 277,261 | 796,480 | 1,659,926 |
| limited-conn (256) | 200,448 | 199,709 | 247,911 |
| json-comp (256) | 12,665 | 22,321 | 50,661 |
| json-tls (256) | 29,314 | 72,706 | 125,323 |
| baseline-h2 (64) | 86,914 | 387,824 | 1,000,706 |
| baseline-h2c (64) | 102,134 | 407,884 | 1,020,712 |
| baseline-h2c (256) | 97,975 | 333,144 | 983,721 |
| json-h2c (256) | 25,158 | 72,316 | 228,316 |
| static-h2 (64) | 3,947 | 4,970 | 3,691 |
| async (4096) | 129,089 | not rerun | 99,674 |
| echo-ws (256) | 212,962 | not rerun | not entered |

The validator passes 101 checks out of 101 for this tree. Against 1.1.0 the
entry passes them only with `ResponseContext.jsonBody` on the JSON route (the
first bug below), so the entry as written needs 1.1.1.

## What the run found

- **`compress()` skipped `jsonWriter` bodies.** The bytes of such a response
  live in its native writer, `body` is null, and the middleware returned it
  unchanged. Fixed; `test/brotli_test.dart`.
- **HTTP/2 wrote once per frame.** Every answer went through the loop's queue
  and each nghttp2 frame (HEADERS, DATA) became its own write and its own TLS
  record run. Now the session gathers the frames of one pump into one buffer,
  and an isolate answering a batch submits each stream and pumps each
  connection once at its next poll, under the same watchdog as held HTTP/1.1
  answers. h2c baseline: 103k to 259k req/s.
- **Every bodyless HTTP/2 request left a stale end marker.** The session
  emitted a body-end record after a head that was already complete; the
  runner had answered by then and parked the marker as "early", and trimming
  that set cost 19% of the server's CPU. The session no longer emits it and
  the runner drops the end of an answered request. 259k to 331k req/s.

- **A pipelined run was taken one request per poll.** A connection was busy
  while its request was at the isolate, so sixteen pipelined requests took
  sixteen polls and sixteen writes. An isolate-driven loop now takes the
  plain handler requests that follow a dispatched one in the same batch (up
  to the batch cap), and the answers the isolate gives in order leave in one
  write. An answer given before its turn, a stream included, waits in its
  connection's parked list. Anything that is not a plain handler request (a
  body, an upgrade, a static route, a 404) stays in the buffer until the ones
  in flight are answered. TLS connections and engine-thread loops are as
  before. 277k to 613k req/s.

- **`Server-Timing` defeated the header caches.** It is on by default and its
  value differs for every answer, so the runner encoded the whole header list
  again each time and the engine decoded and checked it again. The runner now
  rewrites only the value's digits, the engine only that one line, and an
  answer reads the clock once instead of twice. Same tree before and after:
  pipelined 613k to 796k, baseline 233k to 253k, h2c 342k to 408k req/s.
- **`JsonWriter` crossed into the engine for every token.** It writes its
  bytes in Dart now and the native writer is gone. `benchmark/string_bench.dart`
  (AOT, 20 objects of 6 fields): 11.4 us to 6.4 us; 50 string values: 6.2 us
  to 4.2 us.

## What is still open

What is left is CPU per request, spread thin (the profiles are flat):

- Pipelined, where no system call hides it: 2.5 us per request on two cores
  against dox's 1.2 us.
- HTTP/2 is 2.5x behind dox (HPACK, per-stream allocations, the Dart handler
  path); the server also sits at about 170% of its two cores there, so some
  of the gap is waiting.
- JSON is 0.3x to 0.6x of dox. The writer is a third of the server's CPU on
  that route; the rest is the 4 KB body copied several times on its way out
  (five times over HTTP/2). With compression, brotli quality 4 runs on the
  isolate for every response, where dox gzips on a native thread.
- limited-conn is 0.8x.
