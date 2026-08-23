//! What happens when a patch is *not* well-formed, or is applied to the wrong
//! base.
//!
//! The unit tests in `src/lib.rs` all describe the happy path: a good patch
//! against the right base round-trips byte-for-byte. That is the case a device
//! hits when everything works, and it is not the case worth worrying about.
//!
//! These tests pin the behaviour when something is wrong — a truncated
//! download, a flipped bit, a patch matched against the wrong release. The
//! headline result is `wrong_base_of_equal_length_succeeds_with_corrupt_output`:
//! the apply path does not, and cannot, detect that on its own.

use ota_patch_tool::*;
use std::io::Cursor;

const OLDER: &[u8] = b"the quick brown fox jumps over the lazy dog";
const NEWER: &[u8] = b"the quick brown cat jumps over the lazy dog";

fn patch_for(older: &[u8], newer: &[u8]) -> Vec<u8> {
    let mut buf = Cursor::new(Vec::new());
    make_patch(older.to_vec(), newer.to_vec(), &mut buf).expect("make_patch");
    buf.into_inner()
}

fn try_apply(base: &[u8], patch: &[u8]) -> anyhow::Result<Vec<u8>> {
    let mut out = Vec::new();
    apply_patch(Cursor::new(base.to_vec()), Cursor::new(patch.to_vec()), &mut out)?;
    Ok(out)
}

/// The important one.
///
/// Applying a patch to the wrong base does not fail, as long as the wrong base
/// happens to be the same length as the right one. bipatch is a stream of
/// copy-and-add instructions against whatever bytes it is given; it has no
/// notion of which file it was built from, and no checksum of its own.
///
/// So the output here is neither the intended result nor an error. It is a
/// plausible-looking file built from the wrong ingredients — on a device, an
/// app snapshot that would be loaded and executed.
///
/// This is why `hash_result` in the manifest spec (spike #6) is load-bearing
/// rather than belt-and-braces, and why `install_downloaded_patch` in
/// Shorebird's updater re-hashes after inflating instead of trusting the apply
/// step. Nothing below the hash check can catch this.
#[test]
fn wrong_base_of_equal_length_succeeds_with_corrupt_output() {
    let patch = patch_for(OLDER, NEWER);

    let wrong_base = b"XXX quick brown fox jumps over the lazy dog";
    assert_eq!(
        wrong_base.len(),
        OLDER.len(),
        "the point of this test is a wrong base of the *same* length",
    );

    let out = try_apply(wrong_base, &patch).expect(
        "apply against a wrong base of equal length succeeds — if this ever \
         starts failing, the safety story improved and this test should be \
         rewritten rather than deleted",
    );

    assert_ne!(out.as_slice(), NEWER, "output must not be the intended result");
    assert_eq!(
        out.as_slice(),
        b"XXX quick brown cat jumps over the lazy dog",
        "the corruption is deterministic: the diff's edits land on the wrong \
         base, producing a file that looks structurally fine",
    );

    // And this is the check that must therefore never be skipped.
    assert_ne!(
        sha256_bytes(&out),
        sha256_bytes(NEWER),
        "a post-apply hash comparison is what actually catches this",
    );
}

/// A wrong base of a *different* length is caught, but only incidentally: the
/// patch asks to copy bytes past the end of the file. Do not rely on this — it
/// is a side effect of the length mismatch, not a verification step.
#[test]
fn wrong_base_of_different_length_fails_incidentally() {
    let patch = patch_for(OLDER, NEWER);
    let err = try_apply(b"short", &patch).expect_err("should fail");
    let msg = format!("{err:#}");
    assert!(
        msg.contains("failed to fill whole buffer"),
        "expected a short-read failure, got: {msg}",
    );
}

#[test]
fn truncated_patch_is_rejected() {
    let patch = patch_for(OLDER, NEWER);
    let half = &patch[..patch.len() / 2];
    let err = try_apply(OLDER, half).expect_err("a half-downloaded patch must not apply");
    let msg = format!("{err:#}");
    assert!(
        msg.contains("incomplete frame") || msg.contains("failed to fill whole buffer"),
        "expected a truncation failure, got: {msg}",
    );
}

#[test]
fn a_single_flipped_bit_is_rejected() {
    let patch = patch_for(OLDER, NEWER);
    let mut corrupt = patch.clone();
    let mid = corrupt.len() / 2;
    corrupt[mid] ^= 0xFF;

    let err = try_apply(OLDER, &corrupt).expect_err("corrupt patch must not apply");
    let msg = format!("{err:#}");
    assert!(
        msg.contains("wrong magic") || msg.contains("frame"),
        "expected a magic or frame failure, got: {msg}",
    );
}

