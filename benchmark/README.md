# Benchmarks

Two harnesses live here:

- **[`blackbox/`](blackbox/)**: every framework is an opaque HTTP server in
  one pinned Linux container, driven by `oha` from other cores. This is the
  home of every cross-framework number (rules: [`BENCHMARKING.md`](BENCHMARKING.md)).
- **`compare.dart`**: nitro, shelf and `dart:io` in one process with an
  in-process driver. It covers what `oha` cannot drive: files, SSE,
  WebSocket, `Connection: close`.

## All frameworks (blackbox)

`nitro_server` 1.1.0 against dox_core, Go, Node, ion_web, dart:io and shelf.
2026-12-09, Linux container on Apple Silicon, every server on the same 2
pinned cores, `oha` on 2 others, 64 keep-alive connections, 10 s per route,
5 interleaved reps (order reversed on even reps), medians, every response
checked byte for byte.

| framework | configuration |
|-----------|---------------|
| nitro | `nitro_server` 1.1.0, `isolates: 2`: each isolate runs the socket loop of its own connections (the default for more than one isolate) |
| nitro (engine threads) | the same binary with `io: ServerIo.engineThreads` |
| dox | `dox_core` 3.2.13 on `dox_http_native` (Rust HTTP server, handlers in Dart), 2 isolates |
| go | `net/http`, `GOMAXPROCS=2` |
| node | `http` + `cluster`, 2 workers |
| ion_web | `ion_web` 0.1.2 + `ion_router` 0.1.1, 2 isolates |
| dart:io | `HttpServer`, 2 isolates (`SO_REUSEPORT`) |
| shelf | `shelf_io.serve`, 2 isolates |

Throughput (req/s; **bold** = fastest, within 2%):

| route | nitro | dox | nitro (engine threads) | go | node | ion_web | dart:io | shelf |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| `/hello` | **302k** | **298k** | 183k | 151k | 79.9k | 76.2k | 63.0k | 46.0k |
| `/json` | **299k** | **297k** | 185k | 151k | 80.7k | 88.0k | 61.5k | 45.7k |
| `/users/42` | **293k** | **288k** | 185k | 149k | 79.4k | 89.7k | 62.1k | 44.9k |
| `/q?a=1&b=two` | **284k** | 262k | 173k | 146k | 71.9k | 90.3k | 57.8k | 42.7k |
| `/files/x` | **303k** | 276k | 185k | 149k | 79.1k | 97.4k | 61.0k | 45.3k |
| `/mw` | **298k** | **297k** | 191k | 150k | 81.4k | 100k | 62.2k | 46.5k |
| `/static`¹ | **302k** | 294k | **301k** | 149k | 80.8k | 101k | 62.9k | 45.6k |
| `/work`² | **29.6k** | 19.2k | 23.7k | 19.6k | **30.2k** | 15.6k | 5.3k | 5.0k |
| `POST /echo` (4 KiB) | **221k** | 113k | 102k | 80.5k | 61.9k | 58.9k | 50.8k | 38.3k |

¹ nitro answers `/static` from the engine (`getStatic`); the others run a handler.
² every framework encodes the 200 records on each request.

p99 latency (ms; **bold** = lowest, within 5%):

| route | nitro | dox | nitro (engine threads) | go | node | ion_web | dart:io | shelf |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| `/hello` | 0.50 | **0.46** | 0.76 | 1.38 | 1.76 | 3.57 | 1.65 | 3.53 |
| `/users/42` | 0.55 | **0.48** | 0.78 | 1.40 | 1.66 | 1.80 | 1.67 | 3.42 |
| `/work` | **4.39** | **4.48** | 5.26 | 13.99 | 5.14 | 6.69 | 15.14 | 15.37 |
| `POST /echo` (4 KiB) | **0.66** | 0.97 | 2.47 | 2.56 | 2.08 | 4.02 | 3.60 | 2.93 |

Peak memory over the whole run:

