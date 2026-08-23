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

## How patch size scales with the size of the change (2026-08-20)

The 0.23% figure above comes from changing a single string literal. That is the floor, and
planning download sizes on it would be badly wrong. `tool/measure_patch_sizes.sh` builds four
release variants of the Spike #1 test app and diffs each against the base:

| variant | what changed | base bytes | new bytes | patch bytes | patch % |
|---|---|---:|---:|---:|---:|
| `tiny` | one string literal | 2,818,992 | 2,818,992 | 6,430 | 0.2281% |
| `feature` | 12 screens with state and logic | 2,818,992 | 3,474,352 | 775,500 | 22.3207% |
| `large` | 120 screens with state and logic | 2,818,992 | 3,736,496 | 841,657 | 22.5253% |

All three round-tripped byte-for-byte.

**The shape of this is the finding, not the individual numbers.** Patch size is not
proportional to how much Dart changed. Going from 12 screens to 120 — ten times the new code,
and 262 KB more snapshot — moved the patch ratio by two tenths of a percentage point, from
22.32% to 22.53%. Almost the entire cost is paid on the *first* real code change, because
adding code shifts offsets throughout the AOT snapshot and bidiff can no longer match the
unchanged regions.

Practical consequence for download-size planning: budget roughly **20–25% of snapshot size for
any patch that adds real code**, and treat sub-1% patches as the special case they are —
constant-only edits that do not perturb snapshot layout. A 30 MB snapshot means a ~7 MB patch
for a typical bug-fix release, not 70 KB.

Worth revisiting once there is a way to reduce layout churn. Shorebird diffs iOS patches
against a stable "diff base" produced by `aot_tools dump_blobs` rather than against the raw
snapshot, which is plausibly aimed at exactly this problem.

### A trap worth recording

The first run of this measurement reported `feature` and `large` as byte-identical, at
0.3708% each. The cause was tree-shaking: the generated screens were only referenced through
`generatedScreens.length`, so Dart's AOT compiler discarded the widget classes entirely and
both variants compiled to the same snapshot. The table looked plausible and was measuring the
same trivial delta three times.

The script now registers every generated screen as a named route so the compiler must keep
them, and fails outright if two variants that should differ come out identical. Any future
"patches are surprisingly small" result deserves the same suspicion.

## Failure modes (added 2026-08-23)

The six original tests all describe the happy path. `tests/failure_modes.rs` adds ten covering
what happens when something is wrong, which is the case actually worth pinning down.

| situation | result |
|---|---|
| truncated patch | rejected — incomplete zstd frame |
| single flipped bit | rejected — bipatch magic mismatch |
| arbitrary non-zstd bytes | rejected — bad frame descriptor |
| zero-byte patch | rejected — not mistaken for "no changes" |
| wrong base, different length | rejected, but only incidentally |
| **wrong base, same length** | **succeeds, output silently corrupt** |

### The one that matters

Applying a patch against the wrong base does **not** fail, provided the wrong base happens to
be the same length as the right one:

```
base:   "XXX quick brown fox jumps over the lazy dog"   (wrong)
patch:  built for "the quick brown fox..." -> "...cat..."
result: "XXX quick brown cat jumps over the lazy dog"   Ok(())
```

bipatch is a stream of copy-and-add instructions against whatever bytes it is handed. It has
no record of which file it was built from and carries no checksum of its own, so it cannot
detect this even in principle. The output is neither the intended result nor an error — on a
device it would be an app snapshot that looks structurally fine and gets executed.

**Consequence: the post-apply SHA-256 comparison is the only thing standing between a
mismatched base and a corrupted app.** It is load-bearing, not defence in depth. This is why
`hash_result` is a required field in the spike #6 manifest spec, and why Shorebird's
`install_downloaded_patch` re-hashes the inflated output rather than trusting that the apply
step succeeded. Any future code path that applies a patch and skips the hash check is a bug,
however fast it looks.

The length check is worth adding too, but as an early-exit optimisation rather than a safety
mechanism — it catches the easy half of the problem and none of the hard half.

### A known limitation

`make_patch` cannot diff from an *empty* base to a non-empty target; bidiff's suffix-array
partitioning panics on that input. Every other degenerate case works, including the reverse
direction and two inputs with no common substring. The panic happens on the differ thread and
surfaces as an error rather than a crashed process, so it is contained — but an empty base
means the release artifact was missing, and the error text blames bidiff rather than saying so.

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
