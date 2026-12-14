/// A fast JSON writer.
///
/// The handler drives it token by token; the UTF-8 bytes go straight into one
/// reused buffer, with no intermediate `String` or `Map`, and reach the engine
/// in one call when the response is sent. Byte-identical to `jsonEncode`. Use
/// it for hot JSON response handlers; for one-off responses
/// `ResponseContext.jsonBody` is simpler.
///
/// ```dart
/// await server.get('/users', (_) => ResponseContext.jsonWriter((w) {
///   w.beginArray();
///   for (final u in users) {
///     w..beginObject()
///      ..key('id')..writeInt(u.id)
///      ..key('name')..writeString(u.name)
///      ..endObject();
///   }
///   w.endArray();
/// }));
/// ```
///
/// Correctness of the shape (matched `begin`/`end`, a key before each object
/// value) is the caller's, exactly like hand-writing JSON. Numbers:
/// [JsonWriter.writeInt] and [JsonWriter.writeDouble] are byte-identical to
/// `jsonEncode` for finite values — so `5` and `5.0` are the caller's choice,
/// as with `jsonEncode`.
library;

import 'dart:convert';
import 'dart:typed_data';

const _quote = 0x22;
const _backslash = 0x5c;
const _comma = 0x2c;
const _hexDigits = '0123456789abcdef';

/// Writes [c] (a control character, `"` or `\`) escaped at [out]`[j]`;
/// returns the index after it.
int _escapeByte(Uint8List out, int j, int c) {
  out[j++] = _backslash;
  switch (c) {
    case _quote:
      out[j++] = _quote;
    case _backslash:
      out[j++] = _backslash;
    case 0x08:
      out[j++] = 0x62; // \b
    case 0x0c:
      out[j++] = 0x66; // \f
    case 0x0a:
      out[j++] = 0x6e; // \n
    case 0x0d:
      out[j++] = 0x72; // \r
    case 0x09:
      out[j++] = 0x74; // \t
    default: // other control chars < 0x20 -> \u00XX
      out[j++] = 0x75; // u
      out[j++] = 0x30; // 0
      out[j++] = 0x30; // 0
      out[j++] = _hexDigits.codeUnitAt(c >> 4);
      out[j++] = _hexDigits.codeUnitAt(c & 0xf);
  }
  return j;
}

/// The JSON string token `"<escaped>"` for UTF-8 [bytes], then [tail].
Uint8List _quoted(Uint8List bytes, List<int> tail) {
  final out = Uint8List(bytes.length * 6 + 2 + tail.length);
  var j = 0;
  out[j++] = _quote;
  for (final c in bytes) {
    if (c < 0x20 || c == _quote || c == _backslash) {
      j = _escapeByte(out, j, c);
    } else {
      out[j++] =
          c; // UTF-8 bytes >= 0x80 copy as-is (JSON does not escape them)
    }
  }
  out[j++] = _quote;
  for (final c in tail) {
    out[j++] = c;
  }
  return Uint8List.sublistView(out, 0, j);
}

/// A key or string value encoded once, so a hot writer can emit it every
/// request without re-encoding. Create tokens for the fixed strings in a
/// response's schema (its keys, and any constant values) at startup and reuse
/// them; [JsonWriter.key] / [JsonWriter.writeString] encode and escape on
/// every call.
final class JsonToken {
  /// Encodes [value] to UTF-8.
  JsonToken(String value) : bytes = utf8.encode(value);

  /// The token's UTF-8 bytes, as [JsonWriter.writeTemplatedArray] writes them.
  final Uint8List bytes;

  /// Byte length of the token.
  int get length => bytes.length;

  // What [JsonWriter.keyToken] and [JsonWriter.writeStringToken] write.
  late final Uint8List _asKey = _quoted(bytes, const [0x3a]); // "…":
  late final Uint8List _asString = _quoted(bytes, const []); // "…"
}

/// A varying numeric column for [JsonWriter.writeTemplatedArray]. Each row's
/// value is rendered exactly as [JsonWriter.writeInt] / [JsonWriter.writeDouble]
/// would, so the array is byte-identical to building it token by token.
sealed class JsonColumn {
  const JsonColumn();

  /// Number of records in the column.
  int get length;
}

/// An integer column (rendered like [JsonWriter.writeInt]).
final class IntColumn extends JsonColumn {
  const IntColumn(this.values);

  /// The per-record values.
  final Int64List values;

  @override
  int get length => values.length;
}

