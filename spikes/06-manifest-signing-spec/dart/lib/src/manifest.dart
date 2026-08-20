import 'package:unorm_dart/unorm_dart.dart' as unorm;

/// Thrown when a document does not conform to the manifest spec.
///
/// This is deliberately distinct from a signature failure: a malformed
/// manifest is rejected before any cryptography runs, so a caller can tell
/// "this server sent nonsense" apart from "this was signed by someone else".
class ManifestFormatException implements Exception {
  ManifestFormatException(this.message);

  final String message;

  @override
  String toString() => 'ManifestFormatException: $message';
}

/// The signed payload. Field set and types are fixed by the spec; every one of
/// them is required, including `blacklist`, which must be `[]` rather than
/// absent when there is nothing to blacklist.
class Manifest {
  Manifest({
    required this.manifestSeq,
    required this.patchNumber,
    required this.baseHash,
    required this.hashPatch,
    required this.hashResult,
    required this.expiresAt,
    required this.rollback,
    required this.blacklist,
  });

  /// Monotonic sequence number, used for replay protection.
  final int manifestSeq;

  /// Patch identity within the release.
  final int patchNumber;

  /// SHA-256 of the base artifact, as `sha256:` followed by hex.
  final String baseHash;

  /// SHA-256 of the compressed patch blob.
  final String hashPatch;

  /// SHA-256 of the inflated result, after the binary patch is applied.
  final String hashResult;

  /// RFC 3339 UTC instant, verbatim as it appeared on the wire.
  ///
  /// Kept as the original string rather than a [DateTime] because the string
  /// is what gets signed. Re-formatting a parsed [DateTime] could produce
  /// different bytes and silently invalidate the signature.
  final String expiresAt;

  /// If true, the client should revert to its previous good patch.
  final bool rollback;

  /// Patch numbers the client must mark bad and never apply.
  final List<int> blacklist;

  /// Field names in the order the canonical form requires: sorted by UTF-8
  /// byte value. All eight are ASCII, so this is plain lexicographic order.
  static const List<String> canonicalKeys = <String>[
    'base_hash',
    'blacklist',
    'expires_at',
    'hash_patch',
    'hash_result',
    'manifest_seq',
    'patch_number',
    'rollback',
  ];

  /// Parses a manifest payload.
  ///
  /// When [strictBlacklistOrder] is true (the default, and the correct setting
  /// for a client), a `blacklist` that is not already sorted ascending is
  /// rejected as malformed. A client must not quietly repair a document it is
  /// about to check a signature over: sorting it first would mean verifying
  /// bytes the server never sent. Signers may pass false to accept unsorted
  /// input and normalize it.
  factory Manifest.fromJson(
    Map<String, Object?> json, {
    bool strictBlacklistOrder = true,
  }) {
    for (final String key in canonicalKeys) {
      if (!json.containsKey(key)) {
        throw ManifestFormatException('missing required field "$key"');
      }
    }
    final Set<String> unknown = json.keys.toSet()..removeAll(canonicalKeys);
    if (unknown.isNotEmpty) {
      final List<String> sorted = unknown.toList()..sort();
      throw ManifestFormatException(
        'unknown field(s): ${sorted.join(', ')}',
      );
    }

    final List<Object?> rawBlacklist = _requireList(json, 'blacklist');
    final List<int> blacklist = <int>[];
    for (int i = 0; i < rawBlacklist.length; i++) {
      blacklist.add(_asUint('blacklist[$i]', rawBlacklist[i]));
    }
    if (strictBlacklistOrder) {
      for (int i = 1; i < blacklist.length; i++) {
        if (blacklist[i] <= blacklist[i - 1]) {
          throw ManifestFormatException(
            'blacklist must be sorted ascending with no duplicates; '
            'entry $i (${blacklist[i]}) does not follow '
            '${blacklist[i - 1]}',
          );
        }
      }
    } else {
      blacklist.sort();
    }

    return Manifest(
      manifestSeq: _asUint('manifest_seq', json['manifest_seq']),
      patchNumber: _asUint('patch_number', json['patch_number']),
      baseHash: _asNfcString(json, 'base_hash'),
      hashPatch: _asNfcString(json, 'hash_patch'),
      hashResult: _asNfcString(json, 'hash_result'),
      expiresAt: _asNfcString(json, 'expires_at'),
      rollback: _asBool(json, 'rollback'),
      blacklist: List<int>.unmodifiable(blacklist),
    );
  }

  /// The manifest as a plain map, keyed in canonical order.
  Map<String, Object?> toJson() => <String, Object?>{
        'base_hash': baseHash,
        'blacklist': blacklist,
        'expires_at': expiresAt,
        'hash_patch': hashPatch,
        'hash_result': hashResult,
        'manifest_seq': manifestSeq,
        'patch_number': patchNumber,
        'rollback': rollback,
      };

  /// [expiresAt] parsed as a UTC instant.
  DateTime get expiresAtInstant {
    final DateTime? parsed = DateTime.tryParse(expiresAt);
    if (parsed == null) {
      throw ManifestFormatException(
        'expires_at is not a valid RFC 3339 instant: "$expiresAt"',
      );
    }
    return parsed.toUtc();
  }

  static List<Object?> _requireList(Map<String, Object?> json, String key) {
    final Object? value = json[key];
    if (value is! List) {
      throw ManifestFormatException(
        '"$key" must be an array, got ${_describe(value)}',
      );
    }
    return value;
  }

  static bool _asBool(Map<String, Object?> json, String key) {
    final Object? value = json[key];
    if (value is! bool) {
      throw ManifestFormatException(
        '"$key" must be a boolean, got ${_describe(value)}',
      );
    }
    return value;
  }

  static String _asNfcString(Map<String, Object?> json, String key) {
    final Object? value = json[key];
    if (value is! String) {
      throw ManifestFormatException(
        '"$key" must be a string, got ${_describe(value)}',
      );
    }
    // Rule 6: all strings are NFC normalized before they are signed or
    // verified, so the same text spelled two different ways in Unicode
    // produces the same bytes.
    return unorm.nfc(value);
  }

  static int _asUint(String label, Object? value) {
    if (value is! int) {
      // Rule 7: integers only. A JSON float such as 42.0 decodes to a Dart
      // double and is rejected rather than silently truncated.
      throw ManifestFormatException(
        '$label must be an integer, got ${_describe(value)}',
      );
    }
    if (value < 0) {
      throw ManifestFormatException('$label must not be negative, got $value');
    }
    return value;
  }

  static String _describe(Object? value) {
    if (value == null) {
      return 'null';
    }
    if (value is double) {
      return 'a non-integer number ($value)';
    }
    return '${value.runtimeType}';
  }
}