| | nitro | dox | nitro (engine threads) | go | node | ion_web | dart:io | shelf |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| peak RSS | 49 MB | 48 MB | 50 MB | 12 MB | 280 MB | 76 MB | 56 MB | 52 MB |

How to read it:

- **About 300k req/s is the load generator's ceiling** on its two cores.
  nitro and dox both reach it on the light routes, so this table shows a tie
  there, not a ranking. With one server core and three for the generator
  (no ceiling) the two compare like this (5 reps of 8 s):

| route | nitro | dox | |
|---|--:|--:|--:|
| `/hello` | 173k, p99 0.58 ms | 181k, p99 0.69 ms | 0.95× |
| `/users/42` | 159k, p99 0.63 ms | 166k, p99 0.75 ms | 0.96× |
| `/q?a=1&b=two` | 154k, p99 0.65 ms | 149k, p99 0.83 ms | 1.03× |
| `/work` | 15.3k, p99 4.64 ms | 10.0k, p99 10.11 ms | 1.53× |
| `POST /echo` (4 KiB) | 114k, p99 0.86 ms | 58.9k, p99 1.66 ms | 1.93× |

  How those numbers were reached, step by step:
  [`blackbox/ANALYSIS-dox.md`](blackbox/ANALYSIS-dox.md).
- nitro's engine threads are the model before 1.1.0 (and still the default
  for a single isolate): each request hops from an engine thread to an
  isolate and back.
- Full report of this run (every route, p50/p90/p95/p99, validation):
  [`blackbox/REPORT.md`](blackbox/REPORT.md). The first dox comparison, from
  before isolate-driven I/O: [`blackbox/REPORT-dox.md`](blackbox/REPORT-dox.md).
  ion_web's parity notes: [`blackbox/REPORT-ion.md`](blackbox/REPORT-ion.md).

Rerun:

```sh
benchmark/blackbox/run.sh --cpus 0-3 --mem 4g --reps 5 --duration 10s \
  --frameworks "nitro-native nitro-threads go node dartio shelf ion dox"
```

## In-process driver: `compare.dart`

`compare.dart` serves the same routes from nitro, shelf and `dart:io` and
drives them with the same client, in interleaved rounds (A/B/C, A/B/C). Every
case asserts exact status and bytes.

- Sequential latency: one client isolate, `package:benchmark_harness`
  (100 ms warmup, ~2 s exercise), p50/p99 from the same samples.
- Load: several client isolates in a closed loop for a fixed time;
  throughput and per-request latency.
- The driver never shares a server's isolate.

## Cases

| case | exercises |
|------|-----------|
| `/hello`, `/json` | literal routes |
| `/users/:id` | `:param` capture |
| `/files/*` | trailing wildcard |
| `/q?a=1&b=two` | query parsing |
| `/mw` | one pass-through middleware layer |
| `/static` | `getStatic` fixed response, same bytes as `/hello`: engine-served on nitro (no FFI hop), a plain handler on dart:io and shelf |
| `/work` | JSON-encoding handler (200 records): handler CPU |
| `/file` | 64 KiB static file: `File.openRead` on dart:io and shelf, `sendfile` on nitro |
| `POST /echo 4k` | 4 KiB upload and echo |
| `POST /echo 1m` | 1 MiB upload and echo |
| `GET /events` | 20-chunk `text/event-stream` |
| `WS /ws 128B`, `4k`, `4k deflate` | WebSocket echo: text, binary, permessage-deflate |

## Modes

- `--keep-alive`: persistent connections on all sides. Nitro binds with
  `maxRequestsPerConnection: 0`; the other two never cap requests per
  connection.
- Default (close): every side answers `Connection: close`. Sequential
  latency only, one round, `--cooldown` seconds before each side (default
  30). A load sweep in this mode exhausts the client's ephemeral ports
  (macOS: ~16k ports, 30 s TIME_WAIT); `--connections N` forces one anyway.
  The driver retries after 50 ms on `EADDRNOTAVAIL`.

## Run

