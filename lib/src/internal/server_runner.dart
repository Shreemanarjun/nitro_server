/// Request dispatch: the single subscriber behind every server instance.
///
/// Mirrors `nitro_http`'s `RequestRunner`: the generated streams are
/// per-instance with exactly one subscriber each, and this object is it. It
/// demultiplexes on `requestId`, reassembles bodies, runs the registered
/// handler, and answers exactly once with `respond`.
///
/// Lifetime notes:
/// * Body-chunk payloads are `asTypedList` VIEWS into native memory. Every
///   chunk is copied synchronously in its stream handler and THEN acked — the
///   ack is what frees native memory, so acking an uncopied chunk is memory
///   corruption (same protocol as `nitro_http`).
/// * Chunks may arrive before their head (separate ports, no cross-ordering),
///   so early chunks park in [_early] until the head lands.
/// * A handler that completes after its route timeout already answered loses:
///   the native `respond` is a defined no-op for answered ids.
/// * [close] stops the server and cancels the subscriptions. The native
///   instance itself is intentionally NOT disposed: connection threads hold
///   the engine alive and may still reference the bridge — see the spec
///   header. Bridge objects are process-lifetime and tiny.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi' show NativePort, Uint8Pointer;
import 'dart:isolate';
import 'dart:typed_data';

import '../api/context.dart';
import '../api/event.dart';
import '../api/http_method.dart';
import '../api/metrics.dart';
import '../api/ws.dart';
import '../nitro_server.native.dart';
import 'fast_calls.dart';
import 'raw_mapping.dart';

/// Wire token for a route registration: the custom token for custom methods,
/// the enum token otherwise (`*` for all-method routes).
String _tokenOf(HttpMethod method, String customToken) =>
    method == HttpMethod.custom ? customToken : method.token;

/// One registered route: the user handler plus the same handler pre-wrapped
/// by the middleware chains. [routeComposer] composes the route-local (and
/// group) middleware around the handler; [piped] is the route-composed
/// handler wrapped by the server-global chain on top — request flow is
/// global → group/route-local → handler. Both are computed at registration
/// and refreshed on every `use()`, so dispatch never composes per request.
class _RouteEntry {
  _RouteEntry(this.handler, this.routeComposer, this.piped, this.streamBody);

  final RequestHandler handler;
  final HandlerComposer routeComposer;
  RequestHandler piped;

  /// Dispatch on the head and stream the body to the handler.
  final bool streamBody;
}

/// The middleware chain as a handler transformer: composes every registered
/// middleware (outermost first) around the handler it is given. The identity
/// transform — no middleware — returns the handler untouched.
typedef HandlerComposer = RequestHandler Function(RequestHandler handler);

/// The last 1024 ids added. A `Set` that drops its `first` on every add
/// rescans the slots it emptied (1.4 µs per request, measured); a ring of ids
/// beside a hash set does both in constant time. Ids are positive.
final class _RecentIds {
  static const _size = 1024;
  final _ring = List<int>.filled(_size, -1);
  final _live = HashSet<int>();
  var _next = 0;

  void add(int id) {
    if (!_live.add(id)) return;
    final oldest = _ring[_next];
    if (oldest >= 0) _live.remove(oldest);
    _ring[_next] = id;
    _next = (_next + 1) & (_size - 1);
  }

  bool contains(int id) => _live.contains(id);

  Set<int> get ids => {..._live};
}

class _Pending {
  _Pending(this.head);

  final RawIncomingRequest head;
  final BytesBuilder body = BytesBuilder(copy: false);
  String? error;
  bool complete = false;
  bool dispatched = false;

  /// Runner clock reading at dispatch, for the latency metric.
  int startedUs = 0;

  /// Set once a `streamBody` handler is running: chunks go here instead of
  /// [body], and are acked as they are copied rather than at completion.
  StreamController<Uint8List>? stream;

  /// Metrics bucket, resolved once at dispatch so `_record` need not repeat
  /// the route lookup on the answer path.
  String? metricsPattern;
}

/// The engine's handshake choice, recomputed for the session: the first of
/// [accepted] that the client [offered] (comma-separated), else null.
String? selectWsProtocol(String? offered, List<String> accepted) {
  if (offered == null || accepted.isEmpty) return null;
  final offers = {for (final p in offered.split(',')) p.trim()};
  for (final want in accepted) {
    if (offers.contains(want)) return want;
  }
  return null;
}

/// Shared empty body for head-only requests: every GET without a body would
/// otherwise allocate its own zero-length buffer on dispatch.
final Uint8List _emptyBody = Uint8List(0);

class ServerRunner {
  ServerRunner(this._native);

  /// Identity transform: no middleware, the handler runs as registered.
  static RequestHandler _identity(RequestHandler handler) => handler;

  /// Composes [middlewares] (first = outermost) into one handler transformer.
  /// The empty list is the identity — no closures allocated.
  static HandlerComposer _composeAll(List<Middleware> middlewares) {
    if (middlewares.isEmpty) return _identity;
    var compose = _identity;
    for (final middleware in middlewares.reversed) {
      final next = compose;
      compose = (handler) =>
          (request) => middleware(request, next(handler));
    }
    return compose;
  }

  final NitroServerNative _native;

  /// Leaf-call answer path over the real engine (see [FastCalls]); null
  /// when the native side is a fake, in which case the generated bindings
  /// answer. Bound on [start], released on [close].
  FastCalls? _fast;

  /// When true, every handler answer carries a `Server-Timing` header with
  /// the dispatch-to-answer time. Set from [ServerConfig.responseTiming].
  bool _responseTiming = ServerDefaults.responseTiming;

  /// `x-server` value stamped on responses; null sends none. Set from
  /// [ServerConfig.serverHeader].
  String? _serverHeader = ServerDefaults.serverHeader;

  /// Per-route metrics on/off. Set from [ServerConfig.collectMetrics].
  bool _collectMetrics = ServerDefaults.collectMetrics;
  final _pending = <int, _Pending>{};

  /// Per-route metrics, keyed by pattern (`*unmatched*` for not-found).
  final _metrics = <String, MetricsAccumulator>{};
  final _clock = Stopwatch()..start();
  int _answered = 0;
  int _errors = 0;

  /// Answers per status class, index 1..5 (`1xx`..`5xx`); index 0 unused.
  final _statusClasses = List<int>.filled(6, 0);

  /// A snapshot of the counters and latency quantiles so far.
  ServerMetrics get metrics => ServerMetrics(
    requests: _answered,
    errors: _errors,
    inFlight: _pending.length,
    byStatusClass: List.unmodifiable(_statusClasses),
    byRoute: {
      for (final entry in _metrics.entries) entry.key: entry.value.snapshot(),
    },
  );

  /// This isolate's metrics as an isolate-portable map (ints, strings, lists),
  /// for `SendPort` transport and [mergeIsolateMetrics]. See
  /// [MetricsAccumulator.toWire].
  Map<String, Object?> metricsWire() => {
    'requests': _answered,
    'errors': _errors,
    'inFlight': _pending.length,
    'status': List<int>.of(_statusClasses),
    'routes': [for (final acc in _metrics.values) acc.toWire()],
  };

  /// Recently answered request ids, insertion-ordered and bounded.
  ///
  /// A duplicate head for an id that already dispatched must never dispatch
  /// again — the engine assigns each id once, so a repeat is a stale resend.
  /// The in-flight [_pending] entry alone cannot guarantee that: stream
  /// delivery can land the duplicate *after* the answer removed the entry
  /// (broadcast delivery runs queued continuations first), so the guard has
  /// to outlive the request. Unbounded growth is not an option (ids are
  /// process-monotonic), hence the same 1024-entry bound as [_boundEarly]:
  /// duplicates arrive back-to-back, never a thousand requests later.
  final _completed = _RecentIds();
  final _early = <int, List<Uint8List>>{};
  final _earlyErrors = <int, String>{};
  final _earlyComplete = <int>{};

  /// Cumulative ack count per request. Every copied chunk (data or error) is
  /// acked the moment it is copied — including chunks that arrive before
  /// their head — so native memory is freed promptly and exactly once.
  final _acked = <int, int>{};

  /// Handler table, two levels: method token → pattern → route entry. A flat
  /// `'$token $pattern'` key costs a string allocation on every request;
  /// this lookup allocates nothing.
  final _routes = <String, Map<String, _RouteEntry>>{};
  final _middlewares = <Middleware>[];

  /// The composed middleware chain (identity while no middleware is
  /// registered). Rebuilt on every `use()`; every route entry's [piped]
  /// handler is refreshed in the same step.
  HandlerComposer _compose = _identity;
  final _events = StreamController<ServerEvent>.broadcast();

  /// Live outbound stream subscriptions by request id. Cancelled on [close]
  /// so a shutdown server stops forwarding into a dead engine.
  final _outbound = <int, StreamSubscription<Uint8List>>{};