/// A double column (rendered like [JsonWriter.writeDouble]). Values must be
/// finite, as with `jsonEncode`.
final class DoubleColumn extends JsonColumn {
  const DoubleColumn(this.values);

  /// The per-record values.
  final Float64List values;

  @override
  int get length => values.length;
}

/// Builds a JSON document in a reused byte buffer. Create one per hot handler
/// and reuse it via [reset], or use [ResponseContext.jsonWriter].
final class JsonWriter {
  Uint8List _buf = Uint8List(256);
  int _len = 0;
  bool _needComma = false;
  bool _disposed = false;

  /// Clears the buffer so the writer can serialize the next document.
  void reset() {
    _len = 0;
    _needComma = false;
  }

  // Room for [n] more bytes and the comma that may precede them.
  @pragma('vm:prefer-inline')
  void _room(int n) {
    if (_len + n + 1 > _buf.length) _grow(_len + n + 1);
  }

  void _grow(int need) {
    var cap = _buf.length < 128 ? 256 : _buf.length * 2;
    while (cap < need) {
      cap *= 2;
    }
    _buf = Uint8List(cap)..setRange(0, _len, _buf);
  }

  // The comma between two values of an array or two members of an object.
  @pragma('vm:prefer-inline')
  void _sep() {
    if (_needComma) _buf[_len++] = _comma;
  }

  // Appends [bytes]; the caller made room. A short run is copied in a loop
  // (cheaper than a `setRange` call for the few bytes of a key).
  void _put(Uint8List bytes) {
    final n = bytes.length;
    var j = _len;
    if (n <= 32) {
      final out = _buf;
      for (var i = 0; i < n; i++) {
        out[j++] = bytes[i];
      }
    } else {
      _buf.setRange(j, j + n, bytes);
      j += n;
    }
    _len = j;
  }

  void beginObject() {
    _room(1);
    _sep();
    _buf[_len++] = 0x7b; // {
    _needComma = false;
  }

  void endObject() {
    _room(1);
    _buf[_len++] = 0x7d; // }
    _needComma = true;
  }

  void beginArray() {
    _room(1);
    _sep();
    _buf[_len++] = 0x5b; // [
    _needComma = false;
  }

  void endArray() {
    _room(1);
    _buf[_len++] = 0x5d; // ]
    _needComma = true;
  }

  /// Writes an object key (the value follows). UTF-8 and JSON-escaped. Encodes
  /// and escapes on every call; use [keyToken] in hot loops.
  void key(String name) {
    _string(name);
    _buf[_len++] = 0x3a; // :
    _needComma = false;
  }

  /// Writes a pre-encoded object key (the value follows). No re-encoding.
  void keyToken(JsonToken name) {
    final bytes = name._asKey;
    _room(bytes.length);
    _sep();
    _put(bytes);
    _needComma = false;
  }

  /// Writes a pre-encoded string value. No re-encoding.
  void writeStringToken(JsonToken value) {
    final bytes = value._asString;
    _room(bytes.length);
    _sep();
    _put(bytes);
    _needComma = true;
  }

  /// Writes an integer value.
  void writeInt(int value) {
    _room(20);
    _sep();
    _int(value);
    _needComma = true;
  }

  // The digits of [value]; the caller made room for 20 bytes.
  void _int(int value) {
    final out = _buf;
    var j = _len;
    var v = value;
    if (v < 0) {
      out[j++] = 0x2d; // -
      // The smallest int has no positive counterpart: its last digit goes
      // first, by hand.
      if (v == -9223372036854775808) {
        _len = j;
        _int(922337203685477580);
        _buf[_len++] = 0x38; // 8
        return;
      }
      v = -v;
    }
    var digits = 1;
    for (var t = v; t >= 10; t ~/= 10) {
      digits++;
    }
    j += digits;
    _len = j;
    do {
      out[--j] = 0x30 + v % 10;
      v ~/= 10;
    } while (v != 0);
  }

  /// Writes a double value, as `jsonEncode` does (Dart's `double.toString()`
  /// shape). Throws for non-finite values, as `jsonEncode` does.
  void writeDouble(double value) {
    if (!value.isFinite) {
      throw ArgumentError.value(value, 'value', 'not a finite JSON number');
    }
    _room(26);
    _sep();
    _double(value);
    _needComma = true;
  }

