import 'dart:io';
import 'dart:typed_data';

import 'package:fingerprint_checker/src/artifact.dart';
import 'package:fingerprint_checker/src/hashing.dart';
import 'package:path/path.dart' as p;

/// Filenames of the generated registrant, in the order they are preferred.
const List<String> generatedRegistrantFileNames = [
  'GeneratedPluginRegistrant.java',
  'GeneratedPluginRegistrant.kt',
  'GeneratedPluginRegistrant.m',
  'GeneratedPluginRegistrant.swift',
];

/// Dex type descriptors for plugin classes, e.g.
/// `Lio/flutter/plugins/urllauncher/UrlLauncherPlugin;`.
///
/// Only present in unminified builds; R8 renames these in a release build.
final List<RegExp> _dexPluginPatterns = [
  RegExp(r'L[A-Za-z0-9_/$]+Plugin;'),
  RegExp(r'L[A-Za-z0-9_/$]*GeneratedPluginRegistrant;'),
];

/// The literal `GeneratedPluginRegistrant.registerWith` emits for each plugin
/// it registers:
///
/// ```java
/// Log.e(TAG, "Error registering plugin url_launcher_android, "
///     + "io.flutter.plugins.urllauncher.UrlLauncherPlugin", e);
/// ```
///
/// R8 rewrites class *references* but not this string constant, so it survives
/// release minification and names the registered plugin and its class exactly.
final RegExp _registrantLogPattern = RegExp(
  r'Error registering plugin ([A-Za-z0-9_.\-]+), ([A-Za-z0-9_.$]+)',
);

/// Plugin class descriptors found in a dex string dump.
Set<String> findPluginDescriptors(Iterable<String> strings) {
  final descriptors = <String>{};
  for (final line in strings) {
    for (final regex in _dexPluginPatterns) {
      for (final match in regex.allMatches(line)) {
        descriptors.add(match.group(0)!);
      }
    }
  }
  return descriptors;
}

/// `<plugin package>,<plugin class>` pairs registered by the generated
/// registrant, recovered from its per-plugin log literals.
Set<String> findRegisteredPlugins(Iterable<String> strings) {
  final plugins = <String>{};
  for (final line in strings) {
    for (final match in _registrantLogPattern.allMatches(line)) {
      plugins.add('${match.group(1)},${match.group(2)}');
    }
  }
  return plugins;
}

/// Plugin class descriptors found in raw dex bytes.
Set<String> findPluginDescriptorsInDex(Uint8List bytes) =>
    findPluginDescriptors(extractAsciiStrings(bytes));

/// Everything in one dex that identifies the plugin registrant's contents.
Set<String> findRegistrantEvidenceInDex(Uint8List bytes) {
  final strings = extractAsciiStrings(bytes);
  return {
    ...findPluginDescriptors(strings),
    ...findRegisteredPlugins(strings).map((entry) => 'registers:$entry'),
  };
}

/// Result of fingerprinting the plugin registrant of one artifact.
typedef RegistrantScan = ({String hash, String source, String detail});

/// Fingerprints the plugin registrant of the artifact rooted at [root].
///
/// Strategy, in order:
///  1. The generated registrant source file, when it ships inside the artifact
///     (or when the input is a build/source directory).
///  2. **MVP shortcut** for compiled Android artifacts: instead of a full
///     semantic DEX diff (Shorebird's `packages/dex`), hash the sorted set of
///     registrant evidence in `classes*.dex` — the per-plugin registration log
///     literals plus any unminified `*Plugin;` type descriptors. Adding,
///     removing or renaming a plugin changes that set; unrelated Dart changes
///     do not, because Dart code lives in the AOT snapshot rather than the dex.
///  3. iOS: the sorted set of embedded `*.framework` names, which is how
///     registered plugins manifest in a built `.app`.
RegistrantScan? scanPluginRegistrant(Directory root) {
  final files = listFiles(root);

  for (final name in generatedRegistrantFileNames) {
    final match = files.where((f) => p.basename(f.path) == name).firstOrNull;
    if (match != null) {
      return (
        hash: hashCanonicalText(match.readAsStringSync()),
        source: p.relative(match.path, from: root.path),
        detail: 'generated registrant source',
      );
    }
  }

  final dexFiles = files
      .where((f) => RegExp(r'^classes\d*\.dex$').hasMatch(p.basename(f.path)))
      .toList();
  if (dexFiles.isNotEmpty) {
    final evidence = <String>{};
    for (final dex in dexFiles) {
      evidence.addAll(findRegistrantEvidenceInDex(dex.readAsBytesSync()));
    }
    final registered = evidence
        .where((entry) => entry.startsWith('registers:'))
        .length;
    return (
      hash: hashStringSet(evidence),
      source: dexFiles.map((f) => p.basename(f.path)).join(','),
      detail: '$registered registered plugin(s), '
          '${evidence.length - registered} plugin class descriptor(s) in dex',
    );
  }

  final frameworks = files
      .map((f) => f.path)
      .where((path) => path.contains('.framework/'))
      .map((path) {
        final segment = p
            .split(path)
            .firstWhere((s) => s.endsWith('.framework'), orElse: () => '');
        return segment;
      })
      .where((name) => name.isNotEmpty)
      .toSet();
  if (frameworks.isNotEmpty) {
    return (
      hash: hashStringSet(frameworks),
      source: 'Frameworks/*.framework',
      detail: '${frameworks.length} embedded frameworks',
    );
  }

  return null;
}
