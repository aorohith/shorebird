import 'dart:io';

import 'package:fingerprint_checker/src/cli.dart';
import 'package:fingerprint_checker/src/testing/fixture_builder.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Runs the CLI end to end against fixture artifacts, covering the four
/// runbook test cases plus the archive-input path.
void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('fp_fixture_test_'));
  tearDown(() => root.deleteSync(recursive: true));

  const baseSpec = FixtureSpec();

  ({int code, String out, String err}) invoke(List<String> args) {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = run(args, out: out, err: err);
    return (code: code, out: out.toString(), err: err.toString());
  }

  ({int code, String out, String err}) compareCase({
    required FixtureSpec baseline,
    required FixtureSpec candidate,
    bool asApk = false,
    bool registrantSource = false,
    List<String> extraArgs = const [],
  }) {
    final baselineDir = buildFixture(
      root: root,
      name: 'baseline',
      spec: baseline,
      includeRegistrantSource: registrantSource,
    );
    final candidateDir = buildFixture(
      root: root,
      name: 'candidate',
      spec: candidate,
      includeRegistrantSource: registrantSource,
    );
    String input(Directory dir) =>
        asApk ? p.join(dir.path, 'app-release.apk') : dir.path;

    return invoke([
      'compare',
      '--baseline',
      input(baselineDir),
      '--candidate',
      input(candidateDir),
      ...extraArgs,
    ]);
  }

  group('case 1: twin builds', () {
    test('directory inputs pass even though the snapshot bytes differ', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: baseSpec.copyWith(snapshotNonce: 'build-0002'),
      );
      expect(result.out, contains('PASS — all fingerprints match'));
      expect(result.code, ExitCodes.pass);
    });

    test('apk inputs pass', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: baseSpec.copyWith(snapshotNonce: 'build-0002'),
        asApk: true,
      );
      expect(result.code, ExitCodes.pass);
      expect(result.out, contains('PASS'));
    });

    test('passes under --strict too', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: baseSpec.copyWith(snapshotNonce: 'build-0002'),
        extraArgs: ['--strict'],
      );
      expect(result.code, ExitCodes.pass);
    });
  });

  group('case 2: dart sdk bump', () {
    test('fails naming dart_sdk_version', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: baseSpec.copyWith(
          dartVersion: '3.7.0',
          flutterVersion: '3.29.0',
          engineRevision: 'ffffffffffffffffffffffffffffffffffffffff',
        ),
        asApk: true,
      );
      expect(result.code, ExitCodes.fail);
      expect(result.out, contains('FAIL — 1 mismatch(es):'));
      expect(
        result.out,
        contains('• dart_sdk_version: baseline=3.6.2 candidate=3.7.0'),
      );
    });

    test('reports flutter/engine drift as advisory warnings', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: baseSpec.copyWith(
          dartVersion: '3.7.0',
          flutterVersion: '3.29.0',
          engineRevision: 'ffffffffffffffffffffffffffffffffffffffff',
        ),
      );
      expect(result.out, contains('WARN — 2 advisory finding(s):'));
      expect(result.out, contains('engine_revision'));
    });
  });

  group('case 3: dependency bump', () {
    test('fails naming pubspec_lock only', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: baseSpec.copyWith(
          extraLockEntries: const {'crypto': '3.0.6'},
          snapshotNonce: 'build-0003',
        ),
        asApk: true,
      );
      expect(result.code, ExitCodes.fail);
      expect(result.out, contains('FAIL — 1 mismatch(es):'));
      expect(result.out, contains('• pubspec_lock: baseline='));
    });
  });

  group('case 4: plugin added', () {
    final withPlugin = baseSpec.copyWith(
      plugins: [FixturePlugin.named('url_launcher', version: '6.3.1')],
      snapshotNonce: 'build-0004',
    );

    test('apk input fails on plugin_registrant via the dex MVP path', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: withPlugin,
        asApk: true,
      );
      expect(result.code, ExitCodes.fail);
      expect(result.out, contains('• plugin_registrant: baseline='));
      expect(result.out, contains('• platform_channels: baseline='));
      expect(result.out, contains('• pubspec_lock: baseline='));
      expect(result.out, contains('FAIL — 3 mismatch(es):'));
    });

    test('directory input fails via the registrant source file path', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: withPlugin,
        registrantSource: true,
      );
      expect(result.code, ExitCodes.fail);
      expect(result.out, contains('• plugin_registrant: baseline='));
    });

    test('--verbose reports the extractor source for each side', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: withPlugin,
        asApk: true,
        extraArgs: ['--verbose'],
      );
      expect(result.out, contains('0 registered plugin(s)'));
      expect(result.out, contains('1 registered plugin(s)'));
      expect(result.out, contains('lib/arm64-v8a/libapp.so, classes.dex'));
    });

    test('--json reports machine-readable mismatch fields', () {
      final result = compareCase(
        baseline: baseSpec,
        candidate: withPlugin,
        asApk: true,
        extraArgs: ['--json'],
      );
      expect(result.out, contains('"pass": false'));
      expect(result.out, contains('"field": "plugin_registrant"'));
    });
  });

  group('input handling', () {
    test('the same build fingerprints identically as a dir and as an apk', () {
      final dir = buildFixture(root: root, name: 'one', spec: baseSpec);
      final asDir = invoke([
        'compare',
        '--baseline',
        dir.path,
        '--candidate',
        dir.path,
      ]);
      final asApk = invoke([
        'compare',
        '--baseline',
        p.join(dir.path, 'app-release.apk'),
        '--candidate',
        dir.path,
      ]);
      expect(asDir.code, ExitCodes.pass);
      expect(asApk.code, ExitCodes.pass, reason: asApk.out);
    });

    test('explicit --candidate-lockfile overrides the sidecar', () {
      final baselineDir = buildFixture(
        root: root,
        name: 'baseline',
        spec: baseSpec,
      );
      final candidateDir = buildFixture(
        root: root,
        name: 'candidate',
        spec: baseSpec.copyWith(extraLockEntries: const {'crypto': '3.0.6'}),
      );
      final result = invoke([
        'compare',
        '--baseline',
        baselineDir.path,
        '--candidate',
        candidateDir.path,
        '--candidate-lockfile',
        p.join(baselineDir.path, 'pubspec.lock'),
      ]);
      expect(result.code, ExitCodes.pass, reason: result.out);
    });

    test('missing dart sdk metadata warns rather than silently passing', () {
      final baselineDir = buildFixture(
        root: root,
        name: 'baseline',
        spec: baseSpec,
      );
      final candidateDir = buildFixture(
        root: root,
        name: 'candidate',
        spec: baseSpec,
      );
      for (final dir in [baselineDir, candidateDir]) {
        File(p.join(dir.path, 'build_meta.json')).deleteSync();
      }
      final result = invoke([
        'compare',
        '--baseline',
        p.join(baselineDir.path, 'app-release.apk'),
        '--candidate',
        p.join(candidateDir.path, 'app-release.apk'),
      ]);
      expect(result.code, ExitCodes.pass);
      expect(result.out, contains('WARN'));
      expect(result.out, contains('dart_sdk_version'));
      expect(result.out, contains('could not be determined for either build'));
    });

    test('--strict turns undeterminable dart sdk metadata into a failure', () {
      final baselineDir = buildFixture(
        root: root,
        name: 'baseline',
        spec: baseSpec,
      );
      final candidateDir = buildFixture(
        root: root,
        name: 'candidate',
        spec: baseSpec,
      );
      for (final dir in [baselineDir, candidateDir]) {
        File(p.join(dir.path, 'build_meta.json')).deleteSync();
      }
      final result = invoke([
        'compare',
        '--baseline',
        p.join(baselineDir.path, 'app-release.apk'),
        '--candidate',
        p.join(candidateDir.path, 'app-release.apk'),
        '--strict',
      ]);
      expect(result.code, ExitCodes.fail);
    });
  });

  group('usage errors exit 2', () {
    test('missing --candidate', () {
      final result = invoke(['compare', '--baseline', root.path]);
      expect(result.code, ExitCodes.usage);
      expect(result.err, contains('--baseline and --candidate'));
    });

    test('nonexistent path', () {
      final result = invoke([
        'compare',
        '--baseline',
        p.join(root.path, 'nope.apk'),
        '--candidate',
        root.path,
      ]);
      expect(result.code, ExitCodes.usage);
      expect(result.err, contains('does not exist'));
    });

    test('unsupported file extension', () {
      final file = File(p.join(root.path, 'thing.txt'))..writeAsStringSync('x');
      final result = invoke([
        'compare',
        '--baseline',
        file.path,
        '--candidate',
        root.path,
      ]);
      expect(result.code, ExitCodes.usage);
      expect(result.err, contains('unsupported extension'));
    });

    test('unknown command', () {
      final result = invoke(['diff']);
      expect(result.code, ExitCodes.usage);
    });

    test('unknown flag', () {
      final result = invoke(['compare', '--nope']);
      expect(result.code, ExitCodes.usage);
    });

    test('--help prints usage', () {
      final result = invoke(['--help']);
      expect(result.code, ExitCodes.usage);
      expect(result.out, contains('--baseline'));
    });
  });
}
