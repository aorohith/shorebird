//! Manifest types and the strict structural validation that must run *before*
//! canonicalization on both the signing and the verifying side.
//!
//! The rule that motivates this module: a verifier must never silently rewrite
//! attacker-supplied input into a form that then verifies. Everything that could
//! change the canonical byte sequence is either (a) rejected outright here, or
//! (b) a purely representational normalization documented in `canonical.rs`.

use serde::{Deserialize, Serialize};

/// Signed payload. Field order in this struct is irrelevant to the wire format;
/// `canonical::canonical_bytes` emits keys in lexicographic order.
///
/// `deny_unknown_fields` is load-bearing: an unknown key would be dropped during
/// deserialization and therefore excluded from the canonical bytes, letting an
/// attacker append unsigned data that a naive consumer might read back out of the
/// raw JSON.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Manifest {
    pub manifest_seq: u64,
    pub patch_number: u64,
    pub base_hash: String,
    pub hash_patch: String,
    pub hash_result: String,
    pub expires_at: String,
    pub rollback: bool,
    pub blacklist: Vec<u64>,
}

/// Wire envelope: `{"manifest": {...}, "signature": "base64url-no-pad"}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignedManifest {
    pub manifest: Manifest,
    pub signature: String,
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum ValidationError {
    #[error("blacklist must be sorted ascending: entry {index} ({value}) is not greater than the previous entry")]
    BlacklistNotSorted { index: usize, value: u64 },

    #[error("blacklist must not contain duplicate entries: {value} appears more than once")]
    BlacklistDuplicate { value: u64 },

    #[error(
        "expires_at must be RFC 3339 UTC of the exact form YYYY-MM-DDTHH:MM:SSZ \
         (trailing 'Z', no fractional seconds, no numeric offset), got {got:?}"
    )]
    ExpiresAtMalformed { got: String },

    #[error("expires_at is not a real UTC instant: {got:?}")]
    ExpiresAtNotACalendarDate { got: String },
}

impl Manifest {
    /// Strict structural validation. Run by the signer (to fail loudly on bad
    /// server input) and by the verifier (to fail closed on bad wire input).
    pub fn validate_strict(&self) -> Result<(), ValidationError> {
        self.validate_blacklist()?;
        self.validate_expires_at()?;
        Ok(())
    }

    /// Ambiguity #1 as resolved: strictly ascending, no duplicates. Rejected,
    /// never sorted in place, because reordering client-side would mean hashing
    /// bytes the sender never produced.
    pub(crate) fn validate_blacklist(&self) -> Result<(), ValidationError> {
        for (index, window) in self.blacklist.windows(2).enumerate() {
            let (previous, current) = (window[0], window[1]);
            if current == previous {
                return Err(ValidationError::BlacklistDuplicate { value: current });
            }
            if current < previous {
                return Err(ValidationError::BlacklistNotSorted {
                    index: index + 1,
                    value: current,
                });
            }
        }
        Ok(())
    }

    /// Ambiguity #3 as resolved: exactly `YYYY-MM-DDTHH:MM:SSZ`. `+00:00` denotes
    /// the same instant but different canonical bytes, so it is rejected rather
    /// than rewritten.
    fn validate_expires_at(&self) -> Result<(), ValidationError> {
        let s = &self.expires_at;
        let malformed = || ValidationError::ExpiresAtMalformed { got: s.clone() };

        let bytes = s.as_bytes();
        if bytes.len() != 20 {
            return Err(malformed());
        }
        let digits_at = [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18];
        if digits_at.iter().any(|&i| !bytes[i].is_ascii_digit()) {
            return Err(malformed());
        }
        if bytes[4] != b'-' || bytes[7] != b'-' || bytes[10] != b'T' {
            return Err(malformed());
        }
        if bytes[13] != b':' || bytes[16] != b':' || bytes[19] != b'Z' {
            return Err(malformed());
        }

        chrono::DateTime::parse_from_rfc3339(s)
            .map_err(|_| ValidationError::ExpiresAtNotACalendarDate { got: s.clone() })?;
        Ok(())
    }

