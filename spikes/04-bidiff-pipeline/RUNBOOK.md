# Spike #4: Binary-Diff Pipeline

**Status:** Executed 2026-08-23 — PASS, all criteria. 16 tests. Patch-size scaling measured and failure modes pinned. See [RESULTS.md](RESULTS.md)  
**Prerequisite:** None (parallel with Phase 0)  
**Blocks:** Nothing  
**Estimated effort:** 0.5–1 day

---

## Objective

Build a small Rust tool that:

1. **bidiff** two binary files (older → newer)
2. **zstd-compress** the diff
3. **Reverse** the pipeline (decompress → **bipatch** against older)
4. Verify the output matches the newer file **byte-for-byte**

This validates the patch-apply path Shorebird uses in production ([REPO_MAP.md §1](../../REPO_MAP.md)).

---

## Grounding (reference repo)

Shorebird's patch creation (`updater/patch/src/lib.rs`) — 47 lines:

```7:24:updater/patch/src/lib.rs
pub fn make_patch<WS>(older: Vec<u8>, newer: Vec<u8>, patch: &mut WS)
where
    WS: Write + Seek,
{
    let (mut patch_r, mut patch_w) = pipe::pipe();
    let diff_params = DiffParams::new(1, None).unwrap();
    std::thread::spawn(move || {
        bidiff::simple_diff_with_params(&older[..], &newer[..], &mut patch_w, &diff_params)
            .unwrap();
    });

    let compressor = ZstdCompressor::new();

    let mut compatch_w = BufWriter::new(patch);
    compressor
        .compress(&mut compatch_w, &mut patch_r)
        .expect("compress patch");
    compatch_w.flush().expect("flush patch");
}
```

Apply side (inflate) in [updater/library/src/updater.rs](../../updater/library/src/updater.rs) `inflate()` (~845+): zstd decompress → pipe → `bipatch::Reader` streaming against base file.

Zstd magic expected: `0x28B52FFD` (first bytes of compressed patch).

---

## Exact steps

### 0. Setup crate

```bash
cd spikes/04-bidiff-pipeline
cargo init --name ota_patch_tool
mkdir -p artifacts testdata
```

### 1. Add dependencies (`Cargo.toml`)

Match Shorebird pins where possible:

```toml
[dependencies]
bidiff = "1.0"
bipatch = "1.0"
# comde 0.3.1's zstd feature is named "zstandard" (its feature map is
# default/xz/snappy/deflate/zstandard/brotli). There is no "zstd" feature.
# Disabling defaults avoids pulling in xz/brotli/snappy, matching
# updater/patch/Cargo.toml.
comde = { version = "0.3", default-features = false, features = ["zstandard"] }
pipe = "0.4"
sha2 = "0.10"
hex = "0.4"
anyhow = "1"
clap = { version = "4", features = ["derive"] }

[dev-dependencies]
tempfile = "3"
```

### 2. Implement subcommands

| Command | Behavior |
|---------|----------|
| `make-patch --older PATH --newer PATH --out PATH` | bidiff + zstd → patch file |
| `apply-patch --base PATH --patch PATH --out PATH` | zstd decompress + bipatch → output |
| `verify-roundtrip --older PATH --newer PATH` | make → apply → SHA-256 compare |

### 3. Test data

**Synthetic:**

```bash
# artifacts/older.bin — 1 MB pattern
python3 -c "open('artifacts/older.bin','wb').write(bytes(range(256))*4096)"
# artifacts/newer.bin — flip middle 4 KB
# The replacement must be exactly 4096 bytes, otherwise the file length also
# changes: b'PATCHED'*512 is only 3584 bytes and silently shortens the output
# by 512 bytes.
python3 -c "
o=bytearray(open('artifacts/older.bin','rb').read())
o[500000:504096]=(b'PATCHED'*586)[:4096]
open('artifacts/newer.bin','wb').write(o)
"
```

**Realistic (optional):** Copy two `libapp.so` from Spike #1 (`libapp_base.so`, `libapp_patch.so`).

### 4. Run verification

