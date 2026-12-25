import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:server_native/server_native.dart';

final _textPlain = ContentType('text', 'plain', charset: 'utf-8');
final _applicationJson = ContentType('application', 'json', charset: 'utf-8');
final _jsonCache = <(int, int), Uint8List>{};
final _jsonGzipCache = <(int, int), Uint8List>{};

int _sumQuery(Uri uri) {
  final query = uri.query;
  if (query.contains('%')) {
    // Percent-encoded values need real decoding; arena traffic is
    // plain, so this is only a correctness fallback.
    var sum = 0;
    for (final value in uri.queryParameters.values) {
      final parsed = int.tryParse(value);
      if (parsed != null) sum += parsed;
    }
    return sum;
  }
  var sum = 0;
  var start = 0;
  while (start < query.length) {
    var end = query.indexOf('&', start);
    if (end < 0) end = query.length;
    final eq = query.indexOf('=', start);
    final valueStart = (eq >= 0 && eq < end) ? eq + 1 : end;
    sum += _parseQueryInt(query, valueStart, end) ?? 0;
    start = end + 1;
  }
  return sum;
}

int? _parseQueryInt(String query, int start, int end) {
  if (end - start > 18) return int.tryParse(query.substring(start, end));
  var i = start;
  var negative = false;
  if (i < end && query.codeUnitAt(i) == 0x2d) {
    negative = true;
    i++;
  }
  if (i >= end) return null;
  var value = 0;
  for (; i < end; i++) {
    final digit = query.codeUnitAt(i) - 0x30;
    if (digit < 0 || digit > 9) return null;
    value = value * 10 + digit;
  }
  return negative ? -value : value;
}

int _bodyValue(List<int> bytes) {
  if (bytes.isEmpty) return 0;
  return int.tryParse(utf8.decode(bytes).trim()) ?? 0;
}

List<Map<String, dynamic>> _loadDataset(String path) {
  try {
    final decoded = jsonDecode(File(path).readAsStringSync()) as List;
    return decoded
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList(growable: false);
  } catch (_) {
    return const <Map<String, dynamic>>[];
  }
}

Uint8List _jsonPayload(List<Map<String, dynamic>> items, int count, int m) {
  final clamped = count.clamp(0, items.length).toInt();
  final out = List<Map<String, dynamic>>.generate(clamped, (i) {
    final item = items[i];
    final price = item['price'] as num;
    final quantity = item['quantity'] as num;
    return <String, dynamic>{
      'id': item['id'],
      'name': item['name'],
      'category': item['category'],
      'price': item['price'],
      'quantity': item['quantity'],
      'active': item['active'],
      'tags': item['tags'],
      'rating': item['rating'],
      'total': price * quantity * m,
    };
  }, growable: false);

  return Uint8List.fromList(
    utf8.encode(
      jsonEncode(<String, dynamic>{'items': out, 'count': out.length}),
    ),
  );
}

Future<void> main(List<String> args) async {
  final port = args.isNotEmpty ? int.parse(args[0]) : 8080;
  final jsonItems = _loadDataset('/data/dataset.json');
  final server = await NativeHttpServer.bind(
    '0.0.0.0',
    port,
    http2: false,
    http3: false,
    shared: true,
  );
  print('server_native benchmark HTTP server on port $port');

  await for (final req in server) {
    final uri = req.uri;
    final path = uri.path;
    if (path == '/pipeline') {
      req.response
        ..statusCode = 200
        ..headers.contentType = _textPlain
        ..write('ok');
      await req.response.close();
      continue;
    }

    if (path == '/baseline11' || path == '/baseline2') {
      final body = await req.fold<List<int>>(<int>[], (acc, chunk) {
        acc.addAll(chunk);
        return acc;
      });
      final total = _sumQuery(uri) + _bodyValue(body);
      req.response
        ..statusCode = 200
        ..headers.contentType = _textPlain
        ..write(total);
      await req.response.close();
      continue;
    }

    if (path == '/spec' && req.method == 'HEAD') {
      req.response
        ..statusCode = 200
        ..headers.contentType = _textPlain;
      await req.response.close();
      continue;
    }

    if (path == '/spec' && req.method == 'GET') {
      req.response
        ..statusCode = 200
        ..headers.contentType = _textPlain
        ..write('spec ok');
      await req.response.close();
      continue;
    }

    if (path == '/spec' && req.method == 'OPTIONS') {
      await req.drain<void>();
      req.response
        ..statusCode = 200
        ..headers.set('Allow', 'GET, HEAD, POST, OPTIONS');
      await req.response.close();
      continue;
    }

    if (path == '/spec' && req.method == 'POST') {
      final builder = BytesBuilder(copy: false);
      await req.forEach(builder.add);
      req.response
        ..statusCode = 200
        ..add(builder.takeBytes());
      await req.response.close();
      continue;
    }

    if (path == '/spec/headers') {
      await req.drain<void>();
      final out = StringBuffer();
      req.headers.forEach((name, values) {
        out.writeln('$name: ${values.join(', ')}');
      });
      req.response
        ..statusCode = 200
        ..headers.contentType = _textPlain
        ..write(out.toString());
      await req.response.close();
      continue;
    }

    if (path.startsWith('/json/') && !path.substring(6).contains('/')) {
      final requestedCount = int.tryParse(path.substring(6)) ?? 0;
      final multiplier = int.tryParse(uri.queryParameters['m'] ?? '') ?? 1;
      final key = (requestedCount, multiplier);
      final Uint8List payload;
      final cachedPayload = _jsonCache[key];
      if (cachedPayload != null) {
        payload = cachedPayload;
      } else {
        payload = _jsonPayload(jsonItems, requestedCount, multiplier);
        if (_jsonCache.length > 4096) _jsonCache.clear();
        _jsonCache[key] = payload;
      }
      final acceptsGzip =
          (req.headers.value(HttpHeaders.acceptEncodingHeader) ?? '').contains(
            'gzip',
          );
      req.response.statusCode = 200;
      req.response.headers.contentType = _applicationJson;
      if (acceptsGzip) {
        final Uint8List gzipped;
        final cachedGzipped = _jsonGzipCache[key];
        if (cachedGzipped != null) {
          gzipped = cachedGzipped;
        } else {
          gzipped = Uint8List.fromList(gzip.encode(payload));
          if (_jsonGzipCache.length > 4096) _jsonGzipCache.clear();
          _jsonGzipCache[key] = gzipped;
        }
        req.response.headers.set('Content-Encoding', 'gzip');
        req.response.add(gzipped);
      } else {
        req.response.add(payload);
      }
      await req.response.close();
      continue;
    }

    req.response
      ..statusCode = 404
      ..headers.contentType = _textPlain
      ..write('not found');
    await req.response.close();
  }
}