    /// Server-side normalization (ambiguity #1: "signer normalizes at construction
    /// time"). Sorts and de-duplicates `blacklist` and NFC-normalizes every string
    /// so the envelope that goes on the wire is byte-identical to what was signed.
    /// Deliberately **not** called by the verifier.
    pub fn normalized(&self) -> Manifest {
        use unicode_normalization::UnicodeNormalization;
        let nfc = |s: &String| s.nfc().collect::<String>();

        let mut normalized = Manifest {
            base_hash: nfc(&self.base_hash),
            hash_patch: nfc(&self.hash_patch),
            hash_result: nfc(&self.hash_result),
            expires_at: nfc(&self.expires_at),
            ..self.clone()
        };
        normalized.blacklist.sort_unstable();
        normalized.blacklist.dedup();
        normalized
    }

    /// Parsed `expires_at`. Only meaningful after `validate_strict`.
    pub fn expires_at_utc(&self) -> Result<chrono::DateTime<chrono::Utc>, ValidationError> {
        self.validate_expires_at()?;
        Ok(chrono::DateTime::parse_from_rfc3339(&self.expires_at)
            .map_err(|_| ValidationError::ExpiresAtNotACalendarDate {
                got: self.expires_at.clone(),
            })?
            .with_timezone(&chrono::Utc))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(crate) fn sample() -> Manifest {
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

    #[test]
    fn accepts_sorted_blacklist_and_empty_blacklist() {
        let mut m = sample();
        assert!(m.validate_strict().is_ok());
        m.blacklist = vec![3, 5, 9];
        assert!(m.validate_strict().is_ok());
    }

    #[test]
    fn rejects_unsorted_blacklist() {
        let mut m = sample();
        m.blacklist = vec![5, 3];
        assert_eq!(
            m.validate_strict(),
            Err(ValidationError::BlacklistNotSorted { index: 1, value: 3 })
        );
    }

    #[test]
    fn rejects_duplicate_blacklist_entries() {
        let mut m = sample();
        m.blacklist = vec![3, 3];
        assert_eq!(
            m.validate_strict(),
            Err(ValidationError::BlacklistDuplicate { value: 3 })
        );
    }

    #[test]
    fn normalized_sorts_and_dedups() {
        let mut m = sample();
        m.blacklist = vec![9, 3, 5, 3];
        assert_eq!(m.normalized().blacklist, vec![3, 5, 9]);
    }

    #[test]
    fn normalized_composes_strings_to_nfc() {
        let mut m = sample();
        m.base_hash = "sha256:cafe\u{0301}".to_string();
        assert_eq!(m.normalized().base_hash, "sha256:caf\u{00e9}");
    }

    #[test]
    fn rejects_non_z_timestamp_forms() {
        for bad in [
            "2026-12-31T23:59:59+00:00",
            "2026-12-31T23:59:59.000Z",
            "2026-12-31T23:59:59",
            "2026-12-31 23:59:59Z",
            "2026-12-31T23:59:59z",
            "",
        ] {
            let mut m = sample();
            m.expires_at = bad.to_string();
            assert!(
                matches!(
                    m.validate_strict(),
                    Err(ValidationError::ExpiresAtMalformed { .. })
                ),
                "expected {bad:?} to be rejected as malformed"
            );
        }
    }

    #[test]
    fn rejects_shape_valid_but_impossible_date() {
        let mut m = sample();
        m.expires_at = "2026-02-31T23:59:59Z".to_string();
        assert!(matches!(
            m.validate_strict(),
            Err(ValidationError::ExpiresAtNotACalendarDate { .. })
        ));
    }

    /// Canonical rule 5: omitting `blacklist` is invalid, not an implicit `[]`.
    #[test]
    fn deserialization_rejects_missing_blacklist() {
        let json = r#"{"manifest_seq":42,"patch_number":7,"base_hash":"a","hash_patch":"b",
            "hash_result":"c","expires_at":"2026-12-31T23:59:59Z","rollback":false}"#;
        let err = serde_json::from_str::<Manifest>(json)
            .unwrap_err()
            .to_string();
        assert!(err.contains("blacklist"), "unexpected error: {err}");
    }

    /// An unknown key must not be silently dropped: it would be excluded from the
    /// signed bytes while still being present on the wire.
    #[test]
    fn deserialization_rejects_unknown_fields() {
        let json = r#"{"manifest_seq":42,"patch_number":7,"base_hash":"a","hash_patch":"b",
            "hash_result":"c","expires_at":"2026-12-31T23:59:59Z","rollback":false,
            "blacklist":[],"extra":"smuggled"}"#;
        let err = serde_json::from_str::<Manifest>(json)
            .unwrap_err()
            .to_string();
        assert!(err.contains("extra"), "unexpected error: {err}");
    }
}
