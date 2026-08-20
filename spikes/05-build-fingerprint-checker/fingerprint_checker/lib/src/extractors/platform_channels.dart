import 'dart:io';
import 'dart:typed_data';

import 'package:fingerprint_checker/src/artifact.dart';
import 'package:fingerprint_checker/src/hashing.dart';
import 'package:path/path.dart' as p;

/// Patterns for platform-channel names as they appear in the AOT snapshot's
/// string data.
///
/// Deliberately narrow. A broad pattern would also match unrelated Dart string
/// literals, and since the whole point of a patch is that Dart code changed,
/// broad matching would flag every patch as a channel mismatch.
///
/// The leading lookbehind prevents matching inside asset paths such as
/// `packages/flutter/lib/...`.
const List<String> defaultChannelPatterns = [
  r'(?<![A-Za-z0-9_./-])flutter/[a-z][a-z0-9_]*',
  r'(?<![A-Za-z0-9_./-])plugins\.flutter\.io/[A-Za-z0-9_./-]+',
  r'(?<![A-Za-z0-9_./-])dev\.flutter\.pigeon\.[A-Za-z0-9_.]+',
];

/// ABI preference order, so both artifacts are scanned with the same ABI even
/// when they ship several.
const List<String> _abiPreference = ['arm64-v8a', 'armeabi-v7a', 'x86_64', 'x86'];

/// Locates the AOT snapshot to scan: `libapp.so` on Android, `App.framework/App`
/// on iOS, falling back to the JIT kernel blob for debug artifacts.
File? findSnapshotBinary(Directory root) {
  final files = listFiles(root);

  final libapps = files
      .where((file) => p.basename(file.path) == 'libapp.so')
      .toList();
  if (libapps.isNotEmpty) {
    for (final abi in _abiPreference) {
      final match = libapps.firstWhere(
        (file) => p.split(file.path).contains(abi),
        orElse: () => File(''),
      );
      if (match.path.isNotEmpty) return match;
    }
    return libapps.first;
  }

  for (final file in files) {
    if (p.basename(file.path) == 'App' &&
        file.parent.path.endsWith('App.framework')) {
      return file;
    }
  }

  for (final file in files) {
    if (p.basename(file.path) == 'kernel_blob.bin') return file;
  }
  return null;
}

/// Extracts channel-name-looking tokens from a `strings(1)`-style dump.
Set<String> findChannelNames(
  Iterable<String> strings, {
  List<String> patterns = defaultChannelPatterns,
}) {
  final regexes = patterns.map(RegExp.new).toList();
  final channels = <String>{};
  for (final line in strings) {
    for (final regex in regexes) {
      for (final match in regex.allMatches(line)) {
        channels.add(match.group(0)!);
      }
    }
  }
  return channels;
}

/// Channel names found in [bytes].
Set<String> findChannelNamesInBinary(
  Uint8List bytes, {
  List<String> patterns = defaultChannelPatterns,
}) => findChannelNames(extractAsciiStrings(bytes), patterns: patterns);

/// Compiled Android bytecode, which holds the native half of every channel.
List<File> findDexFiles(Directory root) => listFiles(root)
    .where((f) => RegExp(r'^classes\d*\.dex$').hasMatch(p.basename(f.path)))
    .toList();

/// Result of scanning one artifact for channels.
typedef ChannelScan = ({String hash, Set<String> channels, String source});

/// Hashes every channel name reachable in [root].
///
/// Both halves of a channel are scanned: the AOT snapshot (the Dart side) and
/// `classes*.dex` (the native side). Scanning only the snapshot misses plugins
/// whose Dart entry points were tree-shaken out because the app never calls
/// them — their native handlers still ship, and still change the app's channel
/// surface.
ChannelScan? scanPlatformChannels(
  Directory root, {
  List<String> patterns = defaultChannelPatterns,
}) {
  final sources = <File>[?findSnapshotBinary(root), ...findDexFiles(root)];
  if (sources.isEmpty) return null;

  final channels = <String>{};
  for (final file in sources) {
    channels.addAll(
      findChannelNamesInBinary(file.readAsBytesSync(), patterns: patterns),
    );
  }
  return (
    hash: hashStringSet(channels),
    channels: channels,
    source: sources
        .map((f) => p.relative(f.path, from: root.path))
        .join(', '),
  );
}
