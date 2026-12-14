// ─────────────────────────────────────────────────────────────────────────────
// nitro_server — the bridge implementation.
//
// This file is deliberately thin. It does exactly four things:
//
//   1. Registers a typed factory so each Dart-side instance key produces its
//      own C++ object with a `shared_ptr<Engine>` (the libuv reactor;
//      `engine` / `s:<id>`).
//   2. Binds a `BridgeEmitter` that posts request dispatch into the
//      instance-partitioned Nitro streams. The engine never touches the
//      generated class; it goes through `Emitter` instead, which also keeps
//      the engine unit-testable without Dart.
//   3. Deep-copies every parameter before returning. Nitro releases the
//      parameter arena the instant a registering call returns, so retaining a
//      `NitroCppBuffer` or a `@zeroCopy` pointer past that point reads freed
//      memory. This is the single most dangerous contract in the plugin.
//   4. Delegates.
//
// On Apple platforms CocoaPods and SwiftPM glob `Classes/` / `Sources/`, which
// forward here, and the `#include` at the bottom pulls in the whole engine as
// one unity translation unit. The CMake platforms define
// NITRO_SERVER_ENGINE_SEPARATE_TUS and compile each engine source individually.
// ─────────────────────────────────────────────────────────────────────────────

#include "../lib/src/generated/cpp/nitro_server.native.g.h"

#include <atomic>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "dart_api_dl.h"  // Dart_PostInteger_DL: the isolate-driven loop's wake
#include "engine/Brotli.h"
#include "engine/Common.h"
#include "engine/EngineRegistry.h"
#include "engine/EngineTypes.h"
#include "engine/Wire.h"

namespace {

using namespace nitroserver;

RawServerStatus toStatus(const StatusResult& r) {
  RawServerStatus s;
  s.errorKind = static_cast<RawServerErrorKind>(r.kind);
  s.errorMessage = r.message;
  s.boundPort = r.boundPort;
  return s;
}

class BridgeEmitter final : public Emitter {
 public:
  explicit BridgeEmitter(HybridNitroServerNative* bridge) : bridge_(bridge) {}

  void emitHead(int64_t requestId, Method method,
                const std::string& customMethod, const std::string& path,
                const std::string& query, const std::vector<Header>& headers,
                int64_t contentLength, bool hasBody, bool bodyComplete,
                const std::string& routePattern,
                const std::vector<RouteParam>& params,
                const std::string& clientIp) override {
    RawIncomingRequest req;
    req.requestId = requestId;
    req.method = static_cast<RawServerMethod>(method);
    req.customMethod = customMethod;
    req.path = path;
    req.query = query;
    // `name\0value` pairs joined by `\0`: one string across the bridge.
    size_t packed = 0;
    for (const auto& h : headers) packed += h.name.size() + h.value.size() + 2;
    req.packedHeaders.reserve(packed);
    for (const auto& h : headers) {
      if (!req.packedHeaders.empty()) req.packedHeaders.push_back('\0');
      req.packedHeaders.append(h.name);
      req.packedHeaders.push_back('\0');
      req.packedHeaders.append(h.value);
    }
    req.contentLength = contentLength;
    req.hasBody = hasBody;
    req.bodyComplete = bodyComplete;
    req.routePattern = routePattern;
    req.clientIp = clientIp;
    for (const auto& p : params) {
      RawRouteParam rp;
      rp.name = p.name;
      rp.value = p.value;
      req.params.push_back(std::move(rp));
    }
    // Backpressure.batch (nitro 0.7.6) coalesces on the bridge's completion
    // batcher: one post per head, heads arriving while Dart is busy delivered
    // as one message — replacing the hand-rolled per-isolate Combiner.
    // The native buffer's ownership moves to the bridge (freed after the
    // post), which the static analyzer cannot see across the FFI boundary.
    bridge_->emit_incomingRequests(req.toNativeBuffer());
    // NOLINTNEXTLINE(clang-analyzer-unix.Malloc): buffer owned by the bridge now
  }