  /// WebSocket routes by pattern. Disjoint from [_routes] for GET: the
  /// engine holds a single entry per (method, pattern), so registering one
  /// side evicts the other here too (see [addRoute]/[addWsRoute]).
  final _wsHandlers =
      <
        String,
        ({WsHandler handler, List<String> protocols, HandlerComposer gate})
      >{};

  /// Live WebSocket sessions by connection id.
  final _wsSessions = <int, _WsSessionImpl>{};

  /// Recently opened WebSocket connection ids (the last 1024): tells a stale
  /// post-close frame from one that beat its open. Ids only grow, so FIFO
  /// eviction keeps the recent ones; an evicted id's late frame is parked in
  /// [_wsEarly] (bounded) and dropped with it.
  final _wsOpened = _RecentIds();

  /// Cumulative ack count per WebSocket connection id. The engine's `ackBody`
  /// second argument is an absolute cumulative sequence (it frees every tracked
  /// payload with seq < ackedUpTo), so a long-lived socket must ack a
  /// monotonically rising count — a constant 1 frees only the first frame and
  /// leaks every inbound buffer thereafter until the connection closes. Mirrors
  /// the HTTP [_acked] counter; dropped when the session closes.
  final _wsAcked = <int, int>{};

  /// Frames that reached [_onWsMessage] before their session opened. The open
  /// event ([_dispatchWs]) and message events ([_onWsMessage]) ride separate
  /// bridge streams with no cross-ordering — the same property that lets HTTP
  /// body chunks precede their head (see [_early]) — so a client's first frame
  /// can beat its open. Parked here (already copied and acked) and replayed on
  /// open; a frame for an id in [_wsOpened] is instead a post-close stale and
  /// is dropped. Bounded like [_boundEarly].
  final _wsEarly = <int, List<({int kind, int aux, Uint8List bytes})>>{};

  /// The 404 answer before any override: an empty 404.
  static ResponseContext _defaultNotFound(RequestContext _) =>
      const ResponseContext(status: 404);

  /// Whether the default 500 names the thrown error (see
  /// [ServerConfig.exposeErrorDetails]). Off: a fixed generic body, and the
  /// error goes to [events] as [ServerEventKind.handlerError] instead.
  bool _exposeErrorDetails = ServerDefaults.exposeErrorDetails;

  /// The 500 answer before any override.
  ResponseContext _defaultError(Object error, RequestContext _) =>
      _exposeErrorDetails
      ? ResponseContext.text('handler error: $error', status: 500)
      : _genericError;

  static final _genericError = ResponseContext.text(
    'internal server error',
    status: 500,
  );

  /// Answers unmatched requests. Defaults to an empty 404.
  NotFoundHandler _notFoundHandler = _defaultNotFound;

  /// Answers requests whose handler threw. Defaults to a 500 text body.
  late ErrorHandler _errorHandler = _defaultError;

  /// Every (method-token, pattern) pair currently registered in the engine —
  /// handler, WebSocket AND static routes alike, since the engine holds one
  /// entry per (method, pattern) regardless of kind. The single source of
  /// truth for [clearAll]; static routes have no other Dart-side record.
  final _registered = <String, Set<String>>{};

  /// Overrides the 404 answer. A throwing handler falls back to empty 404.
  ///
  /// Ensures the engine subscription: configuring a fallback without any
  /// route registered must still dispatch (broadcast streams drop events
  /// with no listener, so a head emitted before the first `addRoute`/`start`
  /// would otherwise vanish).
  set notFoundHandler(NotFoundHandler handler) {
    _ensureListening();
    _notFoundHandler = handler;
  }

  /// Overrides the 500 answer. A throwing handler falls back to the default.
  ///
  /// Ensures the engine subscription, same as [notFoundHandler].
  set errorHandler(ErrorHandler handler) {
    _ensureListening();
    _errorHandler = handler;
  }

  StreamSubscription<RawIncomingRequest>? _heads;
  StreamSubscription<RawBodyChunk>? _chunks;
  StreamSubscription<RawServerEvent>? _serverEvents;
  StreamSubscription<RawWsMessage>? _wsMessages;
  bool _listening = false;
  bool _closed = false;

  /// The re-broadcast engine events (lifecycle, timeouts, client errors).
  Stream<ServerEvent> get events => _events.stream;

  /// Emits a server-level [ServerEventKind.notice] (helper supervision,
  /// operator-facing conditions the engine does not see).
  void emitNotice(String message) {
    if (_closed) return;
    _events.add(
      ServerEvent(kind: ServerEventKind.notice, requestId: 0, message: message),
    );
  }

  /// This runner's emitter identity in the engine (see
  /// `NitroServerNative.emitterId`); 0 on a fake.
  int get emitterId {
    try {
      return _native.emitterId();
    } catch (_) {
      return 0;
    }
  }

  /// Drops emitter [id] from the engine's rotation (a dead helper isolate).
  bool detachEmitter(int id) {
    try {
      return _native.detachEmitter(id);
    } catch (_) {
      return false;
    }
  }

  /// Live connections the engine holds; 0 before start or on a fake.
  int get liveConnections {
    try {
      return _native.liveConnections();
    } catch (_) {
      return 0;
    }
  }

  /// Test seam: ids with an unfinished request.
  Set<int> get pendingIdsForTesting => {..._pending.keys};

  /// Test seam: ids with a live WebSocket session.
  Set<int> get wsSessionIdsForTesting => {..._wsSessions.keys};

  /// Test seam: every WebSocket connection id ever opened (sessions remove
  /// themselves on close, so liveness alone cannot prove an open happened).
  Set<int> get wsOpenedIdsForTesting => _wsOpened.ids;

  /// Test seam: total frames parked awaiting their session's open.
  int get wsEarlyFrameCountForTesting =>
      _wsEarly.values.fold(0, (sum, list) => sum + list.length);

  /// Test seam: subscribes the engine streams without touching native state,
  /// mirroring what `addRoute`/`start` do in production. Needed by tests that
  /// drive requests against a runner with no routes and no `start()` — the
  /// fake's broadcast streams drop a head emitted before any subscriber, and
  /// in production a request can never arrive before `start()` subscribed.
  void ensureListeningForTesting() => _ensureListening();

  /// Test seam: the in-memory client has no `start()` to read config, so it
  /// sets the `Server-Timing` toggle directly (mirrors
  /// [ServerConfig.responseTiming]).
  set responseTimingForTesting(bool value) => _responseTiming = value;

  /// Test seam for [ServerConfig.exposeErrorDetails] (same reason).
  set exposeErrorDetailsForTesting(bool value) => _exposeErrorDetails = value;

  /// Test seam for [ServerConfig.wsMaxBufferBytes] (same reason).
  set wsMaxBufferBytesForTesting(int value) => _wsMaxBufferBytes = value;

  /// Marks [requestId] answered: drops the in-flight entry, records the
  /// id so a stale duplicate head can never dispatch again, and sends the
  /// deferred cumulative body ack (one FFI crossing instead of one per chunk).
  void _complete(int requestId) {
    // A streaming handler that answered early: nothing more can be read.
    _pending.remove(requestId)?.stream?.close();
    _completed.add(requestId);
    // Flush the deferred body ack: one cumulative ackBody call per request
    // instead of one per 64 KiB body chunk. The native side frees all
    // payloads with seq < ackedUpTo, so a single cumulative ack is safe.
    if (_acked.isEmpty) return; // the usual request carried no body
    final acked = _acked.remove(requestId);
    if (acked != null && acked > 0) {
      _native.ackBody(requestId, acked);
    }
  }

  void _ensureListening() {
    if (_listening) return;
    _listening = true;
    _heads = _native.incomingRequests.listen(_onHead, onError: (_) {});
    _chunks = _native.bodyChunks.listen(_onChunk, onError: (_) {});
    _serverEvents = _native.serverEvents.listen(_onEvent, onError: (_) {});
    _wsMessages = _native.wsMessages.listen(_onWsMessage, onError: (_) {});
  }

  // ── Route table ────────────────────────────────────────────────────────────

  void addRoute(
    HttpMethod method,
    String customToken,
    String pattern,
    Duration? timeout,
    RequestHandler handler, [
    List<Middleware> middleware = const [],
    bool streamBody = false,
    int? maxBodyBytes,
  ]) {
    _ensureListening();
    final (rawMethod, rawCustom) = rawMethodOf(method, customToken);
    final status = _native.registerRoute(
      RawRouteConfig(
        method: rawMethod,
        customMethod: rawCustom,
        pattern: pattern,
        // -1 inherits the server default (see RawRouteConfig).
        timeoutMs: timeout?.inMilliseconds ?? -1,
        streamBody: streamBody,
        maxBodyBytes: maxBodyBytes ?? -1,
      ),
    );
    throwIfFailed(status, operation: 'registerRoute($pattern)');
    // Route-local middleware sits inside the global chain: the entry's
    // `piped` is global(routeLocal(handler)), matching use()'s refresh.
    final routeComposer = _composeAll(middleware);
    final entry = _RouteEntry(
      handler,
      routeComposer,
      _compose(routeComposer(handler)),
      streamBody,
    );
    final token = _tokenOf(method, customToken);
    (_routes[token] ??= {})[pattern] = entry;
    (_registered[token] ??= <String>{}).add(pattern);
    _reloadTouched?.add(_key(token, pattern));
    // Single-entry mirror of the engine table (see addWsRoute).
    if (token == 'GET') _wsHandlers.remove(pattern);
  }