```bash
cargo run -- verify-roundtrip --older artifacts/older.bin --newer artifacts/newer.bin
cargo run -- make-patch --older artifacts/older.bin --newer artifacts/newer.bin --out artifacts/test.patch
# Inspect magic
xxd artifacts/test.patch | head -1   # expect 28 b5 2f fd
cargo run -- apply-patch --base artifacts/older.bin --patch artifacts/test.patch --out artifacts/restored.bin
shasum -a 256 artifacts/newer.bin artifacts/restored.bin  # must match
```

### 5. Unit tests

- Roundtrip on 11-byte strings (mirror [lib.rs test](../../updater/patch/src/lib.rs))
- Empty diff edge case (identical files — document behavior)
- Large file (>10 MB) — record patch size vs full file

---

## Code sketch

```rust
// src/lib.rs
use anyhow::{Context, Result};
use std::io::{BufReader, BufWriter, Read, Seek, Write};

pub fn make_patch(older: &[u8], newer: &[u8], out: impl Write + Seek) -> Result<()> {
    // Mirror updater/patch/src/lib.rs
    todo!()
}

pub fn apply_patch(base: impl Read + Seek, patch_path: &Path, out: impl Write) -> Result<()> {
    use bipatch::Reader;
    use comde::de::Decompressor;
    use comde::zstd::ZstdDecompressor;

    // comde 0.3.1's Decompressor trait has no `decompress` method; the
    // streaming entry point is `copy(source, dest)`, which is also what
    // inflate() in updater/library/src/updater.rs uses.
    let patch_file = BufReader::new(std::fs::File::open(patch_path)?);
    let (decomp_r, decomp_w) = pipe::pipe();
    std::thread::spawn(move || ZstdDecompressor::new().copy(patch_file, decomp_w));

    let mut base = base;
    let mut out = out;
    let mut reader = Reader::new(decomp_r, &mut base)?;
    std::io::copy(&mut reader, &mut out)?;
    Ok(())
}

pub fn sha256_file(path: &Path) -> Result<String> {
    use sha2::{Digest, Sha256};
    let mut file = std::fs::File::open(path)?;
    let mut hasher = Sha256::new();
    std::io::copy(&mut file, &mut hasher)?;
    Ok(hex::encode(hasher.finalize()))
}
```

CLI wiring with `clap` — keep binary under ~200 lines total.

---

## Environment / tooling

| Requirement | Notes |
|-------------|-------|
| Rust toolchain (stable) | `cargo`, `rustc` |
| Network | `cargo fetch` for crates |

No Flutter, Android, or iOS required.

---

## Success criteria

| # | Criterion | Pass |
|---|-----------|------|
| 1 | `verify-roundtrip` on synthetic data | Exit 0, hashes match |
| 2 | Patch starts with zstd magic `28 b5 2f fd` | `xxd` confirms |
| 3 | Roundtrip on real `libapp.so` pair (if available) | Hashes match — **deferred**: Spike #1 has not produced the pair yet |
| 4 | Patch size ≪ newer file for small delta | Log ratio (e.g. PATCH 0.1% of full .so) |
| 5 | `cargo test` green | All tests pass |

---

## Report back

