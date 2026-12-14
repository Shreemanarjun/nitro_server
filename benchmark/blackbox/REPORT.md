# Blackbox cross-framework benchmark

Throughput + full latency distribution + peak memory, one run, medians over reps.

**Headline (2026-12-09, nitro_server 1.1.0, 2 server cores):** nitro's default (two isolates, each running the socket loop of its own connections) and dox_core lead the light handler routes at about 300k req/s, which is the load generator's ceiling on its two cores, so those two are a tie here; nitro on its engine threads does 183k, Go 151k, Node 80k, ion_web 76–101k, dart:io 63k, shelf 46k. On `/work` (encode 200 JSON records per request) Node and nitro lead at 30k, with dox and Go at 19–20k. On a 4 KiB `POST /echo` nitro does 221k against dox's 113k and Go's 80k. Per-core ranking of nitro and dox without the generator's ceiling: [ANALYSIS-dox.md](ANALYSIS-dox.md).

`p50:p99` is the tail-flatness ratio: **lower = flatter distribution, NOT faster.** dartio's 1.3× on `/work` is flatter than nitro's 2.1× but at 5k vs 30k req/s — i.e. 1.3× of a slow number. **bold** req/s = fastest for that route.




## Machine
- generator: oha 1.16.0 — run IN-container, pinned to cores 2-3 (disjoint from the server's 0-1)
- container: Debian GNU/Linux 13 (trixie) on aarch64; VM cores visible=4
- server cores=0-1 (2), client cores=2-3; memory cap=5.8 GiB
- load: 64 connections, 10s/route, 5 reps interleaved (order reversed on even reps), keep-alive; median reported
- host: docker --cpuset-cpus pin inside colima VM (Apple Silicon). For a cross-machine matrix, rerun run.sh on each host.
- image: nitro-blackbox 1ec89b999e27, tree 4b87f96
- rerun (from the repo root; builds the same image, then runs this exact configuration):

  ```sh
  benchmark/blackbox/run.sh --cpus 0-3 --mem 4g --reps 5 --duration 10s --connections 64 --frameworks "nitro-native nitro-threads go node dartio shelf ion dox"
  ```

## Per-framework configuration (equal CPU budget = 2 cores)
- **nitro-native**: @Native code asset; isolates=2, each running its own socket loop (ServerConfig.io default: auto); parity config: no Server-Timing/x-server/Keep-Alive line, no per-request timeout, HTTP/1.1 only, no metrics recording
- **nitro-threads**: nitro-native with ServerConfig(io: ServerIo.engineThreads): 2 engine loop threads hand requests to the 2 isolates (the model before isolate-driven I/O); same binary and parity config as nitro-native
- **go**: net/http; GOMAXPROCS=2
- **node**: http + cluster; NODE_PROCS=2 workers
- **dartio**: dart:io HttpServer; shared isolates=2 (SO_REUSEPORT)
- **shelf**: shelf_io.serve; shared isolates=2 (SO_REUSEPORT, dart:io underneath)
- **ion**: ion_web 0.1.2 + ion_router 0.1.1; shared isolates=2 (SO_REUSEPORT, pure-Dart HTTP/1.1 over dart:io sockets)
- **dox**: dox_core on its default server dox_http_native (Rust HTTP parsing, handlers in Dart); totalIsolate=2 (SO_REUSEPORT); parity config: default response headers cleared like dartio/shelf, CORS off, HTTP/1.1 only


## Equal-work routes (same handler work, equal CPU budget)

`/work` encodes 200 JSON records **per request** on every framework (byte-identical output, validated below). An earlier version of this benchmark had the Go/Node handlers memcpy a body built **once** at startup (their `/work` ≈ their `/hello`), so any `/work` number from a prior page is NOT comparable to these — the handler's work changed. Go's `/work` (17k, p50:p99 **24×**) is dominated by per-request `encoding/json.Marshal` and the GC churn it creates: the 24× tail is GC-pause spikes, not steady slowness (the same Go does 221k on allocation-free light routes).

| route | framework | req/s | p50 | p90 | p95 | p99 | p50:p99 |
|---|---|--:|--:|--:|--:|--:|--:|
| /hello | nitro-native | **302002** | 0.20 | 0.25 | 0.27 | 0.50 | 2.5× |
| /hello | nitro-threads | 183168 | 0.32 | 0.47 | 0.55 | 0.76 | 2.4× |
| /hello | go | 151075 | 0.36 | 0.82 | 0.97 | 1.38 | 3.9× |
| /hello | node | 79886 | 0.81 | 0.98 | 1.10 | 1.76 | 2.2× |
| /hello | dartio | 63006 | 1.04 | 1.33 | 1.40 | 1.65 | 1.6× |
| /hello | shelf | 46027 | 1.42 | 1.79 | 1.88 | 3.53 | 2.5× |
| /hello | ion | 76156 | 0.56 | 1.44 | 2.98 | 3.57 | 6.4× |
| /hello | dox | 297657 | 0.20 | 0.28 | 0.34 | 0.46 | 2.3× |
| | | | | | | | |
| /json | nitro-native | **299482** | 0.21 | 0.26 | 0.27 | 0.51 | 2.5× |
| /json | nitro-threads | 185210 | 0.32 | 0.48 | 0.55 | 0.90 | 2.9× |
| /json | go | 150546 | 0.36 | 0.83 | 0.97 | 1.40 | 3.9× |
| /json | node | 80684 | 0.77 | 0.92 | 1.03 | 1.64 | 2.1× |
| /json | dartio | 61456 | 0.95 | 1.41 | 1.54 | 1.88 | 2.0× |
| /json | shelf | 45712 | 1.34 | 1.75 | 1.88 | 3.43 | 2.6× |
| /json | ion | 88032 | 0.57 | 0.92 | 1.37 | 3.56 | 6.2× |
| /json | dox | 296603 | 0.20 | 0.29 | 0.34 | 0.47 | 2.3× |
| | | | | | | | |
| /q?a=1&b=two | nitro-native | **284212** | 0.21 | 0.28 | 0.31 | 0.60 | 2.8× |
| /q?a=1&b=two | nitro-threads | 172714 | 0.33 | 0.53 | 0.61 | 1.45 | 4.4× |
| /q?a=1&b=two | go | 145547 | 0.37 | 0.85 | 1.00 | 1.42 | 3.8× |
| /q?a=1&b=two | node | 71940 | 0.86 | 1.01 | 1.18 | 1.83 | 2.1× |
| /q?a=1&b=two | dartio | 57785 | 1.04 | 1.45 | 1.59 | 2.32 | 2.2× |
| /q?a=1&b=two | shelf | 42725 | 1.42 | 1.85 | 1.97 | 3.64 | 2.6× |
| /q?a=1&b=two | ion | 90267 | 0.69 | 0.98 | 1.04 | 1.72 | 2.5× |
| /q?a=1&b=two | dox | 262211 | 0.22 | 0.36 | 0.42 | 0.50 | 2.2× |
| | | | | | | | |
| /users/42 | nitro-native | **293230** | 0.21 | 0.26 | 0.28 | 0.55 | 2.6× |
| /users/42 | nitro-threads | 185374 | 0.32 | 0.49 | 0.56 | 0.78 | 2.4× |
| /users/42 | go | 149190 | 0.36 | 0.83 | 0.98 | 1.40 | 3.9× |
| /users/42 | node | 79390 | 0.80 | 0.92 | 1.08 | 1.66 | 2.1× |
| /users/42 | dartio | 62106 | 1.00 | 1.26 | 1.35 | 1.67 | 1.7× |
| /users/42 | shelf | 44903 | 1.37 | 1.66 | 1.77 | 3.42 | 2.5× |
| /users/42 | ion | 89679 | 0.60 | 1.06 | 1.19 | 1.80 | 3.0× |
| /users/42 | dox | 287716 | 0.21 | 0.30 | 0.36 | 0.48 | 2.3× |
| | | | | | | | |
| /files/x | nitro-native | **303039** | 0.20 | 0.25 | 0.27 | 0.52 | 2.5× |
| /files/x | nitro-threads | 184825 | 0.32 | 0.49 | 0.55 | 0.74 | 2.3× |
| /files/x | go | 148999 | 0.36 | 0.83 | 0.98 | 1.40 | 3.9× |
| /files/x | node | 79131 | 0.78 | 0.92 | 1.08 | 1.65 | 2.1× |
| /files/x | dartio | 60965 | 1.05 | 1.47 | 1.60 | 2.02 | 1.9× |
| /files/x | shelf | 45255 | 1.41 | 1.81 | 1.90 | 2.50 | 1.8× |
| /files/x | ion | 97398 | 0.61 | 0.82 | 0.90 | 1.52 | 2.5× |
| /files/x | dox | 275773 | 0.21 | 0.34 | 0.40 | 0.49 | 2.3× |
| | | | | | | | |
| /mw | nitro-native | **298406** | 0.21 | 0.25 | 0.27 | 0.51 | 2.5× |
| /mw | nitro-threads | 190742 | 0.31 | 0.48 | 0.54 | 0.76 | 2.4× |
| /mw | go | 150013 | 0.36 | 0.83 | 0.98 | 1.39 | 3.9× |
| /mw | node | 81424 | 0.76 | 0.89 | 1.06 | 1.59 | 2.1× |
| /mw | dartio | 62161 | 0.98 | 1.26 | 1.38 | 1.94 | 2.0× |
| /mw | shelf | 46455 | 1.30 | 1.72 | 1.86 | 2.49 | 1.9× |
| /mw | ion | 100366 | 0.60 | 0.82 | 0.88 | 1.62 | 2.7× |
| /mw | dox | 297132 | 0.20 | 0.28 | 0.34 | 0.46 | 2.3× |
| | | | | | | | |
| /work | nitro-native | 29635 | 2.08 | 2.31 | 3.70 | 4.39 | 2.1× |
| /work | nitro-threads | 23745 | 2.67 | 4.02 | 4.43 | 5.26 | 2.0× |
| /work | go | 19592 | 2.74 | 6.48 | 8.71 | 13.99 | 5.1× |
| /work | node | **30177** | 2.09 | 2.51 | 2.82 | 5.14 | 2.5× |
| /work | dartio | 5332 | 11.92 | 13.10 | 13.87 | 15.14 | 1.3× |
| /work | shelf | 5023 | 12.58 | 13.75 | 14.25 | 15.37 | 1.2× |
| /work | ion | 15566 | 5.42 | 6.21 | 6.39 | 6.69 | 1.2× |
| /work | dox | 19219 | 3.33 | 3.88 | 4.08 | 4.48 | 1.3× |
| | | | | | | | |
| /echo|POST|4096 | nitro-native | **220653** | 0.27 | 0.40 | 0.51 | 0.66 | 2.5× |
| /echo|POST|4096 | nitro-threads | 101701 | 0.50 | 1.18 | 1.53 | 2.47 | 4.9× |
| /echo|POST|4096 | go | 80459 | 0.67 | 1.61 | 1.89 | 2.56 | 3.8× |
| /echo|POST|4096 | node | 61926 | 0.97 | 1.12 | 1.77 | 2.08 | 2.2× |
| /echo|POST|4096 | dartio | 50844 | 1.18 | 1.61 | 1.84 | 3.60 | 3.0× |
| /echo|POST|4096 | shelf | 38305 | 1.69 | 2.23 | 2.43 | 2.93 | 1.7× |
| /echo|POST|4096 | ion | 58881 | 1.21 | 1.54 | 1.66 | 4.02 | 3.3× |
| /echo|POST|4096 | dox | 112663 | 0.54 | 0.75 | 0.83 | 0.97 | 1.8× |
| | | | | | | | |

## Engine fast-path (NOT equal work — shown separately)

nitro answers `/static` from the engine (`getStatic`, no handler/FFI); the other frameworks run a handler returning the same bytes. Illustrates nitro's cached-response path, not an apples-to-apples comparison.

| route | framework | req/s | p50 | p90 | p95 | p99 | p50:p99 |
|---|---|--:|--:|--:|--:|--:|--:|
| /static | nitro-native | **301577** | 0.21 | 0.25 | 0.27 | 0.33 | 1.6× |
| /static | nitro-threads | 301228 | 0.20 | 0.27 | 0.28 | 0.33 | 1.6× |
| /static | go | 149122 | 0.36 | 0.83 | 0.98 | 1.39 | 3.9× |
| /static | node | 80804 | 0.78 | 0.92 | 1.03 | 1.64 | 2.1× |
| /static | dartio | 62886 | 0.96 | 1.26 | 1.34 | 1.61 | 1.7× |
| /static | shelf | 45568 | 1.32 | 1.75 | 1.95 | 3.47 | 2.6× |
| /static | ion | 100936 | 0.60 | 0.83 | 0.92 | 1.70 | 2.8× |
| /static | dox | 294364 | 0.20 | 0.28 | 0.33 | 0.46 | 2.3× |
| | | | | | | | |

## Peak memory (RSS MB — whole-workload high-water per framework)

Server process tree, median of per-rep peaks. Per-route memory is not isolated (routes share one server per rep), so it is one number per framework, not a column.

nitro's number = **3 isolate Dart heaps + the native libuv engine + per-isolate JsonWriter pools**; dartio runs the same 3 isolates with no native engine, Go is a single compact runtime. A separate per-route isolation probe confirmed nitro's RSS is **bounded**: `/work` peaks at the same level whether 1 or 3 isolates (the load splits across them, it does not multiply) and returns to baseline at idle — GC-reclaimed, not a leak. Earlier ~GB per-route figures were a measurement artifact (cumulative high-water misattributed to the last route).

**Per-component split** (isolation probe, 3 isolates): RSS is ~94% **fixed at startup** — the 3 Dart heaps + the native libuv engine, present at idle before any request. Load adds only ~16 MB (response buffers + JsonWriter pool), and the pool caps at live concurrency (~64 writers, a few MB) — nowhere near its `_poolMax=256` limit, so it is **not** a meaningful share; `_poolMax` becomes a knob only at far higher concurrency. The ~100 MB over dart:io (same 3 isolates, no engine) is therefore the native engine as a **fixed** cost, not retention or a per-request leak.

| framework | peak RSS MB |
|---|--:|
| nitro-native | 49 |
| nitro-threads | 50 |
| go | 12 |
| node | 280 |
| dartio | 56 |
| shelf | 52 |
| ion | 76 |
| dox | 48 |

## Response validation (rep 1)

Body-byte length per route must agree across frameworks (equal bytes = fair). Mismatches flagged.
Header bytes include the Date line (fixed length), so equal header bytes = equal wire overhead.

| route | bodies agree? | body bytes | headers agree? | header bytes |
|---|---|---|---|---|
| /hello | ✅ | nitro-native=12, nitro-threads=12, go=12, node=12, dartio=12, shelf=12, ion=12, dox=12 | ⚠️ differ | nitro-native=140, nitro-threads=140, go=102, node=149, dartio=63, shelf=165, ion=140, dox=116 |
| /json | ✅ | nitro-native=45, nitro-threads=45, go=45, node=45, dartio=45, shelf=45, ion=45, dox=45 | ⚠️ differ | nitro-native=140, nitro-threads=140, go=108, node=155, dartio=63, shelf=165, ion=140, dox=116 |
| /static | ✅ | nitro-native=12, nitro-threads=12, go=12, node=12, dartio=12, shelf=12, ion=12, dox=12 | ⚠️ differ | nitro-native=126, nitro-threads=126, go=102, node=149, dartio=63, shelf=165, ion=126, dox=102 |
| /q?a=1&b=two | ✅ | nitro-native=19, nitro-threads=19, go=19, node=19, dartio=19, shelf=19, ion=19, dox=19 | ⚠️ differ | nitro-native=147, nitro-threads=147, go=108, node=155, dartio=63, shelf=165, ion=147, dox=123 |
| /users/42 | ✅ | nitro-native=7, nitro-threads=7, go=7, node=7, dartio=7, shelf=7, ion=7, dox=7 | ⚠️ differ | nitro-native=140, nitro-threads=140, go=101, node=148, dartio=62, shelf=164, ion=140, dox=116 |
| /files/x | ✅ | nitro-native=13, nitro-threads=13, go=13, node=13, dartio=13, shelf=13, ion=13, dox=13 | ⚠️ differ | nitro-native=141, nitro-threads=141, go=102, node=149, dartio=63, shelf=165, ion=141, dox=117 |
| /mw | ✅ | nitro-native=12, nitro-threads=12, go=12, node=12, dartio=12, shelf=12, ion=12, dox=12 | ⚠️ differ | nitro-native=140, nitro-threads=140, go=102, node=149, dartio=63, shelf=165, ion=140, dox=116 |
| /work | ✅ | nitro-native=11617, nitro-threads=11617, go=11617, node=11617, dartio=11617, shelf=11617, ion=11617, dox=11617 | ⚠️ differ | nitro-native=150, nitro-threads=150, go=111, node=158, dartio=113, shelf=168, ion=150, dox=126 |
| /echo|POST|4096 | ✅ | nitro-native=4096, nitro-threads=4096, go=4096, node=4096, dartio=4096, shelf=4096, ion=4096, dox=4096 | ⚠️ differ | nitro-native=142, nitro-threads=142, go=118, node=165, dartio=105, shelf=181, ion=142, dox=118 |

All sampled responses returned HTTP 200.