#[test]
fn non_zstd_input_is_rejected() {
    let err = try_apply(OLDER, b"this is not a zstd frame at all")
        .expect_err("arbitrary bytes must not apply");
    let msg = format!("{err:#}");
    assert!(
        msg.contains("frame descriptor") || msg.contains("failed to fill whole buffer"),
        "expected a frame-descriptor failure, got: {msg}",
    );
}

#[test]
fn empty_patch_is_rejected() {
    // A zero-byte file is what a download that failed at connect time leaves
    // behind. It must not be mistaken for "no changes".
    let err = try_apply(OLDER, b"").expect_err("an empty patch must not apply");
    let msg = format!("{err:#}");
    assert!(
        msg.contains("incomplete frame") || msg.contains("failed to fill whole buffer"),
        "expected an incomplete-frame failure, got: {msg}",
    );
}

/// Every well-formed patch starts with the zstd magic, so a cheap header check
/// can reject obvious garbage before spending any work on it.
#[test]
fn every_patch_starts_with_the_zstd_magic() {
    for (older, newer) in [
        (OLDER, NEWER),
        (b"".as_slice(), b"".as_slice()),
        (b"a".as_slice(), b"".as_slice()),
        (b"abc".as_slice(), b"xyz".as_slice()),
    ] {
        let patch = patch_for(older, newer);
        assert!(
            patch.starts_with(&ZSTD_MAGIC),
            "patch for {older:?} -> {newer:?} does not start with the zstd magic",
        );
    }
}

/// A known limitation, pinned so it is a documented boundary rather than a
/// surprise.
///
/// `make_patch` cannot diff from an *empty* base to a non-empty target: the
/// suffix-array partitioning inside bidiff panics with "partitioned suffix
/// arrays should always find at least one longest common substring". Every
/// other degenerate combination is fine, including the reverse direction and
/// two inputs sharing no common substring at all.
///
/// This is contained rather than fatal — the panic happens on the differ thread
/// and `make_patch` turns the failed join into an error, so a server generating
/// patches gets a failure instead of a crashed process. Worth knowing anyway,
/// because an empty base means the release artifact was missing or zero-length,
/// and the error text points at bidiff rather than at the real cause.
#[test]
fn diffing_from_an_empty_base_fails_rather_than_panicking_the_process() {
    let mut buf = Cursor::new(Vec::new());
    let err = make_patch(Vec::new(), b"non-empty".to_vec(), &mut buf)
        .expect_err("an empty base is not diffable");
    assert!(
        format!("{err:#}").contains("bidiff thread panicked"),
        "expected the contained-panic error, got: {err:#}",
    );

    // The reverse direction is fine, so this really is specific to an empty base.
    let mut ok_buf = Cursor::new(Vec::new());
    make_patch(b"non-empty".to_vec(), Vec::new(), &mut ok_buf)
        .expect("diffing down to an empty target is supported");
}

/// The round-trip helper is what the CLI reports on, so it must notice a
/// mismatch rather than reporting a match it did not verify.
#[test]
fn roundtrip_report_matches_only_when_the_hashes_agree() {
    let report = verify_roundtrip_bytes(OLDER.to_vec(), NEWER.to_vec()).expect("roundtrip");
    assert!(report.matches(), "a genuine round-trip must report a match");
    assert!(report.zstd_magic_ok, "the report should confirm the zstd header");
    assert_eq!(report.newer_sha256, report.restored_sha256);

    // Ratio is a percentage of the newer file, so it must be finite and
    // non-negative even for these tiny inputs.
    assert!(
        report.ratio_percent().is_finite() && report.ratio_percent() >= 0.0,
        "ratio should be a sane percentage, got {}",
        report.ratio_percent(),
    );
}

/// Patching in the wrong direction is not symmetric: a patch built older ->
/// newer does not turn newer back into older.
#[test]
fn a_patch_is_directional() {
    let patch = patch_for(OLDER, NEWER);
    match try_apply(NEWER, &patch) {
        Ok(out) => assert_ne!(
            out.as_slice(),
            OLDER,
            "applying a forward patch to the newer file must not yield the older one",
        ),
        Err(_) => {
            // Also acceptable: rejecting outright is a fine outcome here.
        }
    }
}
