# Blackbox cross-framework benchmark

Throughput + full latency distribution + peak memory, one run, medians over reps.

**Headline (2 server cores, 2026-12-07):** dox_core 3.2.13 on its default Rust server (dox_http_native 3.2.12) answers the light handler routes at **2.0–2.3× nitro's req/s** (251–290k vs 124–131k) with a much flatter tail (p99 ≈ 0.5 ms vs 3.2–3.4 ms), is 1.26× on `POST /echo` (106k vs 84k) and peaks at about half the memory (23 vs 49 MB). nitro leads on `/work` (CPU-bound JSON: 22.2k vs 18.5k, 1.2×) and is level on the engine-served `/static` (293k vs 285k).

Reading the numbers:

- **Outside the noise floor.** Over the 5 interleaved reps the two sides' req/s ranges never overlap on any equal-work route (light routes: nitro 117–139k, dox 221–295k; `/work`: 21–23k vs 18–19k; `/echo`: 83–87k vs 104–107k). Raw samples: `out/raw/samples.csv` of this run.
- **dox's light-route lead is a lower bound.** dox's light routes and nitro's `/static` all stop near 290k, which looks like the ceiling of `oha` on its 2 client cores rather than of either server.
- **Where nitro's time goes.** nitro's engine alone (`/static`, no handler) is as fast as dox's whole handler path; a handler route costs nitro the hop from the engine's I/O threads to a Dart isolate and back, on every request. With 2 server cores nitro runs 2 isolates plus 2 engine event loops.
- **Header bytes differ by 24 on every route:** nitro sends `Connection: keep-alive`, dox does not. Bodies and content types are identical.
- **Quick run:** 5 s per route (the usual report uses 10 s); same interleaving, warmup and medians.

`p50:p99` is the tail-flatness ratio: **lower = flatter distribution, NOT faster.** **bold** req/s = fastest for that route.

(only one nitro variant ran: no @Native vs DynamicLibrary comparison in this report)