  /// Appends [middleware] to the chain. Order is registration order: the
  /// first `use` is the outermost wrapper. Applies to routes registered
  /// before AND after — the chain is resolved at dispatch, not at
  /// registration. Re-composes every route entry here, once, so dispatch
  /// stays a plain call through [HandlerComposer] output.
  void use(Middleware middleware) {
    _ensureListening();
    _middlewares.add(middleware);
    _recompose();
  }

  /// Rebuilds [_compose] from [_middlewares] and refreshes every route's
  /// piped handler. Registration order is outermost-first: iterating the
  /// reversed list nests each earlier middleware around the later ones.
  void _recompose() {
    _compose = _composeAll(_middlewares);
    for (final byPattern in _routes.values) {
      for (final entry in byPattern.values) {
        entry.piped = _compose(entry.routeComposer(entry.handler));
      }
    }
  }

  void removeRoute(HttpMethod method, String customToken, String pattern) {
    final status = _native.unregisterRoute(
      _tokenOf(method, customToken),
      pattern,
    );
    throwIfFailed(status, operation: 'unregisterRoute($pattern)');
    final token = _tokenOf(method, customToken);
    _routes[token]?.remove(pattern);
    _registered[token]?.remove(pattern);
    // The engine holds one entry per (method, pattern) whatever its kind:
    // removing a GET route removes a WS route on the same pattern too.
    if (method == HttpMethod.get) _wsHandlers.remove(pattern);
  }

  /// A read-only snapshot of every route registered on this runner, classified
  /// by kind. Backs `NitroServer.routes`.
  List<RegisteredRoute> get routes {
    final out = <RegisteredRoute>[];
    for (final entry in _registered.entries) {
      final token = entry.key;
      final (method, custom) = HttpMethod.parse(token);
      for (final pattern in entry.value) {
        final kind = (_routes[token]?.containsKey(pattern) ?? false)
            ? RouteKind.handler
            : (token == 'GET' && _wsHandlers.containsKey(pattern))
            ? RouteKind.webSocket
            : RouteKind.staticResponse;
        out.add(
          RegisteredRoute(
            method: method,
            customMethod: custom,
            pattern: pattern,
            kind: kind,
          ),
        );
      }
    }
    return out;
  }

  /// Keys registered while a [reload] runs, so old routes the fresh setup does
  /// not re-register can be dropped afterwards. Null outside a reload.
  Set<String>? _reloadTouched;

  String _key(String token, String pattern) => '$token $pattern';

  Set<String> _registeredKeys() => {
    for (final e in _registered.entries)
      for (final p in e.value) _key(e.key, p),
  };

  void _unregisterKey(String key) {
    final sp = key.indexOf(' ');
    final token = key.substring(0, sp);
    final pattern = key.substring(sp + 1);
    _native.unregisterRoute(token, pattern);
    _routes[token]?.remove(pattern);
    _registered[token]?.remove(pattern);
    if (token == 'GET') _wsHandlers.remove(pattern);
  }

  /// Rebuilds the routing surface transactionally on the live socket: the
  /// current routes keep serving while [runSetup] registers the new ones
  /// (re-registering a pattern replaces it in place), then routes the fresh
  /// setup did not touch are removed. If [runSetup] throws, the routes it added
  /// are rolled back and the previous middleware and fallbacks restored, so a
  /// bad reload never leaves the server without routes. Backs
  /// [NitroServer.reload].
  Future<void> reload(Future<void> Function() runSetup) async {
    final oldKeys = _registeredKeys();
    final savedMiddleware = List<Middleware>.of(_middlewares);
    final savedNotFound = _notFoundHandler;
    final savedError = _errorHandler;
    // Re-running setup would otherwise append middleware again; clear it so the
    // fresh setup rebuilds from empty (old routes keep their composed handlers
    // until the commit re-composes below).
    _middlewares.clear();
    _notFoundHandler = _defaultNotFound;
    _errorHandler = _defaultError;
    _reloadTouched = <String>{};
    try {
      await runSetup();
    } catch (_) {
      final touched = _reloadTouched ?? const <String>{};
      _reloadTouched = null;
      for (final key in touched) {
        if (!oldKeys.contains(key)) _unregisterKey(key); // undo new additions
      }
      _middlewares
        ..clear()
        ..addAll(savedMiddleware);
      _notFoundHandler = savedNotFound;
      _errorHandler = savedError;
      _recompose();
      rethrow;
    }
    final touched = _reloadTouched ?? const <String>{};
    _reloadTouched = null;
    for (final key in oldKeys) {
      if (!touched.contains(key)) _unregisterKey(key); // drop removed routes
    }
    _recompose();
  }

  /// Registers a static route: the engine answers [status]/[headers]/[body]
  /// entirely on its own thread and never emits a head to this isolate, so no
  /// Dart handler is stored. Evicts any handler or WS route at the same
  /// pattern, mirroring the engine's single entry per (method, pattern).
  void addStaticRoute(
    HttpMethod method,
    String customToken,
    String pattern,
    int status,
    Map<String, String> headers,
    List<int> body,
  ) {
    _ensureListening();
    final token = _tokenOf(method, customToken);
    final result = _native.registerStaticRoute(token, pattern, status, [
      for (final e in headers.entries) RawHeader(name: e.key, value: e.value),
    ], body is Uint8List ? body : Uint8List.fromList(body));
    throwIfFailed(result, operation: 'registerStaticRoute($pattern)');
    _routes[token]?.remove(pattern);
    (_registered[token] ??= <String>{}).add(pattern);
    _reloadTouched?.add(_key(token, pattern));
    if (method == HttpMethod.get) _wsHandlers.remove(pattern);
  }

  /// Registers a WebSocket route: matching handshakes upgrade in-engine and
  /// [handler] receives the live session. Evicts a GET HTTP route on the
  /// same pattern (and vice versa in [addRoute]) — the engine holds a
  /// single entry per (method, pattern).
  void addWsRoute(
    String pattern,
    WsHandler handler, [
    List<String> protocols = const [],
    List<Middleware> middleware = const [],
  ]) {
    _ensureListening();
    final status = _native.registerRoute(
      RawRouteConfig(
        pattern: pattern,
        isWebSocket: true,
        wsProtocols: protocols.join(','),
      ),
    );
    throwIfFailed(status, operation: 'registerRoute($pattern)');
    _routes['GET']?.remove(pattern);
    (_registered['GET'] ??= <String>{}).add(pattern);
    _reloadTouched?.add(_key('GET', pattern));
    _wsHandlers[pattern] = (
      handler: handler,
      protocols: protocols,
      gate: _composeAll(middleware),
    );
  }

  // ── Lifecycle ──────────────────────────────────────────────────────────────

  /// Whether the engine negotiates permessage-deflate (mirrors the config
  /// the engine was started with; helpers inherit it via [prepareHelper]).
  bool _wsCompression = ServerDefaults.wsCompression;

  /// Cap on one inflated WebSocket message (mirrors
  /// [ServerConfig.wsMaxBufferBytes], which the engine applies to the wire
  /// frame; this applies it to what the frame expands to).
  int _wsMaxBufferBytes = ServerDefaults.wsMaxBufferBytes;