```sh
cmake -S src -B build/lib -DCMAKE_BUILD_TYPE=Release
cmake --build build/lib --parallel
dart compile exe benchmark/compare.dart -o build/benchmark/compare
./build/benchmark/compare --keep-alive
./build/benchmark/compare
```

`dart run benchmark/compare.dart` runs the driver under the JIT; quote AOT.

| flag | meaning |
|------|---------|
| `--quick` | 1 s of load per case, 32 connections, one round |
| `--keep-alive` | persistent connections on all sides |
| `--connections N` | load connections (default 64 keep-alive, 0 close) |
| `--clients N` | client isolates (default 4) |
| `--seconds N` | load duration per case (default 3) |
| `--only "<case>"` | one case, e.g. `"GET /events"` |
| `--workers N` | nitro worker-pool cap (0 = engine default) |
| `--isolates N` | Dart isolates for nitro (0 = auto) and `shared: true` isolates for dart:io |
| `--raw` | raw-socket load client for one-shot cases (a few µs of client CPU per request) |
| `--cooldown N` | seconds before each side (default 30 in close mode, 0 otherwise) |
| `--json <path>` | machine-readable results |
| `--dylib <path>` | native library path |

## Columns

| column | measures |
|--------|----------|
| seq p50/p99 | one connection, one request at a time |
| load p50/p99 | per-request latency with N connections open |
| req/s @N | completed requests per second across N connections |

## Results

Measured in October 2026 with nitro_server 1.0.0 and not rerun for 1.1.0: a
single-isolate server, which is what this driver starts, keeps the engine's
threads in 1.1.0. Apple M1 Pro, loopback, AOT. Keep-alive: 64 connections
from 4 client isolates, 3 s of load per case, second of two rounds.

