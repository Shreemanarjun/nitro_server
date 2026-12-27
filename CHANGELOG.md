## 1.1.4

- Upgraded to Nitro 1.1.0 (`nitro` / `nitro_generator` / `nitro_annotations` 1.1.0), regenerated every bridge and refreshed the vendored runtime headers (shared Dart bridge bootstrap, lazy registration, packed-53 instance-id layout).
- Signed desktop prebuilt engines for `v1.1.4` are attached to the GitHub release and locked in `prebuilt_checksums.json`.

## 1.1.3

- Signed desktop prebuilt engines for macOS (arm64/x64), Linux (arm64/x64) and Windows x64 are attached to the `v1.1.3` GitHub release and locked in `prebuilt_checksums.json` with checksum and Sigstore verification. `nitro_server` 1.1.2 shipped without a lock entry and built from source.

## 1.1.2

- Upgraded to Nitro 1.0.0 (`nitro` / `nitro_generator` 1.0.0 -> regenerated with
  `nitro_generator` 1.0.1); every native, Kotlin, Swift and web bridge is
  regenerated and the vendored `nitro_worker_pool.h` / `nitro_completion_batch.h`
  headers are refreshed. Instance ids stay within JavaScript's exact 53-bit
  integer range.
- Documented DartNative support for Android and iOS (Flutter and plain Dart
  keep the same API); mobile builds compile the C++ engine and vendored libuv
  from source through `hook/build.dart`.

## 1.1.1

Numbers: HttpArena, two server cores, against 1.1.0.

- HTTP/2: the answers of a batch leave in one write per connection, and a
  request without a body no longer leaves an end marker behind in the runner.
  h2c, 64 connections of 100 streams: 408k req/s against 102k.
- HTTP/1.1 pipelining: an isolate takes a pipelined run in one batch and
  answers it with one write; an answer given before its turn waits for it.
  TLS connections and engine-thread loops are as before. 16 deep, 256
  connections: 796k req/s against 277k.
- `Server-Timing` (on by default) no longer makes every answer encode and
  check its headers again, and an answer reads the clock once. Default
  configuration, 256 connections: 253k req/s against 227k.
- `JsonWriter` writes its bytes in Dart: no engine call per token, and it
  works without the engine. 20 objects of 6 fields: 6.4 us against 11.4 us.
  Removed with the native writer: `JsonToken.handle` / `pointer`,
  `JsonWriter.nativeBufferPointer`, `ResponseContext.bodyWriterOrNull`
  (`bodyWriter` is typed now).
- Fix: `compress()` skipped a `ResponseContext.jsonWriter` body.

## 1.1.0

- Plain Dart package: works without Flutter (`dart pub add nitro_server`).
  Android and iOS build through the hook (vendored libuv; no TLS, brotli or
  HTTP/2 on mobile).
