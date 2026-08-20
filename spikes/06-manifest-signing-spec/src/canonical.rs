//! Canonical JSON serialization of a `Manifest`.
//!
//! This is the only thing in the crate that must be reproduced bit-for-bit by
//! every other implementation (Dart client, Go server, whatever comes later). If
//! two implementations disagree on a single byte, every signature they exchange
//! is worthless, so the emitter is hand-rolled rather than delegated to a
//! serializer whose output could change across versions.
//!
//! Rules (see RUNBOOK.md "Canonical JSON rules"):
//!
//! 1. Only the `manifest` object is serialized, never the envelope.
//! 2. Keys sorted lexicographically by UTF-8 byte order.
//! 3. Minified: no whitespace anywhere, no trailing newline.
//! 4. Arrays keep their order; `blacklist` must already be ascending and unique
//!    (enforced by `Manifest::validate_strict`, never fixed up here).
//! 5. `blacklist` is always present; `[]` when empty.
//! 6. Strings are NFC-normalized.
//! 7. Integers only, emitted as bare decimal digits.
//!
//! String escaping follows RFC 8785 (JSON Canonicalization Scheme): escape only
//! `"`, `\`, and the C0 controls; emit non-ASCII as raw UTF-8 rather than `\u`.

use crate::manifest::{Manifest, ValidationError};
use unicode_normalization::UnicodeNormalization;

/// The eight payload keys in canonical (lexicographic) order.
///
/// Hard-coded rather than sorted at runtime so the wire order is reviewable in
/// one glance; `canonical_key_order_is_lexicographic` proves the constant is
/// actually sorted.
pub const CANONICAL_KEY_ORDER: [&str; 8] = [
    "base_hash",
    "blacklist",
    "expires_at",
    "hash_patch",
    "hash_result",
    "manifest_seq",
    "patch_number",
    "rollback",
];

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum CanonicalError {
    /// Canonicalizing a manifest whose `blacklist` is out of order would produce
    /// bytes that differ from the input document, which is exactly the silent
    /// rewrite the strict-verifier rule exists to prevent.
    #[error("cannot canonicalize: {0}")]
    Invalid(#[from] ValidationError),
}

/// Canonical bytes of the payload. No trailing newline.
pub fn canonical_bytes(m: &Manifest) -> Result<Vec<u8>, CanonicalError> {
    // Only the ordering rule can change the byte sequence, so that is the one
    // check canonicalization owns; `expires_at` shape is a semantic check owned
    // by the signer and the verifier.
    m.validate_blacklist()?;

    let mut out = String::with_capacity(256);
    out.push('{');
    for (index, key) in CANONICAL_KEY_ORDER.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        write_json_string(&mut out, key);
        out.push(':');
        match *key {
            "base_hash" => write_json_string(&mut out, &m.base_hash),
            "blacklist" => write_u64_array(&mut out, &m.blacklist),
            "expires_at" => write_json_string(&mut out, &m.expires_at),
            "hash_patch" => write_json_string(&mut out, &m.hash_patch),
            "hash_result" => write_json_string(&mut out, &m.hash_result),
            "manifest_seq" => out.push_str(&m.manifest_seq.to_string()),
            "patch_number" => out.push_str(&m.patch_number.to_string()),
            "rollback" => out.push_str(if m.rollback { "true" } else { "false" }),
            unreachable => unreachable!("unhandled canonical key {unreachable}"),
        }
    }
    out.push('}');
    Ok(out.into_bytes())
}

/// Rule 6. Unicode normalization is *representational*, not semantic: NFC and NFD
/// spellings denote the same text, and requiring every producer to preserve a
/// particular spelling through its JSON layer would be brittle. This is why NFC
/// is normalized while `blacklist` order is rejected — reordering a blacklist
/// changes what the document says, re-composing an accent does not.
fn write_json_string(out: &mut String, raw: &str) {
    out.push('"');
    for ch in raw.nfc() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{08}' => out.push_str("\\b"),
            '\u{09}' => out.push_str("\\t"),
            '\u{0a}' => out.push_str("\\n"),
            '\u{0c}' => out.push_str("\\f"),
            '\u{0d}' => out.push_str("\\r"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn write_u64_array(out: &mut String, values: &[u64]) {
    out.push('[');
    for (index, value) in values.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&value.to_string());
    }
    out.push(']');
}

/// Convenience for tests and the CLI: canonical bytes rendered as lowercase hex.
pub fn canonical_hex(m: &Manifest) -> Result<String, CanonicalError> {
    Ok(hex::encode(canonical_bytes(m)?))
}

