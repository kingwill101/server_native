part of 'bridge_runtime.dart';

/// Streaming `HttpResponse` adapter for chunked bridge responses.
/// UTF-8 encodes [text], fast-pathing pure-ASCII strings (the
/// overwhelmingly common handler write) without encoder machinery.
Uint8List _encodeAsciiOrUtf8(String text) {
  final bytes = Uint8List(text.length);
  for (var i = 0; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    if (code > 0x7f) return utf8.encode(text);
    bytes[i] = code;
  }
  return bytes;
}

final class BridgeStreamingHttpResponse implements HttpResponse {
  BridgeStreamingHttpResponse({
    required this.onStart,
    required this.onChunk,
    required String requestMethod,
    required BridgeConnectionInfo connectionInfo,
    void Function(BridgeDetachedSocket detachedSocket)? onDetachedSocket,
    bool bufferUntilClose = false,
  }) : _connectionInfo = connectionInfo,
       _onDetachedSocket = onDetachedSocket,
       _bufferUntilClose = bufferUntilClose,
       _isHeadRequest = _equalsAsciiIgnoreCase(requestMethod, 'HEAD');

  final FutureOr<void> Function(BridgeResponseFrame frame) onStart;
  final FutureOr<void> Function(Uint8List chunkBytes) onChunk;

  _BridgeHttpHeaders? _headers;
  List<Cookie>? _cookies;
  final Completer<void> _done = Completer<void>();
  BridgeDetachedSocket? _detachedSocket;
  Future<void> _pendingWrite = Future<void>.value();
  bool _closed = false;
  bool _requestAllowsKeepAlive = true;
  bool _started = false;
  bool _detachedWriteHeaders = true;
  Encoding _encoding = latin1;
  bool _encodingSet = false;
  int _bytesWritten = 0;
  bool _autoCompressEnabled = false;
  bool _requestAcceptsGzip = false;
  bool _compressBody = false;
  BytesBuilder? _compressionBuffer;
  final bool _bufferUntilClose;
  BytesBuilder? _bodyBuffer;
  final BridgeConnectionInfo _connectionInfo;
  final void Function(BridgeDetachedSocket detachedSocket)? _onDetachedSocket;
  final bool _isHeadRequest;

  bool get isClosed => _closed;

  /// Enables gzip auto-compression based on request/response negotiation.
  void configureAutoCompression({
    required bool enabled,
    required bool requestAcceptsGzip,
  }) {
    _autoCompressEnabled = enabled;
    _requestAcceptsGzip = requestAcceptsGzip;
  }

  /// Applies template default headers (removeAll + add semantics),
  /// bulk-copied when the template is a bridge headers instance.
  void applyDefaultResponseHeaders(HttpHeaders defaults) {
    final mutable = _headers ??= _BridgeHttpHeaders();
    if (defaults case _BridgeHttpHeaders template) {
      mutable.applyDefaultsFrom(template);
      return;
    }
    defaults.forEach((name, values) {
      mutable.removeAll(name);
      for (final value in values) {
        mutable.add(name, value);
      }
    });
  }

  @override
  int statusCode = HttpStatus.ok;

  @override
  String reasonPhrase = 'OK';

  @override
  bool get persistentConnection => headers.persistentConnection;

  @override
  set persistentConnection(bool value) {
    headers.persistentConnection = value;
  }

  @override
  Duration? deadline;

  @override
  bool bufferOutput = true;

  @override
  HttpHeaders get headers => _headers ??= _BridgeHttpHeaders();

  @override
  List<Cookie> get cookies => _cookies ??= <Cookie>[];

  @override
  int get contentLength => _headers?.contentLength ?? -1;

  @override
  set contentLength(int value) => headers.contentLength = value;

  @override
  HttpConnectionInfo? get connectionInfo => _connectionInfo;

