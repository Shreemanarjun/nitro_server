// ─────────────────────────────────────────────────────────────────────────────
// UvReactor — libuv event-loop I/O core (replacement for ServerInstance's
// thread-per-connection transport). N loops, one per worker thread, each with a
// SO_REUSEPORT listener; the kernel load-balances accepts. Connection state is
// heap-owned and driven by read events, so a handful of threads serve thousands
// of keep-alive connections flat (the thread-per-connection pool dips past a
// few hundred). Transport-only: it reuses Common.h, Router, and the Emitter
// dispatch unchanged (see Common.h's note).
//
// Answer path: a handler's `respond` runs on the Dart isolate thread, never the
// loop thread. It enqueues the serialized answer and wakes the connection's
// loop with uv_async_send; the loop writes it. Connections are addressed by a
// monotonic id looked up on the loop thread, so a respond that races a close is
// dropped, never a use-after-free.
//
// This is the engine: HTTP/1.1 request/response, keep-alive, the static fast
// path, request bodies (Content-Length + chunked), streaming responses,
// WebSocket (permessage-deflate) and TLS all run here, wired to the bridge.
// ─────────────────────────────────────────────────────────────────────────────
#pragma once

#ifdef NITRO_SERVER_LIBUV

#include <uv.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include "Common.h"
#include "DispatchController.h"  // adaptive dispatch-width policy
#include "EngineTypes.h"     // Emitter, ServerConfig, StatusResult, ParsedHead
#include "PendingTable.h"    // payload lifecycle (trackPayload / ack)
#include "Router.h"

namespace nitroserver {

class UvReactor {
 public:
  UvReactor() = default;
  ~UvReactor();

  /// Dispatch sinks — one per Dart isolate. Requests are dealt round-robin
  /// across them; every message of a request goes to the sink that got its head.
  void setEmitter(Emitter* e);
  void addEmitter(Emitter* e);
  /// Unbinds [e] (compared by identity, never dereferenced). Returns whether
  /// it was bound.
  bool removeEmitter(Emitter* e);
  size_t emitterCountForTesting();
  /// Payload logs the engine still holds (every answered + acked request's
  /// log must be gone).
  size_t payloadLogCountForTesting() { return pending_.payloadLogCountForTesting(); }
  /// Live request-location entries (every answered request's entry must be
  /// gone).
  size_t requestTableCountForTesting() { return (size_t)inFlightRequests(); }
  // Number of event loops (threads) the server started with. Test seam for the
  // workerThreads loop-count cap.
  size_t loopCountForTesting() const { return loops_.size(); }
  void setHeldMaxForTesting(std::chrono::nanoseconds d) { heldMaxNs_.store(d.count()); }
  // Pin the dispatch width and freeze the adaptive controller, so a test can
  // exercise the raw emitter round-robin (0 = deal across every emitter).
  void setDispatchWidthForTesting(size_t w) {
    dispatchWidth_.store(w, std::memory_order_relaxed);
    ctlEnabled_.store(false, std::memory_order_relaxed);
  }

  void configure(const ServerConfig& cfg) { cfg_ = cfg; }
  StatusResult registerRoute(const RouteEntry& e);
  StatusResult registerStaticRoute(const RouteEntry& e);
  // Bridge-shaped overloads called straight from HybridNitroServer.cpp.
  StatusResult registerRoute(Method method, const std::string& customMethod,
                             const std::string& pattern, int64_t timeoutMs,
                             bool isWebSocket = false, bool streamBody = false,
                             int64_t maxBodyBytes = -1,
                             const std::string& wsProtocols = "");
  StatusResult registerStaticRoute(Method method,
                                   const std::string& customMethod,
                                   const std::string& pattern, int64_t status,
                                   const std::vector<Header>& headers,
                                   const uint8_t* body, size_t bodyLen);
  StatusResult unregisterRoute(Method method, const std::string& customMethod,
                               const std::string& pattern);
  /// Answers [id] with [length] bytes of the file at [path] from [offset]
  /// (`length < 0` = to the end). Read on the calling thread, then written like
  /// a normal response. A file that cannot be opened answers 404.
  void respondFile(int64_t id, int64_t status, const std::vector<Header>& headers,
                   const std::string& path, int64_t offset, int64_t length);

