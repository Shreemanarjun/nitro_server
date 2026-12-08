# Why dox_core is faster than nitro_server on handler routes

Status 2026-12-09, after step 12 under "Progress": with the default config
nitro is at 1.01–1.10× dox on the light handler routes with two server cores
(both at the load generator's ceiling) and 0.94–1.05× with one, ahead on
`/work` (1.5×) and on a 4 KiB `POST` (1.9×). Step 13 adds about 2% on one
core. The rest of this note is how it got there.

Follow-up to [REPORT-dox.md](REPORT-dox.md) (2026-12-07). That run measured
dox_core 3.2.13 at 2.0–2.3× nitro's req/s on light handler routes with 2 server
cores. This note says where the difference comes from and what nitro has to
change. Measurements were taken inside the same `nitro-blackbox` image, server
on cores 0-1, `oha` on cores 2-3, 64 keep-alive connections, `GET /hello`.

## Measured cost of one request

Per-thread CPU from `/proc/<pid>/task/*/stat` over a 5 s run; syscall mix from
`strace -f -c` over 60,000 requests (strace slows the server, the mix holds).
Single runs: read them as sizes, not as a ranking.

| | nitro (2 isolates + 2 loops) | dox (2 isolates) |
|---|--:|--:|
| req/s in that run | 115k | 259k |
| CPU used, of 200% | 163% | 185% |
| CPU per request | 14.2 µs | 7.1 µs |
| of which kernel | 6.5 µs | 4.6 µs |
| of which user space | 7.7 µs | 2.5 µs |
| syscalls per request | 3.95 | 2.47 |
| `futex` per request | 1.71 | 0.03 |
| socket read + write per request | 1.06 + 1.06 | 1.00 + 1.00 |
| `epoll_pwait` per request | 0.06 | 0.10 |

nitro's 14.2 µs by thread: the two engine loop threads spend 3.0 µs in user
code and 6.0 µs in the kernel per request; the Dart threads spend 4.9 µs in
user code and 0.5 µs in the kernel.

Two things stand out:

1. **nitro does about 3× the user-space work per request** (7.7 vs 2.5 µs).
2. **nitro leaves a fifth of its two cores idle** while dox uses nearly all of
   both. A request needs the loop thread, then an isolate, then the loop thread
   again; each side waits for the other.

## The two designs

**dox_http_native** (read in its source, 3.2.12): the Dart isolate's own thread
runs the socket loop. Dart calls one non-leaf FFI function, `dox_run`, in a
loop. That call writes the answers Dart queued, does one `epoll_wait(0)`, reads
every ready connection, parses, and returns a batch of flat request records in
a buffer Dart owns. Handlers run synchronously while the batch is decoded;
their answers are appended to an output buffer and go out on the next call. A
helper thread per isolate sleeps on a condition variable and only takes over
the wait when the isolate has nothing to do. Under load there is no thread
hand-off, no port message and no lock contention: one read, one write and a
share of one `epoll_wait` per request.

**nitro_server** (this repo): libuv loops run on their own threads.

- In: the loop thread parses and matches the route, records the request in a
  map behind a server-wide mutex (`reqMutex_`, `src/engine/UvReactor.cpp`
  `processConn`), copies the head into a `RawIncomingRequest`, serializes it
  to a native buffer and posts it to the isolate's port
  (`BridgeEmitter::emitHead`, `src/HybridNitroServer.cpp`). The isolate wakes,
  decodes the message and dispatches through the generated stream.
- Out: the handler's answer crosses back through `respond`, which takes
  `reqMutex_` again, builds the head, pushes it onto the loop's queue under a
  second mutex and wakes the loop with `uv_async_send`
  (`UvReactor::respond` / `pushWrite`); the loop thread then looks the
  connection up and writes (`UvReactor::onAsync`).

That is two thread hand-offs, two mutexes, one port message and several heap
allocations per request, none of which dox pays.

## What does not fix it

Splitting the two server cores differently changes the tail, not the
throughput (3 interleaved reps, median):

| isolates : loops | req/s | p50 | p99 | CPU of 200% |
|---|--:|--:|--:|--:|
| 2 : 2 | 134k | 0.33 ms | 2.61 ms | 171% |
| 1 : 1 | 129k | 0.48 ms | 0.71 ms | 159% |
| 2 : 1 | 127k | 0.49 ms | 0.73 ms | 158% |
| 1 : 2 | 130k | 0.33 ms | 2.72 ms | 168% |

- Throughput stays at about 130k whatever the split: the two-thread pipeline is
  the limit, not the thread count.
- The 3 ms p99 in the report is oversubscription: two loop threads plus the
  isolates on two cores. With one loop the p99 is 0.7 ms. A machine with few
  cores should run fewer loops than cores (`workerThreads`).
- Answer batching and head-decode tweaks were measured flat earlier
  (`tool/perf/respond_bench.dart`: the `respond` crossing is 0.16 µs).

## What nitro has to change: `PERF-INLINE`

Run the loop on the isolate's thread, as dox does. The engine already gives
every loop its own `SO_REUSEPORT` listener, and its engine-only path on one
thread is as fast as dox's whole path (`/static`: 293k vs 285k), so the engine
is not the problem; the hand-off is.

- **`PERF-INLINE/LOOP`**: a loop with no thread of its own. A non-leaf
  spec method `pollInline(buffer, capacity, budget)` runs `uv_run(UV_RUN_NOWAIT)`
  on the calling isolate's thread; heads, body chunks, WebSocket messages and
  events are written as records into the caller's buffer instead of being
  posted. One loop and one listener per isolate.
- **`PERF-INLINE/ANSWER`**: `respond`, stream chunks and WebSocket sends made on
  the loop's thread write directly (`writeAnswer`), with no `reqLoc_` map, no
  `reqMutex_`, no queue and no `uv_async_send`. The request id carries the
  connection slot and a sequence number.
- **`PERF-INLINE/IDLE`**: one parked helper thread per loop. When a poll finds
  nothing, Dart arms it; it waits on `uv_backend_fd` for at most
  `uv_backend_timeout` and posts one wake-up to the isolate. Windows keeps the
  threaded reactor (IOCP has no pollable descriptor).
- **`PERF-INLINE/DART`**: the runner decodes the batch and calls handlers in the
  same turn, without the port and stream hop; it yields to the event loop every
  few polls so timers and other ports still run.
- **`PERF-INLINE/HEAD`** (after the above): a flat head record with lazy header
  and query decoding, replacing `RawIncomingRequest` and its copies.

Estimate, to be replaced by a measurement: the engine-only path costs 6.8 µs
per request on one thread today; adding inline Dart dispatch should land near
9 µs, about 220k req/s on two cores against today's 130k. `PERF-INLINE/HEAD`
is what closes the rest of the gap to dox.

## Progress

Each step is measured in one blackbox run with three sides interleaved: the
threaded reactor (`nitro-native`), the same binary with isolate-driven I/O
(`nitro-inline`, `NITRO_INLINE=1`) and dox. 2 server cores, 2 client cores, 64
connections, 5 reps of 5 s, medians. The threaded side moves between runs
(119–139k on `/hello`), so compare the sides within a row, not across rows.

- [x] `PERF-INLINE/LOOP` + `/IDLE` + direct answers through the loop's queue
      (step 1): each isolate claims a loop and runs it (`claimLoop`,
      `pollLoop`); a parked waiter thread watches the backend descriptor when
      the isolate is idle.
- [x] `PERF-INLINE/DART` + `/HEAD` (step 2): heads and body chunks reach Dart
      as flat records in a per-loop buffer, decoded and dispatched in the same
      turn. No port message, no stream hop.
- [x] `PERF-INLINE/ANSWER` (step 3): an isolate answering on its own loop
      writes the response in place (`answerNow`, `uv_try_write`): no queue, no
      wake, no write request, and the request is finished without another
      poll.
- [x] Step 4: the runner's "recently completed" set. Dropping `set.first` on
      every add rescans the slots it emptied: 1.4 µs per request in isolation
      against 28 ns for a ring of ids beside a hash set (`_RecentIds`). Also
      helps the threaded mode. Small bodies go out in the head's buffer (one
      plain write).
