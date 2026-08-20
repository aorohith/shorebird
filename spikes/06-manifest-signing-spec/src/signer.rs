//! Server-side signing. Nothing in this module is reachable from `verifier.rs`,
//! and the client-side test suite (`tests/client_only.rs`) never imports it.

use crate::canonical::{canonical_bytes, CanonicalError};
use crate::encoding::{b64url_decode_exact, b64url_encode, EncodingError};
use crate::manifest::{Manifest, SignedManifest, ValidationError};
use ed25519_dalek::{Signer, SigningKey, VerifyingKey};

/// Deterministic keypair used by the committed test vectors.
///
/// The seed is derived from this string rather than read from a file so that the
/// vectors stay reproducible without ever committing a `.key`: anyone can
/// regenerate the exact signature in `tests/vectors/signed_001.json`, and the key
/// is self-evidently not production material.
pub const TEST_KEY_DERIVATION_INPUT: &str =
    "ota_manifest spike 06 TEST KEY -- NOT FOR PRODUCTION USE";

#[derive(Debug, thiserror::Error)]
pub enum SignError {
    #[error(transparent)]
    Invalid(#[from] ValidationError),

    #[error(transparent)]
    Canonical(#[from] CanonicalError),

    #[error(transparent)]
    Encoding(#[from] EncodingError),
}

/// Signs the canonical bytes of `m`.
///
/// The manifest is normalized first (ambiguity #1: the signer is the side allowed
/// to sort `blacklist`), then strictly validated, so a server can hand in an
/// unsorted blacklist and get back an envelope that a strict client will accept.
/// The returned envelope carries the normalized manifest, never the input.
pub fn sign_manifest(m: &Manifest, signing_key: &SigningKey) -> Result<SignedManifest, SignError> {
    let manifest = m.normalized();
    manifest.validate_strict()?;

    let bytes = canonical_bytes(&manifest)?;
    let signature = signing_key.sign(&bytes);

    Ok(SignedManifest {
        manifest,
        signature: b64url_encode(&signature.to_bytes()),
    })
}

/// Fresh random keypair (CLI `gen-keypair`).
pub fn generate_signing_key() -> SigningKey {
    SigningKey::generate(&mut rand_core::OsRng)
}

/// The deterministic TEST keypair described by [`TEST_KEY_DERIVATION_INPUT`].
pub fn test_signing_key() -> SigningKey {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    hasher.update(TEST_KEY_DERIVATION_INPUT.as_bytes());
    let seed: [u8; 32] = hasher.finalize().into();
    SigningKey::from_bytes(&seed)
}

pub fn signing_key_from_b64url(value: &str) -> Result<SigningKey, EncodingError> {
    Ok(SigningKey::from_bytes(&b64url_decode_exact::<32>(value)?))
}

pub fn signing_key_to_b64url(key: &SigningKey) -> String {
    b64url_encode(&key.to_bytes())
}

pub fn public_key_of(key: &SigningKey) -> VerifyingKey {
    key.verifying_key()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::verifier::{verify_manifest_at, VerifyError};
    use chrono::TimeZone;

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

    fn before_expiry() -> chrono::DateTime<chrono::Utc> {
        chrono::Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).unwrap()
    }

    #[test]
    fn signs_the_normalized_manifest_not_the_input() {
        let mut input = sample();
        input.blacklist = vec![9, 3, 5, 3];

        let envelope = sign_manifest(&input, &test_signing_key()).unwrap();

        assert_eq!(envelope.manifest.blacklist, vec![3, 5, 9]);
        // A strict verifier accepts the normalized output, which is the whole
        // point of putting normalization on the signing side.
        verify_manifest_at(
            &envelope,
            &public_key_of(&test_signing_key()),
            before_expiry(),
        )
        .unwrap();
    }

    #[test]
    fn refuses_to_sign_a_malformed_timestamp() {
        let mut m = sample();
        m.expires_at = "2026-12-31T23:59:59+00:00".to_string();
        assert!(matches!(
            sign_manifest(&m, &test_signing_key()),
            Err(SignError::Invalid(
                ValidationError::ExpiresAtMalformed { .. }
            ))
        ));
    }

    /// Ed25519 is deterministic, so the same manifest and key always yield the
    /// same signature. The committed vector depends on this.
    #[test]
    fn signing_is_deterministic() {
        let a = sign_manifest(&sample(), &test_signing_key()).unwrap();
        let b = sign_manifest(&sample(), &test_signing_key()).unwrap();
        assert_eq!(a.signature, b.signature);
    }

    #[test]
    fn signature_is_64_unpadded_base64url_bytes() {
        let envelope = sign_manifest(&sample(), &test_signing_key()).unwrap();
        assert_eq!(envelope.signature.len(), 86);
        assert!(!envelope.signature.contains('='));
    }

    #[test]
    fn randomly_generated_keys_also_round_trip() {
        let key = generate_signing_key();
        let envelope = sign_manifest(&sample(), &key).unwrap();
        assert!(matches!(
            verify_manifest_at(&envelope, &public_key_of(&key), before_expiry()),
            Ok(())
        ));

        let restored = signing_key_from_b64url(&signing_key_to_b64url(&key)).unwrap();
        assert_eq!(restored.to_bytes(), key.to_bytes());
    }

    #[test]
    fn a_signature_from_one_key_does_not_verify_under_another() {
        let envelope = sign_manifest(&sample(), &generate_signing_key()).unwrap();
        let other = generate_signing_key();
        assert!(matches!(
            verify_manifest_at(&envelope, &public_key_of(&other), before_expiry()),
            Err(VerifyError::SignatureInvalid)
        ));
    }
}
