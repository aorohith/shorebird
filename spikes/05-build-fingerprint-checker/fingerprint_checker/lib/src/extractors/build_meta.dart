import 'dart:convert';

/// Build-time metadata that the builder is expected to emit alongside each
/// artifact (`build_meta.json`), because a release APK does not otherwise
/// record which Dart SDK produced its AOT snapshot.
class BuildMeta {
  const BuildMeta({
    required this.dartVersion,
    required this.flutterVersion,
    required this.engineRevision,
    required this.source,
  });

  final String? dartVersion;
  final String? flutterVersion;
  final String? engineRevision;

  /// Path or filename the values came from, used as field provenance.
  final String source;

  bool get isEmpty =>
      dartVersion == null && flutterVersion == null && engineRevision == null;
}

String? _firstString(Map<String, Object?> json, List<String> keys) {
  for (final key in keys) {
    final value = json[key];
    if (value is String && value.trim().isNotEmpty) return value.trim();
  }
  return null;
}

/// `flutter --version --machine` reports e.g. `3.9.2 (build 3.9.2)`; only the
/// leading semver identifies the SDK.
String? _normalizeDartVersion(String? raw) => raw?.split(RegExp(r'\s+')).first;

/// Parses `build_meta.json` or `flutter_assets/version.json`.
///
/// Accepts both snake_case (runbook schema) and the camelCase keys emitted by
/// `flutter --version --machine`, so a builder can pipe either in.
BuildMeta? parseBuildMeta(String contents, String source) {
  final Object? decoded;
  try {
    decoded = jsonDecode(contents);
  } on FormatException {
    return null;
  }
  if (decoded is! Map<String, Object?>) return null;

  final meta = BuildMeta(
    dartVersion: _normalizeDartVersion(
      _firstString(decoded, ['dart_version', 'dartVersion', 'dartSdkVersion']),
    ),
    flutterVersion: _firstString(decoded, [
      'flutter_version',
      'flutterVersion',
      'frameworkVersion',
    ]),
    engineRevision: _firstString(decoded, [
      'engine_revision',
      'engineRevision',
    ]),
    source: source,
  );
  return meta.isEmpty ? null : meta;
}
