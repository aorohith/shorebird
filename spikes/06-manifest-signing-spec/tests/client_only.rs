//! Client-side verification suite.
//!
//! Success criterion 5: this file must be able to do its job with **no access to
//! a signing key**. It therefore touches only `ota_manifest::verifier`,
//! `::manifest` and `::encoding`, plus the committed vectors — no `signer`
//! import, no `SigningKey`, no secret material of any kind. Every negative case
//! is produced by mutating a committed envelope, which is exactly what an
//! attacker on the wire can do.

use ota_manifest::encoding::{b64url_decode, b64url_encode};
use ota_manifest::manifest::SignedManifest;
use ota_manifest::verifier::{
    check_manifest_seq, verify_manifest_at, verifying_key_from_b64url, VerifyError,
};

use chrono::{DateTime, TimeZone, Utc};
use ed25519_dalek::VerifyingKey;

fn vector(name: &str) -> String {
    let path = format!("{}/tests/vectors/{name}", env!("CARGO_MANIFEST_DIR"));
    std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("reading {path}: {e}"))
}

fn signed_001() -> SignedManifest {
    serde_json::from_str(&vector("signed_001.json")).expect("signed_001.json parses")
}

fn test_public_key() -> VerifyingKey {
    verifying_key_from_b64url(vector("test_public_key.txt").trim()).expect("test public key parses")
}

/// A public key whose secret half was generated and thrown away, so "wrong key"
/// really is a key this repository cannot sign with.
fn unrelated_public_key() -> VerifyingKey {
    verifying_key_from_b64url(vector("other_public_key.txt").trim())
        .expect("other public key parses")
}

/// Fixed clocks everywhere: a suite that consults the wall clock would start
/// failing on 2027-01-01 for reasons unrelated to the code.
fn before_expiry() -> DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).unwrap()
}

fn after_expiry() -> DateTime<Utc> {
    Utc.with_ymd_and_hms(2027, 1, 1, 0, 0, 0).unwrap()
}

#[test]
fn committed_envelope_verifies_with_only_the_public_key() {
    verify_manifest_at(&signed_001(), &test_public_key(), before_expiry())
        .expect("vector verifies");
}

/// Runbook step 4: "Tamper field after sign → verify fails".
#[test]
fn tampered_field_fails_verify() {
    let mut envelope = signed_001();
    envelope.manifest.patch_number += 1;
    assert_eq!(
        verify_manifest_at(&envelope, &test_public_key(), before_expiry()),
        Err(VerifyError::SignatureInvalid)
    );
}

/// Same, for a field that an attacker would actually want to change: pointing
/// `hash_result` at a different payload.
#[test]
fn tampered_hash_result_fails_verify() {
    let mut envelope = signed_001();
    envelope.manifest.hash_result =
        "sha256:0000000000000000000000000000000000000000000000000000000000000000".to_string();
    assert_eq!(
        verify_manifest_at(&envelope, &test_public_key(), before_expiry()),
        Err(VerifyError::SignatureInvalid)
    );
}

/// Dropping an entry from `blacklist` is a downgrade attack: it re-enables a
/// patch the server marked bad.
#[test]
fn truncated_blacklist_fails_verify() {
    let mut envelope = signed_001();
    assert_eq!(envelope.manifest.blacklist, vec![3, 5]);
    envelope.manifest.blacklist = vec![3];
    assert_eq!(
        verify_manifest_at(&envelope, &test_public_key(), before_expiry()),
        Err(VerifyError::SignatureInvalid)
    );
}

/// Runbook step 4: "Tamper signature → verify fails".
#[test]
fn tampered_signature_fails_verify() {
    let mut envelope = signed_001();
    let mut bytes = b64url_decode(&envelope.signature).unwrap();
    bytes[0] ^= 0x01;
    envelope.signature = b64url_encode(&bytes);
    assert_eq!(
        verify_manifest_at(&envelope, &test_public_key(), before_expiry()),
        Err(VerifyError::SignatureInvalid)
    );
}

/// Ambiguity #2: a padded signature is rejected with a specific encoding error
/// rather than a vague signature failure, so cross-language drift is diagnosable.
#[test]
fn padded_signature_is_rejected_as_an_encoding_error() {
    let mut envelope = signed_001();
    envelope.signature.push('=');
    assert!(matches!(
        verify_manifest_at(&envelope, &test_public_key(), before_expiry()),
        Err(VerifyError::SignatureEncoding(
            ota_manifest::EncodingError::Padded { .. }
        ))
    ));
}