  // A finite [value]; the caller made room for 26 bytes.
  void _double(double value) {
    // A whole number an int holds exactly: its digits, then `.0`.
    if (value == value.truncateToDouble() &&
        value > -9007199254740992.0 &&
        value < 9007199254740992.0) {
      if (value == 0 && value.isNegative) _buf[_len++] = 0x2d; // -0.0
      _int(value.toInt());
      _buf[_len++] = 0x2e; // .
      _buf[_len++] = 0x30; // 0
      return;
    }
    // Up to three decimals (a price, a score, a ratio): the digits of
    // value × 1000. Dividing them back proves that decimal is the one this
    // double is nearest to, and no shorter one can be: it is what toString()
    // prints.
    final scaled = (value * 1000).roundToDouble();
    if (scaled / 1000 == value &&
        scaled > -9007199254740992.0 &&
        scaled < 9007199254740992.0 &&
        (value >= 0.001 || value <= -0.001)) {
      var k = scaled.toInt();
      if (k < 0) {
        _buf[_len++] = 0x2d; // -
        k = -k;
      }
      _int(k ~/ 1000);
      final thousandths = k % 1000;
      final out = _buf;
      var j = _len;
      out[j++] = 0x2e; // .
      out[j++] = 0x30 + thousandths ~/ 100;
      if (thousandths % 100 != 0) {
        out[j++] = 0x30 + thousandths ~/ 10 % 10;
        if (thousandths % 10 != 0) out[j++] = 0x30 + thousandths % 10;
      }
      _len = j;
      return;
    }
    final text = value.toString(); // at most 24 characters, all ASCII
    final out = _buf;
    var j = _len;
    for (var i = 0; i < text.length; i++) {
      out[j++] = text.codeUnitAt(i);
    }
    _len = j;
  }

  /// Writes a `num` as an integer or a double, matching its runtime type.
  void writeNum(num value) =>
      value is int ? writeInt(value) : writeDouble(value as double);

  /// Writes a string value. UTF-8 and JSON-escaped.
  void writeString(String value) {
    _string(value);
    _needComma = true;
  }

  // The string token `"<escaped>"` for [s], after the comma it may need: one
  // pass that escapes and encodes. The first non-ASCII code unit starts over
  // through `utf8.encode`; the bytes are the same either way.
  void _string(String s) {
    final n = s.length;
    _room(n * 6 + 3); // every char as \u00XX, two quotes, a key's colon
    _sep();
    final out = _buf;
    final start = _len;
    var j = start;
    out[j++] = _quote;
    for (var i = 0; i < n; i++) {
      final c = s.codeUnitAt(i);
      if (c >= 0x80) {
        final quoted = _quoted(utf8.encode(s), const []);
        _len = start;
        _room(quoted.length + 1);
        _put(quoted);
        return;
      }
      if (c < 0x20 || c == _quote || c == _backslash) {
        j = _escapeByte(out, j, c);
      } else {
        out[j++] = c;
      }
    }
    out[j++] = _quote;
    _len = j;
  }

  void writeBool(bool value) {
    _room(5);
    _sep();
    _put(value ? _true : _false);
    _needComma = true;
  }

  void writeNull() {
    _room(4);
    _sep();
    _put(_null);
    _needComma = true;
  }

  static final _true = utf8.encode('true');
  static final _false = utf8.encode('false');
  static final _null = utf8.encode('null');

  /// Serializes an arbitrary JSON [value] (`Map`, `List`, `String`, `int`,
  /// `double`, `bool`, `null`) by walking it and driving the writer directly —
  /// no intermediate `String` like `jsonEncode` + `utf8.encode`, so it is the
  /// fast path behind [ResponseContext.jsonBody]. A non-JSON object is asked
  /// for `.toJson()` (as `jsonEncode` does); if it has none, a
  /// [JsonUnsupportedObjectError] is thrown naming the type.
  void writeValue(Object? value) {
    switch (value) {
      case null:
        writeNull();
      case final bool b:
        writeBool(b);
      case final int i:
        writeInt(i);
      case final double d:
        writeDouble(d);
      case final String s:
        writeString(s);
      case final Map<dynamic, dynamic> m:
        beginObject();
        for (final e in m.entries) {
          key(e.key.toString());
          writeValue(e.value);
        }
        endObject();
      case final List<dynamic> l:
        beginArray();
        for (final v in l) {
          writeValue(v);
        }
        endArray();
      default:
        final Object? converted;
        try {
          converted = (value as dynamic).toJson();
        } catch (_) {
          throw JsonUnsupportedObjectError(value);
        }
        writeValue(converted);
    }
  }