  void emitBodyData(int64_t requestId, uint8_t* payload, size_t n) override {
    RawBodyChunk chunk;
    chunk.bytes = payload;
    chunk.bytesLength = (int64_t)n;
    chunk.requestId = requestId;
    chunk.kind = (int64_t)BodyKind::Data;
    chunk.aux = 0;
    bridge_->emit_bodyChunks(chunk);
  }

  void emitBodyEnd(int64_t requestId) override {
    RawBodyChunk chunk;
    chunk.bytes = nullptr;
    chunk.bytesLength = 0;
    chunk.requestId = requestId;
    chunk.kind = (int64_t)BodyKind::End;
    chunk.aux = 0;
    bridge_->emit_bodyChunks(chunk);
  }

  void emitBodyError(int64_t requestId, uint8_t* payload, size_t n,
                     ErrorKind kind) override {
    // Tracked by the engine before this call, so the runner's cumulative
    // ack frees it — no leak, no race. The end marker follows immediately.
    RawBodyChunk chunk;
    chunk.bytes = payload;
    chunk.bytesLength = (int64_t)n;
    chunk.requestId = requestId;
    chunk.kind = (int64_t)BodyKind::Error;
    chunk.aux = (int64_t)kind;
    bridge_->emit_bodyChunks(chunk);
  }

  void emitWsMessage(int64_t connectionId, uint8_t* payload, size_t n,
                     int opcode, int code) override {
    // Same ownership as body chunks: tracked by the engine, freed by
    // the runner's cumulative ackBody(connectionId, …).
    RawWsMessage msg;
    msg.payload = payload;
    msg.payloadLength = (int64_t)n;
    msg.connectionId = connectionId;
    msg.kind = opcode;
    msg.aux = code;
    bridge_->emit_wsMessages(msg);
  }

  // Isolate-driven I/O: the loop this isolate runs has work while it is idle.
  // Runs on the loop's waiter thread; posting needs no isolate.
  void emitWake() override {
    const int64_t port = wakePort_.load(std::memory_order_acquire);
    if (port != 0) Dart_PostInteger_DL(port, 1);
  }

  void setWakePort(int64_t port) {
    wakePort_.store(port, std::memory_order_release);
  }

  void emitEvent(ServerEventKind kind, int64_t requestId,
                 const std::string& message) override {
    RawServerEvent ev;
    ev.kind = (int64_t)kind;
    ev.requestId = requestId;
    ev.message = message;
    // Ownership of the buffer moves to the bridge (see emitHead).
    bridge_->emit_serverEvents(ev.toNativeBuffer());
    // NOLINTNEXTLINE(clang-analyzer-unix.Malloc): buffer owned by the bridge now
  }

 private:
  HybridNitroServerNative* bridge_;
  std::atomic<int64_t> wakePort_{0};
};

class HybridNitroServerImpl final : public HybridNitroServerNative {
 public:
  explicit HybridNitroServerImpl(const std::string& key)
      : emitter_(this), server_(EngineRegistry::resolve(key, &emitter_)) {}

  // The bridge object owns the sink: unbind it before the sink dies. Dart
  // stops the server before its bridge objects go away, so no request is
  // mid-flight on this sink by then.
  ~HybridNitroServerImpl() override { server_->removeEmitter(&emitter_); }

  // ── Capabilities ───────────────────────────────────────────────────────────

  std::string engineVersion() override {
    return "nitro_server/0.0.1 http/1.1 threads";
  }

  bool supportsTls() override {
#ifdef NITRO_SERVER_TLS
    return true;
#else
    return false;
#endif
  }

  void resetNative() override { EngineRegistry::resetAll(); }

  bool supportsBrotli() override { return nitro_brotli::available(); }

