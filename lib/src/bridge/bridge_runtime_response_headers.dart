part of 'bridge_runtime.dart';

/// Mutable response headers optimized for the bridge write path.
///
/// This implementation keeps both normalized and original casing for names,
/// tracks flattened pair count for preallocation, and mirrors selected typed
/// fields (`contentType`, `contentLength`, connection semantics) to avoid
/// reparsing when adapters query them.
final class _BridgeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _headers = <String, List<String>>{};
  final Map<String, String> _originalNames = <String, String>{};

  /// Template whose value lists are shared by [applyDefaultsFrom]
  /// (copy-on-write: [add]/[remove] copy before mutating in place).
  /// Sharing is only safe because template `set` replaces lists; a
  /// template `add` during an in-flight request would be visible to
  /// that response, matching the live-template semantics elsewhere.
  _BridgeHttpHeaders? _sharedDefaults;
  final Set<String> _noFolding = <String>{HttpHeaders.setCookieHeader};
  int _flattenedHeaderValueCount = 0;

  DateTime? _date;
  DateTime? _expires;
  DateTime? _ifModifiedSince;
  String? _host;
  int? _port;
  ContentType? _contentType;
  int _contentLength = -1;
  bool _persistentConnection = true;
  bool _chunkedTransferEncoding = false;

  // Computed fields above are refreshed lazily on read: mutations only
  // mark the affected field dirty, so handlers that set headers without
  // reading typed getters back never pay for parsing (ContentType,
  // HttpDate, token scans). Setters assign then mutate the map, which
  // re-dirties the field, preserving the parse-on-read round-trip.
  bool _dateDirty = false;
  bool _expiresDirty = false;
  bool _ifModifiedSinceDirty = false;
  bool _hostDirty = false;
  bool _contentTypeDirty = false;
  bool _contentLengthDirty = false;
  bool _persistentDirty = false;
  bool _chunkedDirty = false;

  @override
  DateTime? get date {
    if (_dateDirty) {
      _date = _parseHttpDate(_headers[HttpHeaders.dateHeader]);
      _dateDirty = false;
    }
    return _date;
  }

  @override
  set date(DateTime? value) {
    _date = value;
    _setSingleValue(
      HttpHeaders.dateHeader,
      value == null ? null : HttpDate.format(value),
    );
  }

  @override
  DateTime? get expires {
    if (_expiresDirty) {
      _expires = _parseHttpDate(_headers[HttpHeaders.expiresHeader]);
      _expiresDirty = false;
    }
    return _expires;
  }

  @override
  set expires(DateTime? value) {
    _expires = value;
    _setSingleValue(
      HttpHeaders.expiresHeader,
      value == null ? null : HttpDate.format(value),
    );
  }

  @override
  DateTime? get ifModifiedSince {
    if (_ifModifiedSinceDirty) {
      _ifModifiedSince = _parseHttpDate(
        _headers[HttpHeaders.ifModifiedSinceHeader],
      );
      _ifModifiedSinceDirty = false;
    }
    return _ifModifiedSince;
  }

  @override
  set ifModifiedSince(DateTime? value) {
    _ifModifiedSince = value;
    _setSingleValue(
      HttpHeaders.ifModifiedSinceHeader,
      value == null ? null : HttpDate.format(value),
    );
  }

  @override
  String? get host {
    _ensureHostComputed();
    return _host;
  }

  @override
  set host(String? value) {
    _host = value;
    _updateHostHeader();
  }

  @override
  int? get port {
    _ensureHostComputed();
    return _port;
  }

  @override
  set port(int? value) {
    _port = value;
    _updateHostHeader();
  }

  @override
  ContentType? get contentType {
    if (_contentTypeDirty) {
      _contentTypeDirty = false;
      final values = _headers[HttpHeaders.contentTypeHeader];
      if (values == null || values.isEmpty) {
        _contentType = null;
      } else {
        final raw = values.last;
        // Single-entry memo: handlers typically repeat one content type
        // per response, and parse() dominates the getter on that path.
        if (raw == _cachedContentTypeString) {
          _contentType = _cachedContentType;
        } else {
          try {
            _contentType = ContentType.parse(raw);
          } catch (_) {
            _contentType = null;
          }
          _cachedContentType = _contentType;
          _cachedContentTypeString = raw;
        }
      }
    }
    return _contentType;
  }

  static String? _cachedContentTypeString;
  static ContentType? _cachedContentType;
  static ContentType? _cachedToStringInstance;
  static String? _cachedToStringValue;

  @override
  set contentType(ContentType? value) {
    _contentType = value;
    if (value != null && value == _cachedToStringInstance) {
      _setSingleValue(HttpHeaders.contentTypeHeader, _cachedToStringValue);
      return;
    }
    final text = value?.toString();
    _cachedToStringInstance = value;
    _cachedToStringValue = text;
    _setSingleValue(HttpHeaders.contentTypeHeader, text);
  }

  @override
  int get contentLength {
    if (_contentLengthDirty) {
      _contentLengthDirty = false;
      final values = _headers[HttpHeaders.contentLengthHeader];
      _contentLength = values == null || values.isEmpty
          ? -1
          : int.tryParse(values.last.trim()) ?? -1;
    }
    return _contentLength;
  }

  @override
  set contentLength(int value) {
    _contentLength = value;
    if (value < 0) {
      _setSingleValue(HttpHeaders.contentLengthHeader, null);
      return;
    }
    _setSingleValue(HttpHeaders.contentLengthHeader, value.toString());
  }

  @override
  bool get persistentConnection {
    if (_persistentDirty) {
      _persistentDirty = false;
      final values = _headers[HttpHeaders.connectionHeader];
      if (values == null || values.isEmpty) {
        _persistentConnection = true;
      } else if (_containsTokenIgnoreCase(values, 'close')) {
        _persistentConnection = false;
      } else if (_containsTokenIgnoreCase(values, 'keep-alive')) {
        _persistentConnection = true;
      }
    }
    return _persistentConnection;
  }

  @override
  set persistentConnection(bool value) {
    if (value == persistentConnection) {
      return;
    }
    _persistentConnection = value;
    if (value) {
      remove(HttpHeaders.connectionHeader, 'close');
      return;
    }
    final existing = _originalNames[HttpHeaders.connectionHeader];
    add(existing ?? HttpHeaders.connectionHeader, 'close');
  }

  @override
  bool get chunkedTransferEncoding {
    if (_chunkedDirty) {
      _chunkedDirty = false;
      final values = _headers[HttpHeaders.transferEncodingHeader];
      _chunkedTransferEncoding =
          values != null && _containsTokenIgnoreCase(values, 'chunked');
    }
    return _chunkedTransferEncoding;
  }

  @override
  set chunkedTransferEncoding(bool value) {
    _chunkedTransferEncoding = value;
    if (value) {
      _setSingleValue(HttpHeaders.transferEncodingHeader, 'chunked');
      return;
    }
    remove(HttpHeaders.transferEncodingHeader, 'chunked');
  }

  @override
  List<String>? operator [](String name) {
    final values = _headers[_normalize(name)];
    if (values == null) {
      return null;
    }
    return List<String>.from(values);
  }

  @override
  String? value(String name) {
    final values = _headers[_normalize(name)];
    if (values == null || values.isEmpty) {
      return null;
    }
    if (values.length > 1) {
      throw HttpException('More than one value for header $name');
    }
    return values.first;
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    final normalized = _normalize(name);
    var values = _headers[normalized];
    if (values == null) {
      values = <String>[];
      _headers[normalized] = values;
    } else if (identical(values, _sharedDefaults?._headers[normalized])) {
      values = List<String>.of(values);
      _headers[normalized] = values;
    }
    var addedCount = 0;
    if (value is Iterable<Object?> && value is! String) {
      for (final item in value) {
        values.add(_valueToString(item));
        addedCount++;
      }
    } else {
      values.add(_valueToString(value));
      addedCount = 1;
    }
    if (addedCount == 0) {
      return;
    }
    _flattenedHeaderValueCount += addedCount;
    _originalNames[normalized] = preserveHeaderCase ? name : normalized;
    _updateComputedFields(normalized);
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    final normalized = _normalize(name);
    final previous = _headers[normalized];
    if (previous != null) {
      _flattenedHeaderValueCount -= previous.length;
    }
    _headers.remove(normalized);
    _originalNames.remove(normalized);
    add(name, value, preserveHeaderCase: preserveHeaderCase);
  }

  @override
  void remove(String name, Object value) {
    final normalized = _normalize(name);
    var values = _headers[normalized];
    if (values == null) {
      return;
    }
    if (identical(values, _sharedDefaults?._headers[normalized])) {
      values = List<String>.of(values);
      _headers[normalized] = values;
    }
    final toRemove = _valueToString(value);
    final before = values.length;
    values.removeWhere((element) => element == toRemove);
    final removed = before - values.length;
    if (removed > 0) {
      _flattenedHeaderValueCount -= removed;
    }
    if (values.isEmpty) {
      _headers.remove(normalized);
      _originalNames.remove(normalized);
    }
    _updateComputedFields(normalized);
  }

  @override
  void removeAll(String name) {
    final normalized = _normalize(name);
    final removed = _headers[normalized]?.length ?? 0;
    _flattenedHeaderValueCount -= removed;
    _headers.remove(normalized);
    _originalNames.remove(normalized);
    _updateComputedFields(normalized);
  }

  @override
  void forEach(void Function(String name, List<String> values) action) {
    for (final entry in _headers.entries) {
      action(
        _originalNames[entry.key] ?? entry.key,
        List<String>.from(entry.value),
      );
    }
  }

  @override
  void noFolding(String name) {
    _noFolding.add(_normalize(name));
  }

  @override
  void clear() {
    _headers.clear();
    _originalNames.clear();
    _noFolding.clear();
    _flattenedHeaderValueCount = 0;
    _date = null;
    _expires = null;
    _ifModifiedSince = null;
    _host = null;
    _port = null;
    _contentType = null;
    _contentLength = -1;
    _persistentConnection = true;
    _chunkedTransferEncoding = false;
    _dateDirty = false;
    _expiresDirty = false;
    _ifModifiedSinceDirty = false;
    _hostDirty = false;
    _contentTypeDirty = false;
    _contentLengthDirty = false;
    _persistentDirty = false;
    _chunkedDirty = false;
  }

  /// Total number of flattened header pairs (including repeated values).
  int get flattenedHeaderValueCount {
    return _flattenedHeaderValueCount;
  }

  /// Total number of serialized header pairs after folding rules are applied.
  int get flattenedHeaderPairCount {
    var count = 0;
    for (final entry in _headers.entries) {
      if (entry.key == HttpHeaders.transferEncodingHeader) {
        continue;
      }
      final values = entry.value;
      if (values.isEmpty) {
        continue;
      }
      if (_shouldFoldHeader(entry.key)) {
        count += 1;
      } else {
        count += values.length;
      }
    }
    return count;
  }

  /// Writes all header pairs into [headerNames]/[headerValues] from [offset].
  int writeFlattenedHeaderPairs(
    List<String> headerNames,
    List<String> headerValues,
    int offset,
  ) {
    for (final entry in _headers.entries) {
      if (entry.key == HttpHeaders.transferEncodingHeader) {
        continue;
      }
      final originalName = _originalNames[entry.key] ?? entry.key;
      final values = entry.value;
      if (values.isEmpty) {
        continue;
      }
      if (_shouldFoldHeader(entry.key)) {
        headerNames[offset] = originalName;
        headerValues[offset] = values.length == 1
            ? values.first
            : values.join(', ');
        offset++;
        continue;
      }
      for (var i = 0; i < values.length; i++) {
        headerNames[offset] = originalName;
        headerValues[offset] = values[i];
        offset++;
      }
    }
    return offset;
  }

  /// Replaces each header in [template] with a copy of its values,
  /// mirroring removeAll + add per entry (names normalized). The
  /// fresh-headers path shares the template's lists copy-on-write
  /// (see [_sharedDefaults]); later applies copy.
  void applyDefaultsFrom(_BridgeHttpHeaders template) {
    if (_headers.isEmpty &&
        _originalNames.isEmpty &&
        _flattenedHeaderValueCount == 0) {
      // Fresh headers (the per-request policy path): nothing is
      // displaced, so counts just accumulate. Original names equal
      // the normalized keys here, so _originalNames stays empty and
      // lookups fall back to the key.
      final share = _sharedDefaults == null;
      if (share) _sharedDefaults = template;
      for (final entry in template._headers.entries) {
        final key = entry.key;
        final values = entry.value;
        _headers[key] = share ? values : List<String>.of(values);
        _flattenedHeaderValueCount += values.length;
        _updateComputedFields(key);
      }
      return;
    }
    for (final entry in template._headers.entries) {
      final key = entry.key;
      final values = entry.value;
      final previous = _headers[key];
      if (previous != null) {
        _flattenedHeaderValueCount -= previous.length;
      }
      _headers[key] = List<String>.of(values);
      _originalNames[key] = key;
      _flattenedHeaderValueCount += values.length;
      _updateComputedFields(key);
    }
  }

  /// Appends all header pairs to growable lists (single pass; for hot
  /// streaming paths that would otherwise count, allocate, then fill).
  void appendFlattenedHeaderPairs(
    List<String> headerNames,
    List<String> headerValues,
  ) {
    for (final entry in _headers.entries) {
      if (entry.key == HttpHeaders.transferEncodingHeader) {
        continue;
      }
      final originalName = _originalNames[entry.key] ?? entry.key;
      final values = entry.value;
      if (values.isEmpty) {
        continue;
      }
      if (_shouldFoldHeader(entry.key)) {
        headerNames.add(originalName);
        headerValues.add(values.length == 1 ? values.first : values.join(', '));
        continue;
      }
      for (final value in values) {
        headerNames.add(originalName);
        headerValues.add(value);
      }
    }
  }

  @pragma('vm:prefer-inline')
  bool _shouldFoldHeader(String normalizedName) {
    return !_noFolding.contains(normalizedName);
  }

  @pragma('vm:prefer-inline')
  String _normalize(String name) {
    if (name.isEmpty) {
      throw ArgumentError('Header name cannot be empty');
    }
    return _asciiLower(name);
  }

  @pragma('vm:prefer-inline')
  String _valueToString(Object? value) {
    if (value is DateTime) {
      return HttpDate.format(value);
    }
    if (value is HeaderValue) {
      return value.toString();
    }
    if (value is ContentType) {
      return value.toString();
    }
    return value.toString();
  }

  @pragma('vm:prefer-inline')
  void _setSingleValue(String name, String? value) {
    final normalized = _normalize(name);
    final previousLength = _headers[normalized]?.length ?? 0;
    if (value == null) {
      _headers.remove(normalized);
      _originalNames.remove(normalized);
      _flattenedHeaderValueCount -= previousLength;
      _updateComputedFields(normalized);
      return;
    }
    _headers[normalized] = <String>[value];
    _flattenedHeaderValueCount += 1 - previousLength;
    _originalNames[normalized] = normalized;
    _updateComputedFields(normalized);
  }

  @pragma('vm:prefer-inline')
  void _updateHostHeader() {
    final hostValue = _host;
    if (hostValue == null || hostValue.isEmpty) {
      _setSingleValue(HttpHeaders.hostHeader, null);
      return;
    }
    _setSingleValue(
      HttpHeaders.hostHeader,
      _port == null ? hostValue : '$hostValue:${_port!}',
    );
  }

  /// Marks the typed cache field(s) for [key] stale; recomputation is
  /// deferred to the matching getter.
  void _updateComputedFields(String key) {
    switch (key) {
      case HttpHeaders.contentLengthHeader:
        _contentLengthDirty = true;
      case HttpHeaders.contentTypeHeader:
        _contentTypeDirty = true;
      case HttpHeaders.hostHeader:
        _hostDirty = true;
      case HttpHeaders.dateHeader:
        _dateDirty = true;
      case HttpHeaders.expiresHeader:
        _expiresDirty = true;
      case HttpHeaders.ifModifiedSinceHeader:
        _ifModifiedSinceDirty = true;
      case HttpHeaders.transferEncodingHeader:
        _chunkedDirty = true;
      case HttpHeaders.connectionHeader:
        _persistentDirty = true;
    }
  }

  void _ensureHostComputed() {
    if (!_hostDirty) return;
    _hostDirty = false;
    final values = _headers[HttpHeaders.hostHeader];
    if (values == null || values.isEmpty) {
      _host = null;
      _port = null;
      return;
    }
    final hostValue = values.last;
    final colonIndex = hostValue.lastIndexOf(':');
    if (colonIndex != -1 &&
        colonIndex < hostValue.length - 1 &&
        int.tryParse(hostValue.substring(colonIndex + 1)) != null) {
      _host = hostValue.substring(0, colonIndex);
      _port = int.tryParse(hostValue.substring(colonIndex + 1));
      return;
    }
    _host = hostValue;
    _port = null;
  }

  bool _containsTokenIgnoreCase(List<String> values, String token) {
    final target = _asciiLower(token);
    for (final value in values) {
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
        if (b - a == target.length && b > a) {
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
    }
    return false;
  }

  DateTime? _parseHttpDate(List<String>? values) {
    if (values == null || values.isEmpty) {
      return null;
    }
    try {
      return HttpDate.parse(values.last);
    } catch (_) {
      return null;
    }
  }
}