  /// Binds cfg_.port on `loops` threads (default: CPU cores) and starts
  /// serving. boundPort() is valid after this returns None.
  StatusResult start(int loops = 0);
  void stop();
  /// Hot-swaps the TLS certificate/key on a running TLS server: builds a new
  /// SSL_CTX and atomically replaces the live one, so new handshakes use the
  /// new cert while existing connections keep theirs. Fails on a non-TLS build
  /// or a server not started with TLS. Zero-downtime cert rotation.
  StatusResult reloadTls(const std::string& certPem, const std::string& keyPem,
                         const std::string& certFile,
                         const std::string& keyFile);
  /// Graceful shutdown phase one: stop accepting, mark later answers
  /// `Connection: close`; in-flight requests finish. Poll inFlightRequests().
  void beginDrain();
  int64_t boundPort() const { return boundPort_.load(); }
  int64_t liveConnections() const { return liveConns_.load(); }
  /// Handler requests dispatched but not yet answered.
  int64_t inFlightRequests();
  /// True when `maxInFlightRequests` is set and already reached: the next
  /// request is answered 503 instead of being dispatched.
  bool overInFlightBudget();

  /// Answers request [id] from any thread. No-op if the connection is gone.
  // [headerLines] may carry headerLines(headers) built earlier: a caller that
  // answers with the same headers again and again builds them once.
  void respond(int64_t id, int64_t status, const std::vector<Header>& headers,
               const uint8_t* body, size_t bodyLen,
               const std::string* headerLines = nullptr);
  // The `name: value\r\n` lines a response head carries for [headers]: the
  // ones the engine does not own, with a token name and a safe value.
  static std::string headerLines(const std::vector<Header>& headers);

  /// Releases body-chunk payloads with sequence < [ackedChunks] (the runner's
  /// cumulative ack). Frees native memory; safe from any thread.
  void ackBody(int64_t id, int64_t ackedChunks) { pending_.ack(id, ackedChunks); }

  /// Sends one WebSocket message (binary or text) on [connId]. Cross-thread.
  /// Returns 0 (no backpressure accounting yet); -1 if the connection is gone.
  int64_t wsSend(int64_t connId, const uint8_t* payload, size_t n, bool binary,
                 bool compressed);
  /// Sends a close frame on [connId] and closes it. Cross-thread.
  void wsClose(int64_t connId, int code);

  /// Starts a chunked response (Transfer-Encoding: chunked). Cross-thread.
  void startStream(int64_t id, int64_t status, const std::vector<Header>& headers);
  /// Writes one chunk frame; [last] appends the terminal chunk and finishes
  /// the request. Cross-thread. An empty non-terminal chunk is skipped.
  void sendStreamChunk(int64_t id, const uint8_t* chunk, size_t n, bool last);

  // ── Isolate-driven I/O (ServerConfig::inlineIo) ──────────────────────────
  // Loops have no thread: the isolate that claimed one runs it by calling
  // pollLoop, so a request is read, handled and answered on one thread.
  // Gives [e] a loop to run: its index, -1 when loops run their own threads,
  // or -2 before start(), which then deals one loop to every claimer and
  // wakes it (Emitter::emitWake).
  int claimLoop(Emitter* e);
  int loopOf(Emitter* e);  // the loop [e] was given, or -1
  // What the last pollLoop of loop [idx] produced for its isolate: request
  // heads and body chunks as flat records (see LoopSink), in arrival order.
  // Valid until the next pollLoop of that loop.
  const uint8_t* batchData(int idx) const;
  size_t batchLength(int idx) const;
  // Runs loop [idx] once without blocking. Returns the callbacks run; 0 means
  // the loop was idle and its waiter now watches it (Emitter::emitWake when
  // there is work); -1 once the loop is closed.
  int64_t pollLoop(int idx);
  // The loop the calling thread drives, for the duration of an engine call:
  // an answer for that loop is written on the spot instead of queued.
  struct CallerLoop {
    explicit CallerLoop(int idx) : prev(tlsCallerLoop) { tlsCallerLoop = idx; }
    ~CallerLoop() { tlsCallerLoop = prev; }
    CallerLoop(const CallerLoop&) = delete;
    CallerLoop& operator=(const CallerLoop&) = delete;
    int prev;
  };

