//! Client-side verification. This module must compile and be testable with no
//! access to a secret key, so it deliberately imports nothing from `signer.rs`.
//!
//! Order of operations, and why it differs from the runbook's original numbering
//! (which put the expiry check at step 2, before signature verification):
//!
//! 1. Strict structural validation — reject anything whose canonical form would
//!    differ from what arrived on the wire (unsorted/duplicate `blacklist`,
//!    non-`Z` timestamps).
//! 2. Canonicalize.
//! 3. Verify the Ed25519 signature.
//! 4. Only then enforce `expires_at`.
//!
//! Expiry is a statement made *by the signer*, so it is only meaningful once the
//! signature says the signer actually made it. Checking it first is not
//! exploitable (an attacker could only cause a rejection), but it does mean a
//! forged envelope can be reported as "expired", which sends whoever is reading
//! the logs after the wrong problem. Verifying first keeps the error that comes
//! back the true one.

use crate::canonical::{canonical_bytes, CanonicalError};
use crate::encoding::{b64url_decode_exact, EncodingError};
use crate::manifest::{Manifest, SignedManifest, ValidationError};
use chrono::{DateTime, Utc};
use ed25519_dalek::{Signature, Verifier, VerifyingKey};

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum VerifyError {
    #[error("manifest rejected before canonicalization: {0}")]
    Invalid(#[from] ValidationError),

    #[error(transparent)]
    Canonical(#[from] CanonicalError),

    #[error("signature encoding rejected: {0}")]
    SignatureEncoding(#[from] EncodingError),

    #[error("signature invalid")]
    SignatureInvalid,

    #[error("manifest expired at {expires_at} (now {now})")]
    Expired {
        expires_at: String,
        now: String,
    },

    #[error("manifest_seq {seq} is not newer than the last seen sequence {last_seen} (replay)")]
    ReplayedSequence { seq: u64, last_seen: u64 },
}

/// Verifies against the current wall clock. Prefer [`verify_manifest_at`] in
/// tests so results do not depend on when they run.
pub fn verify_manifest(
    envelope: &SignedManifest,
    public_key: &VerifyingKey,
) -> Result<(), VerifyError> {
    verify_manifest_at(envelope, public_key, Utc::now())
}

/// Verifies the envelope as of `now`.
///
/// Does **not** consult `manifest_seq`; replay protection needs persisted client
/// state and is exposed separately as [`check_manifest_seq`] (ambiguity #6) so
/// this function stays a pure function of its arguments.
pub fn verify_manifest_at(
    envelope: &SignedManifest,
    public_key: &VerifyingKey,
    now: DateTime<Utc>,
) -> Result<(), VerifyError> {
    let manifest = &envelope.manifest;
    manifest.validate_strict()?;

    let message = canonical_bytes(manifest)?;
    let signature = Signature::from_bytes(&b64url_decode_exact::<64>(&envelope.signature)?);
    public_key
        .verify(&message, &signature)
        .map_err(|_| VerifyError::SignatureInvalid)?;

    let expires_at = manifest.expires_at_utc()?;
    if expires_at < now {
        return Err(VerifyError::Expired {
            expires_at: manifest.expires_at.clone(),
            now: now.to_rfc3339(),
        });
    }

    Ok(())
}

/// Replay protection, kept out of the crypto path on purpose.
///
/// The caller owns `last_seen_seq` (persisted client state); a manifest is fresh
/// only if it is strictly newer.
pub fn check_manifest_seq(manifest: &Manifest, last_seen_seq: u64) -> Result<(), VerifyError> {
    if manifest.manifest_seq <= last_seen_seq {
        return Err(VerifyError::ReplayedSequence {
            seq: manifest.manifest_seq,
            last_seen: last_seen_seq,
        });
    }
    Ok(())
}

pub fn verifying_key_from_b64url(value: &str) -> Result<VerifyingKey, VerifyError> {
    let bytes = b64url_decode_exact::<32>(value)?;
    VerifyingKey::from_bytes(&bytes).map_err(|_| VerifyError::SignatureInvalid)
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

    #[test]
    fn manifest_seq_must_be_strictly_newer() {
        let m = sample(); // manifest_seq == 42
        assert!(check_manifest_seq(&m, 41).is_ok());
        assert_eq!(
            check_manifest_seq(&m, 42),
            Err(VerifyError::ReplayedSequence {
                seq: 42,
                last_seen: 42
            })
        );
        assert_eq!(
            check_manifest_seq(&m, 99),
            Err(VerifyError::ReplayedSequence {
                seq: 42,
                last_seen: 99
            })
        );
    }

    #[test]
    fn manifest_seq_check_is_not_performed_by_verify() {
        // Guards ambiguity #6: verify_manifest_at has no access to client state,
        // so it cannot possibly consult a last-seen sequence.
        let key = ed25519_dalek::SigningKey::from_bytes(&[7u8; 32]);
        let message = canonical_bytes(&sample()).unwrap();
        let signature = ed25519_dalek::Signer::sign(&key, &message);
        let envelope = SignedManifest {
            manifest: sample(),
            signature: crate::encoding::b64url_encode(&signature.to_bytes()),
        };
        let now = DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
            .unwrap()
            .with_timezone(&Utc);
        assert!(verify_manifest_at(&envelope, &key.verifying_key(), now).is_ok());
    }

    #[test]
    fn rejects_signature_of_the_wrong_length() {
        let envelope = SignedManifest {
            manifest: sample(),
            signature: crate::encoding::b64url_encode(&[0u8; 32]),
        };
        let key = ed25519_dalek::SigningKey::from_bytes(&[7u8; 32]).verifying_key();
        let now = Utc::now();
        assert!(matches!(
            verify_manifest_at(&envelope, &key, now),
            Err(VerifyError::SignatureEncoding(
                EncodingError::WrongLength { expected: 64, .. }
            ))
        ));
    }

    #[test]
    fn parses_and_rejects_public_keys_by_encoding() {
        let key = ed25519_dalek::SigningKey::from_bytes(&[7u8; 32]).verifying_key();
        let encoded = crate::encoding::b64url_encode(key.as_bytes());
        assert_eq!(verifying_key_from_b64url(&encoded).unwrap(), key);
        assert!(verifying_key_from_b64url(&format!("{encoded}=")).is_err());
    }
}