| Route | Server | seq p50 µs | seq p99 µs | load p50 µs | load p99 µs | req/s @64 |
|-------|--------|-----------:|-----------:|------------:|------------:|----------:|
| /hello | dart:io | 67 | 140 | 1,855 | 3,174 | 32,782 |
| /hello | shelf | 79 | 153 | 2,564 | 3,348 | 24,273 |
| /hello | nitro | 77 | 179 | 1,149 | 2,944 | 49,489 |
| /json | dart:io | 67 | 127 | 1,837 | 2,482 | 33,875 |
| /json | shelf | 79 | 140 | 2,543 | 3,239 | 24,581 |
| /json | nitro | 72 | 124 | 1,128 | 2,896 | 52,021 |
| /users/:id | dart:io | 69 | 141 | 1,861 | 2,559 | 33,354 |
| /users/:id | shelf | 82 | 162 | 2,604 | 3,479 | 23,847 |
| /users/:id | nitro | 75 | 145 | 1,171 | 3,241 | 50,101 |
| /files/* | dart:io | 69 | 160 | 1,882 | 2,871 | 32,599 |
| /files/* | shelf | 99 | 295 | 2,776 | 3,859 | 22,496 |
| /files/* | nitro | 74 | 156 | 1,155 | 2,675 | 51,398 |
| /q?a=1&b=two | dart:io | 68 | 119 | 1,928 | 2,919 | 31,986 |
| /q?a=1&b=two | shelf | 81 | 178 | 2,669 | 3,543 | 23,199 |
| /q?a=1&b=two | nitro | 73 | 123 | 1,139 | 2,397 | 53,180 |
| /mw | dart:io | 67 | 118 | 1,829 | 2,445 | 34,079 |
| /mw | shelf | 79 | 136 | 2,615 | 4,588 | 22,162 |
| /mw | nitro | 74 | 158 | 1,127 | 2,468 | 53,297 |
| /work | dart:io | 372 | 525 | 18,238 | 29,308 | 3,448 |
| /work | shelf | 382 | 515 | 18,965 | 23,338 | 3,345 |
| /work | nitro | 375 | 526 | 17,562 | 20,955 | 3,595 |
| /file | dart:io | 187 | 352 | 5,605 | 9,971 | 10,731 |
| /file | shelf | 227 | 665 | 6,616 | 13,007 | 9,040 |
| /file | nitro | 147 | 306 | 4,804 | 12,120 | 12,679 |
| POST /echo 4k | dart:io | 143 | 286 | 2,403 | 5,054 | 24,806 |
| POST /echo 4k | shelf | 149 | 291 | 3,004 | 4,471 | 20,597 |
| POST /echo 4k | nitro | 144 | 232 | 1,787 | 3,361 | 33,266 |
| POST /echo 1m | dart:io | 14,706 | 15,687 | 259,430 | 546,536 | 255 |
| POST /echo 1m | shelf | 14,843 | 31,390 | 263,898 | 571,859 | 224 |
| POST /echo 1m | nitro | 14,933 | 16,419 | 261,244 | 515,991 | 254 |
| GET /events | dart:io | 97 | 170 | 3,177 | 3,812 | 19,777 |
| GET /events | shelf | 89 | 155 | 2,851 | 3,556 | 21,991 |
| GET /events | nitro | 94 | 151 | 1,766 | 3,921 | 34,710 |

`Connection: close` (sequential only, 30 s cooldown before each side):

| Route | Server | seq p50 µs | seq p99 µs |
|-------|--------|-----------:|-----------:|
| /hello | dart:io | 173 | 391 |
| /hello | shelf | 184 | 458 |
| /hello | nitro | 139 | 260 |
| /json | dart:io | 161 | 339 |
| /json | shelf | 170 | 300 |
| /json | nitro | 149 | 290 |
| /users/:id | dart:io | 160 | 288 |
| /users/:id | shelf | 172 | 308 |
| /users/:id | nitro | 150 | 311 |
| /files/* | dart:io | 166 | 375 |
| /files/* | shelf | 170 | 311 |
| /files/* | nitro | 145 | 270 |
| /q?a=1&b=two | dart:io | 163 | 378 |
| /q?a=1&b=two | shelf | 169 | 309 |
| /q?a=1&b=two | nitro | 139 | 247 |
| /mw | dart:io | 161 | 301 |
| /mw | shelf | 182 | 355 |
| /mw | nitro | 139 | 272 |
| /work | dart:io | 472 | 676 |
| /work | shelf | 487 | 720 |
| /work | nitro | 484 | 664 |
| /file | dart:io | 265 | 462 |
| /file | shelf | 277 | 446 |
| /file | nitro | 201 | 375 |
| POST /echo 4k | dart:io | 231 | 425 |
| POST /echo 4k | shelf | 246 | 439 |
| POST /echo 4k | nitro | 218 | 405 |
| POST /echo 1m | dart:io | 15,195 | 16,851 |
| POST /echo 1m | shelf | 15,155 | 16,158 |
| POST /echo 1m | nitro | 15,036 | 19,874 |
| GET /events | dart:io | 184 | 361 |
| GET /events | shelf | 174 | 283 |
| GET /events | nitro | 155 | 243 |

Additional measurements (`--quick --raw`, 32 connections):

| case | nitro req/s | dart:io req/s | shelf req/s |
|------|------------:|--------------:|------------:|
| `/hello`, 1 isolate | 61,464 | 36,401 | — |
| `/hello`, 4 isolates (dart:io `shared: true` ×4) | 61,269 | 63,253 | — |
| `/work`, 1 isolate | 3,413 | 3,464 | 3,347 |
| `/work`, 4 isolates | 10,929 | 11,298 | 3,058 |
| `/file` | 24,627 | 11,827 | 10,865 |

The engine-served fast path (`getStatic`) and every other framework are in
the blackbox table at the top.

WebSocket echo (keep-alive, one message per round trip; shelf has no
WebSocket):

| case | nitro req/s | dart:io req/s | nitro seq p50 | dart:io seq p50 |
|------|------------:|--------------:|--------------:|----------------:|
| `WS /ws 128B` | 62,730 | 42,859 | 55 us | 51 us |
| `WS /ws 4k` | 58,478 | 41,824 | 59 us | 53 us |
| `WS /ws 4k deflate` | 20,314 | 20,354 | 111 us | 98 us |

Numbers are machine-specific.
