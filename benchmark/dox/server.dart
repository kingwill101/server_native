/// HttpArena-shaped benchmark server for server_native.
///
/// Mirrors the routes of the HttpArena dox harness
/// (frameworks/dox/lib/app/http/controllers/) so server_native can be
/// measured against dox_http_server with the same gcannon/wrk workloads:
///
/// - GET  /baseline11?a&b        -> a+b                (sync)
/// - POST /baseline11?a&b + body -> a+b+bodyNumber
/// - GET  /baseline2?a&b         -> a+b                (h2c profile)
/// - POST /echo                  -> body, byte for byte
/// - POST /parse                 -> body length
/// - GET  /pipeline              -> 'ok'
/// - GET  /delay/{ms}            -> waits ms, returns ms (async profile)
/// - GET  /json/{count}?m=N      -> dataset items with total=price*qty*m
/// - GET  /spec, OPTIONS /spec, GET|POST /spec/headers
/// - GET  /static/*              -> files from --static-dir
///
/// Excluded vs the dox harness: /async-db, /fortunes (need Postgres),
/// /ws (WebSocket), gRPC, TLS ports. The JSON dataset is generated
/// in-process (seeded, 1000 items) instead of loaded from
/// /data/dataset.json; response shape matches dox's ItemList.
///
/// Usage:
///   dart run benchmark/dox/server.dart [--mode=direct|bridge|io]
///       [--host=127.0.0.1] [--port=8080] [--http2]
///       [--static-dir=benchmark/dox/static]
///
/// --mode=direct  NativeHttpServer.bind(nativeCallback: true)  (FFI callback)
/// --mode=bridge  NativeHttpServer.bind(nativeCallback: false) (bridge socket)
/// --mode=io      dart:io HttpServer.bind (baseline; --http2 unsupported)
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:server_native/server_native.dart';

Future<void> main(List<String> args) async {
  var mode = 'direct';
  var host = '127.0.0.1';
  var port = 8080;
  var http2 = false;
  var staticDir = 'benchmark/dox/static';
  String? tlsCert;
  String? tlsKey;

  for (final arg in args) {
    if (arg == '--help' || arg == '-h') {
      _printUsage();
      exit(0);
    } else if (arg.startsWith('--mode=')) {
      mode = arg.substring('--mode='.length);
    } else if (arg.startsWith('--host=')) {
      host = arg.substring('--host='.length);
    } else if (arg.startsWith('--port=')) {
      port = int.parse(arg.substring('--port='.length));
    } else if (arg == '--http2') {
      http2 = true;
    } else if (arg.startsWith('--static-dir=')) {
      staticDir = arg.substring('--static-dir='.length);
    } else if (arg.startsWith('--tls-cert=')) {
      tlsCert = arg.substring('--tls-cert='.length);
    } else if (arg.startsWith('--tls-key=')) {
      tlsKey = arg.substring('--tls-key='.length);
    } else {
      stderr.writeln('Unknown argument: $arg');
      _printUsage();
      exit(64);
    }
  }

  if (!const <String>{'direct', 'bridge', 'io'}.contains(mode)) {
    stderr.writeln('Invalid --mode=$mode (expected direct|bridge|io)');
    exit(64);
  }
  if (http2 && mode == 'io') {
    stderr.writeln(
      '--http2 is unsupported with --mode=io (dart:io has no H2 server)',
    );
    exit(64);
  }
  if ((tlsCert == null) != (tlsKey == null)) {
    stderr.writeln('--tls-cert and --tls-key must be given together');
    exit(64);
  }

  final dataset = _Dataset.generate();
  final handler = _Handler(dataset: dataset, staticDir: staticDir);

  final HttpServer server;
  if (mode == 'io') {
    if (tlsCert != null) {
      final context = SecurityContext()
        ..useCertificateChain(tlsCert)
        ..usePrivateKey(tlsKey!);
      server = await HttpServer.bindSecure(host, port, context);
    } else {
      server = await HttpServer.bind(host, port);
    }
  } else if (tlsCert != null) {
    server = await NativeHttpServer.bindSecure(
      host,
      port,
      certificatePath: tlsCert,
      keyPath: tlsKey!,
      http2: http2,
      http3: false,
      nativeCallback: mode == 'direct',
      shared: false,
    );
  } else {
    server = await NativeHttpServer.bind(
      host,
      port,
      http2: http2,
      http3: false,
      nativeCallback: mode == 'direct',
      shared: false,
    );
  }

  // ignore: discarded_futures
  server.listen(
    handler.handle,
    onError: (Object e) {
      stderr.writeln('handler error: $e');
    },
  );

  stdout.writeln(
    'READY mode=$mode host=$host port=${server.port} http2=$http2 tls=${tlsCert != null}',
  );
  await stdout.flush();

  final done = Completer<void>();
  for (final signal in <ProcessSignal>{
    ProcessSignal.sigint,
    ProcessSignal.sigterm,
  }) {
    signal.watch().listen((_) async {
      await server.close(force: true);
      if (!done.isCompleted) done.complete();
    });
  }
  await done.future;
}

