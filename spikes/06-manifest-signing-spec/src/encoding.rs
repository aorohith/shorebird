//! base64url encoding for keys and signatures.
//!
//! Ambiguity #2 as resolved: **base64url, unpadded, strictly enforced.**
//!
//! The runbook's crypto table already specified "no padding" in two places, and a
//! single accepted spelling is the same fail-closed posture the blacklist rule
//! takes — a verifier that accepts several encodings of the same bytes invites
//! producers to drift apart until one of them ships something the other rejects.
//! Unpadded base64url is also what JWT/COSE use, so it is the form most Ed25519
//! tooling emits.
//!
//! The cost lands on Dart, whose `base64Url.decode` throws on unpadded input and
//! whose `base64UrlEncode` emits padding. That is a one-liner on each side and is
//! documented in RUNBOOK.md and exercised by the Dart implementation in `dart/`:
//!
//! ```text
//! decode: base64Url.decode(base64Url.normalize(s))
//! encode: base64Url.encode(bytes).replaceAll('=', '')
//! ```

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum EncodingError {
    #[error("base64url value must be unpadded: strip the '=' characters from {got:?}")]
    Padded { got: String },

    #[error("value must be base64url (RFC 4648 §5, '-' and '_'), not standard base64: {got:?}")]
    StandardAlphabet { got: String },

    #[error("value is not valid base64url: {got:?}")]
    Malformed { got: String },

    #[error("expected {expected} bytes after decoding, got {actual}")]
    WrongLength { expected: usize, actual: usize },
}

pub fn b64url_encode(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

/// Strict decode: rejects padding and the standard-base64 alphabet with distinct
/// errors, so a cross-language mismatch reports the actual cause instead of a
/// generic "invalid signature".
pub fn b64url_decode(value: &str) -> Result<Vec<u8>, EncodingError> {
    if value.contains('=') {
        return Err(EncodingError::Padded {
            got: value.to_string(),
        });
    }
    if value.contains('+') || value.contains('/') {
        return Err(EncodingError::StandardAlphabet {
            got: value.to_string(),
        });
    }
    URL_SAFE_NO_PAD
        .decode(value)
        .map_err(|_| EncodingError::Malformed {
            got: value.to_string(),
        })
}

pub fn b64url_decode_exact<const N: usize>(value: &str) -> Result<[u8; N], EncodingError> {
    let bytes = b64url_decode(value)?;
    <[u8; N]>::try_from(bytes.as_slice()).map_err(|_| EncodingError::WrongLength {
        expected: N,
        actual: bytes.len(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_raw_bytes() {
        let bytes: Vec<u8> = (0u8..=255).collect();
        assert_eq!(b64url_decode(&b64url_encode(&bytes)).unwrap(), bytes);
    }

    #[test]
    fn encodes_32_and_64_byte_values_without_padding() {
        assert_eq!(b64url_encode(&[0xff; 32]).len(), 43);
        assert_eq!(b64url_encode(&[0xff; 64]).len(), 86);
        assert!(!b64url_encode(&[0xff; 64]).contains('='));
    }

    #[test]
    fn rejects_padded_input_with_an_actionable_error() {
        let padded = format!("{}=", b64url_encode(&[0xff; 32]));
        assert_eq!(
            b64url_decode(&padded),
            Err(EncodingError::Padded { got: padded })
        );
    }

    #[test]
    fn rejects_standard_base64_alphabet() {
        // The bytes fb ff 00 encode as "+/8A" in standard base64 and "-_8A" in
        // base64url; only the latter is accepted.
        assert_eq!(b64url_decode("-_8A").unwrap(), vec![0xfb, 0xff, 0x00]);
        assert!(matches!(
            b64url_decode("+/8A"),
            Err(EncodingError::StandardAlphabet { .. })
        ));
    }

    #[test]
    fn rejects_wrong_decoded_length() {
        let encoded = b64url_encode(&[0u8; 31]);
        assert_eq!(
            b64url_decode_exact::<32>(&encoded),
            Err(EncodingError::WrongLength {
                expected: 32,
                actual: 31
            })
        );
    }
}