  int start(ServerConfig config) {
    _ensureListening();
    _fast ??= _bindFast();
    _wsCompression = config.wsCompression;
    _responseTiming = config.responseTiming;
    _serverHeader = config.serverHeader;
    _collectMetrics = config.collectMetrics;
    _exposeErrorDetails = config.exposeErrorDetails;
    _wsMaxBufferBytes = config.wsMaxBufferBytes;
    _native.configureServer(
      RawServerConfig(
        host: config.host,
        port: config.port,
        backlog: config.backlog,
        maxBodyBytes: config.maxBodyBytes,
        defaultTimeoutMs: config.defaultTimeout.inMilliseconds,
        keepAliveTimeoutMs: config.keepAliveTimeout.inMilliseconds,
        maxRequestsPerConn: config.maxRequestsPerConnection,
        workerThreads: config.workerThreads,
        maxConnections: config.maxConnections,
        maxConnectionsPerIp: config.maxConnectionsPerIp,
        headerTimeoutMs: config.headerTimeout.inMilliseconds,
        writeTimeoutMs: config.writeTimeout.inMilliseconds,
        wsMaxBufferBytes: config.wsMaxBufferBytes,
        streamMaxBufferBytes: config.streamMaxBufferBytes,
        streamIdleTimeoutMs: config.streamIdleTimeout.inMilliseconds,
        maxBufferedBodyBytes: config.maxBufferedBodyBytes,
        wsCompression: config.wsCompression,
        bodyTimeoutMs: config.bodyTimeout.inMilliseconds,
        wsIdleTimeoutMs: config.wsIdleTimeout.inMilliseconds,
        maxConnectionAgeMs: config.maxConnectionAge.inMilliseconds,
        maxInFlightRequests: config.maxInFlightRequests,
        proxyProtocol: config.proxyProtocol,
        keepAliveHeader: config.keepAliveHeader,
        // auto: the isolates run the loops once there is more than one of
        // them (measured faster); a single isolate keeps the engine's threads.
        isolateIo:
            config.io == ServerIo.isolates ||
            (config.io == ServerIo.auto && config.isolates > 1),
        // HTTP/1.1 is always served; the engine's h2 path turns on for http2
        // and above (h3 is not implemented yet, so it caps at h2).
        http2: config.protocol != HttpProtocol.http1,
        tls: RawTlsConfig(
          certPem: config.tls.certPem,
          keyPem: config.tls.keyPem,
          certFile: config.tls.certFile,
          keyFile: config.tls.keyFile,
          minVersion: config.tls.minVersion == TlsVersion.v13 ? 13 : 12,
          ciphers: config.tls.ciphers,
          cipherSuites: config.tls.cipherSuites,
          clientCaPem: config.tls.clientCaPem,
          clientCaFile: config.tls.clientCaFile,
        ),
      ),
    );
    _claimLoop();
    final status = _native.start();
    try {
      return throwIfFailed(status, operation: 'start');
    } catch (_) {
      _wakePort?.close(); // nothing will ever post to it
      _wakePort = null;
      rethrow;
    }
  }

  void stop() {
    _native.stop();
  }

  /// Hot-swaps the TLS cert/key on the live engine. Returns true on success.
  bool reloadTls(TlsConfig tls) => _native.reloadTls(
    RawTlsConfig(
      certPem: tls.certPem,
      keyPem: tls.keyPem,
      certFile: tls.certFile,
      keyFile: tls.keyFile,
    ),
  );