void _printUsage() {
  stdout.writeln(
    'Usage: dart run benchmark/dox/server.dart '
    '[--mode=direct|bridge|io] [--host=ADDR] [--port=N] [--http2] '
    '[--static-dir=DIR] [--tls-cert=PEM --tls-key=PEM]',
  );
}

/// Deterministic stand-in for dox's /data/dataset.json (1000 items).
final class _Dataset {
  _Dataset(this._items);

  final List<Map<String, Object?>> _items;

  static const _names = <String>[
    'widget',
    'gadget',
    'sprocket',
    'doohickey',
    'thingamajig',
    'contraption',
    'apparatus',
    'device',
    'mechanism',
    'instrument',
  ];
  static const _categories = <String>['tools', 'parts', 'hardware', 'supplies'];

  factory _Dataset.generate() {
    final rng = Random(2026);
    final items = List<Map<String, Object?>>.generate(1000, (i) {
      return <String, Object?>{
        'id': i + 1,
        'name': '${_names[rng.nextInt(_names.length)]}-${rng.nextInt(100000)}',
        'category': _categories[rng.nextInt(_categories.length)],
        'price': rng.nextInt(10000),
        'quantity': rng.nextInt(100),
        'active': rng.nextBool(),
        'tags': <String>['t${rng.nextInt(20)}', 't${rng.nextInt(20)}'],
        'rating': <String, Object?>{
          'score': rng.nextInt(50),
          'count': rng.nextInt(1000),
        },
      };
    });
    return _Dataset(items);
  }

  /// First [count] items with total = price * quantity * m, like dox take().
  List<Map<String, Object?>> take(int count, int m) {
    final n = max(0, min(count, _items.length));
    return List<Map<String, Object?>>.generate(n, (i) {
      final item = _items[i];
      return <String, Object?>{
        ...item,
        'total': (item['price'] as int) * (item['quantity'] as int) * m,
      };
    }, growable: false);
  }
}

final class _Handler {
  _Handler({required this.dataset, required this.staticDir});

  final _Dataset dataset;
  final String staticDir;

  static const _contentTypes = <String, String>{
    'html': 'text/html',
    'css': 'text/css',
    'js': 'text/javascript',
    'json': 'application/json',
    'svg': 'image/svg+xml',
    'webp': 'image/webp',
    'woff2': 'font/woff2',
    'txt': 'text/plain',
  };

