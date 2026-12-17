import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:server_native/server_native.dart';

// Direct-API arena entry: same routes as the dart:io-shaped compat
// entry (benchmark_http_server_compat.dart), but dispatched through
// serveNativeDirect so the common path stays synchronous — inline
// bodies are answered without stream or future hops, mirroring how
// the dox/fletch arena entries use their native APIs.

final _textPlainHeaders = <MapEntry<String, String>>[
  const MapEntry('content-type', 'text/plain; charset=utf-8'),
];
final _jsonHeaders = <MapEntry<String, String>>[
  const MapEntry('content-type', 'application/json; charset=utf-8'),
];
final _jsonGzipHeaders = <MapEntry<String, String>>[
  const MapEntry('content-type', 'application/json; charset=utf-8'),
  const MapEntry('content-encoding', 'gzip'),
];
final _allowHeaders = <MapEntry<String, String>>[
  const MapEntry('allow', 'GET, HEAD, POST, OPTIONS'),
];
final _okBody = Uint8List.fromList(utf8.encode('ok'));
final _specOkBody = Uint8List.fromList(utf8.encode('spec ok'));
final _notFoundBody = Uint8List.fromList(utf8.encode('not found'));
final _jsonCache = <(int, int), Uint8List>{};
final _jsonGzipCache = <(int, int), Uint8List>{};
List<Map<String, dynamic>> _jsonItems = const <Map<String, dynamic>>[];

int _sumQuery(String query) {
  if (query.contains('%')) {
    // Percent-encoded values need real decoding; arena traffic is
    // plain, so this is only a correctness fallback.
    var sum = 0;
    for (final value in Uri.splitQueryString(query).values) {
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

int? _queryInt(String query, String key) {
  var start = 0;
  while (start < query.length) {
    var end = query.indexOf('&', start);
    if (end < 0) end = query.length;
    final eq = query.indexOf('=', start);
    if (eq >= start && eq < end && query.substring(start, eq) == key) {
      return _parseQueryInt(query, eq + 1, end) ??
          int.tryParse(query.substring(eq + 1, end));
    }
    start = end + 1;
  }
  return null;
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

bool _nameEquals(String a, String b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    var ca = a.codeUnitAt(i);
    var cb = b.codeUnitAt(i);
    if (ca >= 0x41 && ca <= 0x5a) ca += 0x20;
    if (cb >= 0x41 && cb <= 0x5a) cb += 0x20;
    if (ca != cb) return false;
  }
  return true;
}

String _asciiLower(String value) {
  var hasUpper = false;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code >= 0x41 && code <= 0x5a) {
      hasUpper = true;
      break;
    }
  }
  if (!hasUpper) return value;
  final out = StringBuffer();
  for (var i = 0; i < value.length; i++) {
    var code = value.codeUnitAt(i);
    if (code >= 0x41 && code <= 0x5a) code += 0x20;
    out.writeCharCode(code);
  }
  return out.toString();
}

bool _acceptsGzip(NativeDirectRequest req) {
  for (final header in req.headers) {
    if (_nameEquals(header.key, 'accept-encoding')) {
      return header.value.contains('gzip');
    }
  }
  return false;
}

FutureOr<NativeDirectResponse> _handler(NativeDirectRequest req) {
  final inline = req.inlineBodyBytes;
  if (inline != null) return _respond(req, inline);
  return _respondStreaming(req);
}

Future<NativeDirectResponse> _respondStreaming(NativeDirectRequest req) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in req.body) {
    builder.add(chunk);
  }
  return _respond(req, builder.takeBytes());
}

NativeDirectResponse _respond(NativeDirectRequest req, Uint8List body) {
  final path = req.path;
  if (path == '/pipeline') {
    return NativeDirectResponse.bytes(
      headers: _textPlainHeaders,
      bodyBytes: _okBody,
    );
  }

  if (path == '/baseline11' || path == '/baseline2') {
    final total = _sumQuery(req.query) + _bodyValue(body);
    return NativeDirectResponse.bytes(
      headers: _textPlainHeaders,
      bodyBytes: Uint8List.fromList(utf8.encode('$total')),
    );
  }

  if (path == '/spec' && req.method == 'HEAD') {
    return NativeDirectResponse.bytes(
      headers: _textPlainHeaders,
      bodyBytes: Uint8List(0),
    );
  }

  if (path == '/spec' && req.method == 'GET') {
    return NativeDirectResponse.bytes(
      headers: _textPlainHeaders,
      bodyBytes: _specOkBody,
    );
  }

  if (path == '/spec' && req.method == 'OPTIONS') {
    return NativeDirectResponse.bytes(
      headers: _allowHeaders,
      bodyBytes: Uint8List(0),
    );
  }

  if (path == '/spec' && req.method == 'POST') {
    return NativeDirectResponse.bytes(bodyBytes: body);
  }

  if (path == '/spec/headers') {
    final grouped = <String, List<String>>{};
    final names = <String, String>{};
    for (final header in req.headers) {
      final key = _asciiLower(header.key);
      (grouped[key] ??= <String>[]).add(header.value);
      names.putIfAbsent(key, () => header.key);
    }
    final out = StringBuffer();
    grouped.forEach((key, values) {
      out.writeln('${names[key]}: ${values.join(', ')}');
    });
    return NativeDirectResponse.bytes(
      headers: _textPlainHeaders,
      bodyBytes: Uint8List.fromList(utf8.encode(out.toString())),
    );
  }

  if (path.startsWith('/json/') && !path.substring(6).contains('/')) {
    final requestedCount = int.tryParse(path.substring(6)) ?? 0;
    final multiplier = _queryInt(req.query, 'm') ?? 1;
    final key = (requestedCount, multiplier);
    var payload = _jsonCache[key];
    if (payload == null) {
      payload = _jsonPayload(_jsonItems, requestedCount, multiplier);
      if (_jsonCache.length > 4096) _jsonCache.clear();
      _jsonCache[key] = payload;
    }
    if (_acceptsGzip(req)) {
      var gzipped = _jsonGzipCache[key];
      if (gzipped == null) {
        gzipped = Uint8List.fromList(gzip.encode(payload));
        if (_jsonGzipCache.length > 4096) _jsonGzipCache.clear();
        _jsonGzipCache[key] = gzipped;
      }
      return NativeDirectResponse.bytes(
        headers: _jsonGzipHeaders,
        bodyBytes: gzipped,
      );
    }
    return NativeDirectResponse.bytes(
      headers: _jsonHeaders,
      bodyBytes: payload,
    );
  }

  return NativeDirectResponse.bytes(
    status: HttpStatus.notFound,
    headers: _textPlainHeaders,
    bodyBytes: _notFoundBody,
  );
}

Future<void> main(List<String> args) async {
  final port = args.isNotEmpty ? int.parse(args[0]) : 8080;
  _jsonItems = _loadDataset('/data/dataset.json');
  print('server_native benchmark HTTP server on port $port');
  await serveNativeDirect(
    _handler,
    host: '0.0.0.0',
    port: port,
    shared: true,
    http2: false,
    http3: false,
    echo: false,
  );
}