```
Spike: #4 Binary-diff pipeline
Date: 2026-08-19
Executor: rohith

### What was attempted
- Crate path: spikes/04-bidiff-pipeline (ota_patch_tool)
- Test inputs: synthetic 1 MB / 16 MB pairs, Shorebird's own reference vector,
  and the real Flutter release pair from Spike #1
  (01-android-snapshot-redirection/artifacts/libapp_base.so vs libapp_patch.so)

### What actually happened
- Roundtrip synthetic: MATCH (see RESULTS.md for the full table)
- Roundtrip libapp: MATCH — this closes the previously deferred criterion 3
- Patch size vs newer file size: 6,430 bytes for a 2,818,992-byte libapp.so = 0.2281%
- Test count / failures: 16 passed, 0 failed (6 round-trip unit tests plus 10
  failure-mode tests added 2026-08-23); clippy --all-targets clean

### Evidence
- SHA-256 match output (real libapp pair):
    older:     2818992 bytes
    newer:     2818992 bytes
    patch:     6430 bytes (0.2281% of newer)
    zstd magic: OK
    sha256 newer:    384791a69efb8b2ee82367210f24ad6f36a6c883bc3a7b36b3f812095d7aa6a3
    sha256 restored: 384791a69efb8b2ee82367210f24ad6f36a6c883bc3a7b36b3f812095d7aa6a3
    roundtrip: MATCH
- Byte-for-byte agreement with Shorebird's own reference patch is asserted by
  `make_patch_matches_shorebird_reference_bytes` and passes.
- xxd first line of patch file: `28b5 2ffd 0080 a400 0060 dfb1 0000 0010`
- cargo test output summary: `test result: ok. 6 passed; 0 failed`

### Verdict
[x] PASS
[ ] FAIL

All five success criteria are now met, including criterion 3, which was deferred
in the original RESULTS.md write-up pending Spike #1 artifacts.

### Patch size vs. size of the change (added 2026-08-20)
Measured with `tool/measure_patch_sizes.sh`, which builds four release variants
of the Spike #1 test app and diffs each against base:

  tiny     one string literal            6,430 b     0.2281%
  feature  12 screens, state and logic   775,500 b   22.3207%
  large    120 screens, state and logic  841,657 b   22.5253%

All three round-tripped byte-for-byte.

Patch size is not proportional to how much Dart changed. Ten times more new code
moved the ratio by two tenths of a point. Nearly the whole cost is paid on the
first real code change, because adding code shifts offsets throughout the AOT
snapshot and bidiff can no longer match the unchanged regions.

Plan on roughly 20-25% of snapshot size for any patch that adds code. Sub-1%
patches are the special case, not the norm.

### Blockers / surprises
- Rust toolchain was not on PATH at the start of this session (~/.cargo/bin was
  empty despite ~/.rustup existing). Reinstalled via rustup before running.
- The original 0.23% figure was a floor, not a typical value, and the scaling
  measurement above corrects it. Anyone quoting 0.23% as a download size would
  be off by two orders of magnitude.
- The scaling measurement was wrong on its first run and looked fine. The
  generated screens were only reachable through `generatedScreens.length`, so
  AOT tree-shaking discarded them and two variants compiled byte-identically at
  0.37% each. The script now registers each screen as a named route and fails if
  variants that should differ do not. Treat any surprisingly small patch as a
  measurement bug until proven otherwise.
- Building the variants surfaced a real defect in Spike #1's harness:
  `isDebuggable = true` on its release build type suppresses AOT compilation
  entirely, producing an APK with no libapp.so. Recorded in that spike's runbook.

### Failure modes (added 2026-08-23)
Ten tests in tests/failure_modes.rs pin what happens when a patch is not
well-formed. Truncation, a single flipped bit, non-zstd bytes, and a zero-byte
patch are all rejected. One case is not:

  Applying a patch to the WRONG BASE succeeds, with silently corrupt output,
  whenever the wrong base is the same length as the right one.

bipatch is a stream of copy-and-add instructions against whatever bytes it is
given. It has no record of which file it was built from and no checksum of its
own, so it cannot detect this even in principle. The result is neither the
intended output nor an error — on a device, an app snapshot that looks fine and
gets executed.

The post-apply SHA-256 comparison is therefore the only thing catching a
mismatched base. It is load-bearing, not defence in depth. This is the concrete
justification for hash_result being required in the spike #6 manifest, and any
future code path that applies a patch without re-hashing is a bug.

Also pinned: make_patch cannot diff from an empty base to a non-empty target
(bidiff panics on the differ thread; contained as an error, not a crash).

### Recommended next step
- Re-measure once there is a strategy for reducing snapshot layout churn.
  Shorebird diffs iOS patches against a stable base from `aot_tools dump_blobs`
  rather than the raw snapshot, plausibly for this reason.
- Wire this crate's apply path into the Spike #2 store so a patch is applied from
  a real downloaded diff rather than a pre-staged .so.
```