/// Runbook step 4: "Wrong public key → verify fails".
#[test]
fn wrong_public_key_fails_verify() {
    assert_eq!(
        verify_manifest_at(&signed_001(), &unrelated_public_key(), before_expiry()),
        Err(VerifyError::SignatureInvalid)
    );
}

/// Runbook step 4: "Expired expires_at → verify fails with 'expired'".
#[test]
fn expired_expires_at_fails_verify() {
    let result = verify_manifest_at(&signed_001(), &test_public_key(), after_expiry());
    let message = result.unwrap_err().to_string();
    assert!(
        message.contains("expired"),
        "expected an 'expired' error, got: {message}"
    );
    assert!(message.contains("2026-12-31T23:59:59Z"), "{message}");
}

/// The instant itself is still valid; expiry is exclusive.
#[test]
fn expiry_boundary_is_inclusive_of_the_stated_instant() {
    let exact = Utc.with_ymd_and_hms(2026, 12, 31, 23, 59, 59).unwrap();
    assert!(verify_manifest_at(&signed_001(), &test_public_key(), exact).is_ok());

    let one_second_later = exact + chrono::Duration::seconds(1);
    assert!(matches!(
        verify_manifest_at(&signed_001(), &test_public_key(), one_second_later),
        Err(VerifyError::Expired { .. })
    ));
}

/// Runbook step 4: "blacklist sorted enforcement — unsorted input rejected".
/// Ambiguity #1: the client rejects; it never sorts and re-hashes.
#[test]
fn unsorted_blacklist_is_rejected_before_signature_check() {
    let mut envelope = signed_001();
    envelope.manifest.blacklist = vec![5, 3];
    assert!(
        matches!(
            verify_manifest_at(&envelope, &test_public_key(), before_expiry()),
            Err(VerifyError::Invalid(
                ota_manifest::ValidationError::BlacklistNotSorted { .. }
            ))
        ),
        "unsorted blacklist must be rejected as malformed, not silently reordered"
    );
}

#[test]
fn duplicate_blacklist_entries_are_rejected() {
    let mut envelope = signed_001();
    envelope.manifest.blacklist = vec![3, 3, 5];
    assert!(matches!(
        verify_manifest_at(&envelope, &test_public_key(), before_expiry()),
        Err(VerifyError::Invalid(
            ota_manifest::ValidationError::BlacklistDuplicate { .. }
        ))
    ));
}

/// Ambiguity #3: `+00:00` is the same instant as `Z` but different canonical
/// bytes, so it is rejected instead of normalized.
#[test]
fn non_z_timestamp_is_rejected_before_signature_check() {
    let mut envelope = signed_001();
    envelope.manifest.expires_at = "2026-12-31T23:59:59+00:00".to_string();
    assert!(matches!(
        verify_manifest_at(&envelope, &test_public_key(), before_expiry()),
        Err(VerifyError::Invalid(
            ota_manifest::ValidationError::ExpiresAtMalformed { .. }
        ))
    ));
}

/// Ambiguity #6: replay protection is a separate predicate owned by the caller,
/// so it can be tested without any crypto at all.
#[test]
fn manifest_seq_replay_predicate_is_independent_of_verification() {
    let envelope = signed_001();
    assert_eq!(envelope.manifest.manifest_seq, 42);

    assert!(check_manifest_seq(&envelope.manifest, 41).is_ok());
    assert!(check_manifest_seq(&envelope.manifest, 42).is_err());

    // A replayed manifest still has a perfectly valid signature — which is the
    // reason freshness has to be checked separately.
    assert!(verify_manifest_at(&envelope, &test_public_key(), before_expiry()).is_ok());
}

/// Guards success criterion 5 against future edits: if someone reaches for the
/// signing side to build a fixture here, this fails.
#[test]
fn this_suite_never_touches_signing_material() {
    let source = include_str!("client_only.rs");
    let code_before_this_test: String = source
        .split_once("fn this_suite_never_touches_signing_material")
        .expect("marker present")
        .0
        .lines()
        .filter(|line| !line.trim_start().starts_with("//"))
        .collect::<Vec<_>>()
        .join("\n");

    for forbidden in ["signer", "SigningKey", "sign_manifest", "secret"] {
        assert!(
            !code_before_this_test.contains(forbidden),
            "client-side suite must not reference {forbidden:?}"
        );
    }
}
