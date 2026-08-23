# Spike #6: Manifest + Signing Spec

**Status:** Executed 2026-08-20 — PASS. Rust signer (62 tests) and an independent Dart client verifier (50 tests) agree on the same golden vectors.  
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
Date: 2026-08-20 (Rust side 2026-08-19)
Executor: rohith

### What was attempted
- Language(s): Rust (server / signer) and Dart (client / verifier)
- Crypto library: ed25519-dalek on the Rust side, package:cryptography on the
  Dart side — deliberately different libraries, so agreement is not an artifact
  of shared code
- Canonicalization approach: deterministic canonical JSON — keys sorted by UTF-8
  byte order, minified, blacklist ascending, all strings NFC normalized. Both
  sides emit the bytes by hand rather than trusting a JSON encoder's defaults.

### What actually happened
- Golden vector test: PASS on both sides. Canonical bytes match the committed
  vectors exactly, including the deliberate absence of a trailing newline, and
  the hex and sha256 sidecars agree.
- Roundtrip sign/verify: PASS — Rust signs, Rust verifies, and the Dart client
  independently verifies the same committed envelopes.
- Tamper tests: PASS on both sides — wrong public key, truncated blacklist,
  unsorted blacklist, and (Dart) a flipped rollback flag are all rejected. The
  unsorted case is rejected before the signature is checked.
- Expiry test: PASS — the boundary instant is inclusive on both sides.
- Cross-language: PASS. This is the result that actually closes the spike. The
  Dart verifier was written from RUNBOOK.md and tests/vectors/ rather than from
  src/, and it accepted both committed envelopes on its first run with no
  adjustment to either implementation.

### Evidence
- cargo test: 62 passed, 0 failed across four targets
    src/lib.rs unit tests    33 passed
    tests/client_only.rs     14 passed
    tests/golden_vectors.rs   8 passed
    tests/roundtrip.rs        7 passed
- dart test (dart/): 50 passed, 0 failed
    test/golden_vectors_test.dart     18 — vector agreement, tamper, expiry, replay
    test/manifest_format_test.dart    32 — structural rejection cases
- Both suites read the same files in tests/vectors/, so drift on either side
  turns one of them red.
- `dart analyze` clean under package:lints/recommended with strict-casts,
  strict-inference, and strict-raw-types.

### Verdict
[x] PASS
[ ] FAIL

The hypothesis was that this is implementable and unit-testable on server and
client independently. Two implementations, in two languages, using two unrelated
crypto libraries, now agree byte-for-byte and signature-for-signature on the
committed vectors. That is the evidence the earlier PARTIAL verdict was missing.

### Blockers / surprises
- Dart has no Unicode normalization in its core libraries, so NFC needs the
  unorm_dart package. Worth knowing before this ships inside a Flutter client:
  it is a real dependency, not a one-line helper.
- The Dart verifier passed the vectors on the first run, which raised the fair
  question of whether the cross-language check is actually sensitive or merely
  green. Tested directly: inserting a single space after the colon in the Dart
  canonicalizer turns 10 of the 50 tests red, including both golden-vector
  comparisons and every signature check. The agreement is real, not incidental.
- Note the contrast with Shorebird, recorded in REPO_MAP.md: their signatures
  are opt-in, and without a configured key there is no authenticity check at all
  beyond TLS and a server-sent SHA-256. This spike assumes mandatory signing.

### Recommended next step
1. Decide public-key distribution and rotation. The verifier takes a key as a
   parameter; how a real client pins one, and what happens when it changes, is
   out of scope here and still unanswered.
2. Wire the verifier into the download path so a patch is rejected before it is
   applied, not after — currently nothing calls it.
3. Once spike #4's apply path and this verifier are joined, confirm hash_result
   is checked against the actual post-apply bytes rather than trusted. Spike #4
   has since demonstrated why this is not optional: applying a patch to the
   wrong base of the same length succeeds and returns silently corrupt output,
   because bipatch has no record of which file a patch was built from. The
   post-apply hash comparison is the only thing that catches it. See
   ../04-bidiff-pipeline/tests/failure_modes.rs.
```
