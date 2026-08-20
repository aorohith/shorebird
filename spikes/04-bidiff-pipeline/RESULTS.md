# Spike #4 — Results (2026-07-24)

Toolchain: cargo 1.97.1 (c980f4866 2026-06-30), rustc 1.97.1 (8bab26f4f 2026-07-14),
aarch64-apple-darwin.

## Headline: byte-identical to Shorebird

`make_patch_matches_shorebird_reference_bytes` asserts the exact 28-byte patch from
`updater/patch/src/lib.rs`'s own test (`hello world` → `hello world!`) and passes:

```
40, 181, 47, 253, 0, 128, 157, 0, 0, 104, 223, 177, 0, 0, 0, 16, 0, 0, 11, 0, 1, 33, 0, 1, 0, 27, 64, 2
```

Same bidiff params (`DiffParams::new(1, None)`), same comde/zstd defaults, same output bytes.

## Measurements (synthetic 1 MB, 4 KB delta)

| Input pair | older | newer | patch | ratio | roundtrip |
|---|---|---|---|---|---|
| `older.bin` / `newer.bin` (runbook's original 3584-byte replacement) | 1,048,576 b | 1,048,064 b | 1,868 b | 0.1782% | MATCH |
| `older.bin` / `newer_fixed.bin` (corrected 4096-byte replacement) | 1,048,576 b | 1,048,576 b | 1,874 b | 0.1787% | MATCH |
| 16 MB synthetic, 4 KB delta (unit test) | 16,777,216 b | 16,777,216 b | 814 b | 0.0049% | MATCH |
| identical 43-byte inputs (unit test) | 43 b | 43 b | 25 b | — | MATCH |

zstd magic, first line of `artifacts/test.patch`:

```
00000000: 28b5 2ffd 0080 a400 0060 dfb1 0000 0010  (./......`......
```

SHA-256, `newer.bin` vs `restored.bin`:

```
cc87ae3dcf511ac5e86da21bd5ea093d608e7aa59957340d2587ee0c5ba5aa94  artifacts/newer.bin
cc87ae3dcf511ac5e86da21bd5ea093d608e7aa59957340d2587ee0c5ba5aa94  artifacts/restored.bin
```

`cargo test`: 5 passed, 0 failed. `cargo clippy --all-targets`: no warnings.

## Runbook bugs found and fixed

| Runbook said | Reality | Fix |
|---|---|---|
| `comde = { version = "0.3", features = ["zstd"] }` | comde 0.3.1 features are `default/xz/snappy/deflate/zstandard/brotli` | `default-features = false, features = ["zstandard"]`, matching `updater/patch/Cargo.toml` |
| sketch called `ZstdDecompressor::decompress(writer, reader)` | no such method; the trait exposes `copy(source, dest)` | sketch and implementation both use `copy(patch, pipe_writer)`, matching `inflate()` in `updater/library/src/updater.rs` |
| `o[500000:504096] = b'PATCHED'*512` | 3584 bytes replacing a 4096-byte slice, shortening the file by 512 b | `(b'PATCHED'*586)[:4096]` |

## Real Flutter `libapp.so` pair (criterion 3 — closed 2026-08-19)

Criterion 3 was deferred in the original write-up because Spike #1 had not yet produced a
base/patch `.so` pair. It now has, and the roundtrip passes:

```
older:     2818992 bytes
newer:     2818992 bytes
patch:     6430 bytes (0.2281% of newer)
zstd magic: OK
sha256 newer:    384791a69efb8b2ee82367210f24ad6f36a6c883bc3a7b36b3f812095d7aa6a3
sha256 restored: 384791a69efb8b2ee82367210f24ad6f36a6c883bc3a7b36b3f812095d7aa6a3
roundtrip: MATCH
```

A 2.8 MB Flutter release snapshot with a small Dart-level change diffs to 6.4 KB. Treat 0.23%
as a floor rather than a typical value — a larger feature change will produce a larger patch,
and download-size planning needs that upper bound measured too.

## Reproduce

```bash
cd spikes/04-bidiff-pipeline
cargo test -- --nocapture
cargo run -- verify-roundtrip --older artifacts/older.bin --newer artifacts/newer.bin
cargo run -- make-patch --older artifacts/older.bin --newer artifacts/newer.bin --out artifacts/test.patch
xxd artifacts/test.patch | head -1
cargo run -- apply-patch --base artifacts/older.bin --patch artifacts/test.patch --out artifacts/restored.bin
shasum -a 256 artifacts/newer.bin artifacts/restored.bin
```
