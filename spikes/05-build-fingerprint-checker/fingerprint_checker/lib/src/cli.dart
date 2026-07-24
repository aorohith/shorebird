import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:fingerprint_checker/src/artifact.dart';
import 'package:fingerprint_checker/src/compare.dart';
import 'package:fingerprint_checker/src/extractor.dart';
import 'package:fingerprint_checker/src/extractors/platform_channels.dart';
import 'package:fingerprint_checker/src/fingerprint.dart';
import 'package:path/path.dart' as p;

/// Process exit codes, per the runbook.
abstract final class ExitCodes {
  static const pass = 0;
  static const fail = 1;
  static const usage = 2;
}

const _usageHeader = '''
fingerprint_checker — compares build fingerprints of two Flutter build outputs
to decide whether a patch built from one is safe to apply to the other.

Usage:
  fingerprint_checker compare --baseline <path> --candidate <path> [options]

<path> may be an .apk, .aab, .ipa, a Runner.app bundle, or a build directory.
''';

ArgParser buildParser() {
  final compare = ArgParser()
    ..addOption('baseline', help: 'Release build: apk/aab/ipa/.app/dir.')
    ..addOption('candidate', help: 'Patch build: apk/aab/ipa/.app/dir.')
    ..addOption(
      'platform',
      allowed: ['android', 'ios', 'auto'],
      defaultsTo: 'auto',
      help: 'Expected platform of both inputs.',
    )
    ..addOption('baseline-meta', help: 'build_meta.json for the baseline.')
    ..addOption('candidate-meta', help: 'build_meta.json for the candidate.')
    ..addOption('baseline-lockfile', help: 'pubspec.lock for the baseline.')
    ..addOption('candidate-lockfile', help: 'pubspec.lock for the candidate.')
    ..addMultiOption(
      'channel-pattern',
      help: 'Extra regex(es) for platform-channel names in the AOT snapshot.',
    )
    ..addOption(
      'work-dir',
      help: 'Where archives are unpacked. Defaults to a temp directory.',
    )
    ..addFlag(
      'strict',
      negatable: false,
      help: 'Treat advisory findings (engine/Flutter version, undeterminable '
          'fields) as failures.',
    )
    ..addFlag('json', negatable: false, help: 'Emit a machine-readable report.')
    ..addFlag(
      'keep-extracted',
      negatable: false,
      help: 'Keep unpacked archives for inspection.',
    )
    ..addFlag('verbose', abbr: 'v', negatable: false, help: 'Full hashes and '
        'per-field provenance.')
    ..addFlag('help', abbr: 'h', negatable: false);

  return ArgParser()
    ..addCommand('compare', compare)
    ..addFlag('help', abbr: 'h', negatable: false);
}

/// Runs the CLI and returns the process exit code.
int run(List<String> args, {StringSink? out, StringSink? err}) {
  final stdoutSink = out ?? stdout;
  final stderrSink = err ?? stderr;
  final parser = buildParser();

  final ArgResults results;
  try {
    results = parser.parse(args);
  } on FormatException catch (e) {
    stderrSink.writeln('error: ${e.message}');
    stderrSink.writeln(_usage(parser));
    return ExitCodes.usage;
  }

  if (results.flag('help') && results.command == null) {
    stdoutSink.writeln(_usage(parser));
    return ExitCodes.usage;
  }

  final command = results.command;
  if (command == null || command.name != 'compare') {
    stderrSink.writeln('error: expected the "compare" command.');
    stderrSink.writeln(_usage(parser));
    return ExitCodes.usage;
  }

  if (command.flag('help')) {
    stdoutSink.writeln(_usage(parser));
    return ExitCodes.usage;
  }

  try {
    return _runCompare(command, stdoutSink, stderrSink);
  } on UsageException catch (e) {
    stderrSink.writeln('error: ${e.message}');
    return ExitCodes.usage;
  }
}

String _usage(ArgParser parser) =>
    '$_usageHeader\nOptions:\n${parser.commands['compare']!.usage}';

