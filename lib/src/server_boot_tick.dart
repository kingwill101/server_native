part of 'server_boot.dart';

/// Synchronous tick drain for the direct path. This is the only
/// HTTP/1.1 direct serving path (plaintext and TLS alike).
///
/// One reactor per server is ticked on this isolate: handlers run
/// concurrently as soon as the head parses — bodies already buffered
/// ride inline, later bytes stream through readChunk pulls into sync
/// controllers (credit-bounded in native memory). Each response is
/// serialized to full wire bytes in Dart and handed back with one
/// respond call. When a tick reports no pending work the waiter is
/// armed and its wakeup port drives the next drain.

/// One fresh tick exchange: [streamedBody] is non-null when the body
/// arrives incrementally (pull-fed); null means the inline body in the
/// view is complete. [feed] is the pull feed behind [streamedBody]
/// when one exists (HttpServer exchanges always carry one so a later
/// detach can keep pulling tunnel bytes). The future completes when
/// the exchange is done.
typedef _TickExchangeHandler = Future<void> Function(
  ffi.Pointer<TickExchangeView> viewPtr,
  TickExchangeView view,
  Stream<Uint8List>? streamedBody, {
  _TickBodyFeed? feed,
});

/// Starts the tick drain for [proxy]. The transport owns the reactor
/// and its wake port; both are torn down by transport close, which
/// also makes later handler completions skip their respond call.
void _startTickDrain(
  NativeProxyServer proxy, {
  required _TickExchangeHandler onExchange,
  required void Function()? onSocketOpened,
  required void Function()? onRequestStarted,
  required void Function()? onRequestCompleted,
  required void Function()? onSocketClosed,
  // HttpServer exchanges attach a pull feed even for inline bodies:
  // a detach mid-exchange keeps pulling post-body tunnel bytes.
  bool feedAlways = false,
}) {
  final reactor = proxy.createTickReactor();
  var draining = false;
  // Streamed exchanges awaiting more body bytes, by connection slot
  // (the request id guards slot reuse). A re-ready view whose slot
  // holds a feed for the same request id is a body-progress wakeup,
  // not a new dispatch.
  final feeds = List<_TickBodyFeed?>.filled(2048, null);
  final feedIds = List<int>.filled(2048, -1);

  Future<void> drain() async {
    if (draining || proxy.isClosed) return;
    draining = true;
    try {
      var batches = 0;
      while (!proxy.isClosed) {
        final (count: viewCount, pending: pending) = proxy.tickReactor(
          reactor,
          waitUs: 0,
          maxViews: 256,
        );
        for (var viewIndex = 0; viewIndex < viewCount; viewIndex++) {
          final viewPtr = proxy.tickViewAt(viewIndex);
          final viewRef = viewPtr.ref;
          final requestId = viewRef.requestId;
          final slot = (viewRef.bits >> TickBits.slot) & 0x7ff;
          final existingFeed = feeds[slot];
          if (existingFeed != null && feedIds[slot] == requestId) {
            _pullTickBody(proxy, viewPtr, existingFeed);
            if (existingFeed.isDone) feeds[slot] = null;
            continue;
          }
          final streamed = ((viewRef.bits >> TickBits.bodyStreamed) & 1) != 0;
          _TickBodyFeed? feed;
          Stream<Uint8List>? streamedBody;
          if (streamed || feedAlways) {
            feed = _TickBodyFeed(detachCapable: feedAlways);
            feeds[slot] = feed;
            feedIds[slot] = requestId;
            streamedBody = feed.controller.stream;
          }
          onSocketOpened?.call();
          onRequestStarted?.call();
          unawaited(
            _runTickExchange(
              onExchange,
              viewPtr,
              viewRef,
              streamedBody,
              feed,
              feeds,
              feedIds,
              slot,
              requestId,
              onRequestCompleted,
              onSocketClosed,
            ),
          );
          if (feed != null) _pullTickBody(proxy, viewPtr, feed);
        }
        if (!pending) {
          proxy.armTickReactor(reactor);
          break;
        }
        if (++batches == 64) {
          batches = 0;
          await Future<void>.delayed(Duration.zero);
        }
      }
    } catch (error, stack) {
      stderr.writeln('[server_native] tick drain failed: $error\n$stack');
    } finally {
      draining = false;
    }
  }

  proxy.tickWakeupHandler = () => unawaited(drain());
  unawaited(drain());
}

/// Runs one dispatched exchange to completion, then settles counters
/// and the body feed. One async frame instead of a
/// sync/whenComplete/catchError chain per exchange.
Future<void> _runTickExchange(
  _TickExchangeHandler onExchange,
  ffi.Pointer<TickExchangeView> viewPtr,
  TickExchangeView view,
  Stream<Uint8List>? streamedBody,
  _TickBodyFeed? feed,
  List<_TickBodyFeed?> feeds,
  List<int> feedIds,
  int slot,
  int requestId,
  void Function()? onRequestCompleted,
  void Function()? onSocketClosed,
) async {
  try {
    await onExchange(viewPtr, view, streamedBody, feed: feed);
  } catch (error, stack) {
    stderr.writeln('[server_native] tick exchange failed: $error\n$stack');
  } finally {
    onRequestCompleted?.call();
    onSocketClosed?.call();
    if (feed != null) {
      if (feedIds[slot] == requestId) feeds[slot] = null;
      feed.finish();
    }
  }
}

