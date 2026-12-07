// dox_core side of the blackbox benchmark. Serves the same routes as
// compare.dart's sides and compare_go_server.go, byte-identical, on Dox's
// default server (dox_http_native: Rust HTTP parsing, handlers in Dart), and
// prints "LISTENING <port>" for orchestrate.sh. `--isolates N` is Dox's own
// `totalIsolate` (one isolate per core on SO_REUSEPORT), the same equal-CPU
// budget every other side gets. Kept in its own package so dox_core never
// enters nitro_server's dependency graph.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dox_core/dox_core.dart';
import 'package:dox_core/server/adapter/native_server_adapter.dart';

final _hello = Uint8List.fromList('hello world!'.codeUnits);
final _json = Uint8List.fromList(
  jsonEncode({
    'id': 42,
    'name': 'nitro',
    'tags': ['a', 'b', 'c'],
  }).codeUnits,
);

// Encoded PER REQUEST and INLINE from the index, the same shape as nitro's
// JsonWriter, Go's strings.Builder and Node's loop: no per-request List<Map>.
// Byte-identical to jsonEncode (Dart's double toString gives "0.0", "1.5").
Uint8List _workBody() {
  final b = StringBuffer('[');
  for (var i = 0; i < 200; i++) {
    if (i > 0) b.write(',');
    b
      ..write('{"id":')
      ..write(i)
      ..write(r',"name":"item-$i","tags":["a","b"],"score":')
      ..write(i * 1.5)
      ..write('}');
  }
  b.write(']');
  return utf8.encode(b.toString());
}

// Content-Type values identical to nitro's for each route (equal header
// bytes): ResponseContext.bytes -> octet-stream, .text -> text/plain utf-8,
// .jsonMap/.jsonWriter -> application/json utf-8, getStatic -> text/plain.
final _binary = ContentType('application', 'octet-stream');
final _textUtf8 = ContentType('text', 'plain', charset: 'utf-8');
final _jsonUtf8 = ContentType('application', 'json', charset: 'utf-8');
final _plain = ContentType('text', 'plain');

DoxResponse _bytes(Uint8List b, ContentType type) =>
    response().contentBytes(b).contentType(type);

// Handlers are top-level so Dox can send the routes to every isolate, and
// synchronous like nitro's; only /echo awaits (it reads the body).
DoxResponse _helloRoute(DoxRequest req) => _bytes(_hello, _binary);
DoxResponse _jsonRoute(DoxRequest req) => _bytes(_json, _binary);
DoxResponse _staticRoute(DoxRequest req) => _bytes(_hello, _plain);
DoxResponse _userRoute(DoxRequest req, String id) =>
    _bytes(Uint8List.fromList('user $id'.codeUnits), _textUtf8);
DoxResponse _filesRoute(DoxRequest req, String rest) =>
    _bytes(Uint8List.fromList('wild:${req.uri.path}'.codeUnits), _textUtf8);
DoxResponse _queryRoute(DoxRequest req) => _bytes(
  Uint8List.fromList(jsonEncode(req.uri.queryParameters).codeUnits),
  _jsonUtf8,
);
DoxResponse _workRoute(DoxRequest req) => _bytes(_workBody(), _jsonUtf8);

Future<DoxResponse> _echoRoute(DoxRequest req) async {
  final b = BytesBuilder(copy: false);
  await for (final chunk in req.httpRequest) {
    b.add(chunk);
  }
  return _bytes(b.takeBytes(), _binary);
}

// One pass-through middleware layer, like nitro's `use((r, next) => next(r))`.
Future<DoxResponse> _passThrough(DoxRequest req, Next next) => next();

class BenchRouter extends Router {
  @override
  void register() {
    Route.get('/hello', _helloRoute);
    Route.get('/json', _jsonRoute);
    Route.get('/static', _staticRoute);
    Route.get('/mw', _helloRoute);
    Route.get('/users/{id}', _userRoute);
    Route.get('/files/{rest*}', _filesRoute);
    Route.get('/q', _queryRoute);
    Route.get('/work', _workRoute);
    Route.post('/echo', _echoRoute);
  }
}

// Dox's default (native) server with the default response headers cleared
// (x-frame-options, x-content-type-options, x-xss-protection), like the
// dart:io and shelf sides: every route sets its own Content-Type. A const
// adapter, so Dox can send it to every isolate.
class _BenchServer extends NativeServerAdapter {
  const _BenchServer();

  @override
  Future<HttpServer> bind(
    int port,
    Object? address,
    ServerSettings settings,
  ) async {
    final server = await super.bind(port, address, settings);
    server.defaultResponseHeaders.clear();
    return server;
  }
}

Future<int> _freePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

Future<void> main(List<String> args) async {
  final i = args.indexOf('--isolates');
  final isolates = i >= 0 ? int.parse(args[i + 1]) : 1;
  final port = await _freePort();
  Dox().initialize(
    AppConfig(
      appKey: 'blackbox-benchmark-app-key-01234',
      host: '127.0.0.1',
      serverPort: port,
      totalIsolate: isolates,
      routers: <Router>[BenchRouter()],
      globalMiddleware: <dynamic>[_passThrough],
      // Wire parity with the other sides: no CORS headers, HTTP/1.1 only.
      cors: const CORSConfig(enabled: false),
    ),
  );
  await Dox().startServer(server: const _BenchServer());
  stderr.writeln('dox_core isolates=$isolates');
  stdout.writeln('LISTENING $port');
}
