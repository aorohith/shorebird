import 'dart:convert';
import 'dart:typed_data';

import 'package:fingerprint_checker/src/hashing.dart';
import 'package:test/test.dart';

void main() {
  group('canonicalizeText', () {
    test('normalizes CRLF to LF', () {
      expect(canonicalizeText('a\r\nb'), 'a\nb');
    });

    test('normalizes lone CR to LF', () {
      expect(canonicalizeText('a\rb'), 'a\nb');
    });

    test('strips trailing whitespace on each line', () {
      expect(canonicalizeText('a   \nb\t\n'), 'a\nb');
    });

    test('trims leading and trailing blank lines', () {
      expect(canonicalizeText('\n\na\n\n'), 'a');
    });

    test('preserves interior blank lines and indentation', () {
      expect(canonicalizeText('a\n\n  b'), 'a\n\n  b');
    });
  });

  group('hashCanonicalText', () {
    const lockfile = 'packages:\n  meta:\n    version: "1.16.0"\n';

    test('is stable across line ending and trailing newline differences', () {
      final unix = hashCanonicalText(lockfile);
      final windows = hashCanonicalText(lockfile.replaceAll('\n', '\r\n'));
      final noTrailing = hashCanonicalText(lockfile.trimRight());
      expect(windows, unix);
      expect(noTrailing, unix);
    });

    test('changes when a version changes', () {
      final bumped = lockfile.replaceAll('1.16.0', '1.17.0');
      expect(hashCanonicalText(bumped), isNot(hashCanonicalText(lockfile)));
    });

    test('is a lowercase 64-char hex digest', () {
      expect(hashCanonicalText(lockfile), matches(RegExp(r'^[0-9a-f]{64}$')));
    });

    test('matches a sha256 of the canonicalized bytes', () {
      expect(
        hashCanonicalText('a\r\nb\n'),
        sha256OfBytes(utf8.encode('a\nb')),
      );
    });
  });

  group('hashStringSet', () {
    test('is independent of iteration order', () {
      expect(
        hashStringSet(['flutter/platform', 'flutter/textinput']),
        hashStringSet(['flutter/textinput', 'flutter/platform']),
      );
    });

    test('is independent of duplicates', () {
      expect(
        hashStringSet(['a', 'a', 'b']),
        hashStringSet(['b', 'a']),
      );
    });

    test('changes when an element is added', () {
      expect(
        hashStringSet(['a', 'b']),
        isNot(hashStringSet(['a', 'b', 'c'])),
      );
    });

    test('changes when an element is removed', () {
      expect(hashStringSet(['a', 'b']), isNot(hashStringSet(['a'])));
    });

    test('hashes the empty set to a stable value', () {
      expect(hashStringSet(const []), hashStringSet(const <String>{}));
    });
  });

  group('shortenHash', () {
    test('truncates a full digest', () {
      final hash = sha256OfString('x');
      expect(shortenHash(hash), '${hash.substring(0, 12)}…');
    });

    test('leaves short and non-hash values alone', () {
      expect(shortenHash('3.6.2'), '3.6.2');
      expect(shortenHash('82bd5b7209a3e4e2ae0fef'), '82bd5b7209a3e4e2ae0fef');
    });
  });

  group('extractAsciiStrings', () {
    test('splits printable runs on non-printable bytes', () {
      final bytes = Uint8List.fromList([
        ...utf8.encode('hello'),
        0,
        1,
        ...utf8.encode('world'),
      ]);
      expect(extractAsciiStrings(bytes), ['hello', 'world']);
    });

    test('drops runs shorter than minLength', () {
      final bytes = Uint8List.fromList([
        ...utf8.encode('ab'),
        0,
        ...utf8.encode('abcd'),
      ]);
      expect(extractAsciiStrings(bytes), ['abcd']);
    });

    test('captures a trailing run at end of buffer', () {
      final bytes = Uint8List.fromList([0, ...utf8.encode('tail')]);
      expect(extractAsciiStrings(bytes), ['tail']);
    });

    test('returns nothing for a fully binary buffer', () {
      expect(extractAsciiStrings(Uint8List.fromList([0, 1, 2, 3])), isEmpty);
    });
  });
}
