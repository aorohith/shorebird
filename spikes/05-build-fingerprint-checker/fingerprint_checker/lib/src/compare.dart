import 'package:fingerprint_checker/src/fingerprint.dart';
import 'package:fingerprint_checker/src/hashing.dart';

/// Why a field was flagged.
enum FindingKind {
  /// Both sides produced a value and the values differ.
  valueDiffers,

  /// Exactly one side produced a value.
  presentOnOneSide,

  /// Neither side produced a value, so the field could not be verified.
  indeterminate,
}

/// A single flagged field, renderable as one bullet line of output.
class Finding {
  const Finding({
    required this.field,
    required this.kind,
    required this.baseline,
    required this.candidate,
  });

  final String field;
  final FindingKind kind;
  final FingerprintField baseline;
  final FingerprintField candidate;

  static const _missingLabel = '<missing>';

  String _render(FingerprintField f, {required bool verbose}) {
    final value = f.value;
    if (value == null) return _missingLabel;
    return verbose ? value : shortenHash(value);
  }

  /// The bullet body, e.g. `dart_sdk_version: baseline=3.5.4 candidate=3.6.0`.
  String describe({bool verbose = false}) {
    final buffer = StringBuffer(
      '$field: baseline=${_render(baseline, verbose: verbose)} '
      'candidate=${_render(candidate, verbose: verbose)}',
    );
    if (kind == FindingKind.indeterminate) {
      buffer.write(' (could not be determined for either build)');
    }
    if (verbose) {
      buffer.write(
        '\n      baseline source=${baseline.source}'
        ' candidate source=${candidate.source}',
      );
    }
    return buffer.toString();
  }
}

/// Outcome of comparing two [Fingerprint]s.
class CompareResult {
  const CompareResult({required this.mismatches, required this.warnings});

  /// Findings that fail the check.
  final List<Finding> mismatches;

  /// Findings worth printing that do not by themselves fail the check.
  final List<Finding> warnings;

  bool get isPass => mismatches.isEmpty;
}

/// Compares [baseline] against [candidate].
///
/// When [strict] is true, a field that could not be determined on either side,
/// and any advisory field mismatch (Flutter version / engine revision), is
/// escalated from a warning to a failure.
CompareResult compareFingerprints(
  Fingerprint baseline,
  Fingerprint candidate, {
  bool strict = false,
}) {
  final mismatches = <Finding>[];
  final warnings = <Finding>[];

  void classify(
    String field,
    FingerprintField a,
    FingerprintField b, {
    required bool gating,
  }) {
    if (!a.isPresent && !b.isPresent) {
      // An advisory field that neither build reports is just absent metadata,
      // not something worth reporting.
      if (!gating) return;
      final finding = Finding(
        field: field,
        kind: FindingKind.indeterminate,
        baseline: a,
        candidate: b,
      );
      (strict ? mismatches : warnings).add(finding);
      return;
    }
    if (a.value == b.value) return;

    final finding = Finding(
      field: field,
      kind: a.isPresent && b.isPresent
          ? FindingKind.valueDiffers
          : FindingKind.presentOnOneSide,
      baseline: a,
      candidate: b,
    );
    // A field present on only one side means the two artifacts were not built
    // the same way; that is a real signal, so it fails even when advisory.
    if (gating || strict || finding.kind == FindingKind.presentOnOneSide) {
      mismatches.add(finding);
    } else {
      warnings.add(finding);
    }
  }

  final baselineGating = baseline.gatingFields;
  final candidateGating = candidate.gatingFields;
  for (final field in baselineGating.keys) {
    classify(
      field,
      baselineGating[field]!,
      candidateGating[field]!,
      gating: true,
    );
  }

  final baselineAdvisory = baseline.advisoryFields;
  final candidateAdvisory = candidate.advisoryFields;
  for (final field in baselineAdvisory.keys) {
    classify(
      field,
      baselineAdvisory[field]!,
      candidateAdvisory[field]!,
      gating: false,
    );
  }

  return CompareResult(mismatches: mismatches, warnings: warnings);
}

/// Renders [result] in the runbook's output format.
String renderResult(CompareResult result, {bool verbose = false}) {
  final buffer = StringBuffer();
  if (result.isPass) {
    buffer.writeln('PASS — all fingerprints match');
  } else {
    buffer.writeln('FAIL — ${result.mismatches.length} mismatch(es):');
    for (final mismatch in result.mismatches) {
      buffer.writeln('  • ${mismatch.describe(verbose: verbose)}');
    }
  }
  if (result.warnings.isNotEmpty) {
    buffer.writeln('WARN — ${result.warnings.length} advisory finding(s):');
    for (final warning in result.warnings) {
      buffer.writeln('  • ${warning.describe(verbose: verbose)}');
    }
  }
  return buffer.toString().trimRight();
}
