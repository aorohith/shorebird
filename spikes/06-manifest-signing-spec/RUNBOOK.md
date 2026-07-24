# Spike #6: Manifest + Signing Spec

**Status:** Not started  
**Prerequisite:** None (parallel with Phase 0)  
**Blocks:** Nothing  
**Estimated effort:** 1 day

---

## Objective

Implement **Ed25519 signing** over a **canonical JSON manifest** with fields:

- `manifest_seq`
- `patch_number`
- `base_hash`
- `hash_patch`
- `hash_result`
- `expires_at`
- `rollback`
- `blacklist`

Deliver **signer** (server-side) and **verifier** (client-side) as standalone functions with unit tests — no network, no engine integration.

This deliberately **differs** from Shorebird's default (RSA-PKCS1-SHA256 over hex hash string, opt-in via `shorebird.yaml`). See [updater/library/src/cache/signing.rs](../../updater/library/src/cache/signing.rs) as prior art only.

---

## Grounding (reference repo)

Shorebird signing (contrast — do **not** implement for this spike):

```37:65:updater/library/src/cache/signing.rs
pub fn check_signature(message: &str, signature: &str, public_key: &str) -> Result<()> {
    // RSA PKCS1 SHA256 via ring
    // message = hex hash string, not raw file bytes
    // signature = base64
```

Our spec: **Ed25519** over **canonical JSON bytes** of the manifest payload (excluding the signature field itself).

---

## Manifest schema

### Payload (signed content)

```json
{
  "manifest_seq": 42,
  "patch_number": 7,
  "base_hash": "sha256:abc...",
  "hash_patch": "sha256:def...",
  "hash_result": "sha256:ghi...",
  "expires_at": "2026-12-31T23:59:59Z",
  "rollback": false,
  "blacklist": [3, 5]
}
```

| Field | Type | Description |
|-------|------|-------------|
| `manifest_seq` | uint64 | Monotonic manifest sequence (replay protection) |
| `patch_number` | uint64 | Patch identity within release |
| `base_hash` | string | SHA-256 of base artifact (`sha256:` prefix + hex) |
| `hash_patch` | string | SHA-256 of compressed patch blob |
| `hash_result` | string | SHA-256 of inflated result (post-bipatch) |
| `expires_at` | string | RFC 3339 UTC — reject patch after this instant |
| `rollback` | bool | If true, client should revert to previous good patch |
| `blacklist` | uint64[] | Patch numbers client must mark bad / never apply |

### Wire envelope (transmitted document)

```json
{
  "manifest": { ... payload above ... },
  "signature": "base64url..."
}
```

---

## Canonical JSON rules (must match signer and verifier)

1. Serialize **only** the `manifest` object (not the envelope).
2. Object keys sorted **lexicographically** (UTF-8 byte order).
3. No insignificant whitespace (minified).
4. Arrays preserve order except `blacklist` which must be sorted ascending integers.
5. `blacklist`: `[]` if empty — omitting the key is **invalid**.
6. All strings UTF-8 NFC normalized.
7. Numbers: JSON integers, no floats for seq/patch/blacklist entries.

**Example canonical bytes** (line shown escaped for docs):

```
{"base_hash":"sha256:abc","blacklist":[],"expires_at":"2026-12-31T23:59:59Z","hash_patch":"sha256:def","hash_result":"sha256:ghi","manifest_seq":42,"patch_number":7,"rollback":false}
```

Implement `canonicalize(Manifest) -> Vec<u8>` in one module; unit test against golden vectors.

---

## Cryptography

| Parameter | Value |
|-----------|-------|
| Algorithm | Ed25519 |
| Library (Rust) | `ed25519-dalek` 2.x or `ring` Ed25519 |
| Library (Dart) | `cryptography` package or `pinenacl` |
| Public key encoding | 32 bytes raw, base64url (no padding) in config |
| Signature encoding | 64 bytes raw, base64url (no padding) in envelope |
| Signed message | canonical JSON bytes of `manifest` |

**Verification steps (client):**

1. Parse envelope JSON.
2. Reject if `expires_at` < now (UTC).
3. Canonicalize `manifest` → bytes.
4. Verify Ed25519 signature with embedded public key.
5. Optionally check `manifest_seq` > last_seen_seq (client policy — test in unit tests).
6. Compare `hash_result` to locally computed post-apply hash (integration later — unit test uses fixture hashes).

---

## Exact steps

### 0. Setup (Rust recommended for client parity with updater)

```bash
cd spikes/06-manifest-signing-spec
cargo init --name ota_manifest
mkdir -p artifacts tests/vectors
```

Optional second implementation in Dart under `dart/` for Flutter client reuse.

