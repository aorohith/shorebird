import 'package:fingerprint_checker/src/compare.dart';
import 'package:fingerprint_checker/src/fingerprint.dart';
import 'package:test/test.dart';

const _lockHash =
    '3a7bd3e2360a3d29eea436fcfb7e44c735d117c42d1c1835420b6b9942dd4f1b';
const _otherLockHash =
    'b5bb9d8014a0f9b1d61e21e796d78dccdf1352f23cd32812f4850b878ae4944c';

Fingerprint _fingerprint({
  required String label,
  String? dartSdkVersion = '3.6.2',
  String? pubspecLock = _lockHash,
  String? platformChannels = 'channels-hash',
  String? pluginRegistrant = 'registrant-hash',
  String? flutterVersion = '3.27.4',
  String? engineRevision = 'engine-abc',
}) {
  FingerprintField field(String? value) => value == null
      ? const FingerprintField.missing('not found')
      : FingerprintField(value: value, source: 'test');

  return Fingerprint(
    label: label,
    inputPath: '/tmp/$label',
    dartSdkVersion: field(dartSdkVersion),
    pubspecLock: field(pubspecLock),
    platformChannels: field(platformChannels),
    pluginRegistrant: field(pluginRegistrant),
    flutterVersion: field(flutterVersion),
    engineRevision: field(engineRevision),
  );
}

void main() {
  group('compareFingerprints', () {
    test('identical fingerprints pass with no findings', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate'),
      );
      expect(result.isPass, isTrue);
      expect(result.mismatches, isEmpty);
      expect(result.warnings, isEmpty);
    });

    test('dart sdk bump fails on dart_sdk_version', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', dartSdkVersion: '3.7.0'),
      );
      expect(result.isPass, isFalse);
      expect(result.mismatches.map((m) => m.field), ['dart_sdk_version']);
      expect(result.mismatches.single.kind, FindingKind.valueDiffers);
    });

    test('lockfile change fails on pubspec_lock', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', pubspecLock: _otherLockHash),
      );
      expect(result.mismatches.map((m) => m.field), ['pubspec_lock']);
    });

    test('plugin add fails on plugin_registrant and platform_channels', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(
          label: 'candidate',
          pluginRegistrant: 'registrant-hash-2',
          platformChannels: 'channels-hash-2',
        ),
      );
      expect(
        result.mismatches.map((m) => m.field),
        containsAll(['plugin_registrant', 'platform_channels']),
      );
      expect(result.mismatches, hasLength(2));
    });

    test('platform channel change alone fails on platform_channels', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', platformChannels: 'channels-hash-2'),
      );
      expect(result.mismatches.map((m) => m.field), ['platform_channels']);
      expect(result.mismatches.single.kind, FindingKind.valueDiffers);
    });

    test('plugin registrant change alone fails on plugin_registrant', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', pluginRegistrant: 'registrant-hash-2'),
      );
      expect(result.mismatches.map((m) => m.field), ['plugin_registrant']);
    });

    test('reports every mismatched field, not just the first', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(
          label: 'candidate',
          dartSdkVersion: '3.7.0',
          pubspecLock: _otherLockHash,
          platformChannels: 'x',
          pluginRegistrant: 'y',
        ),
      );
      expect(result.mismatches, hasLength(4));
    });

    test('a field present on only one side is a failure', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', pubspecLock: null),
      );
      expect(result.mismatches.single.field, 'pubspec_lock');
      expect(result.mismatches.single.kind, FindingKind.presentOnOneSide);
    });

    test('a gating field missing on both sides warns but does not fail', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline', dartSdkVersion: null),
        _fingerprint(label: 'candidate', dartSdkVersion: null),
      );
      expect(result.isPass, isTrue);
      expect(result.warnings.single.field, 'dart_sdk_version');
      expect(result.warnings.single.kind, FindingKind.indeterminate);
    });

    test('--strict escalates an undeterminable gating field to a failure', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline', dartSdkVersion: null),
        _fingerprint(label: 'candidate', dartSdkVersion: null),
        strict: true,
      );
      expect(result.isPass, isFalse);
      expect(result.mismatches.single.field, 'dart_sdk_version');
    });

    test('engine revision drift warns by default', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', engineRevision: 'engine-def'),
      );
      expect(result.isPass, isTrue);
      expect(result.warnings.single.field, 'engine_revision');
    });

    test('engine revision drift fails under --strict', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', engineRevision: 'engine-def'),
        strict: true,
      );
      expect(result.mismatches.single.field, 'engine_revision');
    });

    test('advisory fields absent on both sides are silent', () {
      final result = compareFingerprints(
        _fingerprint(
          label: 'baseline',
          engineRevision: null,
          flutterVersion: null,
        ),
        _fingerprint(
          label: 'candidate',
          engineRevision: null,
          flutterVersion: null,
        ),
      );
      expect(result.isPass, isTrue);
      expect(result.warnings, isEmpty);
    });
  });

  group('renderResult', () {
    test('renders the pass line', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate'),
      );
      expect(renderResult(result), 'PASS — all fingerprints match');
    });

    test('renders one bullet per mismatch with both values', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(
          label: 'candidate',
          dartSdkVersion: '3.7.0',
          pluginRegistrant: 'registrant-hash-2',
        ),
      );
      final rendered = renderResult(result);
      expect(rendered, startsWith('FAIL — 2 mismatch(es):'));
      expect(
        rendered,
        contains('• dart_sdk_version: baseline=3.6.2 candidate=3.7.0'),
      );
      expect(rendered, contains('• plugin_registrant: baseline=registrant-hash '
          'candidate=registrant-hash-2'));
    });

    test('truncates long hashes unless verbose', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', pubspecLock: _otherLockHash),
      );
      expect(renderResult(result), contains(_lockHash.substring(0, 12)));
      expect(renderResult(result), isNot(contains(_lockHash)));
      expect(renderResult(result, verbose: true), contains(_lockHash));
    });

    test('marks a missing value as <missing>', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', pluginRegistrant: null),
      );
      expect(renderResult(result), contains('candidate=<missing>'));
    });

    test('prints warnings alongside a pass', () {
      final result = compareFingerprints(
        _fingerprint(label: 'baseline'),
        _fingerprint(label: 'candidate', engineRevision: 'engine-def'),
      );
      final rendered = renderResult(result);
      expect(rendered, contains('PASS — all fingerprints match'));
      expect(rendered, contains('WARN — 1 advisory finding(s):'));
      expect(rendered, contains('engine_revision'));
    });
  });
}