  /// Graceful shutdown: stops accepting, marks every further answer
  /// `Connection: close`, and waits until no request is in flight or
  /// [deadline] passes. The caller then closes.
  Future<void> drain(Duration deadline) async {
    if (_closed) return;
    // Isolate-driven I/O: take in what already reached this isolate's loop,
    // so the drain refuses only connections that arrive from now on.
    _poll();
    try {
      _native.beginDrain();
    } catch (_) {
      return; // Never started: nothing to drain.
    }
    // The engine closes idle connections itself once draining, so the live
    // count converges on the requests still being answered.
    final end = DateTime.now().add(deadline);
    while ((_native.inFlightRequests() > 0 || _native.liveConnections() > 0) &&
        DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Readies a runner that will not call [start] — a helper isolate behind
  /// a server another isolate started: subscribe the streams and bind the
  /// fast path, so the first dealt request finds everything in place.
  void prepareHelper({
    bool wsCompression = ServerDefaults.wsCompression,
    bool responseTiming = ServerDefaults.responseTiming,
    String? serverHeader = ServerDefaults.serverHeader,
    bool collectMetrics = ServerDefaults.collectMetrics,
    bool exposeErrorDetails = ServerDefaults.exposeErrorDetails,
    int wsMaxBufferBytes = ServerDefaults.wsMaxBufferBytes,
  }) {
    _ensureListening();
    _fast ??= _bindFast();
    _wsCompression = wsCompression;
    _responseTiming = responseTiming;
    _serverHeader = serverHeader;
    _collectMetrics = collectMetrics;
    _exposeErrorDetails = exposeErrorDetails;
    _wsMaxBufferBytes = wsMaxBufferBytes;
    _claimLoop();
  }

  // ── Isolate-driven I/O ─────────────────────────────────────────────────────

  /// The engine posts here when this isolate's loop has work while idle.
  RawReceivePort? _wakePort;

  /// A [_poll] is already queued on the event loop (a message to
  /// [_wakePort] from this isolate).
  bool _pollQueued = false;

  /// Asks the engine for a socket loop to run on this isolate. When it gives
  /// one (isolate-driven I/O), requests are read, handled and answered on this
  /// thread: [_pump] runs the loop, the heads it emits arrive on the usual
  /// streams, and answers are written by the answering call itself.
  void _claimLoop() {
    if (_wakePort != null) return;
    final port = RawReceivePort();
    int loop;
    try {
      loop = _native.claimLoop(port.sendPort.nativePort);
    } catch (_) {
      loop = -1; // a fake, or an engine that runs its own loop threads
    }
    if (loop == -1) {
      port.close();
      return;
    }
    // A raw port's handler runs in the root zone. Handlers belong in the zone
    // the server was started in, like the stream callbacks of the other mode.
    // The engine posts 1; this isolate posts null to queue its next poll
    // behind its other events. (A zero-duration `Timer` would do, but every
    // timer event makes the VM re-arm its timer thread: a write and a wake.)
    final zone = Zone.current;
    port.handler = (Object? message) {
      if (message == null) {
        _pollQueued = false;
      } else if (_pollQueued) {
        return; // the queued poll covers this wake
      }
      zone.runGuarded(_poll);
    };
    _wakePort = port;
    // -2: the engine has not started. It deals this isolate a loop at start
    // and posts to the port, which begins the pumping.
    if (loop >= 0) _poll();
  }

  /// Runs this isolate's loop once and handles what it read. While it finds
  /// work it queues itself again; when it finds none the engine watches the
  /// loop and posts to [_wakePort].
  void _poll() {
    final port = _wakePort;
    // Not from inside a batch (a handler that drains, say): the next poll
    // would refill the buffer the batch is being read from.
    if (_closed || port == null || _batchUs >= 0) return;
    final ran = _native.pollLoop();
    if (ran > 0) {
      final length = _native.batchLength();
      if (length > 0) {
        // Read in place: every string and body chunk is copied out as its
        // record is handled, and the engine refills the buffer only on the
        // next poll.
        _onBatch(_native.batchData().pointer.asTypedList(length));
      }
      if (!_pollQueued) {
        _pollQueued = true;
        port.sendPort.send(null);
      }
    } else if (ran < 0) {
      port.close();
      _wakePort = null;
    }
  }

  static final Uint8List _noBytes = Uint8List(0);

  /// The clock when the batch being handled was read (one reading for all of
  /// its requests), or -1 outside a batch.
  int _batchUs = -1;

  /// Handles the records one poll produced, in the order the engine read
  /// them: request heads and body chunks (layout: `LoopSink`, UvReactor.cpp).
  void _onBatch(Uint8List bytes) {
    _batchUs = _clock.elapsedMicroseconds;
    try {
      _readBatch(bytes);
    } finally {
      _batchUs = -1;
    }
  }

  void _readBatch(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    var at = 0;
    String text() {
      final length = data.getUint32(at, Endian.little);
      at += 4;
      if (length == 0) return '';
      final value = _text(bytes, data, at, at + length);
      at += length;
      return value;
    }

    while (at < bytes.length) {
      final kind = bytes[at];
      final requestId = data.getInt64(at + 4, Endian.little);
      switch (kind) {
        case 1:
          final method = RawServerMethod.values[bytes[at + 1]];
          final flags = bytes[at + 2];
          final contentLength = data.getInt64(at + 12, Endian.little);
          at += 20;
          final customMethod = text();
          final path = text();
          final query = text();
          final packedHeaders = text();
          final routePattern = text();
          final clientIp = text();
          final count = data.getUint32(at, Endian.little);
          at += 4;
          _onHead(
            RawIncomingRequest(
              requestId: requestId,
              method: method,
              customMethod: customMethod,
              path: path,
              query: query,
              packedHeaders: packedHeaders,
              contentLength: contentLength,
              hasBody: flags & 1 != 0,
              bodyComplete: flags & 2 != 0,
              routePattern: routePattern,
              params: count == 0
                  ? const []
                  : [
                      for (var i = 0; i < count; i++)
                        RawRouteParam(name: text(), value: text()),
                    ],
              clientIp: clientIp,
            ),
            once: true,
          );
        case 2:
          final end = at + 16 + data.getUint32(at + 12, Endian.little);
          _onChunk(
            RawBodyChunk(
              bytes: Uint8List.sublistView(bytes, at + 16, end),
              requestId: requestId,
              kind: RawBodyKind.data.index,
              aux: 0,
            ),
          );
          at = end;
        case 3:
          _onChunk(
            RawBodyChunk(
              bytes: _noBytes,
              requestId: requestId,
              kind: RawBodyKind.end.index,
              aux: 0,
            ),
          );
          at += 12;
        default: // 4: a body error
          final end = at + 20 + data.getUint32(at + 16, Endian.little);
          _onChunk(
            RawBodyChunk(
              bytes: Uint8List.sublistView(bytes, at + 20, end),
              requestId: requestId,
              kind: RawBodyKind.error.index,
              aux: data.getUint32(at + 12, Endian.little),
            ),
          );
          at = end;
      }
    }
  }

  /// [bytes] from [start] to [end] as text: ASCII directly (checked eight
  /// bytes at a time through [data], the same bytes), anything else through
  /// the UTF-8 decoder.
  static String _text(Uint8List bytes, ByteData data, int start, int end) {
    var i = start;
    var high = 0;
    for (; i + 8 <= end; i += 8) {
      high |= data.getUint64(i, Endian.host);
    }
    for (; i < end; i++) {
      high |= bytes[i];
    }
    if (high & 0x8080808080808080 == 0) {
      return String.fromCharCodes(bytes, start, end);
    }
    return utf8.decode(
      Uint8List.sublistView(bytes, start, end),
      allowMalformed: true,
    );
  }

  /// The fast path needs a real engine instance behind [_native]; a fake
  /// (tests) has none, and the generated bindings serve instead.
  FastCalls? _bindFast() {
    try {
      return FastCalls.bind(_native);
    } catch (_) {
      return null;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      _native.stop();
    } catch (_) {
      // Stopping a never-started server is a no-op, not an error.
    }
    for (final sub in _outbound.values) {
      await sub.cancel();
    }
    _outbound.clear();
    for (final session in _wsSessions.values) {
      session._shutdown();
    }
    _wsSessions.clear();
    _wsEarly.clear();
    _wsAcked.clear();
    await _heads?.cancel();
    await _chunks?.cancel();
    await _serverEvents?.cancel();
    await _wsMessages?.cancel();
    _listening = false;
    _wakePort?.close();
    _wakePort = null;
    _fast?.dispose();
    _fast = null;
    await _events.close();
  }

  // ── Dispatch ───────────────────────────────────────────────────────────────

  /// Copies a chunk payload out of native memory. The ack is deferred until
  /// [_complete] to batch all body chunks into a single FFI crossing instead
  /// of one ackBody call per chunk.
  Uint8List _copyChunk(int requestId, Uint8List view) {
    final copy = Uint8List.fromList(view);
    _acked[requestId] = (_acked[requestId] ?? 0) + 1;
    return copy;
  }

  /// [once]: the head came out of this isolate's own loop, which hands each
  /// request over exactly once, so it cannot be a resend.
  void _onHead(RawIncomingRequest head, {bool once = false}) {
    if (_closed) return;
    final requestId = head.requestId;
    // The engine emits one head per request (a small body's chunk precedes
    // its complete head; a large body's head precedes its chunks and end
    // marker). A second head for a live or finished id is a stale resend:
    // ignore it.
    if (!once &&
        (_completed.contains(requestId) || _pending.containsKey(requestId))) {
      return;
    }
    final pending = _pending[requestId] = _Pending(head);
    // The early tables hold something only when a chunk beat its head.
    final early = _early.isEmpty ? null : _early.remove(requestId);
    if (early != null) {
      for (final bytes in early) {
        pending.body.add(bytes);
      }
    }
    final earlyError = _earlyErrors.isEmpty
        ? null
        : _earlyErrors.remove(requestId);
    if (earlyError != null) pending.error = earlyError;
    if (!head.hasBody ||
        head.bodyComplete ||
        (_earlyComplete.isNotEmpty && _earlyComplete.remove(requestId))) {
      pending.complete = true;
      _dispatch(pending);
    } else if (_entryFor(head)?.streamBody ?? false) {
      // Head first, body later: the handler runs now and reads the body
      // from a stream. Bytes that beat the head go out first.
      final controller = StreamController<Uint8List>();
      pending.stream = controller;
      if (pending.body.isNotEmpty) controller.add(pending.body.takeBytes());
      _ackNow(requestId);
      _dispatch(pending);
    }
  }

  /// The registered entry a head resolves to: the method-specific
  /// registration, else the GET registration for a HEAD (the engine strips
  /// the body), else the `*` fallback, else null.
  _RouteEntry? _entryFor(RawIncomingRequest head) {
    final (method, custom) = httpMethodOf(head.method, head.customMethod);
    final pattern = head.routePattern;
    final byMethod = _routes[_tokenOf(method, custom)]?[pattern];
    if (byMethod != null) return byMethod;
    if (method == HttpMethod.head) {
      final get = _routes['GET']?[pattern];
      if (get != null) return get;
    }
    return _routes['*']?[pattern];
  }

  /// Streaming bodies release native memory chunk by chunk: a long upload
  /// must not hold every payload until the handler finishes.
  void _ackNow(int requestId) {
    final acked = _acked[requestId];
    if (acked != null && acked > 0) _native.ackBody(requestId, acked);
  }

  void _onChunk(RawBodyChunk chunk) {
    if (_closed) return;
    final kind = RawBodyKind.values[chunk.kind];
    switch (kind) {
      case RawBodyKind.data:
        // Already completed? Drop and ack immediately — the payload is
        // a stale straggler that will never be dispatched.
        if (_completed.contains(chunk.requestId)) {
          _native.ackBody(chunk.requestId, 1);
          return;
        }
        // Copy out of native memory. Ack is deferred to [_complete] to
        // batch all body chunks into one FFI crossing.
        final copy = _copyChunk(chunk.requestId, chunk.bytes);
        final pending = _pending[chunk.requestId];
        if (pending == null) {
          (_early[chunk.requestId] ??= []).add(copy);
          _boundEarly();
        } else if (pending.stream case final stream?) {
          stream.add(copy);
          _ackNow(chunk.requestId);
        } else if (!pending.complete) {
          pending.body.add(copy);
        }
      case RawBodyKind.error:
        final message = String.fromCharCodes(chunk.bytes);
        _copyChunk(chunk.requestId, chunk.bytes);
        final pending = _pending[chunk.requestId];
        if (pending == null) {
          _earlyErrors[chunk.requestId] = message;
          _boundEarly();
        } else if (pending.stream case final stream?) {
          // The engine already answered (413/400): the handler's stream
          // fails and its answer, if any, is a no-op.
          stream.addError(StateError(message));
          _ackNow(chunk.requestId);
        } else if (!pending.complete) {
          pending.error = message;
        }
      case RawBodyKind.end:
        // Large bodies (above the engine's inline threshold) and chunked
        // uploads end with this marker; small bodies complete via their
        // head instead (see _onHead).
        final pending = _pending[chunk.requestId];
        if (pending == null) {
          _earlyComplete.add(chunk.requestId);
          _boundEarly();
        } else if (pending.stream case final stream?) {
          pending.complete = true;
          stream.close();
        } else if (!pending.complete) {
          pending.complete = true;
          _dispatch(pending);
        }
    }
  }

  /// Orphan chunks belong to requests answered directly by the engine (413,
  /// truncated body) that never produce a head. Without a bound they would
  /// accumulate once per rejected upload; 1024 parked requests is already
  /// deeper than any real backlog.
  void _boundEarly() {
    while (_early.length + _earlyErrors.length + _earlyComplete.length > 1024) {
      if (_early.isNotEmpty) {
        _early.remove(_early.keys.first);
      } else if (_earlyErrors.isNotEmpty) {
        _earlyErrors.remove(_earlyErrors.keys.first);
      } else {
        _earlyComplete.remove(_earlyComplete.first);
      }
    }
  }

  void _onEvent(RawServerEvent event) {
    if (_closed) return;
    final kind = ServerEventKind.values[event.kind];
    // Name the request in a timeout before it is released below: the engine
    // only knows "handler timed out", which says nothing about which route.
    var message = event.message;
    final timedOut = kind == ServerEventKind.handlerTimeout
        ? _pending[event.requestId]
        : null;
    if (timedOut != null) {
      final head = timedOut.head;
      final verb = head.customMethod.isNotEmpty
          ? head.customMethod
          : head.method.name.toUpperCase();
      final ms = timedOut.dispatched
          ? (_clock.elapsedMicroseconds - timedOut.startedUs) ~/ 1000
          : null;
      message =
          '$message: $verb ${head.path}'
          '${ms == null ? '' : ' after $ms ms'}';
    }
    if (kind == ServerEventKind.clientDisconnect ||
        kind == ServerEventKind.handlerTimeout) {
      // The client went away mid-request, or the engine answered 408 for a
      // handler that missed its deadline: either way nothing this side sends
      // can land. Cancel the handler's outbound stream subscription so an
      // indefinite source (e.g. an SSE `Stream.periodic`) stops producing,
      // and release the request so `inFlight` and readiness stay honest even
      // when the handler never returns.
      _outbound.remove(event.requestId)?.cancel();
      _complete(event.requestId);
    }
    _events.add(
      ServerEvent(kind: kind, requestId: event.requestId, message: message),
    );
  }

  void _dispatch(_Pending pending) {
    if (pending.dispatched) return;
    pending.dispatched = true;
    pending.startedUs = _batchUs >= 0 ? _batchUs : _clock.elapsedMicroseconds;
    final head = pending.head;
    if (pending.error != null) {
      // The engine already answered directly (413, truncated body) and
      // reaped the request. Running the handler would answer into the void —
      // `respond` would no-op — so drop it here instead.
      _complete(head.requestId);
      return;
    }
    final (method, custom) = httpMethodOf(head.method, head.customMethod);
    // Method-specific registrations win, HEAD falls back to GET, and
    // `HttpMethod.all` (`*`) is the last resort — mirroring the native
    // router's precedence. Two-level lookup: no key string is built.
    final entry = _entryFor(head);
    // Resolve the metrics bucket here, where the match is already known, so
    // the answer path (`_record`) does not repeat the route lookup.
    pending.metricsPattern =
        head.routePattern.isEmpty ||
            (entry == null && !_wsHandlers.containsKey(head.routePattern))
        ? '*unmatched*'
        : head.routePattern;
    // The context is built before the branch: both the handler and the
    // not-found fallback receive it.
    final context = RequestContext.packed(
      method: method,
      customMethod: custom,
      path: head.path,
      query: head.query,
      packedHeaders: head.packedHeaders,
      // Paramless routes (the common GET hot path) share one empty map.
      params: head.params.isEmpty
          ? const {}
          : {for (final p in head.params) p.name: p.value},
      routePattern: head.routePattern,
      // GET-style heads carry no body: share one empty buffer instead of
      // allocating per request.
      body: pending.body.isEmpty ? _emptyBody : pending.body.toBytes(),
      bodyStream: pending.stream?.stream,
      clientIp: head.clientIp,
    );
    if (entry == null) {
      final ws = _wsHandlers[head.routePattern];
      if (ws != null) {
        _dispatchWs(head.requestId, context, ws.handler, ws.protocols, ws.gate);
        return;
      }
      _guardedNotFound(context).then((response) {
        _deliver(head.requestId, response);
      });
      return;
    }
    // The middleware chain was composed into `piped` at registration (or at
    // the last `use()`): dispatch is a single call through it — no fold, no
    // per-request closure allocation.
    final piped = entry.piped;
    // A handler that returns its response directly is answered inline: no
    // Future, no microtask, no event-loop turn. Async handlers continue in
    // `then`; a throw either way lands on the (guarded) error page.
    final FutureOr<ResponseContext> result;
    try {
      result = piped(context);
    } catch (error, stack) {
      _guardedError(head.requestId, error, stack, context).then((response) {
        _deliver(head.requestId, response);
      });
      return;
    }
    if (result is ResponseContext) {
      _deliver(head.requestId, result);
      return;
    }
    result.then(
      (response) {
        _deliver(head.requestId, response);
      },
      onError: (Object error, StackTrace stack) {
        _guardedError(head.requestId, error, stack, context).then((response) {
          _deliver(head.requestId, response);
        });
      },
    );
  }

  /// Delivers one handler answer: one-shot bodies go out with exactly-once
  /// `respond`; stream bodies open a chunked stream instead. Fallbacks share
  /// this path, so a custom error page may stream too.
  void _deliver(int requestId, ResponseContext response) {
    // A request the engine already retired (408 on a missed deadline, peer
    // gone) has no connection to answer on: drop the late answer here rather
    // than hand it to the engine, which would discard it anyway.
    if (_completed.contains(requestId) && !_pending.containsKey(requestId)) {
      response.bodyWriterOrNull?.release();
      return;
    }
    // Normalize response header names to lowercase (HTTP/1.1 is case-
    // insensitive; HTTP/2 REQUIRES lowercase — nghttp2 RSTs a mixed-case name,
    // and a mixed-case duplicate would otherwise survive on the wire), drop
    // the hop-by-hop / framing fields the engine owns, and stamp the default
    // server identity (a handler/middleware `x-server` wins). A name that is
    // not a token or a value carrying CR / LF / NUL could split the response
    // (a reflected request header is the classic route): that answer is
    // replaced by a 500 and reported, never sent. One place covers the
    // one-shot, stream and file answer paths. copyWith keeps the body.
    final serverHeader = _serverHeader;
    final source = response.headers;
    // Most answers of a server carry the very same header strings (one
    // handler, one content type): that set was normalized and checked on the
    // previous answer, and identical strings need no second look.
    var headers = _checkedFor(source, serverHeader);
    if (headers == null) {
      final built = <String, String>{'x-server': ?serverHeader};
      var accepted = true;
      for (final e in source.entries) {
        final name = e.key.toLowerCase();
        if (_engineOwnedHeaders.contains(name) || name.startsWith('proxy-')) {
          continue;
        }
        if (!_isToken(name) || !_isSafeHeaderValue(e.value)) {
          _events.add(
            ServerEvent(
              kind: ServerEventKind.handlerError,
              requestId: requestId,
              message:
                  'response header rejected: "${e.key}" (invalid name or '
                  'control byte in value)',
            ),
          );
          response = _genericError;
          built.clear();
          if (serverHeader != null) built['x-server'] = serverHeader;
          accepted = false;
          break;
        }
        built[name] = e.value;
      }
      headers = accepted
          ? _rememberChecked(source, serverHeader, built)
          : built;
    }
    // Cookies ride a separate field and build their own header lines, so
    // they get the same gate: a CR/LF, `;` or control byte in a value would
    // split the response or inject attributes.
    for (final cookie in response.cookies) {
      final problem = cookie.validationError;
      if (problem == null) continue;
      _events.add(
        ServerEvent(
          kind: ServerEventKind.handlerError,
          requestId: requestId,
          message: 'set-cookie rejected: $problem',
        ),
      );
      response = _genericError;
      headers = <String, String>{'x-server': ?serverHeader};
      break;
    }
    response = response.copyWith(headers: headers);
    if (_collectMetrics) _record(requestId, response.status);
    // Dispatch-to-answer time, emitted as `Server-Timing`. Computed once here
    // (the pending entry is still live) and reused by whichever answer path
    // runs. -1 when timing is off or the request is already gone.
    final pending = _responseTiming ? _pending[requestId] : null;
    final timingUs = pending != null
        ? _clock.elapsedMicroseconds - pending.startedUs
        : -1;
    if (response.bodyStream != null) {
      _answerStream(requestId, response, timingUs);
    } else if (response.filePath case final path?) {
      _answerFile(requestId, response, path, timingUs);
      _complete(requestId);
    } else {
      _answer(requestId, response, timingUs);
      _complete(requestId);
    }
  }

  /// RFC 9110 §7.6.1 hop-by-hop and framing fields: the engine's to set.
  /// [_deliver]'s last accepted header set: the strings it was given (key,
  /// value, key, value…), the server header at the time, and the checked map
  /// made from them.
  final List<String> _checkedIn = [];
  String? _checkedServer;
  Map<String, String>? _checkedOut;

  /// The checked map for [source] when it holds exactly the strings of the
  /// last accepted set (compared by identity: strings are immutable).
  Map<String, String>? _checkedFor(
    Map<String, String> source,
    String? serverHeader,
  ) {
    final out = _checkedOut;
    if (out == null ||
        !identical(serverHeader, _checkedServer) ||
        _checkedIn.length != 2 * source.length) {
      return null;
    }
    var i = 0;
    for (final e in source.entries) {
      if (!identical(e.key, _checkedIn[i]) ||
          !identical(e.value, _checkedIn[i + 1])) {
        return null;
      }
      i += 2;
    }
    return out;
  }

  Map<String, String> _rememberChecked(
    Map<String, String> source,
    String? serverHeader,
    Map<String, String> checked,
  ) {
    _checkedIn.clear();
    for (final e in source.entries) {
      _checkedIn
        ..add(e.key)
        ..add(e.value);
    }
    _checkedServer = serverHeader;
    // Handed out again for later answers: nobody may change it.
    return _checkedOut = Map.unmodifiable(checked);
  }

  static const _engineOwnedHeaders = {
    'content-length',
    'connection',
    'transfer-encoding',
    'keep-alive',
    'upgrade',
    'trailer',
    'te',
  };

  /// RFC 9110 §5.6.2 token (field-name alphabet).
  static bool _isToken(String name) {
    if (name.isEmpty) return false;
    for (final c in name.codeUnits) {
      final ok =
          (c >= 0x30 && c <= 0x39) ||
          (c >= 0x41 && c <= 0x5a) ||
          (c >= 0x61 && c <= 0x7a) ||
          c == 0x21 ||
          (c >= 0x23 && c <= 0x27) ||
          c == 0x2a ||
          c == 0x2b ||
          c == 0x2d ||
          c == 0x2e ||
          c == 0x5e ||
          c == 0x5f ||
          c == 0x60 ||
          c == 0x7c ||
          c == 0x7e;
      if (!ok) return false;
    }
    return true;
  }

  /// No CR / LF / NUL / other control byte (HTAB excepted) in a field value.
  static bool _isSafeHeaderValue(String value) {
    for (final c in value.codeUnits) {
      if ((c < 0x20 && c != 0x09) || c == 0x7f) return false;
    }
    return true;
  }

  /// Counts one answer against its route (dispatch to answer, in µs).
  void _record(int requestId, int status) {
    final pending = _pending[requestId];
    if (pending == null) return;
    final pattern = pending.metricsPattern ?? '*unmatched*';
    final acc = _metrics[pattern] ??= MetricsAccumulator(pattern);
    acc.record(_clock.elapsedMicroseconds - pending.startedUs, status);
    _answered++;
    if (status >= 500) _errors++;
    final cls = status ~/ 100;
    if (cls >= 1 && cls <= 5) _statusClasses[cls]++;
  }

  /// A file answer: the engine writes the head now and sends the bytes
  /// from a native worker. Rare enough to ride the generated binding.
  void _answerFile(
    int requestId,
    ResponseContext response,
    String path,
    int timingUs,
  ) {
    if (_closed) return;
    try {
      _native.respondFile(
        requestId,
        response.status,
        _rawHeaders(response, timingUs),
        path,
        response.fileOffset,
        response.fileLength,
      );
    } catch (_) {
      // Already answered (timeout won) or the server went away.
    }
  }

  /// Runs the not-found fallback. A throwing fallback degrades to an empty
  /// 404 rather than wedging dispatch.
  Future<ResponseContext> _guardedNotFound(RequestContext context) async {
    try {
      return await _notFoundHandler(context);
    } catch (_) {
      return const ResponseContext(status: 404);
    }
  }

  /// Runs the error fallback after reporting the failure on [events] (the
  /// only place the error text and stack are guaranteed to surface: the
  /// client gets a generic 500 unless `exposeErrorDetails`). A throwing
  /// fallback degrades to the default 500 body.
  Future<ResponseContext> _guardedError(
    int requestId,
    Object error,
    StackTrace stack,
    RequestContext context,
  ) async {
    _events.add(
      ServerEvent(
        kind: ServerEventKind.handlerError,
        requestId: requestId,
        message:
            '${context.method == HttpMethod.custom ? context.customMethod : context.method.token} '
            '${context.path}: $error\n$stack',
      ),
    );
    try {
      return await _errorHandler(error, context);
    } catch (_) {
      return _defaultError(error, context);
    }
  }

  void _answer(int requestId, ResponseContext response, int timingUs) {
    if (_closed) return;
    final writer = response.bodyWriterOrNull;
    try {
      final fast = _fast;
      if (fast != null && writer != null) {
        // Win ③: send the writer's native buffer straight to the engine — no
        // toBytes() copy, no stage copy.
        fast.respondFromWriter(
          requestId,
          response.status,
          response.headers,
          writer,
          _setCookies(response),
          timingUs,
        );
      } else if (fast != null) {
        fast.respond(
          requestId,
          response.status,
          response.headers,
          response.bodyBytes,
          _setCookies(response),
          timingUs,
        );
      } else {
        _native.respond(
          requestId,
          response.status,
          _rawHeaders(response, timingUs),
          response.bodyBytes,
        );
      }
    } catch (_) {
      // The request was already answered (timeout won) or the server went
      // away mid-flight. Exactly-once is the engine's job; Dart never retries.
    } finally {
      // Read synchronously by respond, so return the writer to the per-isolate
      // pool for reuse now (see JsonWriter pooling); the NativeFinalizer is only
      // the never-answered safety net.
      writer?.release();
    }
  }

  /// Headerless answers (the common small-response case) share one canonical
  /// empty list instead of allocating a fresh growable one. Cookies ride as
  /// one `set-cookie` header each.
  static List<RawHeader> _rawHeaders(
    ResponseContext response, [
    int timingUs = -1,
  ]) {
    if (response.headers.isEmpty && response.cookies.isEmpty && timingUs < 0) {
      return const <RawHeader>[];
    }
    return [
      for (final entry in response.headers.entries)
        RawHeader(name: entry.key, value: entry.value),
      for (final cookie in response.cookies)
        RawHeader(name: 'set-cookie', value: cookie.toHeaderValue()),
      if (timingUs >= 0)
        RawHeader(
          name: 'server-timing',
          value: FastCalls.serverTiming(timingUs),
        ),
    ];
  }

  static List<String> _setCookies(ResponseContext response) =>
      response.cookies.isEmpty
      ? const []
      : [for (final c in response.cookies) c.toHeaderValue()];

  /// Opens a chunked stream and forwards the body into it. Completion —
  /// clean end or stream error — sends the terminal chunk and marks the id
  /// answered, so a stale duplicate head can never dispatch again. A stream
  /// error truncates rather than hangs: the client sees a clean terminator
  /// after the bytes so far.
  void _answerStream(int requestId, ResponseContext response, int timingUs) {
    if (_closed) return;
    try {
      final fast = _fast;
      if (fast != null) {
        fast.startStream(
          requestId,
          response.status,
          response.headers,
          _setCookies(response),
          timingUs,
        );
      } else {
        _native.startStream(
          requestId,
          response.status,
          _rawHeaders(response, timingUs),
        );
      }
    } catch (_) {
      // The timeout won before the first byte (or the server went away):
      // drop the stream unopened and mark the id answered.
      return _complete(requestId);
    }
    // A positive [streamBufferSize] coalesces events into fewer bridge
    // crossings — the win that keeps SSE/streaming off the per-event FFI tax
    // (each tiny event otherwise pays a full native call). It flushes on
    // EITHER the size threshold OR the next event-loop turn: a burst (e.g.
    // `Stream.fromIterable`) collapses into one crossing, while a paced
    // real-time feed still flushes promptly on its own turn and never stalls
    // below the threshold. [streamBufferSize] == 0 opts out — strict
    // per-event delivery for feeds that need every event on the wire now.
    final bufferSize = response.streamBufferSize;
    final BytesBuilder? pending = bufferSize > 0
        ? BytesBuilder(copy: false)
        : null;
    Timer? flushTimer;
    void flush() {
      final acc = pending;
      if (acc != null && acc.isNotEmpty && !_closed) {
        final bytes = acc.toBytes();
        acc.clear();
        _sendChunk(requestId, bytes, false);
      }
    }

    void onEvent(Uint8List chunk) {
      if (chunk.isEmpty) return;
      final acc = pending;
      if (acc == null) {
        if (!_closed) _sendChunk(requestId, chunk, false); // bufferSize 0
        return;
      }
      acc.add(chunk);
      if (acc.length >= bufferSize) {
        flushTimer?.cancel();
        flushTimer = null;
        flush();
      } else {
        // Coalesce the rest of this turn's events, then flush next turn.
        flushTimer ??= Timer(Duration.zero, () {
          flushTimer = null;
          flush();
        });
      }
    }

    void onEnd() {
      // Flush the remainder before the terminal chunk: bytes already
      // accepted must reach the client even when the stream errors.
      flushTimer?.cancel();
      flushTimer = null;
      flush();
      _finishStream(requestId);
    }

    late final StreamSubscription<Uint8List> sub;
    sub = response.bodyStream!.listen(
      onEvent,
      onError: (_) => onEnd(),
      onDone: onEnd,
      cancelOnError: true,
    );
    _outbound[requestId] = sub;
  }

  /// One chunk into the engine, fast path first. Failures are the engine's
  /// no-op cases (dead stream, timeout won): never an error for the handler.
  void _sendChunk(int requestId, Uint8List bytes, bool last) {
    try {
      final fast = _fast;
      if (fast != null) {
        fast.sendStreamChunk(requestId, bytes, last);
      } else {
        _native.sendStreamChunk(requestId, bytes, last);
      }
    } catch (_) {}
  }

  void _finishStream(int requestId) {
    final sub = _outbound.remove(requestId);
    if (!_closed) _sendChunk(requestId, _emptyBody, true);
    _complete(requestId);
    sub?.cancel();
  }

  // ── WebSocket sessions ───────────────────────────────────────────────────

  /// Opens the session for an upgraded head and invokes its handler.
  /// Returning (or throwing) closes the session — `await for`-then-return
  /// is the whole read loop. A missing handler (unregister race) refuses
  /// with 1001 instead of leaving a ghost socket.
  void _dispatchWs(
    int connectionId,
    RequestContext handshake,
    WsHandler handler,
    List<String> protocols,
    HandlerComposer gate,
  ) {
    final offered =
        handshake
            .header('sec-websocket-extensions')
            ?.contains('permessage-deflate') ??
        false;
    // The upgrade head rode `_pending` only to carry itself through `_dispatch`
    // to here; the live socket is tracked in `_wsSessions`, never `_pending`.
    // Dropping it now keeps WebSocket ids out of the request-id map for good:
    // the entry does not linger for the connection's lifetime (a per-socket
    // leak), and nothing downstream can mistake this id for an in-flight HTTP
    // request. The engine already draws request and connection ids from one
    // counter so they cannot collide, but a request map that simply never
    // holds a socket needs no such luck.
    _pending.remove(connectionId);
    final session = _WsSessionImpl(
      connectionId,
      handshake,
      _native,
      _wsCompression && offered,
      selectWsProtocol(handshake.header('sec-websocket-protocol'), protocols),
      () {
        _wsSessions.remove(connectionId);
        _wsAcked.remove(connectionId);
      },
    );
    session.maxInbound = _wsMaxBufferBytes;
    _wsSessions[connectionId] = session;
    _wsOpened.add(connectionId);
    if (identical(gate, _identity)) {
      _runWs(connectionId, session, handler);
      return;
    }
    // Route middleware (`ws(middleware:)`) runs against the handshake before
    // the handler, with [_wsAccept] as its terminal. The engine already sent
    // the 101, so a short-circuit cannot become an HTTP status: it closes the
    // socket instead — 4000+status for a 4xx (4401, 4403: the app range RFC
    // 6455 reserves), 1008 (policy violation) for anything else, 1011 if the
    // middleware throws — and the handler never runs.
    Future<ResponseContext>.sync(() => gate(_wsAccept)(handshake)).then(
      (verdict) {
        final s = verdict.status;
        if (s == _wsAccepted) {
          _runWs(connectionId, session, handler);
          return;
        }
        _wsEarly.remove(connectionId);
        session._closeLocal(s >= 400 && s < 500 ? 4000 + s : 1008);
      },
      onError: (_) {
        _wsEarly.remove(connectionId);
        session._closeLocal(1011);
      },
    );
  }

  /// The WS middleware gate's terminal: reaching it means every middleware
  /// called `next`, so the handshake is accepted.
  static const int _wsAccepted = 101;
  static ResponseContext _wsAccept(RequestContext _) =>
      const ResponseContext(status: _wsAccepted);

  /// Replays any frames that beat the open (buffered in the stream controller
  /// until the handler subscribes), in arrival order, then runs [handler]:
  /// returning closes 1000, throwing 1011.
  void _runWs(int connectionId, _WsSessionImpl session, WsHandler handler) {
    final parked = _wsEarly.remove(connectionId);
    if (parked != null) {
      for (final m in parked) {
        if (session._done) break; // a replayed close already finished it
        _deliverWs(session, m.kind, m.aux, m.bytes);
      }
    }
    Future<void>.sync(() => handler(session)).then(
      (_) => session._closeLocal(1000),
      onError: (_) => session._closeLocal(1011),
    );
  }

  void _onWsMessage(RawWsMessage message) {
    if (_closed) return;
    // Copy FIRST then ack immediately: WS payloads have no _complete path
    // so deferred acks would leak native memory.
    final copy = Uint8List.fromList(message.payload);
    final id = message.connectionId;
    // Cumulative ack: the engine frees payloads with seq < ackedUpTo, and it
    // assigns each inbound frame a rising per-connection seq, so the ack count
    // must rise too. A constant 1 freed only the first frame and leaked the
    // rest for the life of the socket.
    final acked = (_wsAcked[id] ?? 0) + 1;
    _wsAcked[id] = acked;
    _native.ackBody(id, acked);
    final session = _wsSessions[id];
    if (session == null) {
      // No session yet. Either the frame beat its open across the bridge —
      // park it for [_dispatchWs] to replay — or the id already opened and
      // closed, which makes this a stale post-close frame we drop.
      if (!_wsOpened.contains(id)) {
        (_wsEarly[id] ??= []).add((
          kind: message.kind,
          aux: message.aux,
          bytes: copy,
        ));
        _boundWsEarly();
      }
      return;
    }
    _deliverWs(session, message.kind, message.aux, copy);
  }

  /// Decodes one WS frame ([copy] already lifted out of native memory) and
  /// hands it to [session]. Shared by the live path ([_onWsMessage]) and the
  /// pre-open replay ([_dispatchWs]).
  void _deliverWs(_WsSessionImpl session, int kind, int aux, Uint8List copy) {
    if (kind == 8) {
      session._remoteClose(aux);
      return;
    }
    // aux == 1: a permessage-deflate payload (no context takeover), one
    // independent raw-deflate stream per message.
    final Uint8List bytes;
    if (aux == 1) {
      try {
        bytes = wsInflate(copy, maxBytes: _wsMaxBufferBytes);
      } on WsInflateLimitExceeded {
        session._closeLocal(1009); // Message too big once inflated.
        return;
      } on Object {
        session._closeLocal(1007); // Undecodable: invalid frame payload.
        return;
      }
    } else {
      bytes = copy;
    }
    if (kind == 1) {
      // The engine validated UTF-8 for plain text; inflated text is checked
      // here.
      try {
        session._add(WsMessage.text(utf8.decode(bytes)));
      } on FormatException {
        session._closeLocal(1007);
      }
    } else {
      session._add(WsMessage.binary(bytes));
    }
  }

  /// Caps total parked pre-open frames, evicting the oldest connection's
  /// frames first — the same 1024 bound as [_boundEarly].
  void _boundWsEarly() {
    var total = 0;
    for (final list in _wsEarly.values) {
      total += list.length;
    }
    while (total > 1024 && _wsEarly.isNotEmpty) {
      total -= _wsEarly.remove(_wsEarly.keys.first)!.length;
    }
  }
}

/// Server-side [WsSession]. All sends are fire-and-forget into id-keyed
/// native calls, so every path is safe after close — the engine no-ops
/// unknown ids and Dart guards re-entrancy with [_done].
class _WsSessionImpl implements WsSession {
  _WsSessionImpl(
    this._id,
    this._handshake,
    this._native,
    this.compressed,
    this.protocol,
    this._onDone,
  );

  final int _id;
  final RequestContext _handshake;
  final NitroServerNative _native;
  final void Function() _onDone;

  final _messages = StreamController<WsMessage>();

  /// Inbound bytes delivered by the engine but not yet consumed by the
  /// handler. A handler slower than its peer would otherwise let this grow
  /// without bound; past [maxInbound] the session closes 1009.
  int _inboundBuffered = 0;

  /// Cap on [_inboundBuffered] (the runner sets `wsMaxBufferBytes`).
  int maxInbound = 1 << 20;
  bool _done = false;
  int? _closeCode;

  @override
  final bool compressed;

  @override
  final String? protocol;

  @override
  int bufferedBytes = 0;

  @override
  RequestContext get handshake => _handshake;

  late final Stream<WsMessage> _consumed = _messages.stream.map((m) {
    _inboundBuffered -= _sizeOf(m);
    return m;
  });

  @override
  Stream<WsMessage> get messages => _consumed;

  static int _sizeOf(WsMessage m) =>
      m is WsBinary ? m.bytes.length : (m as WsText).text.length;

  @override
  int? get closeCode => _closeCode;

  @override
  int sendText(String text) => _send(wsTextBytes(text), false);

  @override
  int sendBytes(Uint8List bytes) => _send(bytes, true);

  int _send(Uint8List payload, bool binary) {
    if (_done) return -1;
    final deflate = compressed && payload.length >= WsSession.compressThreshold;
    try {
      bufferedBytes = _native.wsSend(
        _id,
        deflate ? wsDeflate(payload) : payload,
        binary,
        deflate,
      );
    } catch (_) {
      bufferedBytes = -1;
    }
    return bufferedBytes;
  }

  @override
  Future<void> close([int code = 1000]) async {
    _closeLocal(code);
  }

  void _add(WsMessage message) {
    if (_done) return;
    final size = _sizeOf(message);
    if (_inboundBuffered + size > maxInbound) {
      _closeLocal(
        1009,
      ); // the handler is not keeping up: message too big to hold
      return;
    }
    _inboundBuffered += size;
    _messages.add(message);
  }

  /// The shared close path: mark done, complete the closing handshake natively
  /// (a no-op on the reaped engine side, but it settles observers like the test
  /// client deterministically), and finish without further answers.
  void _finish(int code) {
    if (_done) return;
    _done = true;
    _closeCode = code;
    try {
      _native.wsClose(_id, code);
    } catch (_) {}
    _messages.close();
    _onDone();
  }

  /// Peer-initiated close (a close frame arrived): echoes the code and finishes.
  void _remoteClose(int code) => _finish(code);

  /// Local close (handler return/throw, explicit close): completes the closing
  /// handshake unless already done.
  void _closeLocal(int code) => _finish(code);

  /// Runner shutdown: same as a local close but without touching native
  /// (stop() already landed).
  void _shutdown() {
    if (_done) return;
    _done = true;
    _closeCode ??= 1006;
    _messages.close();
  }
}
