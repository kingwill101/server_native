part of 'server_boot.dart';

/// Tracks open sockets and in-flight request counts for a proxy runtime.
///
/// Used to implement `HttpServer.connectionsInfo()` semantics on top of the
/// native transport listener(s).
final class _ProxyConnectionCounters {
  int _openSockets = 0;
  int _activeRequests = 0;
  int _detached = 0;
  void onDetached() => _detached++;
  void onDetachedClosed() {
    if (_detached > 0) _detached--;
  }

  /// Records a newly accepted backend bridge socket.
  void onSocketOpened() {
    _openSockets++;
  }

  /// Records socket close and clamps active request count.
  void onSocketClosed() {
    if (_openSockets > 0) {
      _openSockets--;
    }
    if (_activeRequests > _openSockets) {
      _activeRequests = _openSockets;
    }
  }

  /// Records request dispatch start for one bridge frame.
  void onRequestStarted() {
    _activeRequests++;
  }

  /// Records request dispatch completion.
  void onRequestCompleted() {
    if (_activeRequests > 0) {
      _activeRequests--;
    }
  }

  /// Returns a current [HttpConnectionsInfo] snapshot.
  HttpConnectionsInfo snapshot() {
    final info = HttpConnectionsInfo();
    info.total = (_openSockets - _detached).clamp(0, _openSockets);
    info.active = (_activeRequests - _detached).clamp(0, _activeRequests);
    info.idle = (info.total - info.active).clamp(0, info.total);
    info.closing = 0;
    return info;
  }

  /// Clears tracked counters.
  void reset() {
    _openSockets = 0;
    _activeRequests = 0;
  }
}