- [x] Step 5: the next poll is queued as a port message, not a zero-duration
      timer (every timer event made the VM re-arm its timer thread: a pipe
      write and a wake); the clock is read once per poll; response headers are
      decoded into reused storage.
- [x] Step 6: in-flight requests are tracked per loop (the server-wide lock
      that was taken twice per request is gone); ids carry their loop above a
      48-bit sequence. A first version put the loop in the LOW bits and lost
      16% (243k to 205k): Dart's hash tables index by the low bits of an int,
      so every id of an isolate fell into one bucket.
- [x] Step 7: `ServerConfig(io: ServerIo.isolates)` (and `IO=isolates` in
      `fromEnv`) replaces the environment switch; `NITRO_SERVER_IO` remains as
      a process-wide override. Nine C++ tests drive a loop from the test
      thread (`IsolateIoTest`), a Dart test file walks every record kind, and
      CI runs the whole Dart suite a second time with `NITRO_SERVER_IO=isolates`.
- [x] Step 8: the default is `ServerIo.auto`: isolate-driven I/O for a server
      with more than one isolate, engine threads for one (measured below).
      Response headers that are the same strings as on the previous answer
      are neither re-checked nor re-encoded; request text is scanned eight
      bytes at a time.
- [x] Step 9: the request parser makes one pass per header line and refills
      a per-thread head; response header lines are built once and reused
      while a handler sends the same headers; the runner looks a request up
      less often and reads the clock once per batch.
