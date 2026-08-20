//! Golden vectors: the frozen bytes any other implementation must reproduce.
//!
//! These files are the contract. `cargo run -- emit-vectors --out tests/vectors`
//! regenerates them; if that changes a committed file, the wire format changed
//! and every deployed client is affected.

use ota_manifest::canonical::{canonical_bytes, canonical_hex, canonical_sha256};
use ota_manifest::manifest::{Manifest, SignedManifest};
use ota_manifest::signer::{public_key_of, sign_manifest, test_signing_key};
use ota_manifest::verifier::{verify_manifest_at, verifying_key_from_b64url};

use chrono::{TimeZone, Utc};

fn vector_bytes(name: &str) -> Vec<u8> {
    let path = format!("{}/tests/vectors/{name}", env!("CARGO_MANIFEST_DIR"));
    std::fs::read(&path).unwrap_or_else(|e| panic!("reading {path}: {e}"))
}

fn vector_text(name: &str) -> String {
    String::from_utf8(vector_bytes(name)).expect("vector is UTF-8")
}

fn manifest(name: &str) -> Manifest {
    serde_json::from_str(&vector_text(name)).unwrap_or_else(|e| panic!("parsing {name}: {e}"))
}

/// Runbook step 4: "Golden canonical bytes — fixed manifest → exact byte vector
/// in tests/vectors/canonical_001.txt".
#[test]
fn golden_canonical_bytes_match_committed_vector() {
    let produced = canonical_bytes(&manifest("manifest_001.json")).unwrap();
    let committed = vector_bytes("canonical_001.txt");
    assert_eq!(
        String::from_utf8(produced.clone()).unwrap(),
        String::from_utf8(committed.clone()).unwrap()
    );
    assert_eq!(produced, committed);
}

/// Ambiguity #4: the vector file holds the raw canonical line with no trailing
/// newline; hex and SHA-256 live in sidecars so the primary file stays exact.
#[test]
fn golden_vector_file_has_no_trailing_newline() {
    let committed = vector_bytes("canonical_001.txt");
    assert_eq!(*committed.last().unwrap(), b'}');
}

#[test]
fn golden_hex_and_sha256_sidecars_match() {
    let m = manifest("manifest_001.json");
    assert_eq!(
        canonical_hex(&m).unwrap(),
        vector_text("canonical_001.hex.txt").trim()
    );
    assert_eq!(
        canonical_sha256(&m).unwrap(),
        vector_text("canonical_001.sha256.txt").trim()
    );
    assert_eq!(
        hex::decode(vector_text("canonical_001.hex.txt").trim()).unwrap(),
        vector_bytes("canonical_001.txt"),
        "the hex sidecar must decode to the canonical file byte for byte"
    );
}

/// Runbook step 4: "Key order invariance — reordered JSON input → same canonical
/// bytes". `manifest_002_nfc.json` deliberately lists its keys in a scrambled
/// order relative to `manifest_002_nfd.json`.
#[test]
fn key_order_invariance() {
    let schema_order = r#"{"manifest_seq":42,"patch_number":7,
        "base_hash":"sha256:abc","hash_patch":"sha256:def","hash_result":"sha256:ghi",
        "expires_at":"2026-12-31T23:59:59Z","rollback":false,"blacklist":[3,5]}"#;
    let reverse_order = r#"{"blacklist":[3,5],"rollback":false,
        "expires_at":"2026-12-31T23:59:59Z","hash_result":"sha256:ghi",
        "hash_patch":"sha256:def","base_hash":"sha256:abc","patch_number":7,
        "manifest_seq":42}"#;

    let a: Manifest = serde_json::from_str(schema_order).unwrap();
    let b: Manifest = serde_json::from_str(reverse_order).unwrap();
    assert_eq!(canonical_bytes(&a).unwrap(), canonical_bytes(&b).unwrap());

    // And on the committed vectors, which differ in key order as well as spelling.
    assert_eq!(
        canonical_bytes(&manifest("manifest_002_nfd.json")).unwrap(),
        canonical_bytes(&manifest("manifest_002_nfc.json")).unwrap()
    );
}

/// Canonical rule 6, exercised against committed files rather than in-memory
/// strings: the decomposed and precomposed spellings of the same text produce
/// one canonical byte sequence, and it is the NFC one.
#[test]
fn nfc_golden_vector_collapses_both_spellings() {
    let nfd = manifest("manifest_002_nfd.json");
    let nfc = manifest("manifest_002_nfc.json");
    assert_ne!(
        nfd.base_hash, nfc.base_hash,
        "input vectors must differ before canonicalization"
    );

    let committed = vector_bytes("canonical_002.txt");
    assert_eq!(canonical_bytes(&nfd).unwrap(), committed);
    assert_eq!(canonical_bytes(&nfc).unwrap(), committed);

    // U+00E9 as UTF-8 (c3 a9), never the decomposed e + U+0301 (65 cc 81).
    let window = committed.windows(3).any(|w| w == [0x65, 0xcc, 0x81]);
    assert!(
        !window,
        "canonical bytes must be NFC, found a decomposed sequence"
    );
    assert!(committed.windows(2).any(|w| w == [0xc3, 0xa9]));
}

/// The TEST keypair is derived, not stored, so the committed signature is
/// reproducible by anyone without a `.key` file ever being committed.
#[test]
fn committed_signature_is_reproducible_from_the_derived_test_key() {
    let produced = sign_manifest(&manifest("manifest_001.json"), &test_signing_key()).unwrap();
    let committed: SignedManifest = serde_json::from_str(&vector_text("signed_001.json")).unwrap();
    assert_eq!(produced.signature, committed.signature);
    assert_eq!(produced.manifest, committed.manifest);
}

#[test]
fn committed_public_key_matches_the_derived_test_key() {
    let committed = verifying_key_from_b64url(vector_text("test_public_key.txt").trim()).unwrap();
    assert_eq!(committed, public_key_of(&test_signing_key()));
}

#[test]
fn both_committed_envelopes_verify() {
    let key = verifying_key_from_b64url(vector_text("test_public_key.txt").trim()).unwrap();
    let now = Utc.with_ymd_and_hms(2026, 1, 1, 0, 0, 0).unwrap();
    for name in ["signed_001.json", "signed_002.json"] {
        let envelope: SignedManifest = serde_json::from_str(&vector_text(name)).unwrap();
        verify_manifest_at(&envelope, &key, now)
            .unwrap_or_else(|e| panic!("{name} failed to verify: {e}"));
    }
}
