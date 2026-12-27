import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vm_service/vm_service.dart';
import 'package:vm_service/vm_service_io.dart';

/// Captures a named Dart CPU profile from a running VM service and
/// writes aggregate reports. Use with a server started under
/// `--observe`, e.g.:
///
///   dart --observe=0/127.0.0.1 example/devtools_profile_server.dart \
///     --mode=direct --port=18080 &
///   # drive load against the server, then:
///   dart run tool/cpu_profile_capture.dart \
///     `--uri=ws://127.0.0.1:<port>/<token>/ws` --duration=20s
///
/// Samples are cleared at connect, collected for `--duration`, and
/// aggregated into `cpu-profile.txt` / `cpu-profile.json` (plus the raw
/// `cpu-samples.json`) under `--out-dir`.
Future<void> main(List<String> args) async {
  final options = _Options.parse(args);
  final service = await vmServiceConnectUri(options.uri);
  try {
    final vm = await service.getVM();
    final isolates = vm.isolates ?? const <IsolateRef>[];
    if (isolates.isEmpty) {
      stderr.writeln('No isolates found at ${options.uri}');
      exitCode = 2;
      return;
    }
    final isolateId = isolates.first.id!;
    await service.clearCpuSamples(isolateId);
    await Future<void>.delayed(options.duration);
    final data = await service.getCpuSamples(isolateId, 0, 1 << 53);
    final report = _aggregate(data, isolateId, options.top);
    final outDir = Directory(options.outDir)..createSync(recursive: true);
    File('${outDir.path}/cpu-profile.txt').writeAsStringSync(report.text);
    File('${outDir.path}/cpu-profile.json').writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(report.json),
    );
    File('${outDir.path}/cpu-samples.json').writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(data.toJson()),
    );
    stdout.writeln(report.text);
  } finally {
    await service.dispose();
  }
}

typedef _Report = ({String text, Map<String, Object?> json});

_Report _aggregate(CpuSamples data, String isolateId, int top) {
  final functions = data.functions ?? const <ProfileFunction>[];
  String nameFor(int index) {
    if (index < 0 || index >= functions.length) return '?';
    final function = functions[index].function;
    if (function is FuncRef) {
      final owner = function.owner;
      final ownerName = owner is ClassRef ? owner.name : null;
      final name = function.name ?? '?';
      return (ownerName == null || ownerName.isEmpty)
          ? name
          : '$ownerName.$name';
    }
    try {
      return ((function as dynamic).name as String?) ?? '?';
    } catch (_) {
      return '?';
    }
  }

  final leaf = <String, int>{};
  final inclusive = <String, int>{};
  final samples = data.samples ?? const <CpuSample>[];
  for (final sample in samples) {
    final stack = sample.stack ?? const <int>[];
    if (stack.isEmpty) continue;
    final leafName = nameFor(stack.first);
    leaf[leafName] = (leaf[leafName] ?? 0) + 1;
    for (final index in stack.toSet()) {
      final name = nameFor(index);
      inclusive[name] = (inclusive[name] ?? 0) + 1;
    }
  }
  final total = samples.isEmpty ? (data.sampleCount ?? 0) : samples.length;
  List<MapEntry<String, int>> sorted(Map<String, int> counts) =>
      counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  final topLeaf = sorted(leaf).take(top).toList();
  final topInclusive = sorted(inclusive).take(top).toList();
  String pct(int count) =>
      total == 0 ? '0.0%' : '${(100 * count / total).toStringAsFixed(1)}%';
  final buf = StringBuffer()
    ..writeln('CPU profile for isolate $isolateId')
    ..writeln(
      'samples=$total periodMicros=${data.samplePeriod} '
      'functions=${functions.length}',
    )
    ..writeln()
    ..writeln('Top leaf (self):');
  for (final entry in topLeaf) {
    buf.writeln('  ${pct(entry.value)} ${entry.value} ${entry.key}');
  }
  buf.writeln();
  buf.writeln('Top inclusive:');
  for (final entry in topInclusive) {
    buf.writeln('  ${pct(entry.value)} ${entry.value} ${entry.key}');
  }
  Map<String, Object?> section(List<MapEntry<String, int>> entries) => {
    'entries': [
      for (final e in entries)
        {
          'function': e.key,
          'samples': e.value,
          'percent': total == 0 ? 0 : 100 * e.value / total,
        },
    ],
  };
  return (
    text: buf.toString(),
    json: {
      'isolateId': isolateId,
      'sampleCount': total,
      'samplePeriodMicros': data.samplePeriod,
      'maxStackDepth': data.maxStackDepth,
      'pid': data.pid,
      'topLeaf': section(topLeaf),
      'topInclusive': section(topInclusive),
    },
  );
}

final class _Options {
  const _Options({
    required this.uri,
    required this.duration,
    required this.outDir,
    required this.top,
  });

  final String uri;
  final Duration duration;
  final String outDir;
  final int top;

  static _Options parse(List<String> args) {
    String? uri;
    var duration = const Duration(seconds: 20);
    var outDir = '.dart_tool/server_native/profiling';
    var top = 30;
    for (final arg in args) {
      if (arg.startsWith('--uri=')) {
        uri = arg.substring('--uri='.length);
      } else if (arg.startsWith('--duration=')) {
        duration = parseDuration(arg.substring('--duration='.length));
      } else if (arg.startsWith('--out-dir=')) {
        outDir = arg.substring('--out-dir='.length);
      } else if (arg.startsWith('--top=')) {
        top = int.parse(arg.substring('--top='.length));
      } else if (arg == '--help' || arg == '-h') {
        stdout.writeln(
          'Usage: dart run tool/cpu_profile_capture.dart --uri=<ws-uri> '
          '[--duration=20s] [--out-dir=<dir>] [--top=30]',
        );
        exit(0);
      } else {
        stderr.writeln('Unknown argument: $arg');
        exit(64);
      }
    }
    if (uri == null || !uri.startsWith('ws')) {
      stderr.writeln('--uri=ws://... is required');
      exit(64);
    }
    return _Options(uri: uri, duration: duration, outDir: outDir, top: top);
  }

  static Duration parseDuration(String value) {
    final match = RegExp(r'^(\d+(?:\.\d+)?)(ms|s|m)?$')
        .firstMatch(value.trim());
    if (match == null) {
      stderr.writeln('Invalid --duration: $value (expected e.g. 20s, 500ms)');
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
