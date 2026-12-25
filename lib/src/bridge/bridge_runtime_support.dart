part of 'bridge_runtime.dart';

/// Basic connection info exposed by bridge-backed request/response adapters.
///
/// Instances created with `expireOnClose` (tick exchanges) resolve lazily
/// dart:io-style: reading any field before the connection closes caches
/// all values, while a first read after close throws [StateError]. Eager
/// instances never expire.
final class BridgeConnectionInfo implements HttpConnectionInfo {
  BridgeConnectionInfo({
    required InternetAddress remoteAddress,
    required int remotePort,
    required int localPort,
    bool expireOnClose = false,
  }) : _remoteAddress = remoteAddress,
       _remotePort = remotePort,
       _localPort = localPort,
       _expireOnClose = expireOnClose;

  factory BridgeConnectionInfo.fromRequestFrame(BridgeRequestFrame frame) {
    final hostHeader = _bridgeHeaderValue(frame, HttpHeaders.hostHeader);
    return BridgeConnectionInfo.fromAuthority(
      (hostHeader != null && hostHeader.isNotEmpty)
          ? hostHeader
          : frame.authority,
    );
  }

  factory BridgeConnectionInfo.fromAuthority(String authorityValue) {
    final authority = _splitBridgeAuthority(authorityValue);
    final remoteAddress = _inferRemoteAddress(authority.host);
    return BridgeConnectionInfo(
      remoteAddress: remoteAddress,
      remotePort: 0,
      localPort: authority.port ?? 0,
    );
  }

  InternetAddress _remoteAddress;
  int _remotePort;
  int _localPort;
  final bool _expireOnClose;
  bool _read = false;
  bool _expired = false;

  /// Expires unread info: dart:io throws [StateError] when connection
  /// info is first read after the connection closes. No-op for eager
  /// instances and once any field has been read.
  void expire() {
    if (_expireOnClose && !_read) _expired = true;
  }

  void _touch() {
    if (_expired) {
      throw StateError('Connection info is no longer available');
    }
    _read = true;
  }

  @override
  int get localPort {
    _touch();
    return _localPort;
  }

  @override
  InternetAddress get remoteAddress {
    _touch();
    return _remoteAddress;
  }

  @override
  int get remotePort {
    _touch();
    return _remotePort;
  }
}

InternetAddress _inferRemoteAddress(String host) {
  if (host.isEmpty || host == 'localhost' || host == '127.0.0.1') {
    return InternetAddress.loopbackIPv4;
  }
  if (host == '::1' || host == '[::1]') {
    return InternetAddress.loopbackIPv6;
  }
  return InternetAddress.tryParse(host) ?? InternetAddress.loopbackIPv4;
}

/// In-memory `HttpSession` implementation used by bridge-backed requests.
final class BridgeSession extends MapBase<dynamic, dynamic>
    implements HttpSession {
  @override
  String id = 'bridge';

  @override
  bool isNew = false;

  Map<String, dynamic>? _data;

  Duration timeout = const Duration(minutes: 20);

  @override
  void destroy() => _data?.clear();

  @override
  set onTimeout(void Function() callback) {}

  @override
  dynamic operator [](Object? key) => key is String ? (_data?[key]) : null;

  @override
  void clear() => _data?.clear();

  @override
  Iterable<dynamic> get keys => _data?.keys ?? const <String>[];

  @override
  void operator []=(Object? key, dynamic value) {
    if (key is! String) {
      throw ArgumentError('Session keys must be strings');
    }
    (_data ??= <String, dynamic>{})[key] = value;
  }

  @override
  dynamic remove(Object? key) => key is String ? _data?.remove(key) : null;
}