## Machine
- generator: oha 1.16.0 — run IN-container, pinned to cores 2-3 (disjoint from the server's 0-1)
- container: Debian GNU/Linux 13 (trixie) on aarch64; VM cores visible=4
- server cores=0-1 (2), client cores=2-3; memory cap=5.8 GiB
- load: 64 connections, 5s/route, 5 reps interleaved (order reversed on even reps), keep-alive; median reported
- host: docker --cpuset-cpus pin inside colima VM (Apple Silicon). For a cross-machine matrix, rerun run.sh on each host.
- image: nitro-blackbox 0bae4f97c8b9, tree 894578d (nitro_server 1.1.0, nitro 0.9.3) + the then-uncommitted dox harness files (benchmark/dox_server, Dockerfile step 4b, orchestrate.sh entries); Dart 3.14.2
- rerun (from the repo root; builds the same image, then runs this exact configuration):

  ```sh
  benchmark/blackbox/run.sh --cpus 0-3 --mem 4g --reps 5 --duration 5s --connections 64 --frameworks "nitro-native dox"
  ```

## Per-framework configuration (equal CPU budget = 2 cores)
- **nitro-native**: @Native code asset; isolates=2, engine event loops=2; parity config: no Server-Timing/x-server/Keep-Alive line, no per-request timeout, HTTP/1.1 only, no metrics recording
- **dox**: dox_core on its default server dox_http_native (Rust HTTP parsing, handlers in Dart); totalIsolate=2 (SO_REUSEPORT); parity config: default response headers cleared like dartio/shelf, CORS off, HTTP/1.1 only


## Equal-work routes (same handler work, equal CPU budget)

`/work` encodes 200 JSON records **per request** on both sides (byte-identical output, validated below): nitro through its native `JsonWriter`, dox by building the same text inline and sending the bytes (no per-request `List<Map>` on either side).

| route | framework | req/s | p50 | p90 | p95 | p99 | p50:p99 |
|---|---|--:|--:|--:|--:|--:|--:|
| /hello | nitro-native | 124345 | 0.29 | 1.16 | 2.25 | 3.31 | 11.3× |
| /hello | dox | **290302** | 0.20 | 0.29 | 0.35 | 0.49 | 2.4× |
| | | | | | | | |
| /json | nitro-native | 125509 | 0.30 | 1.05 | 2.25 | 3.37 | 11.3× |
| /json | dox | **288719** | 0.20 | 0.31 | 0.36 | 0.50 | 2.4× |
| | | | | | | | |
| /q?a=1&b=two | nitro-native | 126382 | 0.30 | 0.98 | 1.83 | 3.24 | 10.8× |
| /q?a=1&b=two | dox | **251178** | 0.23 | 0.38 | 0.44 | 0.57 | 2.5× |
| | | | | | | | |
| /users/42 | nitro-native | 126060 | 0.30 | 0.89 | 1.99 | 3.31 | 11.2× |
| /users/42 | dox | **276976** | 0.21 | 0.33 | 0.40 | 0.53 | 2.5× |
| | | | | | | | |
| /files/x | nitro-native | 129200 | 0.29 | 0.95 | 1.94 | 3.27 | 11.2× |
| /files/x | dox | **263265** | 0.22 | 0.36 | 0.42 | 0.56 | 2.6× |
| | | | | | | | |
| /mw | nitro-native | 130930 | 0.29 | 0.90 | 1.82 | 3.20 | 10.9× |
| /mw | dox | **287117** | 0.21 | 0.29 | 0.35 | 0.51 | 2.5× |
| | | | | | | | |
| /work | nitro-native | **22238** | 2.84 | 4.27 | 4.79 | 5.86 | 2.1× |
| /work | dox | 18485 | 3.45 | 3.84 | 4.03 | 4.66 | 1.3× |
| | | | | | | | |
| /echo|POST|4096 | nitro-native | 84334 | 0.48 | 1.63 | 2.34 | 3.36 | 7.0× |
| /echo|POST|4096 | dox | **106436** | 0.58 | 0.87 | 0.97 | 1.15 | 2.0× |
| | | | | | | | |

## Engine fast-path (NOT equal work — shown separately)

nitro answers `/static` from the engine (`getStatic`, no handler/FFI); the other frameworks run a handler returning the same bytes. Illustrates nitro's cached-response path, not an apples-to-apples comparison.

| route | framework | req/s | p50 | p90 | p95 | p99 | p50:p99 |
|---|---|--:|--:|--:|--:|--:|--:|
| /static | nitro-native | **293221** | 0.21 | 0.27 | 0.30 | 0.40 | 1.9× |
| /static | dox | 285411 | 0.21 | 0.30 | 0.37 | 0.51 | 2.5× |
| | | | | | | | |

## Peak memory (RSS MB — whole-workload high-water per framework)

Server process tree, median of per-rep peaks. Per-route memory is not isolated (routes share one server per rep), so it is one number per framework, not a column.

nitro's number is 2 isolate Dart heaps plus the native libuv engine; dox's is 2 isolate Dart heaps plus its Rust server. Per-rep peaks: nitro 48.8–49.7 MB, dox 22.8–24.1 MB.

| framework | peak RSS MB |
|---|--:|
| nitro-native | 49 |
| dox | 23 |

## Response validation (rep 1)

Body-byte length per route must agree across frameworks (equal bytes = fair). Mismatches flagged.
Header bytes include the Date line (fixed length), so equal header bytes = equal wire overhead.

| route | bodies agree? | body bytes | headers agree? | header bytes |
|---|---|---|---|---|
| /hello | ✅ | nitro-native=12, dox=12 | ⚠️ differ | nitro-native=140, dox=116 |
| /json | ✅ | nitro-native=45, dox=45 | ⚠️ differ | nitro-native=140, dox=116 |
| /static | ✅ | nitro-native=12, dox=12 | ⚠️ differ | nitro-native=126, dox=102 |
| /q?a=1&b=two | ✅ | nitro-native=19, dox=19 | ⚠️ differ | nitro-native=147, dox=123 |
| /users/42 | ✅ | nitro-native=7, dox=7 | ⚠️ differ | nitro-native=140, dox=116 |
| /files/x | ✅ | nitro-native=13, dox=13 | ⚠️ differ | nitro-native=141, dox=117 |
| /mw | ✅ | nitro-native=12, dox=12 | ⚠️ differ | nitro-native=140, dox=116 |
| /work | ✅ | nitro-native=11617, dox=11617 | ⚠️ differ | nitro-native=150, dox=126 |
| /echo|POST|4096 | ✅ | nitro-native=4096, dox=4096 | ⚠️ differ | nitro-native=142, dox=118 |

All sampled responses returned HTTP 200.