  // brotliEncode/Decode return a @zeroCopy Uint8List: the bridge takes the
  // malloc'd buffer and frees it after copying to Dart (see
  // nitro_server_release_typed_data_return). {nullptr, 0} -> an empty result.
  NitroCppBuffer brotliEncode(const uint8_t* data, size_t data_length,
                              int64_t quality) override {
    const nitro_brotli::Bytes out = nitro_brotli::encode(
        data, data_length, static_cast<int>(quality));
    return NitroCppBuffer{out.data, out.size};
  }

  NitroCppBuffer brotliDecode(const uint8_t* data,
                              size_t data_length) override {
    const nitro_brotli::Bytes out = nitro_brotli::decode(data, data_length);
    return NitroCppBuffer{out.data, out.size};
  }

  // ── Server role ────────────────────────────────────────────────────────────

  void configureServer(NitroCppBuffer config) override {
    const RawServerConfig raw = RawServerConfig::fromNative(config);
    ServerConfig cfg;
    cfg.host = raw.host;
    cfg.port = raw.port;
    cfg.backlog = raw.backlog;
    cfg.maxBodyBytes = raw.maxBodyBytes;
    cfg.defaultTimeoutMs = raw.defaultTimeoutMs;
    cfg.keepAliveTimeoutMs = raw.keepAliveTimeoutMs;
    cfg.keepAliveHeader = raw.keepAliveHeader;
    cfg.maxRequestsPerConn = raw.maxRequestsPerConn;
    cfg.workerThreads = raw.workerThreads;
    cfg.maxConnections = raw.maxConnections;
    cfg.maxConnectionsPerIp = raw.maxConnectionsPerIp;
    cfg.headerTimeoutMs = raw.headerTimeoutMs;
    cfg.writeTimeoutMs = raw.writeTimeoutMs;
    cfg.wsMaxBufferBytes = raw.wsMaxBufferBytes;
    cfg.streamMaxBufferBytes = raw.streamMaxBufferBytes;
    cfg.streamIdleTimeoutMs = raw.streamIdleTimeoutMs;
    cfg.maxBufferedBodyBytes = raw.maxBufferedBodyBytes;
    cfg.wsCompression = raw.wsCompression;
    cfg.bodyTimeoutMs = raw.bodyTimeoutMs;
    cfg.wsIdleTimeoutMs = raw.wsIdleTimeoutMs;
    cfg.maxConnectionAgeMs = raw.maxConnectionAgeMs;
    cfg.maxInFlightRequests = raw.maxInFlightRequests;
    cfg.http2 = raw.http2;
    cfg.tlsRequested = !raw.tls.certPem.empty() || !raw.tls.keyPem.empty() ||
                       !raw.tls.certFile.empty() || !raw.tls.keyFile.empty();
    cfg.tlsCertPem = raw.tls.certPem;
    cfg.tlsKeyPem = raw.tls.keyPem;
    cfg.tlsCertFile = raw.tls.certFile;
    cfg.tlsKeyFile = raw.tls.keyFile;
    cfg.tlsMinVersion = raw.tls.minVersion;
    cfg.tlsCiphers = raw.tls.ciphers;
    cfg.tlsCipherSuites = raw.tls.cipherSuites;
    cfg.tlsClientCaPem = raw.tls.clientCaPem;
    cfg.tlsClientCaFile = raw.tls.clientCaFile;
    cfg.proxyProtocol = raw.proxyProtocol;
    cfg.inlineIo = raw.isolateIo;
    server_->configure(cfg);
  }

  bool reloadTls(NitroCppBuffer tls) override {
    const RawTlsConfig raw = RawTlsConfig::fromNative(tls);
    return server_->reloadTls(raw.certPem, raw.keyPem, raw.certFile,
                              raw.keyFile)
               .kind == ErrorKind::None;
  }

  NitroCppBuffer registerRoute(NitroCppBuffer route) override {
    const RawRouteConfig raw = RawRouteConfig::fromNative(route);
    return toStatus(server_->registerRoute(
        static_cast<Method>(raw.method), raw.customMethod, raw.pattern,
        raw.timeoutMs, raw.isWebSocket, raw.streamBody,
        raw.maxBodyBytes, raw.wsProtocols)).toNativeBuffer();
  }