### 1. Implement types + canonicalize

```rust
// src/manifest.rs
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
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

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SignedManifest {
    pub manifest: Manifest,
    pub signature: String,
}

pub fn canonical_bytes(m: &Manifest) -> Result<Vec<u8>, CanonicalError> {
    // Sort keys manually or via serde_json + jq-like canonicalization crate
    todo!()
}
```

Consider crate `serde_json_canonicalizer` or hand-roll for full control.

### 2. Signer (server)

```rust
pub fn sign_manifest(m: &Manifest, signing_key: &SigningKey) -> Result<SignedManifest> {
    let bytes = canonical_bytes(m)?;
    let sig = signing_key.sign(&bytes);
    Ok(SignedManifest {
        manifest: m.clone(),
        signature: base64_url_encode(sig.to_bytes()),
    })
}
```

CLI for spike testing:

```bash
cargo run -- sign --key artifacts/test_ed25519_secret.key --manifest artifacts/sample.json
```

### 3. Verifier (client)

```rust
pub fn verify_manifest(envelope: &SignedManifest, public_key: &VerifyingKey) -> Result<()> {
    let bytes = canonical_bytes(&envelope.manifest)?;
    let sig_bytes = base64_url_decode(&envelope.signature)?;
    public_key.verify(&bytes, &Signature::from_bytes(&sig_bytes))?;
    if chrono::DateTime::parse_from_rfc3339(&envelope.manifest.expires_at)? < Utc::now() {
        bail!("manifest expired");
    }
    Ok(())
}
```

### 4. Unit tests (required)

| Test | Assert |
|------|--------|
| Golden canonical bytes | Fixed manifest → exact byte vector in `tests/vectors/canonical_001.txt` |
| Sign + verify roundtrip | OK |
| Tamper field after sign | Verify fails |
| Tamper signature | Verify fails |
| Wrong public key | Verify fails |
| Expired `expires_at` | Verify fails with "expired" |
| Key order invariance | Reordered JSON input → same canonical bytes |
| `blacklist` sorted enforcement | Unsorted input rejected or normalized |

Generate test keypair once:

```bash
cargo run -- gen-keypair --out artifacts/test_ed25519
# artifacts/test_ed25519_secret.key (gitignored)
# artifacts/test_ed25519_public.key
```

### 5. Cross-language check (optional bonus)

If Dart impl exists: sign in Rust, verify in Dart on same golden vector — proves spec portability.

---

## Code sketch (Dart verifier)

```dart
import 'package:cryptography/cryptography.dart';

Future<bool> verifySignedManifest(
  Map<String, dynamic> envelope,
  List<int> publicKey32,
) async {
  final manifest = Map<String, dynamic>.from(envelope['manifest'] as Map);
  final canonical = canonicalizeManifest(manifest); // same rules as Rust
  final sig = base64Url.decode(envelope['signature'] as String);
  final algorithm = Ed25519();
  final key = SimplePublicKey(publicKey32, type: KeyPairType.ed25519);
  return algorithm.verify(canonical, signature: Signature(sig, publicKey: key));
}
```

---

## Environment / tooling

| Requirement | Notes |
|-------------|-------|
| Rust stable | Primary impl |
| Dart 3+ | Optional second impl |
| No Flutter/engine | Standalone |

---

## Success criteria

| # | Criterion | Pass |
|---|-----------|------|
| 1 | Canonical bytes golden test | Rust test matches checked-in vector |
| 2 | Sign → verify roundtrip | OK |
| 3 | Tamper detection | ≥2 tamper cases fail verify |
| 4 | Expiry enforcement | Past `expires_at` rejected |
| 5 | Signer and verifier in separate modules | `signer.rs` / `verifier.rs` — no shared secret in client tests |
| 6 | README in spike dir documents wire format | Fields + canonical rules |

---

## Artifacts to commit

- `tests/vectors/manifest_001.json` — sample manifest
- `tests/vectors/canonical_001.txt` — expected bytes (hex)
- `tests/vectors/signed_001.json` — signed envelope (test key — **not production**)

Add `artifacts/*.key` to `.gitignore`.

---

## Report back

```
Spike: #6 Manifest + signing spec
Date:
Executor:

### What was attempted
- Language(s):
- Crypto library:
- Canonicalization approach:

### What actually happened
- Golden vector test:
- Roundtrip sign/verify:
- Tamper tests:
- Expiry test:
- Cross-language (if done):

### Evidence
- cargo test / dart test output:
- Sample signed envelope path:

### Verdict
[ ] PASS
[ ] FAIL

### Blockers / surprises
-

### Recommended next step
-
```
