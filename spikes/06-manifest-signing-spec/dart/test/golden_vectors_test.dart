import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:ota_manifest/ota_manifest.dart';
import 'package:test/test.dart';

/// The vectors live with the Rust implementation. Reading the same files from
/// both languages is the point: if either side drifts, one of the two suites
/// goes red.
final Directory _vectors = Directory('../tests/vectors');

String _readVector(String name) =>
    File('${_vectors.path}/$name').readAsStringSync();

Map<String, Object?> _readJsonVector(String name) =>
    jsonDecode(_readVector(name)) as Map<String, Object?>;

Manifest _manifestFrom(String signedVector) =>
    SignedManifest.parse(_readVector(signedVector)).manifest;

ManifestVerifier _testKeyVerifier() => ManifestVerifier.fromBase64Url(
      _readVector('test_public_key.txt').trim(),
    );

/// Comfortably inside the validity window of both committed envelopes.
final DateTime _wellBeforeExpiry = DateTime.utc(2026, 1, 1);

void main() {
  group('canonical form', () {
    test('vector 001 canonicalizes to the committed bytes', () {
      expect(
        canonicalJsonString(_manifestFrom('signed_001.json')),
        _readVector('canonical_001.txt'),
      );
    });

    test('vector 002 canonicalizes to the committed bytes', () {
      expect(
        canonicalJsonString(_manifestFrom('signed_002.json')),
        _readVector('canonical_002.txt'),
      );
    });

    test('the committed canonical vector has no trailing newline', () {
      // A stray newline would change the signed bytes, so the vector file
      // itself has to be exact. This test guards the fixture, not the code.
      expect(_readVector('canonical_001.txt'), isNot(endsWith('\n')));
      expect(_readVector('canonical_002.txt'), isNot(endsWith('\n')));
    });

    test('the sha256 sidecar matches the canonical bytes', () async {
      final Hash digest = await Sha256().hash(
        canonicalize(_manifestFrom('signed_001.json')),
      );
      final String hex = digest.bytes
          .map((int b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      expect(hex, _readVector('canonical_001.sha256.txt').trim());
    });

    test('non-ASCII is emitted raw, not as a unicode escape', () {
      // The committed vector contains a literal "café". Escaping it would
      // produce different bytes and a signature that no longer verifies.
      expect(canonicalJsonString(_manifestFrom('signed_002.json')),
          contains('café'));
      expect(canonicalJsonString(_manifestFrom('signed_002.json')),
          isNot(contains(r'\u')));
    });

    test('NFD and NFC spellings collapse to the same canonical bytes', () {
      final String fromNfd = canonicalJsonString(
        Manifest.fromJson(_readJsonVector('manifest_002_nfd.json')),
      );
      final String fromNfc = canonicalJsonString(
        Manifest.fromJson(_readJsonVector('manifest_002_nfc.json')),
      );
      expect(fromNfd, fromNfc);
      expect(fromNfd, _readVector('canonical_002.txt'));
    });

    test('key order in the source document is irrelevant', () {
      // manifest_002_nfc.json deliberately lists its keys in reverse order.
      // It still has to canonicalize to the same bytes as the vector.
      expect(
        canonicalJsonString(
          Manifest.fromJson(_readJsonVector('manifest_002_nfc.json')),
        ),
        _readVector('canonical_002.txt'),
      );
    });

    test('an empty blacklist is emitted as []', () {
      expect(
        canonicalJsonString(_manifestFrom('signed_002.json')),
        contains('"blacklist":[]'),
      );
    });
  });

  group('signature verification', () {
    test('both committed envelopes verify against the test key', () async {
      final ManifestVerifier verifier = _testKeyVerifier();
      for (final String vector in <String>[
        'signed_001.json',
        'signed_002.json',
      ]) {
        final Manifest manifest = await verifier.verifyJson(
          _readVector(vector),
          now: _wellBeforeExpiry,
        );
        expect(manifest.hashResult, startsWith('sha256:'));
      }
    });

    test('a different public key is rejected', () async {
      final ManifestVerifier wrongKey = ManifestVerifier.fromBase64Url(
        _readVector('other_public_key.txt').trim(),
      );
      await expectLater(
        wrongKey.verifyJson(
          _readVector('signed_001.json'),
          now: _wellBeforeExpiry,
        ),
        throwsA(
          isA<VerificationException>().having(
            (VerificationException e) => e.reason,
            'reason',
            VerificationFailure.badSignature,
          ),
        ),
      );
    });

    test('a tampered payload is rejected', () async {
      // Drop one blacklist entry, leaving the signature untouched. This is the
      // attack the signature exists to stop: a patch the server blacklisted
      // being quietly un-blacklisted in transit.
      final Map<String, Object?> envelope = _readJsonVector('signed_001.json');
      final Map<String, Object?> manifest =
          envelope['manifest']! as Map<String, Object?>;
      manifest['blacklist'] = <int>[3];

      await expectLater(
        _testKeyVerifier().verifyJson(
          jsonEncode(envelope),
          now: _wellBeforeExpiry,
        ),
        throwsA(
          isA<VerificationException>().having(
            (VerificationException e) => e.reason,
            'reason',
            VerificationFailure.badSignature,
          ),
        ),
      );
    });

    test('a flipped rollback flag is rejected', () async {
      final Map<String, Object?> envelope = _readJsonVector('signed_001.json');
      final Map<String, Object?> manifest =
          envelope['manifest']! as Map<String, Object?>;
      manifest['rollback'] = true;

      await expectLater(
        _testKeyVerifier().verifyJson(
          jsonEncode(envelope),
          now: _wellBeforeExpiry,
        ),
        throwsA(isA<VerificationException>()),
      );
    });

    test('an unsorted blacklist is rejected before the signature is checked',
        () {
      // Order matters here. A client that sorted the list first would be
      // verifying bytes the server never sent.
      final Map<String, Object?> envelope = _readJsonVector('signed_001.json');
      final Map<String, Object?> manifest =
          envelope['manifest']! as Map<String, Object?>;
      manifest['blacklist'] = <int>[5, 3];

      expect(
        () => SignedManifest.parse(jsonEncode(envelope)),
        throwsA(isA<ManifestFormatException>()),
      );
    });
  });

  group('expiry', () {
    test('the boundary instant itself is still valid', () async {
      final Manifest manifest = _manifestFrom('signed_001.json');
      await expectLater(
        _testKeyVerifier().verifyJson(
          _readVector('signed_001.json'),
          now: manifest.expiresAtInstant,
        ),
        completes,
      );
    });

    test('one second past the boundary is expired', () async {
      final Manifest manifest = _manifestFrom('signed_001.json');
      await expectLater(
        _testKeyVerifier().verifyJson(
          _readVector('signed_001.json'),
          now: manifest.expiresAtInstant.add(const Duration(seconds: 1)),
        ),
        throwsA(
          isA<VerificationException>().having(
            (VerificationException e) => e.reason,
            'reason',
            VerificationFailure.expired,
          ),
        ),
      );
    });

    test('expiry is checked before the signature', () async {
      // An expired document signed by the wrong key should report expiry, so
      // a client can tell "come back later" apart from "something is wrong".
      final ManifestVerifier wrongKey = ManifestVerifier.fromBase64Url(
        _readVector('other_public_key.txt').trim(),
      );
      await expectLater(
        wrongKey.verifyJson(
          _readVector('signed_001.json'),
          now: DateTime.utc(2099),
        ),
        throwsA(
          isA<VerificationException>().having(
            (VerificationException e) => e.reason,
            'reason',
            VerificationFailure.expired,
          ),
        ),
      );
    });
  });

  group('replay protection', () {
    test('a sequence that does not advance is rejected', () async {
      await expectLater(
        _testKeyVerifier().verifyJson(
          _readVector('signed_001.json'),
          now: _wellBeforeExpiry,
          lastAcceptedSeq: 42,
        ),
        throwsA(
          isA<VerificationException>().having(
            (VerificationException e) => e.reason,
            'reason',
            VerificationFailure.replayed,
          ),
        ),
      );
    });

    test('an advancing sequence is accepted', () async {
      await expectLater(
        _testKeyVerifier().verifyJson(
          _readVector('signed_001.json'),
          now: _wellBeforeExpiry,
          lastAcceptedSeq: 41,
        ),
        completes,
      );
    });
  });
}