  NitroCppBuffer unregisterRoute(const std::string& method,
                                 const std::string& pattern) override {
    std::string custom;
    const Method m = parseUnregisterMethod(method, custom);
    return toStatus(server_->unregisterRoute(m, custom, pattern))
        .toNativeBuffer();
  }

  NitroCppBuffer registerStaticRoute(const std::string& method,
                                     const std::string& pattern, int64_t status,
                                     NitroCppBuffer headers, const uint8_t* body,
                                     size_t body_length) override {
    std::string custom;
    const Method m = parseUnregisterMethod(method, custom);
    std::vector<Header> hs;
    try {
      hs = decodeHeaderList(headers);
    } catch (...) {
      return toStatus({ErrorKind::BadRequest, "malformed static route headers",
                       0})
          .toNativeBuffer();
    }
    return toStatus(server_->registerStaticRoute(m, custom, pattern, status, hs,
                                                 body, body_length))
        .toNativeBuffer();
  }

  NitroCppBuffer start() override {
    return toStatus(server_->start()).toNativeBuffer();
  }

  void stop() override { server_->stop(); }

  void beginDrain() override { server_->beginDrain(); }

  int64_t inFlightRequests() override { return server_->inFlightRequests(); }

  int64_t liveConnections() override { return server_->liveConnections(); }

  int64_t emitterId() override {
    return static_cast<int64_t>(reinterpret_cast<uintptr_t>(&emitter_));
  }

  bool detachEmitter(int64_t id) override {
    // The pointer is only compared against the attached set, never
    // dereferenced, so a stale id from an already-destroyed bridge is safe.
    return server_->removeEmitter(
        reinterpret_cast<Emitter*>(static_cast<uintptr_t>(id)));
  }

  int64_t claimLoop(int64_t wakePort) override {
    emitter_.setWakePort(wakePort);
    loop_ = server_->claimLoop(&emitter_);
    return loop_;
  }

  int64_t pollLoop() override {
    if (loop_ < 0) loop_ = server_->loopOf(&emitter_);  // dealt at start()
    return server_->pollLoop(loop_);
  }

  int64_t batchLength() override {
    return static_cast<int64_t>(server_->batchLength(loop_));
  }

  void* batchData() override {
    return const_cast<uint8_t*>(server_->batchData(loop_));
  }

  void respondFile(int64_t requestId, int64_t status, NitroCppBuffer headers,
                   const std::string& path, int64_t offset,
                   int64_t length) override {
    std::vector<Header> hs;
    try {
      hs = decodeHeaderList(headers);
    } catch (...) {
      return;  // Malformed blob: drop rather than crash the connection.
    }
    const Engine::CallerLoop own(loop_);
    server_->respondFile(requestId, status, hs, path, offset, length);
  }

