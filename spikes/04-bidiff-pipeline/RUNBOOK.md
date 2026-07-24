# Spike #4: Binary-Diff Pipeline

**Status:** Executed 2026-07-24 — PASS (criterion 3 deferred). Results in [RESULTS.md](RESULTS.md)  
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
Date:
Executor:

### What was attempted
- Crate path:
- Test inputs (synthetic / libapp.so):

### What actually happened
- Roundtrip synthetic:
- Roundtrip libapp (if run):
- Patch size vs newer file size:
- Test count / failures:

### Evidence
- SHA-256 match output:
- xxd first line of patch file:
- cargo test output summary:

### Verdict
[ ] PASS
[ ] FAIL

### Blockers / surprises
-

### Recommended next step
-
```