 private:
  struct Conn;
  class LoopSink;
  struct ReqLoc {
    int loopIdx;
    int64_t connId;
    bool isHead;
    bool keepAlive;
    bool isH2 = false;  // answer routes to the conn's Http2Session, not raw write
    bool hasPayload = true;  // body payloads may be tracked for it (PendingTable)
  };
  // Ids (connections and requests) carry their loop above a 48-bit sequence,
  // so any thread finds a request's table without a server-wide lock. The
  // loop goes in the HIGH bits: Dart's hash tables index by the low bits of an
  // int, and a constant there put every id of an isolate in one bucket
  // (measured: 243k -> 205k req/s).
  static constexpr int kSeqBits = 48;
  static constexpr int kMaxLoops = 1024;
  // An answer held for its batch leaves at the isolate's next poll. When that
  // poll does not come (a handler that blocks), the waiter sends what has
  // waited this long. It looks every kHeldTick: a 1 ms tick cost 1.5-2% of a
  // saturated core (measured), so an answer may wait about 5 ms at worst.
  std::atomic<int64_t> heldMaxNs_{1'000'000};  // 1 ms
  static constexpr std::chrono::milliseconds kHeldTick{4};
  static constexpr size_t kHeldAnswerMax = 8192;  // larger: written, not copied
  // The engine's own answers are held only once a poll has made this many:
  // a loop with little to do writes them the usual way, and the completions
  // keep its isolate polling. Holding all of them let the isolate park after
  // every poll (`/static`, two cores: p99 0.4 -> 1.6 ms, measured).
  static constexpr uint32_t kHoldAfter = 8;
  // Requests one poll hands its isolate. With all 64 of a saturated loop in
  // one batch the answers of the first wait for the handlers of the rest, and
  // every socket has gone cold by the time it is written to. One server
  // core, `/hello`, measured: 8 -> 142k req/s, 16 -> 153k, 32 -> 160k with a
  // p99 of 0.61 ms, no cap -> 157k with 0.85 ms.
  static constexpr uint32_t kBatchHeads = 32;
  static int64_t steadyNs() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
  }
  struct Loop {
    uv_loop_t loop{};
    uv_async_t async{};
    uv_tcp_t server{};
    uv_timer_t sweep{};  // periodic idle/request-deadline sweep (loop thread)
    int fd = -1;
    std::thread thread;
    // Loop-thread-owned: live connections by id.
    std::unordered_map<int64_t, Conn*> conns;
    // Cross-thread inbox: answers waiting to be written on this loop.
    std::mutex qMutex;
    struct Pending {
      int64_t connId;
      std::string bytes;
      bool keepAlive;
      bool finish;  // true = last write of the answer (resume/close after)
      // HTTP/2: when set, onAsync routes this to the connection's Http2Session
      // (respond on the loop thread) instead of writing HTTP/1.1 bytes. `bytes`
      // carries the response body; the head fields ride alongside.
      bool isH2 = false;
      int64_t h2ReqId = 0;
      int h2Status = 0;
      std::vector<Header> h2Headers;
      // A file answer: `bytes` is the head; the body streams from fileFd.
      int fileFd = -1;
      int64_t fileOffset = 0;
      int64_t fileRemaining = 0;
      // The HTTP/1.1 request this answers (0: none, e.g. a WebSocket frame).
      // One dispatched behind others on its connection waits for its turn.
      int64_t reqId = 0;
    };
    std::vector<Pending> queue;
    // Connections whose oldest request has answers parked for it (onAsync).
    std::vector<int64_t> replay;
    size_t behindTotal = 0;  // requests dispatched behind another, all conns
    bool stopping = false;  // set cross-thread; acted on by onAsync (loop thread)
    UvReactor* owner = nullptr;
    // In-flight requests dispatched by this loop: where each answer goes.
    // Written by the loop, read by whoever answers (reqMutex).
    std::mutex reqMutex;
    std::unordered_map<int64_t, ReqLoc> reqs;
    ParsedHead head;    // the request head being handled (processConn)
    int64_t idSeq = 0;  // loop thread only
    int64_t newId() { return ((int64_t)index << kSeqBits) | ++idSeq; }
    // Isolate-driven I/O. runMutex serializes every touch of the loop (the
    // owning isolate's polls and answers, stop(), the waiter's overdue flush).
    int index = 0;
    bool inlineMode = false;
    std::atomic<Emitter*> inlineEmitter{nullptr};  // the claiming isolate
    std::mutex runMutex;
    bool closed = false;               // handles closed (under runMutex)
    uint64_t activity = 0;             // callbacks run (under runMutex)
    std::atomic<bool> armed{false};    // waiter owes a wake when work shows up
    std::thread waiter;
    std::mutex wMutex;
    std::condition_variable wCv;
    bool wStop = false;                // under wMutex
    int wTimeoutMs = 0;                // next timer, set when arming (wMutex)
    int wakePipe[2] = {-1, -1};        // breaks the waiter's poll (pokeWaiter)
    std::atomic<bool> wWatching{false};  // the waiter is inside that poll
    std::string batch;                 // records for the isolate (LoopSink)
    std::string scratch;               // head of an answer written in place
    std::chrono::steady_clock::time_point now{};  // taken once per pollLoop
    std::vector<int64_t> resume;       // conns with a request left to parse
    // Answers held so that a batch's writes leave back to back (flushHeld).
    struct Held {
      int64_t connId;
      // Set for an answer the isolate gave between two polls: the connection
      // cannot be freed before the loop runs again, so the flush sends on
      // [fd] without looking anything up. Null: find connId first.
      Conn* conn;
      int fd;
      int wrote;                       // what that send returned
      size_t off, len;                 // its bytes in heldBytes
      bool keepAlive;
      uint32_t answers = 1;            // a pipelined run: that many, one send
    };
    std::vector<Held> held;
    std::vector<int64_t> h2Dirty;      // conns whose h2 session has answers to pump
    std::string heldBytes;
    uint32_t batchHeads = 0;           // request heads in [batch]
    uint32_t pollAnswers = 0;          // answers the engine made in this poll
    bool holding = false;              // the isolate is working through a batch
    std::atomic<int64_t> heldSinceNs{0};  // steady time of held[0]; 0 = none
    std::unique_ptr<Emitter> sink;     // what this loop's connections emit to
  };

