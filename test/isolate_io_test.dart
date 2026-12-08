// Isolate-driven I/O (`ServerConfig(io: ServerIo.isolates)`) against the real
// engine: each isolate runs the socket loop of its own connections, so a
// request is read, handled and answered on one thread. The engine hands heads
// and body chunks over as flat records; these tests walk every record kind and
// the idle/wake path. The whole suite also runs in this mode with
// `NITRO_SERVER_IO=isolates` (see CI); here the mode is asked for explicitly.
//
// Like the other end-to-end file it needs the built engine and skips without
// it.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:nitro_server/nitro_server.dart';
import 'package:nitro_server/src/internal/instance_keys.dart';
import 'package:nitro_server/src/internal/native_attach.dart';
import 'package:test/test.dart';

String? _locateLibrary() {
  for (final candidate in nitroServerLibraryCandidates()) {
    if (File(candidate).existsSync()) return File(candidate).absolute.path;
  }
  return null;
}

const _isolateIo = ServerConfig(io: ServerIo.isolates);

/// One request on a fresh connection.
Future<({int status, String body})> _send(
  int port,
  String path, {
  String method = 'GET',
  List<int>? body,
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    if (body != null) request.add(body);
    final response = await request.close().timeout(const Duration(seconds: 15));
    return (
      status: response.statusCode,
      body: await utf8.decodeStream(response),
    );
  } finally {
    client.close(force: true);
  }
}

/// Raw bytes out, the whole answer back (the request says `Connection: close`).
Future<String> _raw(int port, List<int> request) async {
  final socket = await Socket.connect('127.0.0.1', port);
  socket.add(request);
  final bytes = await socket
      .fold<List<int>>([], (all, chunk) => all..addAll(chunk))
      .timeout(const Duration(seconds: 5));
  socket.destroy();
  return utf8.decode(bytes);
}

/// Another isolate opens [count] connections, says so on [ready], and 100 ms
/// later sends a request down each at once. Returns when each answer arrived,
/// in ms after the first one, in order.
Future<List<int>> _burst(int port, int count, SendPort ready) =>
    Isolate.run(() async {
      final sockets = [
        for (var i = 0; i < count; i++) await Socket.connect('127.0.0.1', port),
      ];
      ready.send(null);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final clock = Stopwatch()..start();
      final request = utf8.encode(
        'GET /x HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n',
      );
      final times = await Future.wait([
        for (final socket in sockets)
          (socket..add(request))
              .drain<void>()
              .timeout(const Duration(seconds: 5))
              .then((_) => clock.elapsedMilliseconds),
      ]);
      for (final socket in sockets) {
        socket.destroy();
      }
      times.sort();
      return [for (final time in times) time - times.first];
    });

// Top-level: a multi-isolate server sends its setup to every isolate.
Future<void> _whoSetup(NitroServer server) async {
  await server.get(
    '/who',
    (_) => ResponseContext.text('${Isolate.current.hashCode}'),
  );
}

