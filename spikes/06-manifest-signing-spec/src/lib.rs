//! Ed25519 signing over a canonical JSON manifest — spike #6.
//!
//! Module split mirrors the trust boundary:
//!
//! | Module       | Side   | Holds secrets |
//! |--------------|--------|---------------|
//! | `manifest`   | both   | no            |
//! | `canonical`  | both   | no            |
//! | `encoding`   | both   | no            |
//! | `signer`     | server | yes           |
//! | `verifier`   | client | no            |
//!
//! `verifier` imports nothing from `signer`, so the client path can be built and
//! tested with no signing key present (see `tests/client_only.rs`).

pub mod canonical;
pub mod encoding;
pub mod manifest;
pub mod signer;
pub mod verifier;

pub use canonical::{canonical_bytes, canonical_hex, canonical_sha256, CanonicalError};
pub use encoding::{b64url_decode, b64url_encode, EncodingError};
pub use manifest::{Manifest, SignedManifest, ValidationError};
pub use signer::{sign_manifest, SignError};
pub use verifier::{check_manifest_seq, verify_manifest, verify_manifest_at, VerifyError};