  Future<void> handle(HttpRequest request) async {
    final response = request.response;
    try {
      final path = request.uri.path;
      final method = request.method;

      if (path == '/baseline11' || path == '/baseline2') {
        final a = _intParam(request, 'a');
        final b = _intParam(request, 'b');
        if (method == 'POST' && path == '/baseline11') {
          final body = await utf8.decoder.bind(request).join();
          await _text(
            response,
            (a + b + (int.tryParse(body.trim()) ?? 0)).toString(),
          );
        } else {
          await _text(response, (a + b).toString());
        }
        return;
      }
      if (path == '/echo' && method == 'POST') {
        final builder = BytesBuilder(copy: false);
        await request.forEach(builder.add);
        final body = builder.takeBytes();
        response.statusCode = HttpStatus.ok;
        response.headers.contentLength = body.length;
        response.add(body);
        await response.close();
        return;
      }
      if (path == '/parse' && method == 'POST') {
        var length = 0;
        await request.forEach((chunk) => length += chunk.length);
        await _text(response, length.toString());
        return;
      }
      if (path == '/pipeline' && method == 'GET') {
        await _text(response, 'ok');
        return;
      }
      if (path.startsWith('/delay/') && method == 'GET') {
        final ms = max(0, int.tryParse(path.substring('/delay/'.length)) ?? 0);
        await Future<void>.delayed(Duration(milliseconds: ms));
        await _text(response, ms.toString());
        return;
      }
      if (path.startsWith('/json/') && method == 'GET') {
        final count = int.tryParse(path.substring('/json/'.length)) ?? 0;
        final m = _intParam(request, 'm', fallback: 1);
        final items = dataset.take(count, m);
        await _json(response, <String, Object?>{
          'items': items,
          'count': items.length,
        });
        return;
      }
      if (path == '/spec' && method == 'GET') {
        await _text(response, 'spec ok');
        return;
      }
      if (path == '/spec' && method == 'OPTIONS') {
        await request.drain<void>();
        response.headers.set('Allow', 'GET, HEAD, POST, OPTIONS');
        await _text(response, '');
        return;
      }
      if (path == '/spec' && method == 'POST') {
        final builder = BytesBuilder(copy: false);
        await request.forEach(builder.add);
        response
          ..statusCode = HttpStatus.ok
          ..add(builder.takeBytes());
        await response.close();
        return;
      }
      if (path == '/spec/headers') {
        await request.drain<void>();
        final out = StringBuffer();
        request.headers.forEach((name, values) {
          out.writeln('$name: ${values.join(', ')}');
        });
        await _text(response, out.toString());
        return;
      }
      if (path.startsWith('/static/') && method == 'GET') {
        await _static(request, path.substring('/static/'.length));
        return;
      }

      await _text(response, 'not found', status: HttpStatus.notFound);
    } catch (_) {
      try {
        response.statusCode = HttpStatus.internalServerError;
        await response.close();
      } catch (_) {
        // Connection already gone; nothing to surface.
      }
    }
  }

  Future<void> _static(HttpRequest request, String relative) async {
    final response = request.response;
    // Strip any traversal: only plain file names under staticDir resolve.
    final safe = relative
        .split('/')
        .where((s) => s.isNotEmpty && s != '.' && s != '..')
        .join('/');
    if (safe.isEmpty) {
      await _text(response, 'not found', status: HttpStatus.notFound);
      return;
    }
    final accept =
        request.headers.value(HttpHeaders.acceptEncodingHeader) ?? '';
    File? file;
    var encoding = '';
    if (accept.contains('br')) {
      final candidate = File('$staticDir/$safe.br');
      if (await candidate.exists()) {
        file = candidate;
        encoding = 'br';
      }
    }
    if (file == null && accept.contains('gzip')) {
      final candidate = File('$staticDir/$safe.gz');
      if (await candidate.exists()) {
        file = candidate;
        encoding = 'gzip';
      }
    }
    file ??= File('$staticDir/$safe');
    if (!await file.exists()) {
      await _text(response, 'not found', status: HttpStatus.notFound);
      return;
    }
    final ext = safe.contains('.') ? safe.split('.').last : '';
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = ContentType.parse(
      _contentTypes[ext] ?? 'application/octet-stream',
    );
    if (encoding.isNotEmpty) {
      response.headers.set(HttpHeaders.contentEncodingHeader, encoding);
    }
    response.contentLength = await file.length();
    await response.addStream(file.openRead());
    await response.close();
  }

  int _intParam(HttpRequest request, String name, {int fallback = 0}) =>
      int.tryParse(request.uri.queryParameters[name] ?? '') ?? fallback;

  Future<void> _text(
    HttpResponse response,
    String body, {
    int status = HttpStatus.ok,
  }) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.text;
    final bytes = utf8.encode(body);
    response.contentLength = bytes.length;
    response.add(bytes);
    await response.close();
  }

  Future<void> _json(
    HttpResponse response,
    Map<String, Object?> payload,
  ) async {
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = ContentType.json;
    final bytes = utf8.encode(jsonEncode(payload));
    response.contentLength = bytes.length;
    response.add(bytes);
    await response.close();
  }
}