/// Runs one tick exchange through [handler] and responds once with the
/// serialized wire response. The view is snapshotted synchronously;
/// after the handler await the view pointer is only passed back to
/// respond, guarded by the closed check (no await between check and
/// the synchronous FFI respond, so a concurrent close cannot free the
/// reactor in between).
Future<void> _handleTickExchange(
  NativeProxyServer proxy,
  NativeDirectHandler handler,
  ffi.Pointer<TickExchangeView> viewPtr,
  TickExchangeView view, {
  Stream<Uint8List>? streamedBody,
  _TickBodyFeed? feed,
  int http3Port = 0,
}) async {
  final keepAlive = ((view.bits >> TickBits.keepAlive) & 1) != 0;
  final request = _tickRequestFromView(view, streamedBody: streamedBody);
  BridgeResponseFrame frame;
  try {
    final response = await handler(request);
    if (response.body != null &&
        response.encodedBridgePayload == null &&
        (view.bits & 0xff) != TickMethod.head &&
        _tickStatusAllowsBody(response.status)) {
      await _streamTickResponse(
        proxy,
        viewPtr,
        response,
        keepAlive: keepAlive,
        http10: ((view.bits >> TickBits.version) & 0xff) == 0,
        http3Port: http3Port,
      );
      return;
    }
    final encoded = response.encodedBridgePayload;
    if (encoded != null) {
      frame = BridgeResponseFrame.decodePayload(encoded);
    } else if (response.bodyBytes != null) {
      frame = BridgeResponseFrame(
        status: response.status,
        headers: response.headers,
        bodyBytes: response.bodyBytes!,
      );
    } else {
      frame = await _tickFrameFromResponse(response);
    }
  } catch (error, stack) {
    stderr.writeln('[server_native] tick handler error: $error\n$stack');
    frame = _internalServerErrorFrame(error);
  }
  if (proxy.isClosed) return;
  final serialized = _serializeTickWire(
    frame,
    keepAlive: keepAlive,
    http3Port: http3Port,
  );
  proxy.respondTickReactor(
    viewPtr,
    serialized.wire,
    !keepAlive || serialized.handlerClose,
  );
}

/// Streams a handler response body as native-framed chunks without
/// collecting it: head first, then one respond per chunk, then the
/// terminator. A mid-stream error terminates the chunked body cleanly
/// (the client sees a truncated response) after logging, mirroring
/// the queued path where chunks already sent cannot be unsent.
Future<void> _streamTickResponse(
  NativeProxyServer proxy,
  ffi.Pointer<TickExchangeView> viewPtr,
  NativeDirectResponse response, {
  required bool keepAlive,
  required bool http10,
  int http3Port = 0,
}) async {
  final head = _tickHead(
    response.status,
    response.headers,
    keepAlive: keepAlive,
    http10: http10,
    suppressBody: false,
    http3Port: http3Port,
  );
  if (proxy.isClosed) return;
  proxy.respondTickStart(
    viewPtr,
    head.wire,
    !head.effectiveKeepAlive,
    chunked: head.chunked,
  );
  var total = 0;
  try {
    await for (final chunk in response.body!) {
      if (chunk.isEmpty) continue;
      total += chunk.length;
      if (total > _maxBridgeBodyBytes) {
        throw FormatException('direct response body too large: $total');
      }
      if (proxy.isClosed) return;
      proxy.respondTickChunk(viewPtr, chunk);
    }
  } catch (error, stack) {
    stderr.writeln('[server_native] tick stream handler error: $error\n$stack');
  }
  if (!proxy.isClosed) proxy.respondTickEnd(viewPtr);
}

/// Materializes a direct request from a tick view. Head fields are
/// copied out synchronously (the view is only borrowed until
/// respond); inline bodies copy too, while [streamedBody] (early
/// dispatch) replaces the body with the pull-fed stream.
NativeDirectRequest _tickRequestFromView(
  TickExchangeView view, {
  Stream<Uint8List>? streamedBody,
}) {
  final parts = _tickViewParts(view);
  final bodyLength = view.bodyLen;
  final bodyBytes =
      streamedBody != null || bodyLength == 0 || view.body == ffi.nullptr
      ? Uint8List(0)
      : Uint8List.fromList(view.body.asTypedList(bodyLength));

  return NativeDirectRequest._tick(
    method: parts.method,
    scheme: 'http',
    authority: parts.authority,
    path: parts.path,
    query: parts.query,
    protocol: parts.version == 0 ? '1.0' : '1.1',
    headers: UnmodifiableListView(parts.headers),
    inlineBodyBytes: streamedBody == null ? bodyBytes : null,
    body:
        streamedBody ??
        (bodyBytes.isEmpty
            ? const Stream<Uint8List>.empty()
            : Stream<Uint8List>.value(bodyBytes)),
  );
}

typedef _TickHeadParts = ({
  String method,
  String target,
  String path,
  String query,
  List<MapEntry<String, String>> headers,
  String authority,
  int version,
  bool persistentConnection,
  Uri? uri,
});

/// Per-slot memo of the last no-body-sized head and its decoded parts:
/// keep-alive clients repeat the same head bytes, and a byte match
/// (the only sound key) skips re-decoding every slice. Borrowed head
/// bytes are copied once on store; slot ids wrap at 2048 and stale
/// entries simply miss on compare, so sharing across reactors is safe.
final Map<int, (Uint8List, _TickHeadParts)> _tickHeadMemo = {};

