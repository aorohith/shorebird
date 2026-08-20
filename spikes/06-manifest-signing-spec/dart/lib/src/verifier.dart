import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'canonical.dart';
import 'manifest.dart';

/// Why a manifest was rejected.
///
/// Callers care about the difference. An expired manifest means "ask the
/// server again later"; a bad signature means "something is wrong, stop".
enum VerificationFailure {
  /// The envelope or the manifest inside it did not match the spec.
  malformed,

  /// `expires_at` is in the past.
  expired,

  /// `manifest_seq` did not advance past the last one this client accepted.
  replayed,

  /// Ed25519 verification failed against the supplied public key.
  badSignature,
}

/// Thrown when verification rejects a document.
class VerificationException implements Exception {
  VerificationException(this.reason, this.message);

  final VerificationFailure reason;
  final String message;

  @override
  String toString() => 'VerificationException(${reason.name}): $message';
}

/// A parsed wire envelope: the payload plus the signature over it.
class SignedManifest {
  SignedManifest({required this.manifest, required this.signature});

  final Manifest manifest;

  /// The raw 64 signature bytes, already base64url-decoded.
  final List<int> signature;

  /// Parses an envelope document.
  ///
  /// The envelope has exactly two fields. An extra field is rejected rather
  /// than ignored: unknown content next to a signed payload is exactly where
  /// an attacker would put something a lenient client might act on.
  factory SignedManifest.fromJson(Map<String, Object?> json) {
    const Set<String> allowed = <String>{'manifest', 'signature'};
    final Set<String> unknown = json.keys.toSet()..removeAll(allowed);
    if (unknown.isNotEmpty) {
      final List<String> sorted = unknown.toList()..sort();
      throw ManifestFormatException(
        'unknown envelope field(s): ${sorted.join(', ')}',
      );
    }

    final Object? rawManifest = json['manifest'];
    if (rawManifest is! Map<String, Object?>) {
      throw ManifestFormatException('envelope is missing a "manifest" object');
    }
    final Object? rawSignature = json['signature'];
    if (rawSignature is! String) {
      throw ManifestFormatException(
        'envelope is missing a "signature" string',
      );
    }

    final List<int> signature = decodeBase64Url(rawSignature, 'signature');
    if (signature.length != 64) {
      throw ManifestFormatException(
        'signature must decode to 64 bytes, got ${signature.length}',
      );
    }

    return SignedManifest(
      manifest: Manifest.fromJson(rawManifest),
      signature: signature,
    );
  }

  /// Parses an envelope from its JSON text.
  factory SignedManifest.parse(String source) {
    final Object? decoded = jsonDecode(source);
    if (decoded is! Map<String, Object?>) {
      throw ManifestFormatException('envelope must be a JSON object');
    }
    return SignedManifest.fromJson(decoded);
  }
}

/// Client-side verifier.
///
/// Holds the public key the client was configured with. The key never travels
/// in the envelope — a signature is only worth checking against a key that
/// arrived by a different route than the document it signs.
class ManifestVerifier {
  ManifestVerifier(this.publicKeyBytes) {
    if (publicKeyBytes.length != 32) {
      throw ArgumentError.value(
        publicKeyBytes.length,
        'publicKeyBytes.length',
        'an Ed25519 public key is 32 bytes',
      );
    }
  }

  /// Builds a verifier from a base64url-encoded, unpadded public key.
  factory ManifestVerifier.fromBase64Url(String encoded) =>
      ManifestVerifier(decodeBase64Url(encoded, 'public key'));

  final List<int> publicKeyBytes;

  static final Ed25519 _ed25519 = Ed25519();

  /// Runs the full check and returns the manifest, or throws.
  ///
  /// Order matters and is deliberate:
  ///
  ///  1. Structure, including blacklist ordering. Cheap, and it means a
  ///     malformed document never reaches the crypto path.
  ///  2. Expiry. Also cheap, and it is the common benign rejection.
  ///  3. Replay, when [lastAcceptedSeq] is supplied.
  ///  4. Signature, last, because it is the expensive one.
  ///
  /// [now] defaults to the current UTC time and is injectable so tests do not
  /// depend on the wall clock.
  Future<Manifest> verify(
    SignedManifest signed, {
    DateTime? now,
    int? lastAcceptedSeq,
  }) async {
    final Manifest manifest = signed.manifest;

    final DateTime evaluatedAt = (now ?? DateTime.now()).toUtc();
    final DateTime expiry = manifest.expiresAtInstant;
    // The boundary is inclusive: a manifest is still good at the instant it
    // names, and bad only after it.
    if (evaluatedAt.isAfter(expiry)) {
      throw VerificationException(
        VerificationFailure.expired,
        'manifest expired at ${manifest.expiresAt}, evaluated at '
        '${evaluatedAt.toIso8601String()}',
      );
    }

    if (lastAcceptedSeq != null && manifest.manifestSeq <= lastAcceptedSeq) {
      throw VerificationException(
        VerificationFailure.replayed,
        'manifest_seq ${manifest.manifestSeq} does not advance past the last '
        'accepted sequence $lastAcceptedSeq',
      );
    }

    final bool ok = await _ed25519.verify(
      canonicalize(manifest),
      signature: Signature(
        signed.signature,
        publicKey: SimplePublicKey(
          publicKeyBytes,
          type: KeyPairType.ed25519,
        ),
      ),
    );
    if (!ok) {
      throw VerificationException(
        VerificationFailure.badSignature,
        'Ed25519 verification failed against the configured public key',
      );
    }

    return manifest;
  }

  /// Convenience wrapper over [verify] for envelope text.
  Future<Manifest> verifyJson(
    String source, {
    DateTime? now,
    int? lastAcceptedSeq,
  }) =>
      verify(
        SignedManifest.parse(source),
        now: now,
        lastAcceptedSeq: lastAcceptedSeq,
      );
}

/// Decodes unpadded base64url.
///
/// The spec says signatures and keys travel base64url with no padding, so the
/// padding is restored here rather than requiring the sender to include it.
List<int> decodeBase64Url(String encoded, String label) {
  if (encoded.contains('+') || encoded.contains('/')) {
    throw ManifestFormatException(
      '$label must use the base64url alphabet, not standard base64',
    );
  }
  final int remainder = encoded.length % 4;
  if (remainder == 1) {
    throw ManifestFormatException('$label is not valid base64url');
  }
  final String padded =
      remainder == 0 ? encoded : encoded + '=' * (4 - remainder);
  try {
    return base64Url.decode(padded);
  } on FormatException catch (e) {
    throw ManifestFormatException(
        '$label is not valid base64url: ${e.message}');
  }
}