  // Carries a write's payload (kept alive until completion) + its conn.
  struct WriteCtx {
    Conn* c;
    std::string* payload;
    bool keepAlive;
    bool finish;  // resume reading / close once this write lands
    uint32_t answers = 1;  // requests this write finishes (a pipelined run)
  };

  // Where a request lives, for respond() to route the answer to its loop.

  static void onConnection(uv_stream_t* server, int status);
  static void onAsync(uv_async_t* async);
  static void onSweep(uv_timer_t* timer);  // idle/deadline sweep (loop thread)
  static void allocCb(uv_handle_t* h, size_t suggested, uv_buf_t* b);
  static void readCb(uv_stream_t* s, ssize_t nread, const uv_buf_t* b);
  static void onWrite(uv_write_t* req, int status);
  static void onCloseConn(uv_handle_t* h);
  // Release a connection's admission accounting (liveConns_ + per-IP). Idempotent.
  void releaseAdmission(Conn* c);
  void runLoop(Loop* lp);
  void processConn(Conn* c);            // parse + dispatch complete requests
  void emitStreamBytes(Conn* c);        // stream a Content-Length streamBody
  void emitStreamChunked(Conn* c);      // stream a chunked streamBody
  void abortStreamTooLarge(Conn* c);    // chunked upload over the body cap: 413
  void lingerClose(Conn* c);            // FIN, drain to EOF, then close
#ifdef NITRO_SERVER_HTTP2
  void createH2Session(Conn* c);        // attach an Http2Session (loop thread)
  bool feedH2(Conn* c);                 // feed buffered bytes to the session
  int loopIndexOf(const Conn* c) const; // this conn's loop index, for reqLoc
#endif
  void wsProcess(Conn* c);              // decode WebSocket frames (loop thread)
  void continueFileSend(Conn* c);       // next chunk of a file answer (loop thread)
  // Bounds what a busy (answering) connection may buffer unprocessed; true
  // when it just answered 400 and is closing.
  bool overBusyBuffer(Conn* c);
  void wsCloseConn(Conn* c, int code);  // send a close frame + close (loop thread)
#ifdef NITRO_SERVER_TLS
  // TLS over libuv via OpenSSL memory BIOs: ciphertext moves on the socket,
  // plaintext through SSL_read/SSL_write. All on the connection's loop thread.
  StatusResult setupTls();              // build sslCtx_ from cfg_ (once, at start)
  // Build a fresh SSL_CTX from PEM/file material; shared by setupTls/reloadTls.
  // Returns the ctx in [*out] on success, else a TlsError StatusResult.
  StatusResult buildSslCtx(const std::string& certPem, const std::string& keyPem,
                           const std::string& certFile,
                           const std::string& keyFile, void** out);
  bool tlsInit(Conn* c);                // new SSL + memory BIOs for [c]
  void tlsOnRead(Conn* c, const char* data, size_t n);  // decrypt + drive
  std::string tlsDrain(Conn* c);        // pull ciphertext out of the write BIO
  void tlsRawWrite(Conn* c, std::string cipher);        // fire-and-forget write
#endif
  // Loop thread: perform the RFC 6455 handshake, switch [c] to WebSocket mode.
  void wsHandshake(Conn* c, const ParsedHead& head, const MatchResult& m,
                   const std::string& path, const std::string& query);
  // Loop thread: write bytes; when done, resume reading / close iff `finish`.
  // A small whole answer made inside a poll is held instead (see flushHeld).
  void writeAnswer(Conn* c, std::string bytes, bool keepAlive, bool finish);
  void queueAnswer(Conn* c, std::string bytes, bool keepAlive, bool finish,
                   uint32_t answers = 1);
  // An isolate answering on the loop it runs: one writev, no queue, and the
  // request is finished in place (or held, while the isolate works through a
  // batch). False when the connection has to take the queued path (TLS,
  // writes already waiting, or a request ahead of [id] still unanswered).
  bool answerNow(Loop* lp, int64_t id, const ReqLoc& loc, int64_t status,
                 const std::vector<Header>& headers, const uint8_t* body,
                 size_t bodyLen, bool sendBody,
                 const std::string* headerLines);
  // The answer is fully written: reset the connection for its next request.
  // [parseNow] false defers a pipelined request to the next pollLoop.
  // [answers]: the write carried that many answers of a pipelined run.
  void finishRequest(Conn* c, bool keepAlive, bool parseNow,
                     uint32_t answers = 1);
  // A whole answer, written without the queue; what the socket does not take
  // goes through writeAnswer. Finishes the request.
  void writeNow(Conn* c, const uv_buf_t* bufs, unsigned count, bool keepAlive,
                uint32_t answers = 1);
  int sendNow(Conn* c, const uv_buf_t* bufs, unsigned count);
  // What follows a send of a whole answer: finish the request, queue what
  // the socket did not take, or drop a peer that is gone.
  void settleWrite(Conn* c, const uv_buf_t* bufs, unsigned count, int wrote,
                   bool keepAlive, uint32_t answers = 1);
  // An answer whose bytes sit at heldBytes[off..] waits for flushHeld.
  // [betweenPolls]: given by the isolate, not from inside the loop.
  void holdAnswer(Conn* c, size_t off, bool keepAlive, bool betweenPolls);
  void flushHeld(Loop* lp);
  // HTTP/2 answers are submitted to their session and pumped once per batch.
#ifdef NITRO_SERVER_HTTP2
  void markH2Dirty(Conn* c);
#endif
  void flushH2(Loop* lp);
  // Loop thread: write bytes now without touching request state (100-continue,
  // TLS handshake flights). TLS-aware.
  void writeRaw(Conn* c, std::string bytes);
  // Any thread: hand [bytes], part of the answer to request [id], to [loc]'s
  // loop for writing (async wake).
  void pushWrite(const ReqLoc& loc, int64_t id, std::string bytes, bool finish);
  // Loop thread: answers in [batch] to requests that are not their
  // connection's oldest are set aside; those of a request that became the
  // oldest come back in front.
  void orderAnswers(Loop* lp, std::vector<Loop::Pending>& batch);
  // Any thread: look up request [id]; erases the reqLoc when [erase].
  bool lookupReq(int64_t id, ReqLoc& out, bool erase);
  Loop* reqLoopOf(int64_t id) const;  // the loop whose table holds [id]
  void dropReq(int64_t id);           // forget [id] (already answered)
  MatchResult match(Method m, const std::string& custom,
                    const std::string& path) const;
  Emitter* nextEmitter();  // round-robin pick, or null when none bound
  Emitter* emitterFor(Loop* lp);  // the loop's own isolate, else nextEmitter
  void kick(Loop* lp);            // run lp's queue: here if the caller owns it
  void closeLoop(Loop* lp);       // close every handle and run to completion
  static void waiterMain(Loop* lp);
  static void pokeWaiter(Loop* lp);  // out of its poll, to look at the loop again
  // The time to stamp a connection with: an isolate-driven loop reads the
  // clock once per poll (the idle and write timeouts are far coarser).
  static std::chrono::steady_clock::time_point nowOf(const Loop* lp) {
    return lp->inlineMode ? lp->now : std::chrono::steady_clock::now();
  }
  static thread_local int tlsCallerLoop;   // see CallerLoop
  static thread_local Loop* tlsPolling;    // the loop this thread is inside
  void broadcastEvent(ServerEventKind kind, int64_t requestId,
                      const std::string& message);  // to every sink