- [x] Step 10: the batch is read in place; a connection refused during a
      drain gets a lingering close (FIN, drain to EOF) instead of a reset; a
      restarted engine no longer starts in the drained state.
- [x] Step 11: answers that were read together are written together (see
      "One server core").
- [x] Step 12: at most 32 requests per poll; answers leave through `send`;
      a head's record is written with one resize; header lines are checked
      eight bytes at a time (see "One server core").
- [x] Step 13: a burst sends first, straight off the list of held answers,
      and settles the connections afterwards (see "One server core").
- [ ] Left in user space, each a few tens of nanoseconds per request: the
      parser still copies names and values into an intermediate head; the
      request table is a node-based map behind a mutex; six thread-local
      lookups per request go through the dynamic TLS path.

| step | route | threaded | isolate-driven | dox |
|---|---|--:|--:|--:|
| 1 | `/hello` | 139k, p99 3.08 ms | 160k, p99 0.66 ms | 289k, p99 0.48 ms |
| 1 | `/users/42` | 136k | 150k | 286k |
| 1 | `/work` | 22.6k, p99 5.76 ms | 24.3k, p99 3.27 ms | 19.1k, p99 4.31 ms |
| 1 | `POST /echo` | 94k, p99 3.17 ms | 105k, p99 1.25 ms | 110k, p99 1.02 ms |
| 2 | `/hello` | 126k, p99 3.25 ms | 176k, p99 0.74 ms | 287k, p99 0.48 ms |
| 2 | `/users/42` | 119k | 166k | 278k |
| 2 | `/work` | 21.2k, p99 5.89 ms | 25.2k, p99 3.15 ms | 18.7k, p99 4.74 ms |
| 2 | `POST /echo` | 83k, p99 3.13 ms | 128k, p99 1.03 ms | 107k, p99 1.05 ms |
| 3 | `/hello` | 126k, p99 3.10 ms | 189k, p99 0.79 ms | 286k, p99 0.49 ms |
| 3 | `/users/42` | 126k | 179k | 276k |
| 3 | `/work` | 22.1k, p99 5.82 ms | 26.2k, p99 4.94 ms | 18.5k, p99 4.64 ms |
| 3 | `POST /echo` | 80k, p99 3.20 ms | 137k, p99 1.01 ms | 106k, p99 1.08 ms |
| 4 | `/hello` | 139k, p99 2.79 ms | 216k, p99 0.84 ms | 289k, p99 0.48 ms |
| 4 | `/users/42` | 118k | 206k | 245k |
| 4 | `/work` | 21.1k, p99 7.06 ms | 27.8k, p99 4.55 ms | 17.5k, p99 6.25 ms |
| 4 | `POST /echo` | 78k, p99 3.22 ms | 148k, p99 1.06 ms | 99k, p99 1.25 ms |
| 5 | `/hello` | 168k, p99 1.32 ms | 243k, p99 0.66 ms | 293k, p99 0.48 ms |
| 5 | `/users/42` | 154k | 223k | 281k |
| 5 | `/work` | 22.7k, p99 5.58 ms | 28.0k, p99 4.78 ms | 18.1k, p99 4.69 ms |
| 5 | `POST /echo` | 88k, p99 3.07 ms | 164k, p99 0.93 ms | 107k, p99 1.02 ms |
| 6 | `/hello` | 173k, p99 0.89 ms | 254k, p99 0.64 ms | 287k, p99 0.50 ms |
| 6 | `/users/42` | 162k | 233k | 277k |
| 6 | `/work` | 22.6k, p99 5.51 ms | 26.4k, p99 4.94 ms | 18.7k, p99 4.60 ms |
| 6 | `POST /echo` | 90k, p99 2.74 ms | 166k, p99 0.91 ms | 107k, p99 1.02 ms |
| 8 | `/hello` | 182k, p99 1.00 ms | 275k, p99 0.57 ms | 295k, p99 0.48 ms |
| 8 | `/users/42` | 167k | 257k | 283k |
| 8 | `/work` | 22.9k, p99 5.52 ms | 29.1k, p99 4.88 ms | 18.7k, p99 4.65 ms |
| 8 | `POST /echo` | 91k, p99 2.83 ms | 177k, p99 0.88 ms | 108k, p99 1.08 ms |
| 9 | `/hello` | 181k, p99 0.90 ms | 286k, p99 0.56 ms | 294k, p99 0.48 ms |
| 9 | `/users/42` | 173k | 267k | 283k |
| 9 | `/work` | 22.8k, p99 5.47 ms | 29.2k, p99 4.59 ms | 18.7k, p99 5.03 ms |
| 9 | `POST /echo` | 91.9k, p99 3.12 ms | 181k, p99 0.85 ms | 109k, p99 1.07 ms |
| 10 | `/hello` | 172k, p99 1.19 ms | 286k, p99 0.56 ms | 292k, p99 0.48 ms |
| 10 | `/users/42` | 174k | 271k | 285k |
| 10 | `/work` | 23.0k, p99 5.53 ms | 29.4k, p99 4.61 ms | 18.8k, p99 4.89 ms |
| 10 | `POST /echo` | 92.3k, p99 2.94 ms | 192k, p99 0.85 ms | 108k, p99 1.03 ms |
| 11 | `/hello` | 188k, p99 0.76 ms | 298k, p99 0.51 ms | 298k, p99 0.47 ms |
| 11 | `/users/42` | 182k | 285k | 290k |
| 11 | `/work` | 23.6k, p99 5.37 ms | 29.7k, p99 4.52 ms | 19.2k, p99 4.76 ms |
| 11 | `POST /echo` | 103k, p99 2.15 ms | 211k, p99 0.68 ms | 110k, p99 0.98 ms |
| 12 | `/hello` | 198k, p99 0.68 ms | 301k, p99 0.50 ms | 295k, p99 0.47 ms |
| 12 | `/users/42` | 185k | 293k | 290k |
| 12 | `/work` | 24.0k, p99 5.28 ms | 29.8k, p99 4.28 ms | 19.3k, p99 4.44 ms |
| 12 | `POST /echo` | 104k, p99 2.39 ms | 220k, p99 0.67 ms | 110k, p99 0.99 ms |

