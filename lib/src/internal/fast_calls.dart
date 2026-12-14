/// Hot-path answer calls: `respond`, `startStream`, `sendStreamChunk` as
/// leaf FFI calls over reusable native buffers.
///
/// The generated bindings are correct but general: per call they allocate
/// an `Arena`, grow a `RecordWriter`, encode the header list into fresh
/// native memory, copy the body into another fresh block, wrap the call in
/// the runtime's error/log plumbing and free both blocks. Every request
/// pays that on the single Dart isolate — the one serial stage of the whole
/// server — so this binding does the same wire encoding (indexed
/// `List<RawHeader>` argument, see Wire.h) into buffers that live for the
/// runner's lifetime and grow only when a response outsizes them. The body
/// copy remains: Dart heap memory has no stable address.
///
/// Symbols, instance id and error slot are the ones the generated binding
/// uses, so the engine cannot tell the two apart. Measured with
/// `tool/perf/respond_bench.dart`.
library;

import 'package:nitro/nitro.dart';

import '../nitro_server.native.dart';

// Bound like the generated bindings (same code asset), so they resolve to the
// engine image the runtime loaded, wherever the SDK staged it. A by-name or
// by-path open can map a second engine copy with no server registered.
@Native<
  Void Function(
    Int64,
    Int64,
    Int64,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Size,
    Pointer<NitroErrorFfi>,
  )
>(
  symbol: 'nitro_server_respond',
  assetId: 'package:nitro_server/nitro_server',
  isLeaf: true,
)
external void _respond(
  int instanceId,
  int requestId,
  int status,
  Pointer<Uint8> headers,
  Pointer<Uint8> body,
  int bodyLength,
  Pointer<NitroErrorFfi> err,
);

@Native<
  Void Function(Int64, Int64, Int64, Pointer<Uint8>, Pointer<NitroErrorFfi>)
>(
  symbol: 'nitro_server_start_stream',
  assetId: 'package:nitro_server/nitro_server',
  isLeaf: true,
)
external void _startStream(
  int instanceId,
  int requestId,
  int status,
  Pointer<Uint8> headers,
  Pointer<NitroErrorFfi> err,
);

@Native<
  Void Function(
    Int64,
    Int64,
    Pointer<Uint8>,
    Size,
    Int8,
    Pointer<NitroErrorFfi>,
  )
>(
  symbol: 'nitro_server_send_stream_chunk',
  assetId: 'package:nitro_server/nitro_server',
  isLeaf: true,
)
external void _sendChunk(
  int instanceId,
  int requestId,
  Pointer<Uint8> chunk,
  int chunkLength,
  int last,
  Pointer<NitroErrorFfi> err,
);

final class FastCalls {
  FastCalls._(this._instanceId) {
    _headerView = _headers.asTypedList(_headerCap);
    _headerData = ByteData.sublistView(_headerView);
    _bodyView = _body.asTypedList(_bodyCap);
  }

  /// Binds to [native]'s engine instance. Throws when the native side is not
  /// a real engine (fakes in tests): callers fall back to the generated
  /// bindings.
  factory FastCalls.bind(NitroServerNative native) =>
      FastCalls._(native.asAnyNativeObject.instanceId);

  final int _instanceId;
  final Pointer<NitroErrorFfi> _err = calloc<NitroErrorFfi>();

  Pointer<Uint8> _headers = malloc<Uint8>(_initialHeaderBytes);
  int _headerCap = _initialHeaderBytes;
  Uint8List _headerView = Uint8List(0);
  ByteData _headerData = ByteData(0);

  Pointer<Uint8> _body = malloc<Uint8>(_initialBodyBytes);
  int _bodyCap = _initialBodyBytes;
  Uint8List _bodyView = Uint8List(0);

  static const _initialHeaderBytes = 2048;
  static const _initialBodyBytes = 64 * 1024;

  bool _disposed = false;

  /// Answers [requestId]. Same contract as the generated `respond`.
  /// [setCookies] are sent as one `set-cookie` header each. A non-negative
  /// [timingUs] appends one `Server-Timing` header (see [serverTiming]).
  void respond(
    int requestId,
    int status,
    Map<String, String> headers,
    Uint8List body, [
    List<String> setCookies = const [],
    int timingUs = -1,
  ]) {
    if (_disposed) return;
    _encodeHeaders(headers, setCookies, timingUs);
    _stageBody(body);
    _respond(
      _instanceId,
      requestId,
      status,
      _headers,
      _body,
      body.length,
      _err,
    );
    _check();
  }

