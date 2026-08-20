/// Synthesizes build outputs that mimic the layout of an extracted Flutter
/// release APK, for exercising the checker without waiting on real builds.
///
/// These are fixtures, not real artifacts: the AOT snapshot and dex files are
/// plausible byte blobs carrying the strings the extractors look for, not
/// genuine ELF/DEX containers. Everything the extractors actually read
/// (string tables, sidecar metadata, lockfile text) is faithful.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// A plugin as it appears across the artifacts a build produces.
class FixturePlugin {
  const FixturePlugin({
    required this.package,
    required this.dexDescriptor,
    required this.javaClass,
    required this.channel,
    required this.version,
  });

  /// A plugin named [package], with class names derived the way the Flutter
  /// tool derives them.
  factory FixturePlugin.named(String package, {String version = '1.0.0'}) {
    final camel = package
        .split('_')
        .map((part) => part[0].toUpperCase() + part.substring(1))
        .join();
    final flat = package.replaceAll('_', '');
    return FixturePlugin(
      package: package,
      dexDescriptor: 'Lio/flutter/plugins/$flat/${camel}Plugin;',
      javaClass: 'io.flutter.plugins.$flat.${camel}Plugin',
      channel: 'plugins.flutter.io/$package',
      version: version,
    );
  }

  /// The pigeon channel a modern plugin registers on the native side.
  String get pigeonChannel {
    final api = javaClass.split('.').last.replaceAll('Plugin', 'Api');
    return 'dev.flutter.pigeon.$package.$api.doThing';
  }

  final String package;
  final String dexDescriptor;
  final String javaClass;
  final String channel;
  final String version;
}

/// Everything that distinguishes one fixture build from another.
class FixtureSpec {
  const FixtureSpec({
    this.dartVersion = '3.6.2',
    this.flutterVersion = '3.27.4',
    this.engineRevision = '82bd5b7209a3e4e2ae0fef4f5c9c0e6c1d1a2b3c',
    this.extraLockEntries = const {},
    this.plugins = const [],
    this.snapshotNonce = 'build-0001',
    this.minifiedDex = true,
  });

  final String dartVersion;
  final String flutterVersion;
  final String engineRevision;

  /// Extra `package: version` pairs written into `pubspec.lock`.
  final Map<String, String> extraLockEntries;

  final List<FixturePlugin> plugins;

  /// Mirrors a real `flutter build apk --release`, where R8 renames plugin
  /// classes so only the registrant's log literals name them. Set false to
  /// mimic an unminified build that still carries `*Plugin;` descriptors.
  final bool minifiedDex;

  /// Stand-in for recompiled Dart code: changes the snapshot bytes without
  /// changing any channel name, exactly like an ordinary patch build.
  final String snapshotNonce;

  FixtureSpec copyWith({
    String? dartVersion,
    String? flutterVersion,
    String? engineRevision,
    Map<String, String>? extraLockEntries,
    List<FixturePlugin>? plugins,
    String? snapshotNonce,
    bool? minifiedDex,
  }) => FixtureSpec(
    dartVersion: dartVersion ?? this.dartVersion,
    flutterVersion: flutterVersion ?? this.flutterVersion,
    engineRevision: engineRevision ?? this.engineRevision,
    extraLockEntries: extraLockEntries ?? this.extraLockEntries,
    plugins: plugins ?? this.plugins,
    snapshotNonce: snapshotNonce ?? this.snapshotNonce,
    minifiedDex: minifiedDex ?? this.minifiedDex,
  );
}

/// Framework channels present in every Flutter app.
const _frameworkChannels = [
  'flutter/platform',
  'flutter/textinput',
  'flutter/lifecycle',
  'flutter/navigation',
  'flutter/keyevent',
  'flutter/system',
  'flutter/accessibility',
];

/// Strings that look channel-adjacent but must not be picked up, so the
/// fixtures also guard against an over-broad channel pattern.
const _decoyStrings = [
  'packages/flutter/lib/src/widgets/framework.dart',
  'packages/flutter/lib/src/material/app.dart',
  'file:///Users/ci/app/lib/main.dart',
];

const _baseDexDescriptors = [
  'Lio/flutter/plugins/GeneratedPluginRegistrant;',
  'Lio/flutter/embedding/engine/FlutterEngine;',
  'Lio/flutter/embedding/android/FlutterActivity;',
  'Landroidx/lifecycle/DefaultLifecycleObserver;',
];

Uint8List _binaryWithStrings(List<String> strings, {required int seed}) {
  final random = Random(seed);
  final bytes = BytesBuilder();
  // A plausible ELF header so the blob does not look like plain text.
  bytes.add([0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00]);
  for (final value in strings) {
    bytes.add(List.generate(4 + random.nextInt(8), (_) => random.nextInt(32)));
    bytes.add(utf8.encode(value));
    bytes.addByte(0);
  }
  bytes.add(List.generate(256, (_) => random.nextInt(256)));
  return bytes.toBytes();
}