void main() {
  final libraryPath = _locateLibrary();
  final skipReason = libraryPath == null
      ? 'native library not built — run: cmake -S src -B build/lib && '
            'cmake --build build/lib --parallel'
      : null;

  group('isolate-driven I/O', () {
    setUpAll(() {
      if (libraryPath == null) return;
      DynamicLibrary.open(libraryPath);
      resetNativeAttachForTesting();
      Ids.resetForTesting();
    });

    NitroServer? server;

    tearDown(() async {
      await server?.close();
      server = null;
    });

    test('a request is read, handled and answered on the isolate', () async {
      server = await NitroServer.bind(_isolateIo);
      final handlerZone = Zone.current;
      Zone? seenZone;
      await server!.get('/users/:id', (request) {
        seenZone = Zone.current;
        return ResponseContext.jsonBody({
          'id': request.param('id'),
          'q': request.queryParameters,
          'ip': request.clientIp,
        });
      });
      await server!.post('/echo', (r) => ResponseContext.bytes(r.body));
      final port = server!.port;

      final user = await _send(port, '/users/42?a=1&b=two');
      expect(user.status, 200);
      expect(jsonDecode(user.body), {
        'id': '42',
        'q': {'a': '1', 'b': 'two'},
        'ip': '127.0.0.1',
      });
      // Handlers run in the zone the server was started in.
      expect(seenZone, same(handlerZone));

      // A small body arrives whole, ahead of its head.
      final small = await _send(
        port,
        '/echo',
        method: 'POST',
        body: utf8.encode('ping'),
      );
      expect(small.body, 'ping');
      // A body over the engine's 64 KiB buffer arrives in several records.
      final big = List<int>.generate(300 * 1024, (i) => 0x30 + i % 10);
      final echoed = await _send(port, '/echo', method: 'POST', body: big);
      expect(echoed.body.length, big.length);
      expect(echoed.body.codeUnits, big);

      expect((await _send(port, '/nowhere')).status, 404);
      // Keep-alive: many requests down one connection.
      final client = HttpClient();
      for (var i = 0; i < 50; i++) {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/users/$i'),
        );
        final response = await request.close();
        expect(jsonDecode(await utf8.decodeStream(response))['id'], '$i');
      }
      client.close(force: true);
    }, skip: skipReason);

    test('header bytes beyond ASCII are read as UTF-8', () async {
      server = await NitroServer.bind(_isolateIo);
      await server!.get(
        '/name',
        (request) => ResponseContext.text(request.header('x-name') ?? 'none'),
      );
      final answer = await _raw(
        server!.port,
        utf8.encode(
          'GET /name HTTP/1.1\r\nHost: x\r\nX-Name: Zoë ✓\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      expect(answer, startsWith('HTTP/1.1 200'));
      expect(answer, endsWith('Zoë ✓'));
    }, skip: skipReason);

    test('a streamed upload arrives as it is read; its failure reaches the '
        'handler', () async {
      server = await NitroServer.bind(_isolateIo);
      await server!.post('/up', streamBody: true, (request) async {
        var bytes = 0;
        var chunks = 0;
        await for (final chunk in request.bodyStream!) {
          chunks++;
          bytes += chunk.length;
        }
        return ResponseContext.jsonBody({'bytes': bytes, 'chunks': chunks});
      });
      Object? streamError;
      await server!.post('/capped', streamBody: true, maxBodyBytes: 8, (
        request,
      ) async {
        try {
          await for (final _ in request.bodyStream!) {}
        } catch (e) {
          streamError = e;
        }
        return ResponseContext.text('unreached');
      });
      final port = server!.port;

      final upload = await _send(
        port,
        '/up',
        method: 'POST',
        body: Uint8List(2 * 1024 * 1024),
      );
      final counted = jsonDecode(upload.body) as Map<String, Object?>;
      expect(counted['bytes'], 2 * 1024 * 1024);
      expect(counted['chunks'], greaterThan(1));

      // Chunked and over the route's cap: the engine answers 413 and tells the
      // handler's stream.
      final refused = await _raw(
        port,
        ascii.encode(
          'POST /capped HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n'
          'Connection: close\r\n\r\n4\r\n0123\r\n8\r\n456789AB\r\n0\r\n\r\n',
        ),
      );
      expect(refused.split('\r\n').first, contains('413'));
      expect(streamError, isA<StateError>());
    }, skip: skipReason);

    test('an idle isolate wakes for a request and for a late answer', () async {
      server = await NitroServer.bind(_isolateIo);
      await server!.get('/now', (_) => ResponseContext.text('now'));
      await server!.get('/later', (_) async {
        // Long enough for the isolate to go idle and hand its loop to the
        // engine's watcher before the answer is written.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return ResponseContext.text('later');
      });
      final port = server!.port;
      expect((await _send(port, '/now')).body, 'now');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final clock = Stopwatch()..start();
      expect((await _send(port, '/now')).body, 'now');
      expect(clock.elapsedMilliseconds, lessThan(1000));
      expect((await _send(port, '/later')).body, 'later');
      // And again after the late answer: the loop is still served.
      expect((await _send(port, '/now')).body, 'now');
    }, skip: skipReason);

    test(
      'an answer does not wait for a handler that blocks the isolate',
      () async {
        server = await NitroServer.bind(_isolateIo);
        var seen = 0;
        await server!.get('/x', (_) {
          // The last of the burst keeps the isolate from polling again.
          if (++seen == 9) sleep(const Duration(milliseconds: 600));
          return ResponseContext.text('$seen');
        });
        final ready = ReceivePort();
        final arrivals = _burst(server!.port, 9, ready.sendPort);
        await ready.first;
        // Nobody polls while the burst lands, so the next poll reads it as
        // one batch: eight answers held to leave together, then the sleeper.
        sleep(const Duration(milliseconds: 300));
        final times = await arrivals;
        expect(times.take(8), everyElement(lessThan(300)));
        expect(times.last, greaterThan(400));
      },
      skip: skipReason,
    );

    test('every isolate of a multi-isolate server runs a loop', () async {
      server = await NitroServer.bind(
        const ServerConfig(isolates: 2, io: ServerIo.isolates),
        _whoSetup,
      );
      expect(server!.isolates, 2);
      final port = server!.port;
      // Whichever listener the kernel hands a connection to, the isolate that
      // owns it answers: no connection may hang.
      final answers = await Future.wait([
        for (var i = 0; i < 40; i++) _send(port, '/who'),
      ]);
      expect(answers.map((a) => a.status), everyElement(200));
      expect(answers.map((a) => a.body).toSet().length, inInclusiveRange(1, 2));
    }, skip: skipReason);

    test('a drain serves what is in flight, then the server closes', () async {
      server = await NitroServer.bind(_isolateIo);
      final gate = Completer<void>();
      await server!.get('/slow', (_) async {
        await gate.future;
        return ResponseContext.text('done');
      });
      final port = server!.port;
      final pending = _send(port, '/slow');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final closing = server!.close(drain: const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await _send(port, '/slow')).status, 503);
      gate.complete();
      expect((await pending).body, 'done');
      await closing;
      server = null;
    }, skip: skipReason);
  });
}
