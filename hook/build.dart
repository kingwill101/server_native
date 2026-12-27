import 'dart:io';

import 'package:native_prebuilt/hooks.dart';

/// Resolves the Zig library from `binary/<target>/` inside the package
/// (see native_prebuilt.yaml). In a source checkout without bundles,
/// falls back to building from `zig/` via the recipe in
/// native_prebuilt.yaml.
Future<void> main(List<String> args) => nativePrebuiltBuild(
  args,
  bundledDirectory: 'binary',
  skipUndeclaredTargets: true,
  sourceDependencies: (input) => [
    input.packageRoot.resolve('zig/build.zig'),
    input.packageRoot.resolve('zig/build.zig.zon'),
    input.packageRoot.resolve('zig/protocol_dependencies.zig'),
    input.packageRoot.resolve('zig/protocol_sources.zig'),
    ...Directory.fromUri(input.packageRoot.resolve('zig/src/'))
        .listSync(recursive: true)
        .whereType<File>()
        .map((file) => file.uri),
    ...Directory.fromUri(input.packageRoot.resolve('zig/include/'))
        .listSync(recursive: true)
        .whereType<File>()
        .map((file) => file.uri),
  ],
);