  @override
  void add(List<int> data) {
    _ensureOpen();
    if (data.isEmpty) {
      return;
    }
    final chunk = data is Uint8List ? data : Uint8List.fromList(data);
    if (_lazyActive && _writeIdle) {
      // Synchronous lazy append: no write in flight, and the append
      // itself cannot interleave. Only the validation-free case goes
      // inline (a declared content-length must keep its async error
      // path through _done).
      final declared = headers.contentLength;
      if (declared < 0 || headers.chunkedTransferEncoding) {
        _bytesWritten += chunk.length;
        (_bodyBuffer ??= BytesBuilder(copy: false)).add(chunk);
        if (_bodyBuffer!.length > 32768) {
          _enqueueWrite(() async {
            await _flushBufferedLocked();
          });
        }
        return;
      }
    }
    _enqueueWrite(() async {
      _validateContentLengthOnAdd(chunk.length);
      if (_lazyActive) {
        (_bodyBuffer ??= BytesBuilder(copy: false)).add(chunk);
        if (_bodyBuffer!.length > 32768) {
          await _flushBufferedLocked();
        }
        return;
      }
      await _ensureStarted();
      if (_compressBody) {
        (_compressionBuffer ??= BytesBuilder(copy: false)).add(chunk);
        return;
      }
      await onChunk(chunk);
    });
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    _ensureOpen();
    // Emit response start as soon as body streaming begins so the Zig side
    // can flush status/headers even if first body chunk arrives later.
    _enqueueWrite(() async {
      await _flushBufferedLocked();
    });
    await _pendingWrite;
    await for (final chunk in stream) {
      add(chunk);
      await _pendingWrite;
    }
    await _pendingWrite;
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    if (!_done.isCompleted) {
      _done.completeError(error, stackTrace);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _enqueueWrite(() async {
      await _flushBufferedLocked();
      _validateContentLengthOnClose();
      if (_compressBody) {
        final buffered = _compressionBuffer?.takeBytes() ?? Uint8List(0);
        if (buffered.isNotEmpty) {
          await onChunk(Uint8List.fromList(gzip.encode(buffered)));
        }
      }
    });
    await _pendingWrite;
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  @override
  Future<void> get done => _done.future;

  @override
  Encoding get encoding {
    if (_encodingSet) {
      return _encoding;
    }
    final charset = headers.contentType?.charset ?? 'iso-8859-1';
    return Encoding.getByName(charset) ?? latin1;
  }

  @override
  set encoding(Encoding value) {
    _encoding = value;
    _encodingSet = true;
  }

  @override
  void write(Object? object) {
    if (!_encodingSet) {
      _encoding = encoding;
      _encodingSet = true;
    }
    final text = object?.toString() ?? '';
    add(
      identical(_encoding, utf8)
          ? _encodeAsciiOrUtf8(text)
          : _encoding.encode(text),
    );
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  Future<void> flush() async {
    if (_bodyBuffer != null) {
      _enqueueWrite(() async {
        await _flushBufferedLocked();
      });
    }
    return _pendingWrite;
  }

  bool get _lazyActive => _bufferUntilClose && bufferOutput && !_started;

  /// Starts the response if needed and sends any lazily buffered body
  /// as one chunk (gzipped whole when compression applies and the
  /// response had not started yet, matching close-time compression).
  FutureOr<void> _flushBufferedLocked() {
    final buffered = _bodyBuffer?.takeBytes();
    _bodyBuffer = null;
    final wasStarted = _started;
    final started = _ensureStarted();
    if (started is Future<void>) {
      return started.then((_) => _sendBufferedLocked(buffered, wasStarted));
    }
    return _sendBufferedLocked(buffered, wasStarted);
  }

  FutureOr<void> _sendBufferedLocked(Uint8List? buffered, bool wasStarted) {
    if (buffered == null || buffered.isEmpty) return null;
    if (_compressBody) {
      if (wasStarted) {
        (_compressionBuffer ??= BytesBuilder(copy: false)).add(buffered);
        return null;
      }
      return onChunk(Uint8List.fromList(gzip.encode(buffered)));
    }
    return onChunk(buffered);
  }

  @override
  Future<void> redirect(
    Uri location, {
    int status = HttpStatus.movedTemporarily,
  }) async {
    headers.set(HttpHeaders.locationHeader, location.toString());
    statusCode = status;
    await close();
  }

  @override
  Future<Socket> detachSocket({bool writeHeaders = true}) async {
    _ensureOpen();
    if (_detachedSocket != null) {
      throw StateError('Response socket has already been detached');
    }
    _detachedWriteHeaders = writeHeaders;
    if (_bodyBuffer != null) {
      _enqueueWrite(() async {
        await _flushBufferedLocked();
      });
      await _pendingWrite;
    }
    final detached = await _createDetachedSocketPair();
    _detachedSocket = detached;
    _onDetachedSocket?.call(detached);
    if (_detachedWriteHeaders) {
      await _ensureStarted();
    } else {
      detached.raw = true;
      await onStart(
        BridgeResponseFrame(
          status: HttpStatus.switchingProtocols,
          headers: const [],
          bodyBytes: Uint8List(0),
          detachedSocket: detached,
        ),
      );
      _started = true;
    }
    _closed = true;
    if (!_done.isCompleted) {
      _done.complete();
    }
    return detached.applicationSocket;
  }

  FutureOr<void> _ensureStarted() {
    if (_started) {
      return null;
    }
    _started = true;
    // Clearing response headers cannot reopen a nonpersistent request.
    if (!_requestAllowsKeepAlive &&
        statusCode != HttpStatus.switchingProtocols) {
      headers.persistentConnection = false;
    }
    _compressBody = _shouldCompressBody();
    if (_compressBody) {
      final compressionHeaders = headers;
      compressionHeaders.set(HttpHeaders.contentEncodingHeader, 'gzip');
      compressionHeaders.contentLength = -1;
    }

    final bridgeHeaders = _headers;
    final cookies = _cookies;
    final headerNames = <String>[];
    final headerValues = <String>[];
    if (bridgeHeaders != null) {
      bridgeHeaders.appendFlattenedHeaderPairs(headerNames, headerValues);
    }
    if (cookies != null) {
      for (final cookie in cookies) {
        headerNames.add(HttpHeaders.setCookieHeader);
        headerValues.add(cookie.toString());
      }
    }

    return onStart(
      BridgeResponseFrame.fromHeaderPairs(
        status: statusCode,
        headerNames: headerNames,
        headerValues: headerValues,
        bodyBytes: Uint8List(0),
        detachedSocket: _detachedSocket,
      ),
    );
  }

  bool _writeIdle = true;

  void _enqueueWrite(Future<void> Function() action) {
    // Fast path: when no write is in flight, invoke the action now
    // instead of paying a microtask hop through .then on an already
    // completed future. The action still runs synchronously only
    // until its first await; ordering is preserved because idle is
    // cleared until that action's future completes.
    if (_writeIdle) {
      _writeIdle = false;
      _pendingWrite = action().whenComplete(() => _writeIdle = true).catchError(
        (error, stack) {
          if (!_done.isCompleted) {
            _done.completeError(error, stack);
          }
        },
      );
      return;
    }
    _pendingWrite = _pendingWrite.then((_) => action()).catchError((
      error,
      stack,
    ) {
      if (!_done.isCompleted) {
        _done.completeError(error, stack);
      }
    });
  }

  void _ensureOpen() {
    if (_closed) {
      throw StateError('Response is already closed');
    }
  }

  bool _shouldCompressBody() {
    if (!_autoCompressEnabled || !_requestAcceptsGzip) {
      return false;
    }
    final contentEncoding = _headers?.value(HttpHeaders.contentEncodingHeader);
    if (contentEncoding != null && contentEncoding.isNotEmpty) {
      return false;
    }
    return true;
  }

  void _validateContentLengthOnAdd(int length) {
    final declaredContentLength = headers.contentLength;
    if (declaredContentLength < 0 || headers.chunkedTransferEncoding) {
      _bytesWritten += length;
      return;
    }

    final nextBytesWritten = _bytesWritten + length;
    if (nextBytesWritten > declaredContentLength) {
      throw HttpException(
        'Content size exceeds specified contentLength. '
        '$nextBytesWritten bytes written while expected $declaredContentLength.',
      );
    }
    _bytesWritten = nextBytesWritten;
  }

  void _validateContentLengthOnClose() {
    final declaredContentLength = headers.contentLength;
    if (declaredContentLength < 0 || headers.chunkedTransferEncoding) {
      return;
    }
    if (_skipContentLengthValidationOnClose()) {
      return;
    }
    if (_bytesWritten < declaredContentLength) {
      throw HttpException(
        'Content size below specified contentLength. '
        '$_bytesWritten bytes written but expected $declaredContentLength.',
      );
    }
  }

  bool _skipContentLengthValidationOnClose() {
    if (_isHeadRequest) {
      return true;
    }
    final status = statusCode;
    return (status >= 100 && status < 200) ||
        status == HttpStatus.noContent ||
        status == HttpStatus.notModified;
  }
}
