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
final List<RegExp> _dexPluginPatterns = [
  RegExp(r'L[A-Za-z0-9_/$]+Plugin;'),
  RegExp(r'L[A-Za-z0-9_/$]*GeneratedPluginRegistrant;'),
];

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

/// Plugin class descriptors found in raw dex bytes.
Set<String> findPluginDescriptorsInDex(Uint8List bytes) =>
    findPluginDescriptors(extractAsciiStrings(bytes));

/// Result of fingerprinting the plugin registrant of one artifact.
typedef RegistrantScan = ({String hash, String source, String detail});

/// Fingerprints the plugin registrant of the artifact rooted at [root].
///
/// Strategy, in order:
///  1. The generated registrant source file, when it ships inside the artifact
///     (or when the input is a build/source directory).
///  2. **MVP shortcut** for compiled Android artifacts: instead of a full
///     semantic DEX diff (Shorebird's `packages/dex`), hash the sorted set of
///     `*Plugin;` type descriptors in `classes*.dex`. Adding, removing or
///     renaming a plugin changes that set; unrelated Dart changes do not.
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
    final descriptors = <String>{};
    for (final dex in dexFiles) {
      descriptors.addAll(findPluginDescriptorsInDex(dex.readAsBytesSync()));
    }
    return (
      hash: hashStringSet(descriptors),
      source: dexFiles.map((f) => p.basename(f.path)).join(','),
      detail: '${descriptors.length} plugin class descriptors in dex',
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