  std::mutex emitterMutex_;
  std::vector<Emitter*> emitters_;
  std::vector<Emitter*> claimers_;  // claimLoop before start() (emitterMutex_)
  std::atomic<uint64_t> emitterRr_{0};
  // Active dispatch width: heads deal round-robin over the first N emitters
  // only (0 = all). Lets a controller concentrate light handlers on one
  // isolate (others parked, ~0 CPU) and fan CPU-bound handlers out across all.
  std::atomic<size_t> dispatchWidth_{0};

  // Adaptive dispatch: on loop[0]'s sweep, feed the controller this tick's
  // answer count and backlog and publish the width it picks to dispatchWidth_.
  void runDispatchController();
  DispatchController dispatch_;
  std::atomic<int64_t> completions_{0};  // handler answers, bumped in respond
  int64_t ctlLastCompletions_ = 0;       // last value, for the per-tick delta
  // false when NITRO_DISPATCH / the test seam pins the width; read on the sweep
  // thread, written from start() and (in tests) another thread, so atomic.
  std::atomic<bool> ctlEnabled_{true};
  ServerConfig cfg_;
  // Seconds for `Keep-Alive: timeout=N`, or -1 to omit the line
  // (ServerConfig::keepAliveHeader off).
  int64_t keepAliveHeaderSecs() const {
    return cfg_.keepAliveHeader ? (cfg_.keepAliveTimeoutMs + 999) / 1000 : -1;
  }
  Router router_;                        // writer: registration; reader: match
  std::atomic<int64_t> boundPort_{0};
  int reservedPort_ = 0;  // app-level port claim, released on stop()
  std::atomic<int64_t> liveConns_{0};
  // One id space for both HTTP request ids and connection ids. They key the
  // same maps downstream — PendingTable (payload logs) here, and the Dart
  // runner's `_pending` map (a WebSocket open is emitted as a head keyed by
  // its connection id). Drawing both from one counter makes every id globally
  // unique, so a connection id can never collide with a request id. Separate
  // counters both starting at 1 caused HTTP requests to be dropped whenever a
  // request id swept past a live WebSocket connection id, and risked a
  // double-free when their PendingTable payload logs aliased.
  std::atomic<bool> running_{false};
  std::atomic<bool> draining_{false};
  // SSL_CTX*; opaque here to keep OpenSSL out of the header. Atomic: loop
  // threads read it per accept while reloadTls() may swap it from another.
  std::atomic<void*> sslCtx_{nullptr};
  std::vector<std::unique_ptr<Loop>> loops_;
  PendingTable pending_;  // body-chunk payload logs (freed on ack / stop)

  // reqId -> where to send the answer. Guarded (respond is cross-thread).
  std::mutex reqMutex_;  // guards h2StreamAccum_ and wsConnLoop_
#ifdef NITRO_SERVER_HTTP2
  // h2 has no chunked framing: a streamed response (startStream + chunks) is
  // buffered per request and sent as one DATA body on the terminal chunk.
  // ponytail: buffers the whole streamed body — true per-frame h2 DATA
  // streaming is the documented long-tail. Guarded by reqMutex_.
  struct H2StreamAccum {
    int status = 0;
    std::vector<Header> headers;
    std::string body;
  };
  std::unordered_map<int64_t, H2StreamAccum> h2StreamAccum_;
#endif
  // WebSocket connId -> loop index, for cross-thread wsSend/wsClose routing.
  std::unordered_map<int64_t, int> wsConnLoop_;
  // Live connections per remote IP, for maxConnectionsPerIp. Accepts land on
  // every loop thread, so this shared map is guarded by its own mutex.
  std::mutex ipMutex_;
  std::unordered_map<std::string, int64_t> ipCounts_;
};

}  // namespace nitroserver

#endif  // NITRO_SERVER_LIBUV