bool _tickBytesEqual(Uint8List a, Uint8List b) {
  final da = ByteData.sublistView(a);
  final db = ByteData.sublistView(b);
  var i = 0;
  for (; i + 16 <= a.length; i += 16) {
    if (da.getUint64(i, Endian.little) != db.getUint64(i, Endian.little) ||
        da.getUint64(i + 8, Endian.little) !=
            db.getUint64(i + 8, Endian.little)) {
      return false;
    }
  }
  for (; i + 8 <= a.length; i += 8) {
    if (da.getUint64(i, Endian.little) != db.getUint64(i, Endian.little)) {
      return false;
    }
  }
  for (; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Connection info for one tick exchange, from the remote/local
/// addresses the reactor captured at admit time (getpeername/
/// getsockname). Built fresh per exchange: it is per-connection state,
/// so it must not ride the per-slot head memo. Expiry is armed here and
/// driven by the exchange handler when the connection closes.
BridgeConnectionInfo _tickConnectionInfo(TickExchangeView view) {
  final remotePort = (view.bits >> TickBits.remotePort) & 0xffff;
  final localPort = (view.bits >> TickBits.localPort) & 0xffff;
  final addrData = ByteData(16)
    ..setUint64(0, view.remoteAddrLow, Endian.little)
    ..setUint64(8, view.remoteAddrHigh, Endian.little);
  final raw = addrData.buffer.asUint8List();
  final v6 = ((view.bits >> TickBits.remoteV6) & 1) != 0;
  final InternetAddress remoteAddress;
  if (v6 &&
      raw[0] == 0 &&
      raw[1] == 0 &&
      raw[2] == 0 &&
      raw[3] == 0 &&
      raw[4] == 0 &&
      raw[5] == 0 &&
      raw[6] == 0 &&
      raw[7] == 0 &&
      raw[8] == 0 &&
      raw[9] == 0 &&
      raw[10] == 0xff &&
      raw[11] == 0xff) {
    // IPv4-mapped IPv6 peer: report the IPv4 address.
    remoteAddress = InternetAddress.fromRawAddress(
      Uint8List.fromList(raw.sublist(12, 16)),
    );
  } else if (v6) {
    remoteAddress = InternetAddress.fromRawAddress(Uint8List.fromList(raw));
  } else {
    remoteAddress = InternetAddress.fromRawAddress(
      Uint8List.fromList(raw.sublist(0, 4)),
    );
  }
  return BridgeConnectionInfo(
    remoteAddress: remoteAddress,
    remotePort: remotePort,
    localPort: localPort,
    expireOnClose: true,
  );
}

/// Head fields of a tick view, copied out synchronously.
_TickHeadParts _tickViewParts(TickExchangeView view) {
  final head = view.head.asTypedList(view.headLen);
  final slot = (view.bits >> TickBits.slot) & 0x7ff;
  final memo = _tickHeadMemo[slot];
  if (memo != null &&
      memo.$1.length == head.length &&
      _tickBytesEqual(memo.$1, head)) {
    return memo.$2;
  }

  String decodeSlice(int offset, int length) {
    final view = Uint8List.sublistView(head, offset, offset + length);
    // ASCII fast path: protocol tokens are overwhelmingly ASCII.
    var ascii = true;
    for (final byte in view) {
      if (byte >= 0x80) {
        ascii = false;
        break;
      }
    }
    return ascii
        ? String.fromCharCodes(view)
        : utf8.decode(view, allowMalformed: true);
  }

  final firstSpace = head.indexOf(0x20);
  final method = firstSpace < 0 ? '' : decodeSlice(0, firstSpace);
  final target = decodeSlice(view.targetOff, view.targetLen);

  final headers = <MapEntry<String, String>>[];
  var authority = '';
  for (var i = 0; i < view.headerCount; i++) {
    final slot = (view.headers + i).ref;
    final colon = head.indexOf(0x3a, slot.nameOff);
    final name = decodeSlice(
      slot.nameOff,
      (colon < 0 ? slot.nameOff : colon) - slot.nameOff,
    );
    final value = decodeSlice(slot.valueOff, slot.valueLen);
    if (authority.isEmpty && _equalsAsciiIgnoreCase(name, 'host')) {
      authority = value;
    }
    if (_equalsAsciiIgnoreCase(name, 'connection')) {
      // Mirror bridge_protocol.zig's frame encoding: Connection
      // values split into one entry per token (dart:io semantics),
      // empty/sentinel tokens dropped, one empty entry if none left.
      var emitted = false;
      for (final rawToken in value.split(',')) {
        final token = rawToken.trim();
        if (token.isEmpty ||
            _equalsAsciiIgnoreCase(
              token,
              '__server_native_empty_connection__',
            )) {
          continue;
        }
        headers.add(MapEntry(name, token));
        emitted = true;
      }
      if (!emitted) headers.add(MapEntry(name, ''));
      continue;
    }
    headers.add(MapEntry(name, value));
  }

  final queryIndex = target.indexOf('?');
  final path = queryIndex < 0 ? target : target.substring(0, queryIndex);
  final query = queryIndex < 0 ? '' : target.substring(queryIndex + 1);
  final version = (view.bits >> TickBits.version) & 0xff;
  var hasClose = false;
  var hasKeepAlive = false;
  for (final header in headers) {
    if (_equalsAsciiIgnoreCase(header.key, 'connection')) {
      if (_equalsAsciiIgnoreCase(header.value, 'close')) {
        hasClose = true;
      } else if (_equalsAsciiIgnoreCase(header.value, 'keep-alive')) {
        hasKeepAlive = true;
      }
    }
  }
  Uri? uri;
  try {
    uri = Uri.parse(query.isEmpty ? path : '$path?$query');
  } catch (_) {
    // Leave unparsed: the request uri getter re-parses (and throws
    // there) exactly as before.
    uri = null;
  }
  final parts = (
    method: method,
    target: target,
    path: path,
    query: query,
    headers: headers,
    authority: authority,
    version: version,
    persistentConnection: hasClose ? false : hasKeepAlive || version != 0,
    uri: uri,
  );
  if (head.length <= 512) {
    _tickHeadMemo[slot] = (Uint8List.fromList(head), parts);
  }
  return parts;
}

/// Inline body bytes of a tick view as a one-chunk stream (copied).
Stream<Uint8List> _tickInlineBodyStream(ffi.Pointer<TickExchangeView> viewPtr) {
  final view = viewPtr.ref;
  if (view.bodyLen == 0 || view.body == ffi.nullptr) {
    return const Stream<Uint8List>.empty();
  }
  return Stream<Uint8List>.value(
    Uint8List.fromList(view.body.asTypedList(view.bodyLen)),
  );
}

/// Mirrors the post-parse half of [_handleDirectPayload]: bytes,
/// streams, and pre-encoded payloads all become one response frame.
Future<BridgeResponseFrame> _tickFrameFromResponse(
  NativeDirectResponse response,
) async {
  final encoded = response.encodedBridgePayload;
  if (encoded != null) return BridgeResponseFrame.decodePayload(encoded);
  final bodyBytes =
      response.bodyBytes ?? await _collectDirectBodyBytes(response.body);
  return BridgeResponseFrame(
    status: response.status,
    headers: response.headers,
    bodyBytes: bodyBytes,
  );
}

final _tickEntryPrefixCache = Expando<Uint8List>();
final _tickEntryValueCache = Expando<Uint8List>();

int _putBytes(Uint8List out, int offset, Uint8List slice) {
  out.setRange(offset, offset + slice.length, slice);
  return offset + slice.length;
}

/// Serializes a response frame to full HTTP/1.1 wire bytes, mirroring
/// Zig's appendHttpResponse (proxy_http1.zig) so tick and queued modes
/// emit identical bytes: handler headers verbatim, content-length and
/// connection appended only when absent.
({Uint8List wire, bool handlerClose}) _serializeTickWire(
  BridgeResponseFrame frame, {
  required bool keepAlive,
  int http3Port = 0,
}) {
  final headers = frame.headers;
  final statusBytes = _tickStatusLineBytes(frame.status);
  var hasLength = false;
  var hasConnection = false;
  var hasAltSvc = false;
  var handlerClose = false;
  var total = statusBytes.length + 2 + frame.bodyBytes.length;
  for (final header in headers) {
    final key = header.key;
    final keyLength = key.length;
    if (keyLength == 14 &&
        (key == 'content-length' ||
            _equalsAsciiIgnoreCase(key, 'content-length'))) {
      hasLength = true;
    } else if (keyLength == 7 &&
        (key == 'alt-svc' || _equalsAsciiIgnoreCase(key, 'alt-svc'))) {
      hasAltSvc = true;
    } else if (keyLength == 10 &&
        (key == 'connection' || _equalsAsciiIgnoreCase(key, 'connection'))) {
      hasConnection = true;
      handlerClose = _tickHasCloseToken(header.value);
    }
    total +=
        (_tickEntryPrefixCache[header] ??= _tickHeaderPrefixBytes(key)).length +
        (_tickEntryValueCache[header] ??= _tickHeaderValueBytes(
          header.value,
        )).length +
        2;
  }
  Uint8List? lengthValueBytes;
  if (!hasLength) {
    lengthValueBytes = _tickHeaderValueBytes('${frame.bodyBytes.length}');
    total +=
        _tickHeaderPrefixBytes('content-length').length +
        lengthValueBytes.length +
        2;
  }
  if (!hasConnection) {
    total += (keepAlive ? _tickKeepAliveBytes : _tickCloseBytes).length;
  }
  Uint8List? altSvcBytes;
  if (http3Port > 0 && !hasAltSvc) {
    altSvcBytes = utf8.encode('alt-svc: h3=":$http3Port"; ma=86400\r\n');
    total += altSvcBytes.length;
  }
  final out = Uint8List(total);
  var offset = _putBytes(out, 0, statusBytes);
  for (final header in headers) {
    offset = _putBytes(
      out,
      offset,
      _tickEntryPrefixCache[header] ??= _tickHeaderPrefixBytes(header.key),
    );
    offset = _putBytes(
      out,
      offset,
      _tickEntryValueCache[header] ??= _tickHeaderValueBytes(header.value),
    );
    offset = _putBytes(out, offset, _tickCrlf);
  }
  if (!hasLength) {
    offset = _putBytes(out, offset, _tickHeaderPrefixBytes('content-length'));
    offset = _putBytes(out, offset, lengthValueBytes!);
    offset = _putBytes(out, offset, _tickCrlf);
  }
  if (!hasConnection) {
    offset = _putBytes(
      out,
      offset,
      keepAlive ? _tickKeepAliveBytes : _tickCloseBytes,
    );
  }
  if (altSvcBytes != null) {
    offset = _putBytes(out, offset, altSvcBytes);
  }
  offset = _putBytes(out, offset, _tickCrlf);
  _putBytes(out, offset, frame.bodyBytes);
  return (wire: out, handlerClose: handlerClose);
}

/// Allocation-free scan for a `close` token in a Connection value.
bool _tickHasCloseToken(String value) {
  const target = 'close';
  var start = 0;
  while (start < value.length) {
    var end = value.indexOf(',', start);
    if (end < 0) end = value.length;
    var a = start;
    var b = end;
    while (a < b && (value[a] == ' ' || value[a] == '\t')) {
      a++;
    }
    while (b > a && (value[b - 1] == ' ' || value[b - 1] == '\t')) {
      b--;
    }
    if (b - a == target.length) {
      var matches = true;
      for (var i = 0; i < target.length; i++) {
        var code = value.codeUnitAt(a + i);
        if (code >= 0x41 && code <= 0x5a) code += 32;
        if (code != target.codeUnitAt(i)) {
          matches = false;
          break;
        }
      }
      if (matches) return true;
    }
    start = end + 1;
  }
  return false;
}

/// Builds a streaming response head, mirroring the queued path's
/// ResponseWriter rules (proxy_http1.zig): handler transfer-encoding
/// is dropped; chunked framing is selected unless a content-length
/// was set, the body is suppressed (HEAD/1xx/204/304), or the request
/// was HTTP/1.0 (which then also forces close). Header casing and
/// order are preserved verbatim otherwise.
({Uint8List wire, bool effectiveKeepAlive, bool chunked}) _tickHead(
  int status,
  List<MapEntry<String, String>> headers, {
  required bool keepAlive,
  required bool http10,
  required bool suppressBody,
  int http3Port = 0,
}) {
  final buf = BytesBuilder(copy: false)..add(_tickStatusLineBytes(status));
  var hasLength = false;
  var hasConnection = false;
  var hasAltSvc = false;
  var effectiveKeepAlive = keepAlive;
  for (final header in headers) {
    final key = header.key;
    // Length dispatch first: bridge header names are usually already
    // normalized lowercase, so the ignore-case scan rarely runs.
    final keyLength = key.length;
    if (keyLength == 17 &&
        (key == 'transfer-encoding' ||
            _equalsAsciiIgnoreCase(key, 'transfer-encoding'))) {
      continue;
    } else if (keyLength == 7 &&
        (key == 'alt-svc' || _equalsAsciiIgnoreCase(key, 'alt-svc'))) {
      hasAltSvc = true;
    } else if (keyLength == 10 &&
        (key == 'connection' || _equalsAsciiIgnoreCase(key, 'connection'))) {
      hasConnection = true;
      if (_tickHasCloseToken(header.value)) {
        effectiveKeepAlive = false;
      }
    } else if (keyLength == 14 &&
        (key == 'content-length' ||
            _equalsAsciiIgnoreCase(key, 'content-length'))) {
      hasLength = true;
    }
    buf
      ..add(_tickHeaderPrefixBytes(header.key))
      ..add(_tickHeaderValueBytes(header.value))
      ..add(_tickCrlf);
  }
  final chunked = !hasLength && !suppressBody && !http10;
  if (!hasLength && !suppressBody && http10) {
    effectiveKeepAlive = false;
  }
  if (chunked) buf.add(_tickChunkedBytes);
  if (!hasConnection || (!hasLength && !suppressBody && http10)) {
    buf.add(effectiveKeepAlive ? _tickKeepAliveBytes : _tickCloseBytes);
  }
  // Mirror Zig advertiseHttp3: when an HTTP/3 listener is live and
  // the handler did not set alt-svc, advertise the server port.
  if (http3Port > 0 && !hasAltSvc) {
    buf.add(utf8.encode('alt-svc: h3=":$http3Port"; ma=86400\r\n'));
  }
  buf.add(_tickCrlf);
  return (
    wire: buf.takeBytes(),
    effectiveKeepAlive: effectiveKeepAlive,
    chunked: chunked,
  );
}

final Uint8List _tickCrlf = Uint8List.fromList('\r\n'.codeUnits);
final Uint8List _tickChunkedBytes = utf8.encode(
  'transfer-encoding: chunked\r\n',
);
final Uint8List _tickKeepAliveBytes = utf8.encode('connection: keep-alive\r\n');
final Uint8List _tickCloseBytes = utf8.encode('connection: close\r\n');
final Map<int, Uint8List> _tickStatusLineCache = {};
final Map<String, Uint8List> _tickHeaderPrefixCache = {};
final Map<String, Uint8List> _tickHeaderValueCache = {};

Uint8List _tickHeaderValueBytes(String value) {
  final cached = _tickHeaderValueCache[value];
  if (cached != null) return cached;
  if (_tickHeaderValueCache.length > 256) _tickHeaderValueCache.clear();
  final bytes = utf8.encode(value);
  _tickHeaderValueCache[value] = bytes;
  return bytes;
}

Uint8List _tickStatusLineBytes(int status) {
  return _tickStatusLineCache[status] ??= utf8.encode(
    'HTTP/1.1 $status ${_tickReasonPhrase(status)}\r\n',
  );
}

Uint8List _tickHeaderPrefixBytes(String key) {
  final cached = _tickHeaderPrefixCache[key];
  if (cached != null) return cached;
  if (_tickHeaderPrefixCache.length > 128) _tickHeaderPrefixCache.clear();
  final bytes = utf8.encode('$key: ');
  _tickHeaderPrefixCache[key] = bytes;
  return bytes;
}

/// Whether a response to this exchange carries no body, per the
/// ResponseWriter suppression rule (HEAD method or 1xx/204/304).
bool _tickSuppressBody(ffi.Pointer<TickExchangeView> viewPtr, int status) {
  final view = viewPtr.ref;
  return (view.bits & 0xff) == TickMethod.head ||
      status < 200 ||
      status == 204 ||
      status == 304;
}

/// Whether a streamed response may carry a body (mirrors the native
/// suppression rule for HEAD/1xx/204/304, checked Dart-side so such
/// responses take the collected path where suppression already works).
bool _tickStatusAllowsBody(int status) =>
    status != 204 && status != 304 && !(status >= 100 && status < 200);

/// Reason phrases mirroring proxy_http1.zig's reason() table.
String _tickReasonPhrase(int status) => switch (status) {
  101 => 'Switching Protocols',
  200 => 'OK',
  201 => 'Created',
  204 => 'No Content',
  301 => 'Moved Permanently',
  302 => 'Found',
  400 => 'Bad Request',
  401 => 'Unauthorized',
  403 => 'Forbidden',
  404 => 'Not Found',
  405 => 'Method Not Allowed',
  500 => 'Internal Server Error',
  502 => 'Bad Gateway',
  503 => 'Service Unavailable',
  _ => 'Response',
};

/// Pull state for one streamed exchange: a sync controller fed by
/// readChunk pulls, plus reusable out-param scratch. Finished (and
/// freed) at body end/error or when the handler completes, whichever
/// comes first; the native side discards any unread remainder.
final class _TickBodyFeed {
  _TickBodyFeed({this.detachCapable = false}) {
    final pooled = _scratchPool.isEmpty ? null : _scratchPool.removeLast();
    if (pooled != null) {
      _outPtr = pooled.$1;
      _outLen = pooled.$2;
    } else {
      _outPtr = calloc<ffi.Pointer<ffi.Uint8>>();
      _outLen = calloc<ffi.UintPtr>();
    }
  }

  // Reusable readChunk out-param pairs, returned at finish() instead of
  // freed: exchanges create them per request on the hot path.
  static final List<
    (ffi.Pointer<ffi.Pointer<ffi.Uint8>>, ffi.Pointer<ffi.UintPtr>)
  >
  _scratchPool = [];

  /// A detach-capable feed survives request-body end (the native
  /// `end` result): the exchange may detach later and keep pulling
  /// tunnel bytes through the same feed until tunnel EOF (`-3`) or
  /// exchange completion finishes it. Body-end consumers learn via
  /// [onBodyEndSync] instead of stream close.
  final bool detachCapable;

  /// Invoked synchronously, once, when the request body is fully
  /// pulled (or the feed finishes, whichever comes first).
  void Function()? onBodyEndSync;
  bool _bodyEndDone = false;

  final StreamController<Uint8List> controller = StreamController<Uint8List>(
    sync: true,
  );
  late final ffi.Pointer<ffi.Pointer<ffi.Uint8>> _outPtr;
  late final ffi.Pointer<ffi.UintPtr> _outLen;
  bool _disposed = false;

  bool get isDone => _disposed || controller.isClosed;

  void completeBodyEnd() {
    if (_bodyEndDone) return;
    _bodyEndDone = true;
    onBodyEndSync?.call();
  }

  void finish([Object? error]) {
    if (_disposed) return;
    _disposed = true;
    completeBodyEnd();
    if (!controller.isClosed) {
      if (error != null) controller.addError(error);
      unawaited(controller.close());
    }
    if (_scratchPool.length < 128) {
      _scratchPool.add((_outPtr, _outLen));
    } else {
      calloc
        ..free(_outPtr)
        ..free(_outLen);
    }
  }
}

/// Drains every currently buffered body slice into the feed's
/// controller (copying each borrowed slice before the next pull).
/// Stops at would-block; the reactor re-readies the exchange when
/// more bytes arrive.
void _pullTickBody(
  NativeProxyServer proxy,
  ffi.Pointer<TickExchangeView> viewPtr,
  _TickBodyFeed feed,
) {
  while (!feed.isDone) {
    final result = proxy.readTickChunk(viewPtr, feed._outPtr, feed._outLen);
    switch (result) {
      case 1:
        final length = feed._outLen.value;
        if (length == 0) continue;
        final chunk = Uint8List.fromList(
          feed._outPtr.value.asTypedList(length),
        );
        try {
          feed.controller.add(chunk);
        } catch (_) {
          // Sync listener threw: stop feeding this exchange.
          feed.finish();
          return;
        }
      case 0:
        return;
      case -1:
        // Body end. Detach-capable feeds stay open for a possible
        // later detach (tunnel bytes keep pulling); the exchange
        // learns of body end via feed.bodyEnd.
        feed.completeBodyEnd();
        if (!feed.detachCapable) feed.finish();
        return;
      case -3:
        // Detached tunnel EOF: peer closed and tunnel buffer drained.
        feed.completeBodyEnd();
        feed.finish();
        return;
      default:
        feed.finish(StateError('tick request body read failed'));
        return;
    }
  }
}

/// Runs one tick exchange through the HttpServer streaming handler
/// ([_BridgeHandleStream]), mirroring the queued path's stream routing
/// in `_handleDirectStream` (server_boot_proxy_direct.dart) with tick
/// responds as the sink: body chunks buffer for a possible detach
/// replay, detached-socket output forwards raw, and the exchange only
/// completes after detached forwarding ends.
Future<void> _handleTickHttpExchange(
  NativeProxyServer proxy,
  _BridgeHandleStream handleStream,
  ffi.Pointer<TickExchangeView> viewPtr,
  TickExchangeView view, {
  Stream<Uint8List>? streamedBody,
  _TickBodyFeed? feed,
  int http3Port = 0,
}) async {
  final keepAlive = ((view.bits >> TickBits.keepAlive) & 1) != 0;
  final http10 = ((view.bits >> TickBits.version) & 0xff) == 0;
  final parts = _tickViewParts(view);
  final connectionInfo = _tickConnectionInfo(view);
  final frame = BridgeRequestFrame(
    method: parts.method,
    scheme: 'http',
    authority: parts.authority,
    path: parts.path,
    query: parts.query,
    protocol: parts.version == 0 ? '1.0' : '1.1',
    headers: parts.headers,
    bodyBytes: Uint8List(0),
    persistentConnection: parts.persistentConnection,
    connectionInfo: connectionInfo,
    uri: parts.uri,
  );

  final requestBody = StreamController<Uint8List>(sync: true);
  final state = _NativeDirectRequestStreamState(
    requestBody,
    onTrackedClose: () {},
  );
  late final forwardingDone = Completer<void>();
  // Completes when the client→application direction ends (the pull
  // feed finishes on tunnel EOF or error). Detached exchanges end
  // here, not when the application→client pump ends: the peer may
  // still reply (e.g. a WebSocket close echo) after the application
  // socket closes.
  final feedDone = Completer<void>();
  var responseStartSent = false;
  var detachedForwardingStarted = false;
  // Expiry follows dart:io: info first read after the connection closes
  // throws. A keep-alive exchange leaves the socket open, so only
  // exchanges that close expire (detached tunnels never do here).
  var connectionWillClose = !keepAlive;

  void startDetachedForwardingIfNeeded() {
    if (!responseStartSent || detachedForwardingStarted) return;
    final detachedSocket = state.detachedSocket;
    if (detachedSocket == null) return;
    detachedForwardingStarted = true;
    unawaited(() async {
      try {
        await _forwardTickDetached(proxy, viewPtr, detachedSocket);
      } catch (_) {
        // Peer closure and write errors both end the tunnel.
      } finally {
        // End the response at application EOF: queued segments
        // flush, then the reactor half-closes (FIN) while still
        // delivering any peer reply until its EOF.
        if (!proxy.isClosed) proxy.respondTickEnd(viewPtr);
        if (!forwardingDone.isCompleted) forwardingDone.complete();
      }
    }());
  }

  // Body tap: detached exchanges replay unconsumed chunks into the
  // socket pair; otherwise chunks buffer for the HttpRequest reader.
  final bodySource = streamedBody ?? _tickInlineBodyStream(viewPtr);
  final bodySub = bodySource.listen(
    (chunk) {
      if (chunk.isEmpty) return;
      final detachedSocket = state.detachedSocket;
      if (detachedSocket != null) {
        detachedSocket.bridgeSocket.add(chunk);
      } else {
        state.maybeBufferUnconsumedRequestChunk(chunk);
        requestBody.add(chunk);
      }
    },
    onError: (Object error, StackTrace stack) {
      if (!feedDone.isCompleted) feedDone.complete();
      requestBody.addError(error, stack);
    },
    onDone: () {
      if (!feedDone.isCompleted) feedDone.complete();
      state.requestEnded = true;
      unawaited(requestBody.close());
      final detachedSocket = state.detachedSocket;
      if (detachedSocket != null) {
        // Tunnel EOF (feed finished by the native detach_end pull,
        // or exchange teardown): propagate EOF to the application
        // socket so its stream ends and forwarding unwinds.
        unawaited(() async {
          try {
            await detachedSocket.bridgeSocket.close();
          } catch (_) {}
        }());
      }
    },
  );

  // A detach-capable feed stays open past body end for a possible
  // later detach; mirror body end into the request body stream now
  // unless the exchange already detached (then the tap above routes
  // tunnel bytes and feed-close drives EOF).
  if (feed != null) {
    // Synchronous mirror: closes the request body the moment the
    // pull hits body end, without a future hop before the handler's
    // body future completes.
    feed.onBodyEndSync = () {
      if (state.detachedSocket == null && !state.requestEnded) {
        state.requestEnded = true;
        if (!requestBody.isClosed) unawaited(requestBody.close());
      }
    };
  }

  try {
    await handleStream(
      frame: frame,
      bodyStream: requestBody.stream,
      bufferUntilClose: true,
      onDetachedSocket: (socket) {
        state.detachedSocket = socket;
        state.flushBufferedChunksToDetachedSocket();
        startDetachedForwardingIfNeeded();
      },
      onResponseStart: (responseFrame) {
        responseStartSent = true;
        state.responseStatusCode = responseFrame.status;
        state.detachedSocketUsesTunnel =
            responseFrame.status == HttpStatus.switchingProtocols;
        state.detachedSocket = responseFrame.detachedSocket;
        state.flushBufferedChunksToDetachedSocket();
        if (proxy.isClosed) return;
        final detached = responseFrame.detachedSocket;
        if (detached != null) {
          if (detached.raw) {
            // Handler writes its own preface; open raw forwarding with
            // an empty head so preface bytes pass through verbatim.
            proxy.respondTickStart(
              viewPtr,
              Uint8List(0),
              true,
              chunked: false,
              detach: true,
            );
          } else {
            final head = _tickHead(
              responseFrame.status,
              responseFrame.headers,
              keepAlive: keepAlive,
              http10: http10,
              suppressBody: _tickSuppressBody(viewPtr, responseFrame.status),
              http3Port: http3Port,
            );
            proxy.respondTickStart(
              viewPtr,
              head.wire,
              true,
              chunked: false,
              detach: true,
            );
          }
        } else {
          final head = _tickHead(
            responseFrame.status,
            responseFrame.headers,
            keepAlive: keepAlive,
            http10: http10,
            suppressBody: _tickSuppressBody(viewPtr, responseFrame.status),
            http3Port: http3Port,
          );
          if (!head.effectiveKeepAlive) connectionWillClose = true;
          proxy.respondTickStart(
            viewPtr,
            head.wire,
            !head.effectiveKeepAlive,
            chunked: head.chunked,
          );
        }
        startDetachedForwardingIfNeeded();
      },
      onResponseChunk: (chunkBytes) {
        if (chunkBytes.isEmpty || proxy.isClosed) return;
        for (var offset = 0; offset < chunkBytes.length; offset += 16384) {
          final end = offset + 16384 < chunkBytes.length
              ? offset + 16384
              : chunkBytes.length;
          proxy.respondTickChunk(
            viewPtr,
            Uint8List.sublistView(chunkBytes, offset, end),
          );
        }
      },
    );
    state.responseCompleted = true;
    if (state.detachedSocket != null) {
      startDetachedForwardingIfNeeded();
      await forwardingDone.future;
      // The application→client pump may end (application socket
      // EOF) while the peer still replies; keep the tap alive until
      // the client direction itself ends. Raw (non-101) detaches
      // also end when the application socket is fully done
      // (closed/destroyed). 101 tunnels must not: the WebSocket
      // implementation ends its stream on socket EOF with code
      // 1006 unless the peer's close echo is delivered first, and
      // the echo arrives via the tap after the socket local-closes.
      // Then end the response so queued segments flush before the
      // connection closes.
      if (state.detachedSocketUsesTunnel && !state.detachedSocket!.raw) {
        await feedDone.future;
      } else {
        await Future.any([
          feedDone.future,
          state.detachedSocket!.applicationSocket.done,
        ]);
      }
      if (!proxy.isClosed) proxy.respondTickEnd(viewPtr);
    } else if (!proxy.isClosed) {
      proxy.respondTickEnd(viewPtr);
    }
  } catch (error, stack) {
    stderr.writeln('[server_native] tick http handler error: $error\n$stack');
    if (state.detachedSocket != null) {
      await forwardingDone.future;
    } else if (!responseStartSent) {
      if (!proxy.isClosed) {
        final serialized = _serializeTickWire(
          _internalServerErrorFrame(error),
          keepAlive: keepAlive,
          http3Port: http3Port,
        );
        proxy.respondTickReactor(viewPtr, serialized.wire, true);
        connectionWillClose = true;
      }
    } else if (!proxy.isClosed) {
      // Response already started: abort (flush + close) like the
      // queued path's tracked-request close. A graceful end would
      // strand clients awaiting bytes (e.g. a short content-length
      // body) that will never arrive.
      proxy.abortTick(viewPtr);
      connectionWillClose = true;
    }
  } finally {
    await bodySub.cancel();
    if (!requestBody.isClosed) unawaited(requestBody.close());
    final detached = state.detachedSocket;
    if (detached != null) {
      try {
        await detached.close();
      } catch (_) {}
    }
    if (connectionWillClose && state.detachedSocket == null) {
      connectionInfo.expire();
    }
  }
}

/// Pumps a detached socket pair's bridge end to the client as raw
/// tick segments (bounded like the queued path's forwarding).
Future<void> _forwardTickDetached(
  NativeProxyServer proxy,
  ffi.Pointer<TickExchangeView> viewPtr,
  BridgeDetachedSocket detachedSocket,
) async {
  void emitBounded(Uint8List bytes) {
    for (var offset = 0; offset < bytes.length; offset += 16384) {
      final end = offset + 16384 < bytes.length ? offset + 16384 : bytes.length;
      if (proxy.isClosed) return;
      proxy.respondTickChunk(
        viewPtr,
        Uint8List.sublistView(bytes, offset, end),
      );
    }
  }

  final prefetched = detachedSocket.takePrefetchedTunnelBytes();
  if (prefetched != null) emitBounded(prefetched);
  final bridgeIterator = detachedSocket.bridgeIterator();
  while (await bridgeIterator.moveNext()) {
    emitBounded(bridgeIterator.current);
  }
}