String _registrantSource(List<FixturePlugin> plugins) {
  final registrations = plugins
      .map(
        (plugin) => '    flutterEngine.getPlugins().add(new '
            '${plugin.javaClass}());',
      )
      .join('\n');
  return '''
package io.flutter.plugins;

import io.flutter.embedding.engine.FlutterEngine;

/**
 * Generated file. Do not edit.
 */
public final class GeneratedPluginRegistrant {
  public static void registerWith(FlutterEngine flutterEngine) {
$registrations
  }
}
''';
}

String _lockfile(FixtureSpec spec) {
  final entries = <String, String>{
    'characters': '1.3.0',
    'collection': '1.19.0',
    'material_color_utilities': '0.11.1',
    'meta': '1.16.0',
    ...spec.extraLockEntries,
    for (final plugin in spec.plugins) plugin.package: plugin.version,
  };
  final sortedNames = entries.keys.toList()..sort();
  final buffer = StringBuffer('# Generated by pub\n# See https://dart.dev\n');
  buffer.writeln('packages:');
  for (final name in sortedNames) {
    buffer.writeln('  $name:');
    buffer.writeln('    dependency: transitive');
    buffer.writeln('    description:');
    buffer.writeln('      name: $name');
    buffer.writeln('      url: "https://pub.dev"');
    buffer.writeln('    source: hosted');
    buffer.writeln('    version: "${entries[name]}"');
  }
  // pubspec.lock records the constraints declared in pubspec.yaml, not the SDK
  // that ran pub, so these stay fixed as the fixture's SDK version varies.
  buffer.writeln('sdks:');
  buffer.writeln('  dart: ">=3.5.0 <4.0.0"');
  buffer.writeln('  flutter: ">=3.24.0"');
  return buffer.toString();
}

/// Writes one fixture build under `<root>/<name>/` and returns that directory.
///
/// The directory doubles as both supported input shapes: pass the directory
/// itself to exercise the build-directory path, or `<dir>/app-release.apk` to
/// exercise archive extraction. Sidecar `build_meta.json` and `pubspec.lock`
/// sit at the top level, which is where the checker looks beside an artifact.
Directory buildFixture({
  required Directory root,
  required String name,
  required FixtureSpec spec,
  bool includeRegistrantSource = false,
}) {
  final dir = Directory(p.join(root.path, name));
  if (dir.existsSync()) dir.deleteSync(recursive: true);
  dir.createSync(recursive: true);

  File(p.join(dir.path, 'build_meta.json')).writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert({
      'flutter_version': spec.flutterVersion,
      'dart_version': spec.dartVersion,
      'engine_revision': spec.engineRevision,
    })}\n',
  );
  File(p.join(dir.path, 'pubspec.lock')).writeAsStringSync(_lockfile(spec));

  final payload = Directory(p.join(dir.path, 'payload'))
    ..createSync(recursive: true);

  File(p.join(payload.path, 'AndroidManifest.xml'))
      .writeAsStringSync('<manifest package="com.example.fp_fixture" />\n');

  final libDir = Directory(p.join(payload.path, 'lib', 'arm64-v8a'))
    ..createSync(recursive: true);
  // The plugin's Dart-side channel is deliberately absent: as observed in a
  // real build, adding a dependency the app never imports leaves the AOT
  // snapshot's channel set untouched, so the dex scan has to carry the signal.
  File(p.join(libDir.path, 'libapp.so')).writeAsBytesSync(
    _binaryWithStrings([
      ..._frameworkChannels,
      ..._decoyStrings,
      'dart-snapshot-${spec.snapshotNonce}',
    ], seed: spec.snapshotNonce.hashCode),
  );
  File(p.join(libDir.path, 'libflutter.so')).writeAsBytesSync(
    _binaryWithStrings(['flutter engine placeholder'], seed: 7),
  );

  File(p.join(payload.path, 'classes.dex')).writeAsBytesSync(
    _binaryWithStrings([
      ..._baseDexDescriptors,
      ..._frameworkChannels,
      for (final plugin in spec.plugins) ...[
        'Error registering plugin ${plugin.package}, ${plugin.javaClass}',
        plugin.pigeonChannel,
        if (!spec.minifiedDex) plugin.dexDescriptor,
      ],
    ], seed: 42),
  );

  final assets = Directory(p.join(payload.path, 'assets', 'flutter_assets'))
    ..createSync(recursive: true);
  File(p.join(assets.path, 'AssetManifest.json')).writeAsStringSync('{}\n');

  if (includeRegistrantSource) {
    final registrantDir = Directory(
      p.join(dir.path, 'android/app/src/main/java/io/flutter/plugins'),
    )..createSync(recursive: true);
    File(p.join(registrantDir.path, 'GeneratedPluginRegistrant.java'))
        .writeAsStringSync(_registrantSource(spec.plugins));
  }

  final encoder = ZipFileEncoder()
    ..create(p.join(dir.path, 'app-release.apk'));
  for (final entity in payload.listSync(recursive: true).whereType<File>()) {
    encoder.addFileSync(entity, p.relative(entity.path, from: payload.path));
  }
  encoder.closeSync();

  return dir;
}