Where it stands after step 12, one run of 5 reps of 10 s (`nitro-threads`,
`nitro-native` with the default config, dox; last column is default against
dox). This setup is near the load generator's ceiling (about 300k req/s on
two cores), so it shows that nitro reaches it, not by how much it could pass
it; the last section removes that limit.

| route | engine threads | default | dox | |
|---|--:|--:|--:|--:|
| `/hello` | 198k, p99 0.68 ms | 301k, p99 0.50 ms | 295k, p99 0.47 ms | 1.02× |
| `/json` | 191k, p99 0.82 ms | 297k, p99 0.52 ms | 295k, p99 0.47 ms | 1.01× |
| `/static` | 299k, p99 0.33 ms | 301k, p99 0.34 ms | 294k, p99 0.46 ms | 1.02× |
| `/q?a=1&b=two` | 177k, p99 1.08 ms | 288k, p99 0.57 ms | 263k, p99 0.51 ms | 1.10× |
| `/users/42` | 185k, p99 0.76 ms | 293k, p99 0.54 ms | 290k, p99 0.48 ms | 1.01× |
| `/files/x` | 194k, p99 0.78 ms | 295k, p99 0.53 ms | 275k, p99 0.50 ms | 1.07× |
| `/mw` | 188k, p99 0.73 ms | 300k, p99 0.50 ms | 295k, p99 0.47 ms | 1.02× |
| `/work` | 24.0k, p99 5.28 ms | 29.8k, p99 4.28 ms | 19.3k, p99 4.44 ms | 1.54× |
| `POST /echo` (4 KiB) | 104k, p99 2.39 ms | 220k, p99 0.67 ms | 110k, p99 0.99 ms | 1.99× |

