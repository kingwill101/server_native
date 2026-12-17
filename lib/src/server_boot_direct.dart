part of 'server_boot.dart';

/// Handles a direct bridge request in compact payload form.
Future<_BridgeHandleFrameResult> _handleDirectPayload(
  NativeDirectHandler handler,
  Uint8List payload,
) async {
  try {
    final requestView = _DirectPayloadRequestView.parse(payload);
    final request = NativeDirectRequest._fromPayload(
      requestView,
      _lazyDirectPayloadBodyStream(requestView),
    );
    final response = await handler(request);
    if (response.encodedBridgePayload != null) {
      return _BridgeHandleFrameResult.encoded(response.encodedBridgePayload!);
    }
    if (response.bodyBytes != null) {
      return _BridgeHandleFrameResult.frame(
        BridgeResponseFrame(
          status: response.status,
          headers: response.headers,
          bodyBytes: response.bodyBytes!,
        ),
      );
    }
    final bodyBytes = await _collectDirectBodyBytes(response.body);
    return _BridgeHandleFrameResult.frame(
      BridgeResponseFrame(
        status: response.status,
        headers: response.headers,
        bodyBytes: bodyBytes,
      ),
    );
  } catch (error, stack) {
    stderr.writeln('[server_native] direct handler error: $error\n$stack');
    return _BridgeHandleFrameResult.frame(_internalServerErrorFrame(error));
  }
}

/// Lazily projects direct request payload bytes into a body stream.
Stream<Uint8List> _lazyDirectPayloadBodyStream(
  _DirectPayloadRequestView requestView,
) {
  return _DirectPayloadBodyStream(requestView);
}

/// Handles streamed direct requests and emits response start/chunk callbacks.
Future<void> _handleDirectStream(
  NativeDirectHandler handler, {
  required BridgeRequestFrame frame,
  required Stream<Uint8List> bodyStream,
  required FutureOr<void> Function(BridgeResponseFrame frame) onResponseStart,
  required FutureOr<void> Function(Uint8List chunkBytes) onResponseChunk,
  void Function(BridgeDetachedSocket detachedSocket)? onDetachedSocket,
  bool bufferUntilClose = false,
}) async {
  // bufferUntilClose only applies to the streaming-response path;
  // direct responses are already complete when the handler returns.
  var responseStarted = false;
  try {
    final request = _toDirectRequest(frame, bodyStream);
    final response = await handler(request);
    if (response.encodedBridgePayload != null) {
      final decoded = BridgeResponseFrame.decodePayload(
        response.encodedBridgePayload!,
      );
      await onResponseStart(
        BridgeResponseFrame(
          status: decoded.status,
          headers: decoded.headers,
          bodyBytes: Uint8List(0),
        ),
      );
      responseStarted = true;
      if (decoded.bodyBytes.isNotEmpty) {
        await onResponseChunk(decoded.bodyBytes);
      }
      return;
    }
    await onResponseStart(
      BridgeResponseFrame(
        status: response.status,
        headers: response.headers,
        bodyBytes: Uint8List(0),
      ),
    );
    responseStarted = true;

    if (response.bodyBytes != null) {
      if (response.bodyBytes!.isNotEmpty) {
        await onResponseChunk(response.bodyBytes!);
      }
      return;
    }

    var totalBytes = 0;
    await for (final chunk
        in response.body ?? const Stream<Uint8List>.empty()) {
      if (chunk.isEmpty) {
        continue;
      }
      totalBytes += chunk.length;
      if (totalBytes > _maxBridgeBodyBytes) {
        throw FormatException('direct response body too large: $totalBytes');
      }
      await onResponseChunk(chunk);
    }
  } catch (error, stack) {
    if (responseStarted) {
      rethrow;
    }
    stderr.writeln(
      '[server_native] direct stream handler error: $error\n$stack',
    );
    final errorResponse = _internalServerErrorFrame(error);
    await onResponseStart(
      BridgeResponseFrame(
        status: errorResponse.status,
        headers: errorResponse.headers,
        bodyBytes: Uint8List(0),
      ),
    );
    if (errorResponse.bodyBytes.isNotEmpty) {
      await onResponseChunk(errorResponse.bodyBytes);
    }
  }
}

/// Converts a bridge frame/body stream pair into a [NativeDirectRequest].
NativeDirectRequest _toDirectRequest(
  BridgeRequestFrame frame,
  Stream<Uint8List> bodyStream,
) {
  return NativeDirectRequest._fromFrame(frame, bodyStream);
}

/// Builds a request URI from bridge request primitives.
Uri _buildDirectUri({
  required String scheme,
  required String authority,
  required String path,
  required String query,
}) {
  final parsed = _splitDirectAuthority(authority);
  return Uri(
    scheme: scheme.isEmpty ? 'http' : scheme,
    host: parsed.host.isEmpty ? '127.0.0.1' : parsed.host,
    port: parsed.port,
    path: path.isEmpty ? '/' : path,
    query: query.isEmpty ? null : query,
  );
}

/// Parsed host/port authority tuple.
final class _DirectAuthority {
  const _DirectAuthority({required this.host, required this.port});

  final String host;
  final int? port;
}

/// Splits an authority string into host/optional port.
_DirectAuthority _splitDirectAuthority(String authority) {
  if (authority.isEmpty) {
    return const _DirectAuthority(host: '127.0.0.1', port: null);
  }

  if (authority.startsWith('[')) {
    final end = authority.indexOf(']');
    if (end > 0) {
      final host = authority.substring(1, end);
      final suffix = authority.substring(end + 1);
      if (suffix.startsWith(':')) {
        final parsedPort = int.tryParse(suffix.substring(1));
        if (parsedPort != null) {
          return _DirectAuthority(host: host, port: parsedPort);
        }
      }
      return _DirectAuthority(host: host, port: null);
    }
  }

  final firstColon = authority.indexOf(':');
  final lastColon = authority.lastIndexOf(':');
  if (firstColon != -1 && firstColon == lastColon) {
    final host = authority.substring(0, firstColon);
    final parsedPort = int.tryParse(authority.substring(firstColon + 1));
    if (parsedPort != null) {
      return _DirectAuthority(host: host, port: parsedPort);
    }
  }

  return _DirectAuthority(host: authority, port: null);
}

/// Collects response body chunks into a single byte buffer.
Future<Uint8List> _collectDirectBodyBytes(Stream<Uint8List>? bodyStream) async {
  if (bodyStream == null) {
    return Uint8List(0);
  }
  final builder = BytesBuilder(copy: false);
  var total = 0;
  await for (final chunk in bodyStream) {
    if (chunk.isEmpty) {
      continue;
    }
    total += chunk.length;
    if (total > _maxBridgeBodyBytes) {
      throw FormatException('direct response body too large: $total');
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
}

/// Creates a generic 500 response frame for uncaught direct handler failures.
BridgeResponseFrame _internalServerErrorFrame(Object error) {
  return BridgeResponseFrame(
    status: HttpStatus.internalServerError,
    headers: const <MapEntry<String, String>>[
      MapEntry(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8'),
    ],
    bodyBytes: Uint8List.fromList(utf8.encode('direct handler error: $error')),
  );
}

/// Encodes a `400 Bad Request` bridge payload for direct payload parsing errors.
Uint8List _encodeDirectBadRequestPayload(Object error) {
  return BridgeResponseFrame(
    status: HttpStatus.badRequest,
    headers: const <MapEntry<String, String>>[],
    bodyBytes: Uint8List.fromList(
      utf8.encode('invalid bridge request: $error'),
    ),
  ).encodePayload();
}