  void respond(int64_t requestId, int64_t status, NitroCppBuffer headers,
               const uint8_t* body, size_t body_length) override {
    // Deep-copy under the call: `headers` and `body` die with the arena.
    // `headers` is an indexed argument list — see Wire.h.
    // Most answers of a server carry the same header bytes as the one before
    // (Dart reuses its encoding too): decode and build their lines only when
    // the bytes change.
    static thread_local std::string wire;  // the bytes `hs` was decoded from
    static thread_local std::vector<Header> hs;
    static thread_local std::string lines;  // Engine::headerLines(hs)
    static thread_local bool held = false;
    // A timed answer ends with Server-Timing, whose value differs every time
    // while everything before it repeats. [timingAt] is where that value
    // starts in [wire] (0: the list does not end that way), [timingLine]
    // where its line starts in [lines]; [last] is that one header.
    static thread_local size_t timingAt = 0;
    static thread_local size_t timingLine = 0;
    static thread_local std::vector<Header> last(1);
    const char* data = reinterpret_cast<const char*>(headers.data);
    const size_t n = headers.size;
    int32_t valueLen = 0;
    if (held && timingAt != 0 && n >= timingAt)
      std::memcpy(&valueLen, data + timingAt - 4, sizeof valueLen);
    if (held && timingAt != 0 && n >= timingAt &&
        (size_t)valueLen == n - timingAt &&
        std::memcmp(wire.data(), data, timingAt - 4) == 0) {
      // Only the value changed: its header and its line are made again (the
      // line through headerLines, which is what checks the value).
      last[0].value.assign(data + timingAt, n - timingAt);
      hs.back().value = last[0].value;
      lines.resize(timingLine);
      lines += Engine::headerLines(last);
    } else if (!held || wire.size() != n ||
               std::memcmp(wire.data(), data, n) != 0) {
      held = false;
      try {
        decodeHeaderListInto(headers, hs);
      } catch (...) {
        return;  // Malformed blob: drop rather than crash the connection.
      }
      wire.assign(data, n);
      lines = Engine::headerLines(hs);
      timingAt = 0;
      if (!hs.empty() && hs.back().name == "server-timing") {
        last[0] = hs.back();
        timingAt = n - last[0].value.size();
        timingLine = lines.size() - Engine::headerLines(last).size();
      }
      held = true;
    }
    const Engine::CallerLoop own(loop_);
    server_->respond(requestId, status, hs, body, body_length, &lines);
  }

  void ackBody(int64_t requestId, int64_t ackedChunks) override {
    server_->ackBody(requestId, ackedChunks);
  }

  void startStream(int64_t requestId, int64_t status,
                   NitroCppBuffer headers) override {
    // Same indexed-argument-list decoding as respond (see Wire.h).
    std::vector<Header> hs;
    try {
      hs = decodeHeaderList(headers);
    } catch (...) {
      return;  // Malformed blob: drop rather than crash the connection.
    }
    const Engine::CallerLoop own(loop_);
    server_->startStream(requestId, status, hs);
  }

  void sendStreamChunk(int64_t requestId, const uint8_t* chunk,
                       size_t chunk_length, bool last) override {
    // Deep-copy happens in the engine call: the arena dies on return.
    const Engine::CallerLoop own(loop_);
    server_->sendStreamChunk(requestId, chunk, chunk_length, last);
  }

  int64_t wsSend(int64_t connectionId, const uint8_t* payload,
                 size_t payload_length, bool binary, bool compressed) override {
    // Whatever the socket does not take right now is copied into the
    // session's queue inside the call: nothing outlives the arena.
    const Engine::CallerLoop own(loop_);
    return server_->wsSend(connectionId, payload, payload_length, binary,
                           compressed);
  }

  void wsClose(int64_t connectionId, int64_t code) override {
    const Engine::CallerLoop own(loop_);
    server_->wsClose(connectionId, (int)code);
  }

 private:
  BridgeEmitter emitter_;
  std::shared_ptr<Engine> server_;  // Engine = UvReactor (libuv reactor)
  int loop_ = -1;  // the loop this isolate runs (isolate-driven I/O), else -1
};

}  // namespace

// Typed factory: one C++ object per Dart instance key.
#if defined(_WIN32)
namespace {
struct _AutoRegister {
  _AutoRegister() {
    nitro_server_register_factory_typed(
        [](const std::string& key) -> std::shared_ptr<HybridNitroServerNative> {
          return std::make_shared<HybridNitroServerImpl>(key);
        });
  }
};
_AutoRegister _auto_register_instance;
}  // namespace
#else
__attribute__((constructor)) static void nitro_server_auto_register() {
  nitro_server_register_factory_typed(
      [](const std::string& key) -> std::shared_ptr<HybridNitroServerNative> {
        return std::make_shared<HybridNitroServerImpl>(key);
      });
}
#endif

// Apple unity build: CocoaPods/SwiftPM compile this single TU.
#if !defined(NITRO_SERVER_ENGINE_SEPARATE_TUS)
#include "engine/EngineUnity.cpp"
#endif
