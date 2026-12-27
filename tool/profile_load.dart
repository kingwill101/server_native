import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Small duration-based HTTP load generator for profiling runs.
///
/// Drives `--connections` keep-alive workers against one endpoint and
/// prints a single JSON summary line on stdout. Pair with
/// `tool/cpu_profile_capture.dart` (VM CPU profile) and Linux `perf`
/// (native stacks) started over the same window; see
/// `.github/workflows/server_native_profiling.yml`.
Future<void> main(List<String> args) async {
  final options = _Options.parse(args);
  final client = HttpClient()
    ..maxConnectionsPerHost = options.connections
    ..autoUncompress = false;
  final bodyBytes = options.body == null
      ? null
      : Uint8List.fromList(utf8.encode(options.body!));
  final deadline = DateTime.now().add(options.duration);
  var ok = 0;
  var failed = 0;

  Future<void> worker() async {
    while (DateTime.now().isBefore(deadline)) {
      try {
        final request = options.method == 'POST'
            ? await client.post(options.host, options.port, options.path)
            : await client.get(options.host, options.port, options.path);
        if (bodyBytes != null) request.add(bodyBytes);
        final response = await request.close();
        await response.drain<void>();
        if (response.statusCode >= 200 && response.statusCode < 300) {
          ok++;
        } else {
          failed++;
        }
      } catch (_) {
        failed++;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
  }

  final stopwatch = Stopwatch()..start();
  await Future.wait([for (var i = 0; i < options.connections; i++) worker()]);
  stopwatch.stop();
  client.close(force: true);
  final seconds =
      stopwatch.elapsedMicroseconds / Duration.microsecondsPerSecond;
  stdout.writeln(
    jsonEncode({
      'host': options.host,
      'port': options.port,
      'path': options.path,
      'method': options.method,
      'connections': options.connections,
      'requests': ok,
      'errors': failed,
      'elapsedSeconds': double.parse(seconds.toStringAsFixed(3)),
      'requestsPerSecond': seconds == 0
          ? 0
          : double.parse((ok / seconds).toStringAsFixed(1)),
    }),
  );
}

final class _Options {
  const _Options({
    required this.host,
    required this.port,
    required this.duration,
    required this.connections,
    required this.path,
    required this.method,
    required this.body,
  });

  final String host;
  final int port;
  final Duration duration;
  final int connections;
  final String path;
  final String method;
  final String? body;

  static _Options parse(List<String> args) {
    var host = '127.0.0.1';
    var port = 8080;
    var duration = const Duration(seconds: 10);
    var connections = 64;
    var path = '/health';
    var method = 'GET';
    String? body;
    for (final arg in args) {
      if (arg.startsWith('--host=')) {
        host = arg.substring('--host='.length);
      } else if (arg.startsWith('--port=')) {
        port = int.parse(arg.substring('--port='.length));
      } else if (arg.startsWith('--duration=')) {
        duration = parseDuration(arg.substring('--duration='.length));
      } else if (arg.startsWith('--connections=')) {
        connections = int.parse(arg.substring('--connections='.length));
      } else if (arg.startsWith('--path=')) {
        path = arg.substring('--path='.length);
      } else if (arg.startsWith('--method=')) {
        method = arg.substring('--method='.length).toUpperCase();
      } else if (arg.startsWith('--body=')) {
        body = arg.substring('--body='.length);
      } else if (arg == '--help' || arg == '-h') {
        stdout.writeln(
          'Usage: dart run tool/profile_load.dart [--host=127.0.0.1] '
          '[--port=8080] [--duration=10s] [--connections=64] '
          '[--path=/health] [--method=GET] [--body=<text>]',
        );
        exit(0);
      } else {
        stderr.writeln('Unknown argument: $arg');
        exit(64);
      }
    }
    return _Options(
      host: host,
      port: port,
      duration: duration,
      connections: connections,
      path: path,
      method: method,
      body: body,
    );
  }

  static Duration parseDuration(String value) {
    final match = RegExp(r'^(\d+(?:\.\d+)?)(ms|s|m)?$')
        .firstMatch(value.trim());
    if (match == null) {
      stderr.writeln('Invalid --duration: $value (expected e.g. 10s, 500ms)');
      exit(64);
    }
    final amount = double.parse(match.group(1)!);
    return switch (match.group(2)) {
      'ms' => Duration(milliseconds: amount.toInt()),
      'm' => Duration(minutes: amount.toInt()),
      _ => Duration(seconds: amount.round()),
    };
  }
}
