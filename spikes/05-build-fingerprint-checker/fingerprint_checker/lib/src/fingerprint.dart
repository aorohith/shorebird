/// A single fingerprint value plus provenance describing where it came from.
///
/// [value] is `null` when the field could not be determined for an artifact;
/// callers must decide how strict to be about unknown fields rather than
/// silently treating "unknown" as "equal".
class FingerprintField {
  const FingerprintField({required this.value, required this.source, this.detail});

  /// An undeterminable field, e.g. no lockfile shipped with the artifact.
  const FingerprintField.missing(String reason)
    : value = null,
      source = 'unavailable',
      detail = reason;

  final String? value;

  /// Where the value came from, e.g. `build_meta.json`, `classes.dex`.
  final String source;

  /// Extra human-readable context, e.g. how many channels were found.
  final String? detail;

  bool get isPresent => value != null;

  Map<String, Object?> toJson() => {
    'value': value,
    'source': source,
    if (detail != null) 'detail': detail,
  };
}

/// The four fingerprints the spike compares, plus the two Flutter/engine
/// identifiers that are collected opportunistically and gated as warnings.
class Fingerprint {
  const Fingerprint({
    required this.label,
    required this.inputPath,
    required this.dartSdkVersion,
    required this.pubspecLock,
    required this.platformChannels,
    required this.pluginRegistrant,
    required this.flutterVersion,
    required this.engineRevision,
  });

  /// `baseline` or `candidate`.
  final String label;
  final String inputPath;

  final FingerprintField dartSdkVersion;
  final FingerprintField pubspecLock;
  final FingerprintField platformChannels;
  final FingerprintField pluginRegistrant;

  /// Extensions beyond the runbook's four fields; compared as warnings.
  final FingerprintField flutterVersion;
  final FingerprintField engineRevision;

  /// The four gating fields, keyed by the name printed in mismatch lines.
  Map<String, FingerprintField> get gatingFields => {
    'dart_sdk_version': dartSdkVersion,
    'pubspec_lock': pubspecLock,
    'platform_channels': platformChannels,
    'plugin_registrant': pluginRegistrant,
  };

  /// Fields that are informative but not part of the runbook's four; a
  /// mismatch here is a warning unless `--strict` is passed.
  Map<String, FingerprintField> get advisoryFields => {
    'flutter_version': flutterVersion,
    'engine_revision': engineRevision,
  };

  Map<String, Object?> toJson() => {
    'label': label,
    'input': inputPath,
    for (final entry in gatingFields.entries) entry.key: entry.value.toJson(),
    for (final entry in advisoryFields.entries) entry.key: entry.value.toJson(),
  };
}
