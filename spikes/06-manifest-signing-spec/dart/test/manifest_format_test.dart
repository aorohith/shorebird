import 'dart:convert';

import 'package:ota_manifest/ota_manifest.dart';
import 'package:test/test.dart';

/// A structurally valid payload, used as the base every case below mutates.
Map<String, Object?> _validPayload() => <String, Object?>{
      'manifest_seq': 42,
      'patch_number': 7,
      'base_hash': 'sha256:aa',
      'hash_patch': 'sha256:bb',
      'hash_result': 'sha256:cc',
      'expires_at': '2026-12-31T23:59:59Z',
      'rollback': false,
      'blacklist': <int>[3, 5],
    };

Matcher get _rejected => throwsA(isA<ManifestFormatException>());

void main() {
  group('required fields', () {
    test('the baseline payload parses', () {
      expect(() => Manifest.fromJson(_validPayload()), returnsNormally);
    });

    for (final String field in Manifest.canonicalKeys) {
      test('a missing "$field" is rejected', () {
        final Map<String, Object?> payload = _validPayload()..remove(field);
        expect(() => Manifest.fromJson(payload), _rejected);
      });
    }

    test('an empty blacklist is valid, an absent one is not', () {
      expect(
        () => Manifest.fromJson(_validPayload()..['blacklist'] = <int>[]),
        returnsNormally,
      );
      expect(
        () => Manifest.fromJson(_validPayload()..remove('blacklist')),
        _rejected,
      );
    });

    test('an unknown field is rejected rather than ignored', () {
      // Silently dropping an unrecognized field would let a future signer add
      // a security-relevant one that old clients quietly disregard.
      expect(
        () => Manifest.fromJson(_validPayload()..['priority'] = 'urgent'),
        _rejected,
      );
    });
  });

  group('types', () {
    test('a float where an integer belongs is rejected', () {
      expect(
        () => Manifest.fromJson(_validPayload()..['manifest_seq'] = 42.5),
        _rejected,
      );
    });

    test('an integer-valued float is still rejected', () {
      // 42.0 is a Dart double. Accepting it would mean the same logical
      // manifest could canonicalize two different ways.
      expect(
        () => Manifest.fromJson(_validPayload()..['patch_number'] = 7.0),
        _rejected,
      );
    });

    test('a negative sequence number is rejected', () {
      expect(
        () => Manifest.fromJson(_validPayload()..['manifest_seq'] = -1),
        _rejected,
      );
    });

    test('a numeric string where a number belongs is rejected', () {
      expect(
        () => Manifest.fromJson(_validPayload()..['patch_number'] = '7'),
        _rejected,
      );
    });

    test('a string where a boolean belongs is rejected', () {
      expect(
        () => Manifest.fromJson(_validPayload()..['rollback'] = 'false'),
        _rejected,
      );
    });

    test('a null in any field is rejected', () {
      for (final String field in Manifest.canonicalKeys) {
        expect(
          () => Manifest.fromJson(_validPayload()..[field] = null),
          _rejected,
          reason: 'null "$field" should not parse',
        );
      }
    });

    test('a non-integer blacklist entry is rejected', () {
      expect(
        () => Manifest.fromJson(
          _validPayload()..['blacklist'] = <Object>[3, 'five'],
        ),
        _rejected,
      );
    });
  });

  group('blacklist ordering', () {
    test('a descending blacklist is rejected', () {
      expect(
        () => Manifest.fromJson(_validPayload()..['blacklist'] = <int>[5, 3]),
        _rejected,
      );
    });

    test('a duplicated entry is rejected', () {
      expect(
        () => Manifest.fromJson(_validPayload()..['blacklist'] = <int>[3, 3]),
        _rejected,
      );
    });

    test('a signer may normalize what a client must reject', () {
      // The asymmetry is deliberate: a signer is producing the bytes, so it
      // may sort them; a client is checking bytes it did not produce, so it
      // must not.
      final Manifest normalized = Manifest.fromJson(
        _validPayload()..['blacklist'] = <int>[5, 3],
        strictBlacklistOrder: false,
      );
      expect(normalized.blacklist, <int>[3, 5]);
      expect(
        canonicalJsonString(normalized),
        contains('"blacklist":[3,5]'),
      );
    });
  });

  group('expires_at', () {
    test('an unparseable instant is rejected when read', () {
      final Manifest manifest =
          Manifest.fromJson(_validPayload()..['expires_at'] = 'next tuesday');
      expect(() => manifest.expiresAtInstant, _rejected);
    });

    test('the wire text is preserved verbatim', () {
      // The string is what was signed. Re-rendering a parsed DateTime could
      // produce different bytes.
      const String wire = '2026-12-31T23:59:59Z';
      final Manifest manifest =
          Manifest.fromJson(_validPayload()..['expires_at'] = wire);
      expect(manifest.expiresAt, wire);
      expect(canonicalJsonString(manifest), contains('"$wire"'));
    });
  });

  group('envelope', () {
    String envelopeJson(Map<String, Object?> body) => jsonEncode(body);

    test('a missing manifest is rejected', () {
      expect(
        () => SignedManifest.parse(
          envelopeJson(<String, Object?>{'signature': 'AA'}),
        ),
        _rejected,
      );
    });

    test('a missing signature is rejected', () {
      expect(
        () => SignedManifest.parse(
          envelopeJson(<String, Object?>{'manifest': _validPayload()}),
        ),
        _rejected,
      );
    });

    test('an extra envelope field is rejected', () {
      expect(
        () => SignedManifest.parse(
          envelopeJson(<String, Object?>{
            'manifest': _validPayload(),
            'signature': base64Url.encode(List<int>.filled(64, 0)),
            'note': 'trust me',
          }),
        ),
        _rejected,
      );
    });

    test('a signature of the wrong length is rejected', () {
      expect(
        () => SignedManifest.parse(
          envelopeJson(<String, Object?>{
            'manifest': _validPayload(),
            'signature': base64Url.encode(List<int>.filled(32, 0)),
          }),
        ),
        _rejected,
      );
    });

    test('a non-object document is rejected', () {
      expect(() => SignedManifest.parse('[]'), _rejected);
    });
  });

  group('base64url decoding', () {
    test('unpadded input decodes', () {
      expect(decodeBase64Url('AAAA', 'test'), <int>[0, 0, 0]);
      expect(decodeBase64Url('AAA', 'test'), <int>[0, 0]);
    });

    test('standard base64 characters are rejected', () {
      // "+" and "/" mean the sender used the wrong alphabet. Accepting both
      // would make two different encodings of the same key look valid.
      expect(() => decodeBase64Url('a+b/', 'test'), _rejected);
    });

    test('a length that cannot be padded is rejected', () {
      expect(() => decodeBase64Url('AAAAA', 'test'), _rejected);
    });

    test('a public key of the wrong size is rejected', () {
      expect(
        () => ManifestVerifier.fromBase64Url(
          base64Url.encode(List<int>.filled(31, 0)).replaceAll('=', ''),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}