Which mode is faster depends on the isolate count (2 server cores, 3
interleaved reps, medians), which is what `ServerIo.auto` encodes:

| isolates | engine threads | isolate-driven |
|---|--:|--:|
| 1 | 167k on `/hello` (2 loops, 172% CPU), 15.8k on `/work` | 138k (one core, 99% CPU), 14.1k |
| 2 | 174k, 22.7k | 261k, 26.7k |

From step 8 on, the harness side for the engine's threads is `nitro-threads`
(`--io threads`); `nitro-native` runs the package default. Steps 1–6 called
the isolate-driven side `nitro-inline`.

The step 4 run had two reps where every side dipped (the host was busy); its
clean reps had the isolate-driven side at 221k on `/hello`. Steps 4 and 5 also
lift the threaded side (126–139k to 168k on `/hello`, p99 3 ms to 1.3 ms).

CPU per request on `/hello`, isolate-driven (`/proc` thread times): 10.4 µs
after step 3, 8.6 µs after step 4; dox 6.3 µs. A `perf` profile after step 4
is flat: 57% kernel, 17% Dart, 22% engine and C library, nothing above 2%.

`/static` stays level in every run (288–302k on all three sides). Peak memory:
49 MB threaded, 47–48 MB isolate-driven, 23 MB dox. No response-validation
errors on any side.

Behaviour the new mode had to keep, each found by running the whole Dart suite
with `NITRO_INLINE=1`:

- Handlers run in the zone the server was started in (a raw port's handler
  runs in the root zone otherwise).
- A connection refused while draining gets its 503 without a reset: the bytes
  it already sent are read before the close.
- A drain first takes in what already reached the isolate's loop, so it only
  refuses connections that arrive after it began.
- Helper isolates ask for their loop before the engine starts; the engine
  deals the loops at start and wakes each claimer.

Gates for the change: blackbox A/B against this tree (`run.sh --base`) with
the dox side in the same run, TSan and ASan, h2spec, Autobahn, the crash gate
and the 100% coverage floor. The spec method changes the bridge checksum, so
it needs a new release with new prebuilts.

## One server core

Two server cores against two generator cores sit at `oha`'s ceiling, so those
runs cannot rank two servers that both reach it. With one server core and
three for the generator (`SRV_CORES=0 CLI_CORES=1-3`, sides `nitro-isolates`
and `dox`, 64 connections) the server is the only limit. After step 10 nitro
was behind dox there on every light route ("before" in the table below).

`perf` on both servers, `/hello`, that setup (136k against 165k req/s in the
profiled run, so 7.34 µs against 6.08 µs of the core per request):