- Isolate-driven I/O: a server with more than one isolate now has each isolate
  run the socket loop of its own connections, so a request is read, handled
  and answered on one thread (`ServerConfig.io`, default `ServerIo.auto`;
  `ServerIo.engineThreads` keeps the engine's loop threads). Two server cores,
  two isolates, `/hello`: 301k req/s against 198k, p99 0.50 ms against 0.68 ms.
- Faster with engine threads too: the per-request bookkeeping lost a rescan
  and a server-wide lock.
- Fixes: responses hanging on Dart 3.14 / Flutter 3.50 (a second engine copy
  was loaded), `bind()` and `jsonWriter` on mobile, JSON doubles on
  iOS < 16.3, source build without nghttp2, a reset instead of the 503 for a
  connection refused during a drain.
- HTTP/2: a finished session closes gracefully (FIN, drain, 2 s cap).
- `JsonWriter` binds through the nitro spec; `handlerTimeout` events name the
  request (`GET /slow after 1002 ms`).
- nitro / nitro_generator 0.9.3. macOS prebuilts need macOS 14 or later.

## 1.0.1

- `ServerDefaults`: every `ServerConfig` default in one exported class;
  `ServerConfig`, the runner and helper isolates all read from it.
- New `ServerConfig` switches, all defaulting to the 1.0.0 behaviour:
  `serverHeader` (`x-server` value; `null` sends none), `keepAliveHeader`
  (`Keep-Alive: timeout=N` line; the engine change needs the 1.0.1 prebuilts),
  `collectMetrics` (per-route metrics; off skips the per-request bookkeeping).
- `nitro deploy <docker|cloudflare|netlify|vercel>`: writes what the host
  needs (Dockerfile with the prebuilt engine, Cloudflare Containers Worker +
  `wrangler.jsonc`, `netlify.toml`, `vercel.json`); `--run` runs the deploy
  commands; `public`/`assets`/`web` are copied into the image (`--assets`).
  The generated Dockerfile builds on `dart:stable` via a `FLUTTER_ROOT` stub.
  Guides in `doc/deployment.md`.
- `netlify.toml`: WebSocket proxy rule removed (Netlify's proxy does not carry
  upgrades and ends proxied requests after 26 s).
- Benchmarks: ion_web joins the blackbox harness (`benchmark/ion_server`);
  reports validate header bytes as well as bodies, alternate framework order
  per rep, and record the image and rerun command.

## 1.0.0

First stable release: HTTP/1.1 + WebSocket (+ optional HTTP/2, TLS, brotli)
server for Dart/Flutter on a native C++ (libuv) engine over Nitro FFI.

- Engine: one event loop per core (`SO_REUSEPORT`), adaptive isolate dispatch,
  keep-alive, pipelining, `Expect: 100-continue`, chunked I/O, chunked native
  file send, `getStatic` fast path; optional HTTP/2 (ALPN `h2` + h2c, h2spec
  137/146), TLS with cert hot-reload, mutual TLS and TLS policy, HAProxy
  PROXY v1/v2.
- Routing: trie router (`:param`, `*`, custom verbs, `group`), per-route
  `timeout` / `maxBodyBytes` / `middleware` / `streamBody`, WebSocket routes
  with middleware, `RequestContext` / `ResponseContext` (json, bytes, stream,
  file, SSE, cookies, RFC 7807), `Server-Timing`, live `reload`, graceful
  `close({drain})`.
- Middleware: `cors`, `compress` (gzip/brotli), `accessLog`, `requestId`,
  `rateLimit` (pluggable store, `trustedProxies`), `validateJsonBody`,
  `bearerAuth` / `apiKeyAuth` / `basicAuth`, `originPolicy`, `staticFiles`,
  `serveObservability` (`/healthz`, `/readyz`, Prometheus, dashboard),
  `shutdownOnSignals`.
- OpenAPI 3 + Swagger UI from the routes (`serveOpenApi`, `ApiSchema` for docs
  and validation).
- Tooling: `NitroTestClient`, hot reload, `nitro` CLI (`serve`, `build`),
  `ServerConfig.fromEnv`, benchmark harness, deploy recipes.
- Limits (all in `ServerConfig`, all from env): `maxBodyBytes`,
  `maxConnections`, `maxConnectionsPerIp`, `maxRequestsPerConnection`,
  `maxInFlightRequests`, `maxBufferedBodyBytes` (HTTP/2 body budget),
  `headerTimeout` (absolute), `bodyTimeout`, `writeTimeout`,
  `keepAliveTimeout`, `maxConnectionAge`, `wsIdleTimeout`, `wsMaxBufferBytes`,
  `streamIdleTimeout`, `streamMaxBufferBytes`.
- Security: static-file containment, header/cookie validation (CR/LF → 500 +
  `handlerError`), strict request parsing (control bytes, `Transfer-Encoding`
  token list, chunk sizes, UTF-8 headers, HTTP version → 505), generic 500
  body, bounded buffers everywhere, RFC 6455 frame validation
  (Autobahn-clean), helper-isolate supervision (wedged or dead helpers are
  killed, detached, reported; `/readyz` 503).
- Supply chain: SHA-pinned actions, `-Werror`, ASan/TSan/fuzz/clang-tidy/
  Trivy/h2spec/Autobahn in CI, nightly soak + long fuzz, release signed (Sigstore provenance,
  keyless cosign bundle, SPDX SBOM); the build hook verifies a prebuilt
  against `prebuilt_checksums.json` (shipped in the package) and,
  with `NITRO_SERVER_VERIFY_SIGSTORE=1`, `cosign verify-blob`. Linux prebuilts
  are built on Ubuntu 22.04 with libstdc++ linked in (glibc 2.35 floor, gated
  in the release workflow); macOS prebuilts need macOS 14+.
- Breaking vs. the release candidates: `ServerConfig` validates in `bind`
  (`validate()`), not `assert`; the default 500 body is generic; a method
  mismatch is 405; `ServerEventKind.handlerError` added; the example server
  has no built-in credentials.
- Build hook: a `build/lib` engine built in the package tree is used ahead of
  a prebuilt (tests in the repo and in CI run the tree's engine); a Linux host
  below the prebuilt's glibc floor builds from source instead.
- Fixed before publishing, found by the nightly soak: a per-request payload-log
  leak in the engine for requests with bodies, and an unbounded set of
  WebSocket connection ids.
- Quality gates: 100% Dart line coverage, ≥90% C++ coverage, blackbox
  benchmark (`benchmark/blackbox/run.sh`, `--base <ref>` for A/B).