  /// Same contract as the generated `startStream`. A non-negative [timingUs]
  /// appends one `Server-Timing` header (see [serverTiming]).
  void startStream(
    int requestId,
    int status,
    Map<String, String> headers, [
    List<String> setCookies = const [],
    int timingUs = -1,
  ]) {
    if (_disposed) return;
    _encodeHeaders(headers, setCookies, timingUs);
    _startStream(_instanceId, requestId, status, _headers, _err);
    _check();
  }

  /// Same contract as the generated `sendStreamChunk`.
  void sendStreamChunk(int requestId, Uint8List chunk, bool last) {
    if (_disposed) return;
    _stageBody(chunk);
    _sendChunk(_instanceId, requestId, _body, chunk.length, last ? 1 : 0, _err);
    _check();
  }

  /// Frees the native buffers. The runner calls this on close.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    malloc.free(_headers);
    malloc.free(_body);
    calloc.free(_err);
  }

  void _check() {
    if (_err.ref.hasError != 0) NitroRuntime.throwIfOutParamError(_err);
  }

  void _stageBody(Uint8List bytes) {
    if (bytes.length > _bodyCap) _growBody(bytes.length);
    if (bytes.isNotEmpty) _bodyView.setRange(0, bytes.length, bytes);
  }

  void _encodeHeaders(
    Map<String, String> headers,
    List<String> setCookies, [
    int timingUs = -1,
  ]) {
    final timed = timingUs >= 0;
    // The buffer may have these bytes already: all but the timing's value.
    if (setCookies.isNotEmpty || timed != _heldTimed || !_holds(headers)) {
      final need = headerListBytes(
        headers,
        setCookies,
        timed ? _widestTiming : null,
      );
      if (need > _headerCap) _growHeaders(need);
      // The timing goes last, its value empty for now: [_timingAt] is where
      // the value's bytes start (its length is the i32 before them).
      _timingAt = encodeHeaderList(
        headers,
        _headerView,
        _headerData,
        setCookies,
        timed ? '' : null,
      );
      _held.clear();
      _holding = setCookies.isEmpty;
      _heldTimed = timed;
      if (_holding) {
        for (final entry in headers.entries) {
          _held
            ..add(entry.key)
            ..add(entry.value);
        }
      }
    }
    if (timed) {
      final end = putServerTiming(timingUs, _headerView, _timingAt);
      _headerData
        ..setInt32(_timingAt - 4, end - _timingAt, Endian.little)
        ..setInt32(0, end - 4, Endian.little);
    }
  }

  /// The strings (key, value, key, value…) of the header map the buffer was
  /// last encoded from, when it had no cookies; [_heldTimed]: with a
  /// `Server-Timing` entry after them.
  final List<String> _held = [];
  bool _holding = false;
  bool _heldTimed = false;
  int _timingAt = 0;

  // Room for any timing value.
  static const _widestTiming = 'app;dur=9223372036854775.807';

  /// Whether the buffer still holds [headers]' encoding: the same strings in
  /// the same order (by identity: strings are immutable, so identical strings
  /// encode to the same bytes).
  bool _holds(Map<String, String> headers) {
    if (!_holding || _held.length != 2 * headers.length) return false;
    var i = 0;
    for (final entry in headers.entries) {
      if (!identical(entry.key, _held[i]) ||
          !identical(entry.value, _held[i + 1])) {
        return false;
      }
      i += 2;
    }
    return true;
  }

  /// The `Server-Timing` value for a response that took [us] microseconds:
  /// `app;dur=<milliseconds>` (the W3C shape browsers surface in DevTools).
  /// One source of truth for both the fast path and the generated path.
  static String serverTiming(int us) =>
      'app;dur=${(us / 1000).toStringAsFixed(3)}';

  /// Writes [serverTiming] of [us] (not negative) into [view] from [at],
  /// digit by digit: no string is made. Returns the position after it.
  static int putServerTiming(int us, Uint8List view, int at) {
    var j = at;
    for (var i = 0; i < _appDur.length; i++) {
      view[j++] = _appDur.codeUnitAt(i);
    }
    final ms = us ~/ 1000;
    var digits = 1;
    for (var t = ms; t >= 10; t ~/= 10) {
      digits++;
    }
    j += digits;
    var p = j;
    var v = ms;
    do {
      view[--p] = 0x30 + v % 10;
      v ~/= 10;
    } while (v != 0);
    final rest = us % 1000;
    view[j++] = 0x2e; // .
    view[j++] = 0x30 + rest ~/ 100;
    view[j++] = 0x30 + rest ~/ 10 % 10;
    view[j++] = 0x30 + rest % 10;
    return j;
  }

  static const _appDur = 'app;dur=';

  /// Upper bound on the encoded size of [headers] plus [setCookies] plus an
  /// optional `server-timing: [timing]` header: 3 bytes per UTF-16 unit (the
  /// UTF-8 worst case) plus the fixed framing.
  static int headerListBytes(
    Map<String, String> headers, [
    List<String> setCookies = const [],
    String? timing,
  ]) {
    final extra = timing != null ? 1 : 0;
    var need = 8 + 8 * (headers.length + setCookies.length + extra);
    for (final entry in headers.entries) {
      need += 8 + 3 * (entry.key.length + entry.value.length);
    }
    for (final cookie in setCookies) {
      need += 8 + 3 * (_setCookie.length + cookie.length);
    }
    if (timing != null) {
      need += 8 + 3 * (_serverTiming.length + timing.length);
    }
    return need;
  }

  static const _setCookie = 'set-cookie';
  static const _serverTiming = 'server-timing';

  /// Encodes [headers] as an indexed `List<RawHeader>` argument into [view]
  /// (which must hold [headerListBytes]): `[i32 payloadLen][i32 count]
  /// [i64 offset × count][items…]`, each item `[i32 len][utf8 name]
  /// [i32 len][utf8 value]`, offsets payload-relative (from the byte after
  /// the outer length). [data] is a `ByteData` over the same bytes. Returns
  /// the total encoded length. Byte-identical to
  /// `RecordWriter.encodeIndexedList` — a test pins that.
  static int encodeHeaderList(
    Map<String, String> headers,
    Uint8List view,
    ByteData data, [
    List<String> setCookies = const [],
    String? timing,
  ]) {
    final extra = timing != null ? 1 : 0;
    final count = headers.length + setCookies.length + extra;
    data.setInt32(4, count, Endian.little);
    var pos = 8 + 8 * count;
    var i = 0;
    for (final entry in headers.entries) {
      data.setInt64(8 + 8 * i, pos - 4, Endian.little);
      pos = _putString(pos, entry.key, view, data);
      pos = _putString(pos, entry.value, view, data);
      i++;
    }
    for (final cookie in setCookies) {
      data.setInt64(8 + 8 * i, pos - 4, Endian.little);
      pos = _putString(pos, _setCookie, view, data);
      pos = _putString(pos, cookie, view, data);
      i++;
    }
    if (timing != null) {
      data.setInt64(8 + 8 * i, pos - 4, Endian.little);
      pos = _putString(pos, _serverTiming, view, data);
      pos = _putString(pos, timing, view, data);
      i++;
    }
    data.setInt32(0, pos - 4, Endian.little);
    return pos;
  }

  /// Writes `[i32 len][utf8]` at [pos]; ASCII takes the direct path, other
  /// text goes through the encoder. Returns the position after the string.
  static int _putString(int pos, String s, Uint8List view, ByteData data) {
    final start = pos + 4;
    var end = start;
    for (var i = 0; i < s.length; i++) {
      final unit = s.codeUnitAt(i);
      if (unit >= 0x80) {
        final encoded = utf8.encode(s);
        view.setRange(start, start + encoded.length, encoded);
        data.setInt32(pos, encoded.length, Endian.little);
        return start + encoded.length;
      }
      view[end++] = unit;
    }
    data.setInt32(pos, end - start, Endian.little);
    return end;
  }

  void _growHeaders(int need) {
    var cap = _headerCap;
    while (cap < need) {
      cap *= 2;
    }
    malloc.free(_headers);
    _headers = malloc<Uint8>(cap);
    _headerCap = cap;
    _headerView = _headers.asTypedList(cap);
    _headerData = ByteData.sublistView(_headerView);
  }

  void _growBody(int need) {
    var cap = _bodyCap;
    while (cap < need) {
      cap *= 2;
    }
    malloc.free(_body);
    _body = malloc<Uint8>(cap);
    _bodyCap = cap;
    _bodyView = _body.asTypedList(cap);
  }
}