| per request | nitro | dox |
|---|--:|--:|
| user space | 2.43 µs | 2.04 µs |
| `write` / `sendto`, the whole call | 4.06 µs | 3.09 µs |
| of that, waking the reader (`__wake_up_sync_key`) | 0.99 µs | 0.48 µs |
| `read` / `recvfrom`, the whole call | 0.53 µs | 0.40 µs |

Both make one read and one write per request and poll once per batch. The
difference is inside `write`. On
loopback the sender's `write` also runs the receiving side and wakes its
thread, and a thread that is still awake costs nothing to wake. dox queues a
batch's answers and writes them back to back at its next poll, so the
generator is still busy with one answer when the next lands. nitro wrote each
answer as its handler returned: a handler's time apart, long enough for the
reader to sleep again, so every write paid for a wake-up. A proxy on the same
machine sees the same cost; a remote client does not.

Step 11, **held answers**:

- When a poll hands the isolate more than one request, their answers are
  appended to one buffer and written back to back at the isolate's next poll
  (`answerNow`, `flushHeld`). A batch of one is answered in place as before.
- The isolate may not come back (a handler that blocks it). The loop's waiter
  thread, which so far only slept while the isolate worked, now looks every
  4 ms and sends anything held for 1 ms. A 1 ms tick cost 1.5–2% of a
  saturated core (158k against 161k on `/hello`), hence 4 ms.
- Closing the loop sends what is held first.
- The engine's own answers (`getStatic`, 404, ...) are held only once a poll
  has made eight of them, and leave when the loop has run. Holding all of
  them looked best on one core (147k to 189k on `/static`) but on two cores
  the isolates, at 95% of a core before, parked 2–5k times a second, and the
  p99 on `/static` went from 0.4 ms to 1.6 ms: a write's completion is what
  keeps a lightly loaded isolate polling. With the threshold the p99 is
  0.32 ms (dox 0.47 ms) and most of the one-core gain stays (176k against
  160k without any holding, same run).

The switch on its own, same binary, interleaved with dox, 3 reps of 6 s:
`/hello` 137.6k to 159.2k (p99 0.97 to 0.84 ms), `/json` 137.6k to 161.0k,
`/users/42` 125.0k to 150.3k; dox 176k, 176k, 164k in that run.

One server core, before (after step 10, 3 reps) and after (5 reps of 8 s):

| route | nitro before | dox | | nitro | dox | |
|---|--:|--:|--:|--:|--:|--:|
| `/hello` | 131.9k | 161.5k | 0.82× | 162k, p99 0.84 ms | 180k, p99 0.70 ms | 0.90× |
| `/json` | 132k | 159k | 0.83× | 162k, p99 0.84 ms | 178k, p99 0.70 ms | 0.91× |
| `/static` | 147k | 160k | 0.92× | 172k, p99 0.79 ms | 179k, p99 0.70 ms | 0.96× |
| `/q?a=1&b=two` | 115k | 133k | 0.86× | 144k, p99 0.93 ms | 150k, p99 0.82 ms | 0.96× |
| `/users/42` | 121k | 149k | 0.81× | 149k, p99 0.90 ms | 166k, p99 0.74 ms | 0.90× |
| `/files/x` | 127k | 138k | 0.92× | 156k, p99 0.87 ms | 156k, p99 0.80 ms | 1.00× |
| `/mw` | 131k | 159k | 0.82× | 160k, p99 0.85 ms | 180k, p99 0.69 ms | 0.89× |
| `/work` | 14.3k | 9.5k | 1.51× | 15.2k, p99 8.13 ms | 10.0k, p99 10.03 ms | 1.52× |
| `POST /echo` (4 KiB) | 86.8k | 55.4k | 1.57× | 106k, p99 1.24 ms | 58.6k, p99 1.67 ms | 1.82× |

After step 11 nitro was at 0.89–1.00× dox on the handler routes on one core
(it was 0.81–0.92×), 0.96× on `/static` (0.92×) and ahead on `/work` and on a
4 KiB `POST`.

