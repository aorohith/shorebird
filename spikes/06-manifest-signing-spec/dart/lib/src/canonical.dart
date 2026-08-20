import 'dart:convert';

import 'manifest.dart';

/// Produces the exact bytes that get signed.
///
/// The rules, from the spec:
///
///  1. Only the `manifest` object is serialized, never the envelope.
///  2. Keys are sorted by UTF-8 byte order.
///  3. No insignificant whitespace.
///  4. `blacklist` is ascending.
///  5. `blacklist` is present even when empty.
///  6. Strings are NFC normalized — handled during parsing, in [Manifest].
///  7. Integers are emitted as integers; floats are rejected during parsing.
///
/// The emitter is written by hand rather than delegating to [jsonEncode]
/// because the byte-exactness is the whole point. Anything that might change
/// spacing, key order, or escaping between Dart versions would turn a valid
/// manifest into an invalid one.
List<int> canonicalize(Manifest manifest) =>
    utf8.encode(canonicalJsonString(manifest));

/// The canonical form as a string. Prefer [canonicalize] when signing or
/// verifying; this exists for comparing against the committed text vectors.
String canonicalJsonString(Manifest manifest) {
  final Map<String, Object?> fields = manifest.toJson();

  // The map is already built in canonical order, but sorting explicitly means
  // the output does not silently depend on that. Keys are compared by UTF-8
  // bytes rather than by UTF-16 code units, which is what the spec says and
  // what would start to matter the moment a key outside ASCII is added.
  final List<String> keys = fields.keys.toList()
    ..sort((String a, String b) => _compareUtf8(a, b));

  final StringBuffer out = StringBuffer('{');
  for (int i = 0; i < keys.length; i++) {
    if (i > 0) {
      out.write(',');
    }
    _writeString(out, keys[i]);
    out.write(':');
    _writeValue(out, fields[keys[i]]);
  }
  out.write('}');
  return out.toString();
}

void _writeValue(StringBuffer out, Object? value) {
  if (value is String) {
    _writeString(out, value);
  } else if (value is int) {
    out.write(value.toString());
  } else if (value is bool) {
    out.write(value ? 'true' : 'false');
  } else if (value is List<int>) {
    out.write('[');
    for (int i = 0; i < value.length; i++) {
      if (i > 0) {
        out.write(',');
      }
      out.write(value[i].toString());
    }
    out.write(']');
  } else {
    throw ManifestFormatException(
      'value of type ${value.runtimeType} has no canonical form',
    );
  }
}

/// Writes a JSON string with the minimum escaping the grammar requires.
///
/// Non-ASCII characters are emitted as raw UTF-8, not as `\u` escapes — the
/// committed vector for the accented case contains a literal `café`, so
/// escaping it would produce different bytes and a failed signature.
void _writeString(StringBuffer out, String value) {
  out.write('"');
  for (final int unit in value.codeUnits) {
    switch (unit) {
      case 0x22:
        out.write(r'\"');
      case 0x5C:
        out.write(r'\\');
      case 0x08:
        out.write(r'\b');
      case 0x0C:
        out.write(r'\f');
      case 0x0A:
        out.write(r'\n');
      case 0x0D:
        out.write(r'\r');
      case 0x09:
        out.write(r'\t');
      default:
        if (unit < 0x20) {
          out.write('\\u${unit.toRadixString(16).padLeft(4, '0')}');
        } else {
          out.writeCharCode(unit);
        }
    }
  }
  out.write('"');
}

int _compareUtf8(String a, String b) {
  final List<int> ba = utf8.encode(a);
  final List<int> bb = utf8.encode(b);
  final int shorter = ba.length < bb.length ? ba.length : bb.length;
  for (int i = 0; i < shorter; i++) {
    if (ba[i] != bb[i]) {
      return ba[i] - bb[i];
    }
  }
  return ba.length - bb.length;
}
