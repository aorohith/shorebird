import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// Shape of the input the user pointed at.
enum ArtifactKind {
  apk,
  aab,
  ipa,
  appBundleDirectory,
  buildDirectory;

  String get label => switch (this) {
    ArtifactKind.apk => 'apk',
    ArtifactKind.aab => 'aab',
    ArtifactKind.ipa => 'ipa',
    ArtifactKind.appBundleDirectory => '.app directory',
    ArtifactKind.buildDirectory => 'directory',
  };
}

/// Thrown for user-correctable input problems (missing path, unknown type).
class UsageException implements Exception {
  UsageException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A normalized build output: a directory tree the extractors can walk, plus
/// the directories where build-time sidecar metadata may live.
class NormalizedArtifact {
  NormalizedArtifact({
    required this.inputPath,
    required this.kind,
    required this.root,
    required this.sidecarDirs,
    required this.extractedTo,
  });

  final String inputPath;
  final ArtifactKind kind;

  /// Root of the unpacked (or in-place) artifact contents.
  final Directory root;

  /// Directories searched for `build_meta.json` / `pubspec.lock` that ship
  /// alongside rather than inside the artifact.
  final List<Directory> sidecarDirs;

  /// Non-null when this artifact was unzipped and can be cleaned up.
  final Directory? extractedTo;

  void dispose({required bool keepExtracted}) {
    final dir = extractedTo;
    if (dir == null || keepExtracted) return;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}

/// Files whose names never carry fingerprint signal but are large/numerous.
bool _isIrrelevantEntry(String name) =>
    name.contains('..') || name.startsWith('/');

/// Turns an apk/aab/ipa/`.app`/build-directory path into a [NormalizedArtifact].
///
/// Archives are unzipped under [workDir]; directories are used in place.
NormalizedArtifact normalizeInput({
  required String inputPath,
  required String label,
  required Directory workDir,
}) {
  final asDirectory = Directory(inputPath);
  final asFile = File(inputPath);

  if (asDirectory.existsSync()) {
    final kind = inputPath.endsWith('.app') || inputPath.endsWith('.app/')
        ? ArtifactKind.appBundleDirectory
        : ArtifactKind.buildDirectory;
    return NormalizedArtifact(
      inputPath: inputPath,
      kind: kind,
      root: asDirectory,
      sidecarDirs: _sidecarDirsFor(asDirectory),
      extractedTo: null,
    );
  }

  if (!asFile.existsSync()) {
    throw UsageException('$label path does not exist: $inputPath');
  }

  final extension = p.extension(inputPath).toLowerCase();
  final kind = switch (extension) {
    '.apk' => ArtifactKind.apk,
    '.aab' => ArtifactKind.aab,
    '.ipa' => ArtifactKind.ipa,
    '.zip' => ArtifactKind.buildDirectory,
    _ => throw UsageException(
      '$label is a file with unsupported extension "$extension". '
      'Expected .apk, .aab, .ipa, .zip, a .app bundle, or a build directory.',
    ),
  };

  final destination = Directory(
    p.join(workDir.path, '${label}_${p.basenameWithoutExtension(inputPath)}'),
  );
  if (destination.existsSync()) destination.deleteSync(recursive: true);
  destination.createSync(recursive: true);
  _unzip(asFile, destination);

  return NormalizedArtifact(
    inputPath: inputPath,
    kind: kind,
    root: destination,
    sidecarDirs: _sidecarDirsFor(asFile.parent),
    extractedTo: destination,
  );
}

List<Directory> _sidecarDirsFor(Directory base) {
  final candidates = [base, Directory(p.join(base.path, 'artifacts'))];
  return candidates.where((dir) => dir.existsSync()).toList();
}

void _unzip(File archiveFile, Directory destination) {
  final input = InputFileStream(archiveFile.path);
  try {
    final archive = ZipDecoder().decodeStream(input);
    for (final entry in archive) {
      if (!entry.isFile) continue;
      if (_isIrrelevantEntry(entry.name)) continue;
      final outPath = p.join(destination.path, entry.name);
      final outFile = File(outPath);
      outFile.parent.createSync(recursive: true);
      final output = OutputFileStream(outPath);
      try {
        entry.writeContent(output);
      } finally {
        output.closeSync();
      }
    }
  } finally {
    input.closeSync();
  }
}

/// All files under [root], sorted by path so discovery order is deterministic.
List<File> listFiles(Directory root) {
  if (!root.existsSync()) return const [];
  final files = root
      .listSync(recursive: true, followLinks: false)
      .whereType<File>()
      .toList();
  files.sort((a, b) => a.path.compareTo(b.path));
  return files;
}

/// First file under [root] whose basename equals [name].
File? findFileNamed(Directory root, String name) {
  for (final file in listFiles(root)) {
    if (p.basename(file.path) == name) return file;
  }
  return null;
}

/// First file under any of [dirs] (non-recursive) named [name].
File? findSidecar(List<Directory> dirs, String name) {
  for (final dir in dirs) {
    final file = File(p.join(dir.path, name));
    if (file.existsSync()) return file;
  }
  return null;
}
