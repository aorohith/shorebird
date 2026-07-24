import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Number of leading hex characters shown when a hash is printed without
/// `--verbose`.
const int shortHashLength = 12;

/// SHA-256 of raw bytes, as lowercase hex.
String sha256OfBytes(List<int> bytes) => sha256.convert(bytes).toString();

/// SHA-256 of a string's UTF-8 encoding, as lowercase hex.
String sha256OfString(String value) => sha256OfBytes(utf8.encode(value));

/// Canonicalizes text before hashing so that cosmetic differences (CRLF vs LF,
/// a trailing newline, trailing spaces on a line) do not produce a false
/// mismatch.
///
/// Deliberately conservative: it does not reorder or strip content, so any
/// semantic change to the file still changes the hash.
String canonicalizeText(String raw) {
  final lines = raw
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n')
      .map((line) => line.trimRight());
  return lines.join('\n').trim();
}

/// SHA-256 of [raw] after [canonicalizeText].
String hashCanonicalText(String raw) => sha256OfString(canonicalizeText(raw));

/// SHA-256 of a lockfile's canonicalized contents.
String hashLockfile(File file) => hashCanonicalText(file.readAsStringSync());

/// Hash of an unordered set of strings (channel names, plugin class
/// descriptors, ...).
///
/// Sorting makes the result independent of discovery order, which differs
/// between a zip walk and a directory walk of the same artifact.
String hashStringSet(Iterable<String> values) {
  final sorted = values.toSet().toList()..sort();
  return sha256OfString(sorted.join('\n'));
}

/// Shortens a hash for console output. Non-hash values are returned unchanged.
String shortenHash(String value) {
  if (value.length <= shortHashLength) return value;
  final isHex = RegExp(r'^[0-9a-f]{64}$').hasMatch(value);
  if (!isHex) return value;
  return '${value.substring(0, shortHashLength)}…';
}

/// Extracts printable ASCII runs of at least [minLength] characters from a
/// binary blob — a pure-Dart equivalent of `strings(1)`.
///
/// Used instead of shelling out to `strings` so the tool has no binutils
/// dependency and behaves identically on macOS and Linux CI.
List<String> extractAsciiStrings(Uint8List bytes, {int minLength = 4}) {
  final results = <String>[];
  final current = StringBuffer();
  for (final byte in bytes) {
    final isPrintable = byte >= 0x20 && byte <= 0x7e;
    if (isPrintable) {
      current.writeCharCode(byte);
      continue;
    }
    if (current.length >= minLength) results.add(current.toString());
    current.clear();
  }
  if (current.length >= minLength) results.add(current.toString());
  return results;
}