  /// Writes already-encoded JSON [fragment] verbatim as one value (e.g. a
  /// cached sub-document). The caller guarantees it is valid JSON.
  void writeRaw(String fragment) {
    final bytes = utf8.encode(fragment);
    _room(bytes.length);
    _sep();
    _put(bytes);
    _needComma = true;
  }

  /// Writes a JSON array of records built from a fixed template: the constant
  /// bytes of a record are copied, never re-encoded. For a fixed-schema array
  /// whose only varying fields are numeric (the common
  /// `[{id, ...metrics}, …]` response), this is the fast path; the
  /// token-by-token methods stay for irregular shapes.
  ///
  /// [segments] are the constant bytes around and between the varying values —
  /// [JsonToken]s built once. [columns] are the varying numeric fields
  /// ([IntColumn]/[DoubleColumn]); the array holds `columns.first.length`
  /// records, and each record is
  /// `segments[0] col[0][i] segments[1] col[1][i] … columns.last[i] segments[last]`.
  /// There must be exactly one more segment than columns, and every column the
  /// same length. Example — `[{"id":0,"score":0.0},…]`:
  ///
  /// ```dart
  /// w.writeTemplatedArray(
  ///   [JsonToken('{"id":'), JsonToken(',"score":'), JsonToken('}')],
  ///   [IntColumn(ids), DoubleColumn(scores)],
  /// );
  /// ```
  void writeTemplatedArray(List<JsonToken> segments, List<JsonColumn> columns) {
    final k = columns.length;
    if (segments.length != k + 1) {
      throw ArgumentError(
        'writeTemplatedArray needs one more segment than '
        'columns (${segments.length} segments, $k columns)',
      );
    }
    final n = k == 0 ? 0 : columns.first.length;
    var record = segments[k].length + 1; // its bytes at their widest
    for (var c = 0; c < k; c++) {
      if (columns[c].length != n) {
        throw ArgumentError(
          'every column must be the same length '
          '(column $c has ${columns[c].length}, expected $n)',
        );
      }
      record += segments[c].length + 26;
    }
    _room(2 + n * record);
    _sep();
    _buf[_len++] = 0x5b; // [
    for (var row = 0; row < n; row++) {
      if (row != 0) _buf[_len++] = _comma;
      for (var c = 0; c < k; c++) {
        _put(segments[c].bytes);
        switch (columns[c]) {
          case IntColumn(:final values):
            _int(values[row]);
          case DoubleColumn(:final values):
            final value = values[row];
            if (!value.isFinite) {
              throw ArgumentError.value(value, 'columns[$c][$row]');
            }
            _double(value);
        }
      }
      _put(segments[k].bytes);
    }
    _buf[_len++] = 0x5d; // ]
    _needComma = true;
  }

  /// The bytes written so far, copied.
  Uint8List toBytes() => Uint8List.fromList(bytesView);

  /// The bytes written so far, in place: valid until the next write, [reset]
  /// or [release].
  Uint8List get bytesView => Uint8List.sublistView(_buf, 0, _len);

  /// Number of bytes written so far.
  int get byteLength => _len;

  /// Drops the buffer. Idempotent; the writer must not be used after.
  void dispose() {
    _disposed = true;
    _buf = Uint8List(0);
    _len = 0;
  }

  // ── Pooling (hot response path) ────────────────────────────────────────────
  // Per-isolate free-list so `ResponseContext.jsonWriter` reuses a writer's
  // buffer across requests instead of allocating one per response. The pool
  // caps LIVE writers at [_poolMax]; a burst past it disposes the extras.
  // Statics are per-isolate (no race), and a checked-out writer is off the
  // list until [release].
  static final List<JsonWriter> _pool = <JsonWriter>[];
  static const int _poolMax = 256;
  bool _pooled = false; // in the free-list — guards a double [release]

  /// Checks out a cleared writer from the per-isolate pool (or makes one). Pair
  /// with [release] once the response bytes have been read by the engine.
  static JsonWriter checkout() {
    if (_pool.isEmpty) return JsonWriter();
    final w = _pool.removeLast();
    w._pooled = false;
    return w;
  }

  /// Returns this writer to the pool for reuse (clearing it first), or disposes
  /// it when the pool is full. Idempotent; the caller must not use the writer
  /// afterward. A no-op if already pooled (so a stray double-release can't alias
  /// one writer to two responses) or disposed.
  void release() {
    if (_disposed || _pooled) return;
    if (_pool.length < _poolMax) {
      reset();
      _pooled = true;
      _pool.add(this);
    } else {
      dispose();
    }
  }
}
