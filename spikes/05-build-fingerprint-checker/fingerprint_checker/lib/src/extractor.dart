import 'dart:io';

import 'package:fingerprint_checker/src/artifact.dart';
import 'package:fingerprint_checker/src/extractors/build_meta.dart';
import 'package:fingerprint_checker/src/extractors/platform_channels.dart';
import 'package:fingerprint_checker/src/extractors/plugin_registrant.dart';
import 'package:fingerprint_checker/src/fingerprint.dart';
import 'package:fingerprint_checker/src/hashing.dart';
import 'package:path/path.dart' as p;

/// Per-side overrides for metadata the artifact itself cannot carry.
class ExtractionOverrides {
  const ExtractionOverrides({
    this.metaPath,
    this.lockfilePath,
    this.channelPatterns = defaultChannelPatterns,
  });

  final String? metaPath;
  final String? lockfilePath;
  final List<String> channelPatterns;
}

/// Reads all four fingerprints (plus the two advisory fields) from one
/// normalized artifact.
Fingerprint extractFingerprint({
  required NormalizedArtifact artifact,
  required String label,
  ExtractionOverrides overrides = const ExtractionOverrides(),
}) {
  final meta = _loadBuildMeta(artifact, overrides.metaPath);
  final lockfile = _resolveLockfile(artifact, overrides.lockfilePath);
  final channels = scanPlatformChannels(
    artifact.root,
    patterns: overrides.channelPatterns,
  );
  final registrant = scanPluginRegistrant(artifact.root);

  return Fingerprint(
    label: label,
    inputPath: artifact.inputPath,
    dartSdkVersion: meta?.dartVersion == null
        ? const FingerprintField.missing(
            'no build_meta.json / version.json with a Dart SDK version; '
            'pass --$_metaFlagHint or embed build_meta.json next to the build',
          )
        : FingerprintField(value: meta!.dartVersion, source: meta.source),
    pubspecLock: lockfile == null
        ? const FingerprintField.missing(
            'no pubspec.lock in or beside the artifact; pass --*-lockfile',
          )
        : FingerprintField(
            value: hashLockfile(lockfile),
            source: lockfile.path,
          ),
    platformChannels: channels == null
        ? const FingerprintField.missing(
            'no libapp.so / App.framework / kernel_blob.bin found',
          )
        : FingerprintField(
            value: channels.hash,
            source: channels.source,
            detail: '${channels.channels.length} channel names',
          ),
    pluginRegistrant: registrant == null
        ? const FingerprintField.missing(
            'no GeneratedPluginRegistrant, classes.dex or frameworks found',
          )
        : FingerprintField(
            value: registrant.hash,
            source: registrant.source,
            detail: registrant.detail,
          ),
    flutterVersion: meta?.flutterVersion == null
        ? const FingerprintField.missing('not reported by build metadata')
        : FingerprintField(value: meta!.flutterVersion, source: meta.source),
    engineRevision: meta?.engineRevision == null
        ? const FingerprintField.missing('not reported by build metadata')
        : FingerprintField(value: meta!.engineRevision, source: meta.source),
  );
}

const _metaFlagHint = '<side>-meta';

BuildMeta? _loadBuildMeta(NormalizedArtifact artifact, String? overridePath) {
  final candidates = <File>[
    if (overridePath != null) File(overridePath),
    ?findSidecar(artifact.sidecarDirs, 'build_meta.json'),
    ?findFileNamed(artifact.root, 'build_meta.json'),
    ?findFileNamed(artifact.root, 'version.json'),
  ];

  for (final file in candidates) {
    if (!file.existsSync()) continue;
    final meta = parseBuildMeta(file.readAsStringSync(), p.basename(file.path));
    if (meta != null) return meta;
  }
  return null;
}

File? _resolveLockfile(NormalizedArtifact artifact, String? overridePath) {
  if (overridePath != null) {
    final file = File(overridePath);
    if (!file.existsSync()) {
      throw UsageException('lockfile does not exist: $overridePath');
    }
    return file;
  }
  return findSidecar(artifact.sidecarDirs, 'pubspec.lock') ??
      findFileNamed(artifact.root, 'pubspec.lock');
}