Step 12. A second profile, after step 11, moved the target: user space was
level (1.97 µs a request against 1.98 µs) and the whole difference was kernel
time (4.37 µs against 3.70 µs), still inside `write`: waking the reader 0.65
against 0.44 µs, the ACK the answer carries 0.38 against 0.27 µs, `read` 0.49
against 0.35 µs. Both servers put exactly 2.00 segments on the wire per
request with no pure ACK (`nstat`), and `strace` shows the same order for
both: a run of writes, one `epoll_pwait`, a run of reads. So the kernel is
asked for the same work and does it faster for dox. Rewriting the parser
could not close that, and was not done. What was:

- **A poll hands the isolate at most 32 requests**; the rest stay in their
  connections' buffers for the next poll. With all 64 in one batch the first
  answer waited for the other 63 handlers. Measured on `/hello`: cap 8 142k
  req/s, 16 153k, 32 160k with a p99 of 0.61 ms, none 157k with 0.85 ms.
- Single-buffer answers leave through `send` on the socket, not `write`
  through libuv (0.11 against 0.17 µs of kernel entry per call).
- A head's record is sized once and filled with plain copies (twenty appends
  before), and the parser checks header lines eight bytes at a time. A test
  puts every byte value at every offset of a line and compares the verdict
  with the byte-at-a-time rules. Parser and record went from 3.4% of the
  core to 1.8%.
- One clock read and one thread-local lookup less per request; heads from
  the isolate's own loop skip the stale-resend lookups in the runner.

One server core after step 12, 5 reps of 8 s:

| route | nitro | dox | |
|---|--:|--:|--:|
| `/hello` | 173k, p99 0.58 ms | 181k, p99 0.69 ms | 0.95× |
| `/json` | 172k, p99 0.58 ms | 179k, p99 0.70 ms | 0.96× |
| `/static` | 180k, p99 0.76 ms | 179k, p99 0.70 ms | 1.01× |
| `/q?a=1&b=two` | 154k, p99 0.65 ms | 149k, p99 0.83 ms | 1.03× |
| `/users/42` | 159k, p99 0.63 ms | 166k, p99 0.75 ms | 0.96× |
| `/files/x` | 165k, p99 0.61 ms | 157k, p99 0.80 ms | 1.05× |
| `/mw` | 170k, p99 0.59 ms | 181k, p99 0.69 ms | 0.94× |
| `/work` | 15.3k, p99 4.64 ms | 10.0k, p99 10.11 ms | 1.53× |
| `POST /echo` (4 KiB) | 114k, p99 0.86 ms | 58.9k, p99 1.66 ms | 1.93× |

nitro is at 0.94–1.05× dox on the handler routes and its p99 is lower than
dox's on every route but `/static`. Per request it now spends less in user
space than dox (1.75 against 1.98 µs) and more in the kernel (4.17 against
3.69 µs): waking the reader 0.62 against 0.43 µs, `epoll_pwait` 0.17 against
0.11 µs (libuv polls level-triggered, so every ready socket is looked at
twice), the rest spread over the receive path.

Step 13. What makes the same write dearer is how often the reader has gone to
sleep. Counted on the load generator (voluntary context switches of its three
threads), it sleeps 0.102 times per request against nitro and 0.072 against
dox, and a wake-up costs the writer about 6 µs here (0.62 / 0.102 and
0.43 / 0.072: an idle virtual CPU is parked by the hypervisor). That is the
whole difference in waking the reader. Smaller batches do not help (0.57 µs a
request with 64 per batch, 0.62 with 32, 0.71 with 20, 0.69 with 16): what
keeps the reader awake is answers arriving faster than it works them off, and
dox's were 2.8 µs apart, nitro's 3.2. So a burst now sends first, straight
off the list of held answers (descriptor, offset, length), and looks at the
connections only afterwards. Same binary with and without, interleaved, 5
reps on one core: `/hello` 169k to 173k req/s, `/users/42` 158.5k to 160.9k
(dox 179k and 164.5k in that run). The tables above are from before this
step: its full run fell in a busy hour on the machine and is not used.

One rep of the first two-core run of step 11 had nitro at about 40k req/s for
70 s. Sixteen further reps did not repeat it, and the engine-thread and dox
sides were degraded in the same minutes: the host, not the server. Runs since
then are made under `caffeinate` with nothing else building on the machine.