int _runCompare(ArgResults args, StringSink out, StringSink err) {
  final baselinePath = args.option('baseline');
  final candidatePath = args.option('candidate');
  if (baselinePath == null || candidatePath == null) {
    throw UsageException('--baseline and --candidate are both required.');
  }

  final verbose = args.flag('verbose');
  final workDirOption = args.option('work-dir');
  final workDir = workDirOption != null
      ? (Directory(workDirOption)..createSync(recursive: true))
      : Directory.systemTemp.createTempSync('fingerprint_checker_');
  final keepExtracted = args.flag('keep-extracted') || workDirOption != null;

  final channelPatterns = [
    ...defaultChannelPatterns,
    ...args.multiOption('channel-pattern'),
  ];

  NormalizedArtifact? baselineArtifact;
  NormalizedArtifact? candidateArtifact;
  try {
    baselineArtifact = normalizeInput(
      inputPath: baselinePath,
      label: 'baseline',
      workDir: workDir,
    );
    candidateArtifact = normalizeInput(
      inputPath: candidatePath,
      label: 'candidate',
      workDir: workDir,
    );

    if (verbose) {
      out.writeln('baseline  : $baselinePath (${baselineArtifact.kind.label})');
      out.writeln('candidate : $candidatePath (${candidateArtifact.kind.label})');
      out.writeln('work dir  : ${workDir.path}');
      out.writeln('');
    }

    final baseline = extractFingerprint(
      artifact: baselineArtifact,
      label: 'baseline',
      overrides: ExtractionOverrides(
        metaPath: args.option('baseline-meta'),
        lockfilePath: args.option('baseline-lockfile'),
        channelPatterns: channelPatterns,
      ),
    );
    final candidate = extractFingerprint(
      artifact: candidateArtifact,
      label: 'candidate',
      overrides: ExtractionOverrides(
        metaPath: args.option('candidate-meta'),
        lockfilePath: args.option('candidate-lockfile'),
        channelPatterns: channelPatterns,
      ),
    );

    final result = compareFingerprints(
      baseline,
      candidate,
      strict: args.flag('strict'),
    );

    if (args.flag('json')) {
      out.writeln(
        const JsonEncoder.withIndent('  ').convert({
          'pass': result.isPass,
          'baseline': baseline.toJson(),
          'candidate': candidate.toJson(),
          'mismatches': [
            for (final m in result.mismatches)
              {'field': m.field, 'kind': m.kind.name},
          ],
          'warnings': [
            for (final w in result.warnings)
              {'field': w.field, 'kind': w.kind.name},
          ],
        }),
      );
    } else {
      if (verbose) {
        _writeFingerprintTable(out, baseline, candidate);
        out.writeln('');
      }
      out.writeln(renderResult(result, verbose: verbose));
    }

    return result.isPass ? ExitCodes.pass : ExitCodes.fail;
  } on FileSystemException catch (e) {
    err.writeln('error: ${e.message} (${e.path})');
    return ExitCodes.usage;
  } finally {
    baselineArtifact?.dispose(keepExtracted: keepExtracted);
    candidateArtifact?.dispose(keepExtracted: keepExtracted);
    if (!keepExtracted && workDir.existsSync()) {
      workDir.deleteSync(recursive: true);
    }
  }
}

void _writeFingerprintTable(
  StringSink out,
  Fingerprint baseline,
  Fingerprint candidate,
) {
  final fields = {...baseline.gatingFields.keys, ...baseline.advisoryFields.keys};
  final baselineAll = {...baseline.gatingFields, ...baseline.advisoryFields};
  final candidateAll = {...candidate.gatingFields, ...candidate.advisoryFields};

  for (final field in fields) {
    final b = baselineAll[field]!;
    final c = candidateAll[field]!;
    out.writeln(field);
    out.writeln('  baseline : ${b.value ?? '<missing>'}');
    out.writeln('    source : ${b.source}${b.detail == null ? '' : ' (${b.detail})'}');
    out.writeln('  candidate: ${c.value ?? '<missing>'}');
    out.writeln('    source : ${c.source}${c.detail == null ? '' : ' (${c.detail})'}');
  }
}

/// Relative path helper used by tests and tooling.
String describePath(String path) => p.prettyUri(path);
