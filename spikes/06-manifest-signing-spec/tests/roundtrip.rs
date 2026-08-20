//! End-to-end server → wire → client tests with ephemeral keys.

use ota_manifest::manifest::{Manifest, SignedManifest};
use ota_manifest::signer::{generate_signing_key, public_key_of, sign_manifest};
use ota_manifest::verifier::{verify_manifest, verify_manifest_at, VerifyError};

use chrono::{TimeZone, Utc};

fn manifest() -> Manifest {
    Manifest {
        manifest_seq: 42,
        patch_number: 7,
        base_hash: "sha256:abc".to_string(),
        hash_patch: "sha256:def".to_string(),
        hash_result: "sha256:ghi".to_string(),
        expires_at: "2026-12-31T23:59:59Z".to_string(),
        rollback: false,
        blacklist: vec![3, 5],
    }
}

fn before_expiry() -> chrono::DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).unwrap()
}

/// Runbook step 4: "Sign + verify roundtrip → OK".
#[test]
fn sign_verify_roundtrip() {
    let key = generate_signing_key();
    let envelope = sign_manifest(&manifest(), &key).unwrap();
    verify_manifest_at(&envelope, &public_key_of(&key), before_expiry()).unwrap();
}

/// The envelope must survive a trip through JSON, which is how it actually
/// travels. Serialization order is irrelevant because the verifier canonicalizes.
#[test]
fn roundtrip_survives_json_serialization() {
    let key = generate_signing_key();
    let envelope = sign_manifest(&manifest(), &key).unwrap();

    let wire = serde_json::to_string(&envelope).unwrap();
    let parsed: SignedManifest = serde_json::from_str(&wire).unwrap();

    assert_eq!(parsed, envelope);
    verify_manifest_at(&parsed, &public_key_of(&key), before_expiry()).unwrap();
}

/// Exercises the wall-clock entry point that production would call. Uses a
/// far-future expiry so the suite is not a time bomb.
#[test]
fn wall_clock_entry_point_accepts_an_unexpired_manifest() {
    let key = generate_signing_key();
    let mut m = manifest();
    m.expires_at = "2099-01-01T00:00:00Z".to_string();

    let envelope = sign_manifest(&m, &key).unwrap();
    verify_manifest(&envelope, &public_key_of(&key)).unwrap();
}

#[test]
fn wall_clock_entry_point_rejects_a_long_expired_manifest() {
    let key = generate_signing_key();
    let mut m = manifest();
    m.expires_at = "2000-01-01T00:00:00Z".to_string();

    let envelope = sign_manifest(&m, &key).unwrap();
    assert!(matches!(
        verify_manifest(&envelope, &public_key_of(&key)),
        Err(VerifyError::Expired { .. })
    ));
}

/// Ambiguity #1 end to end: the server may hand in an unsorted blacklist, the
/// signer normalizes it, and the strict client accepts the result. This is the
/// pairing that makes "signer normalizes / verifier rejects" coherent rather
/// than self-defeating.
#[test]
fn signer_normalization_and_strict_verification_agree() {
    let key = generate_signing_key();
    let mut unsorted = manifest();
    unsorted.blacklist = vec![9, 3, 5, 3];

    let envelope = sign_manifest(&unsorted, &key).unwrap();
    assert_eq!(envelope.manifest.blacklist, vec![3, 5, 9]);
    verify_manifest_at(&envelope, &public_key_of(&key), before_expiry()).unwrap();
}

/// A rollback manifest is just another signed manifest; nothing about the
/// rollback flag bypasses verification.
#[test]
fn rollback_and_empty_blacklist_roundtrip() {
    let key = generate_signing_key();
    let mut m = manifest();
    m.rollback = true;
    m.blacklist = vec![];

    let envelope = sign_manifest(&m, &key).unwrap();
    assert!(serde_json::to_string(&envelope)
        .unwrap()
        .contains(r#""blacklist":[]"#));
    verify_manifest_at(&envelope, &public_key_of(&key), before_expiry()).unwrap();
}

/// Two different manifests signed by the same key must not share a signature —
/// a sanity check that the signature actually covers the payload.
#[test]
fn distinct_manifests_produce_distinct_signatures() {
    let key = generate_signing_key();
    let a = sign_manifest(&manifest(), &key).unwrap();

    let mut other = manifest();
    other.manifest_seq += 1;
    let b = sign_manifest(&other, &key).unwrap();

    assert_ne!(a.signature, b.signature);
}