/// SHA-256 of the canonical bytes, lowercase hex. Committed alongside the golden
/// vector as a cheap tamper check on the vector file itself.
pub fn canonical_sha256(m: &Manifest) -> Result<String, CanonicalError> {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    hasher.update(canonical_bytes(m)?);
    Ok(hex::encode(hasher.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Manifest {
        Manifest {
            manifest_seq: 42,
            patch_number: 7,
            base_hash: "sha256:abc".to_string(),
            hash_patch: "sha256:def".to_string(),
            hash_result: "sha256:ghi".to_string(),
            expires_at: "2026-12-31T23:59:59Z".to_string(),
            rollback: false,
            blacklist: vec![],
        }
    }

    /// Rule 2 is stated as "lexicographic UTF-8 byte order"; this proves the
    /// hard-coded constant actually is that order instead of trusting the author.
    #[test]
    fn canonical_key_order_is_lexicographic() {
        let mut sorted = CANONICAL_KEY_ORDER.to_vec();
        sorted.sort_unstable_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
        assert_eq!(sorted, CANONICAL_KEY_ORDER.to_vec());
    }

    /// The line printed in RUNBOOK.md must be exactly what the code emits,
    /// otherwise the spec document and the implementation have drifted.
    #[test]
    fn reproduces_the_runbook_example_line() {
        let expected = r#"{"base_hash":"sha256:abc","blacklist":[],"expires_at":"2026-12-31T23:59:59Z","hash_patch":"sha256:def","hash_result":"sha256:ghi","manifest_seq":42,"patch_number":7,"rollback":false}"#;
        assert_eq!(canonical_bytes(&sample()).unwrap(), expected.as_bytes());
    }

    #[test]
    fn emits_no_trailing_newline_or_whitespace() {
        let bytes = canonical_bytes(&sample()).unwrap();
        assert_eq!(*bytes.last().unwrap(), b'}');
        let text = String::from_utf8(bytes).unwrap();
        assert!(!text.contains(' '), "canonical output must be minified");
        assert!(!text.contains('\n'));
    }

    #[test]
    fn emits_populated_blacklist_in_order() {
        let mut m = sample();
        m.blacklist = vec![3, 5];
        let text = String::from_utf8(canonical_bytes(&m).unwrap()).unwrap();
        assert!(text.contains(r#""blacklist":[3,5]"#), "{text}");
    }

    #[test]
    fn refuses_to_canonicalize_unsorted_blacklist() {
        let mut m = sample();
        m.blacklist = vec![5, 3];
        assert!(matches!(
            canonical_bytes(&m),
            Err(CanonicalError::Invalid(
                ValidationError::BlacklistNotSorted { .. }
            ))
        ));
    }

    #[test]
    fn escapes_quote_backslash_and_control_characters() {
        let mut m = sample();
        m.base_hash = "a\"b\\c\nd\u{01}e".to_string();
        let text = String::from_utf8(canonical_bytes(&m).unwrap()).unwrap();
        assert!(
            text.contains(r#""base_hash":"a\"b\\c\nd\u0001e""#),
            "{text}"
        );
    }

    /// RFC 8785 leaves `/` unescaped and does not `\u`-escape non-ASCII.
    #[test]
    fn does_not_escape_solidus_or_non_ascii() {
        let mut m = sample();
        m.base_hash = "a/b\u{00e9}".to_string();
        let text = String::from_utf8(canonical_bytes(&m).unwrap()).unwrap();
        assert!(text.contains("\"base_hash\":\"a/b\u{00e9}\""), "{text}");
    }

    /// Rule 6, exercised for real: the decomposed spelling of "é" (e + U+0301)
    /// and the precomposed spelling (U+00E9) must canonicalize identically.
    #[test]
    fn nfc_normalizes_decomposed_and_precomposed_alike() {
        let mut decomposed = sample();
        decomposed.base_hash = "sha256:cafe\u{0301}".to_string();
        let mut precomposed = sample();
        precomposed.base_hash = "sha256:caf\u{00e9}".to_string();

        assert_ne!(
            decomposed.base_hash, precomposed.base_hash,
            "the two spellings must differ before canonicalization or the test proves nothing"
        );
        assert_eq!(
            canonical_bytes(&decomposed).unwrap(),
            canonical_bytes(&precomposed).unwrap()
        );
        let text = String::from_utf8(canonical_bytes(&decomposed).unwrap()).unwrap();
        assert!(
            text.contains("sha256:caf\u{00e9}"),
            "expected NFC output: {text}"
        );
    }

    #[test]
    fn u64_extremes_round_trip_as_bare_integers() {
        let mut m = sample();
        m.manifest_seq = u64::MAX;
        m.patch_number = 0;
        m.blacklist = vec![0, u64::MAX];
        let text = String::from_utf8(canonical_bytes(&m).unwrap()).unwrap();
        assert!(
            text.contains(r#""manifest_seq":18446744073709551615"#),
            "{text}"
        );
        assert!(text.contains(r#""patch_number":0"#), "{text}");
        assert!(
            text.contains(r#""blacklist":[0,18446744073709551615]"#),
            "{text}"
        );
    }
}
