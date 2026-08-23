# Handoff

Written 2026-08-23. Self-contained: hand this to a fresh session with no other context.

---

## 1. What this project is

A research workspace for building an **over-the-air (OTA) code-push service for Flutter apps** —
shipping a Dart-level bug fix to already-installed apps without going through Play Store or App
Store review. Modelled on how [Shorebird](https://shorebird.dev) does it.

It is **not** a Flutter app. It contains two things:

1. **Reference clones** of Shorebird's three open-source repos, read to understand a working system.
2. **Spikes** — seven experiments that test the load-bearing assumptions independently.

The owner is a Flutter developer, new to the engine/Rust/AOT side of this. Explanations should
not assume familiarity with the Flutter engine internals, the Dart AOT snapshot format, or Rust.

### Repository layout

```
shorebird/
├── README.md                 entry point
├── REPO_MAP.md               full cross-repo analysis of the three clones — read this first
├── HANDOFF.md                this file
├── engine/                   clone: Shorebird's Flutter engine fork (C++)      — gitignored
├── shorebird/                clone: Shorebird's CLI monorepo (Dart)            — gitignored
├── updater/                  clone: Shorebird's on-device runtime (Rust)       — gitignored
└── spikes/
    ├── README.md             sequencing, gating rules, status table
    ├── run_all_tests.sh      one command, runs everything needing no hardware
    ├── 01-android-snapshot-redirection/
    ├── 02-boot-canary-crash-rollback/
    ├── 03-ios-interpreter-feasibility/
    ├── 04-bidiff-pipeline/
    ├── 05-build-fingerprint-checker/
    ├── 06-manifest-signing-spec/
    └── 07-product-backend-plan/
```

The three clones are independent git checkouts, excluded via `.gitignore`. If they are missing,
re-clone `shorebirdtech/updater`, `shorebirdtech/shorebird`, and `shorebirdtech/engine`.

---

## 2. How the mechanism works

Explained plainly, because the rest of this document assumes it.

A Flutter release app compiles your Dart code ahead-of-time into a single native library —
`libapp.so` on Android, `App.framework` on iOS. At startup the engine `dlopen()`s it and resolves
four symbols (VM snapshot data/instructions, isolate snapshot data/instructions).

OTA code push has four parts:

1. **Redirect.** Patch the engine so it loads a *downloaded* `libapp.so` from app storage instead
   of the one bundled in the APK. On Android this is roughly 60 lines: rewrite
   `Settings::application_library_path` before `DartSnapshot::VMSnapshotFromSettings` runs.
   That is the entire Android snapshot-loading story.

2. **Diff.** Don't download a whole 3–30 MB snapshot. Send a `bidiff` binary diff, zstd-compressed.
   The device reconstructs the new snapshot from the old one plus the diff.

3. **Boot canary.** Write a breadcrumb file to disk immediately *before* loading the patched
   snapshot, and clear it only after the Dart VM confirms it booted. If the process crashes in
   between, the breadcrumb survives. The next launch sees it, marks that patch permanently bad,
   and falls back. This is what stops a bad patch from bricking the app.

4. **Signing.** Anyone can serve bytes. Every manifest is signed, and the client verifies before
   applying.

**iOS is a fundamentally different and much harder problem.** Apple forbids executable pages for
freshly downloaded code, so Shorebird splits patched functions between native AOT and a Dart
*interpreter*. That logic lives in `aot-tools.dill` and a forked Dart SDK — both closed-source,
neither present in any of the three clones. Budget it as 12–18 months of specialist work, not as
"port the engine change to iOS".

The single most useful thing to internalise from `REPO_MAP.md`: **the engine fork is small and
mechanically simple; the real intellectual property is the iOS linker.**

---

## 3. Current state

Branch: **`spikes/phase0-evidence`**, 13 commits ahead of `main`, working tree clean.

To fold into main:

```bash
git checkout main && git merge --ff-only spikes/phase0-evidence
```

| # | Spike | Status | Evidence |
|---|---|---|---|
| 1 | Android snapshot redirection | **In progress** — never run on hardware | engine patch, test app, `libapp` pair |
| 2 | Boot canary + crash rollback | **Partial** — logic only | 41 Rust tests |
| 3 | iOS interpreter feasibility | **Blocked** — no device | prep notes only |
| 4 | Bidiff pipeline | **PASS** | 16 Rust tests + real `.so` round-trip |
| 5 | Build-fingerprint checker | **PASS** | 81 Dart tests |
| 6 | Manifest + Ed25519 signing | **PASS** | 62 Rust + 50 Dart tests |
| 7 | Product/backend plan | Planning doc only | — |

### The gate

**Nothing has booted from a redirected snapshot on real hardware.** Spike #1 is what everything
downstream rests on. Until an Android device boots a patched app, spikes #2 and #4 are proving
properties of code that has never run in its intended context.

The sequencing rules in `spikes/README.md` say #2 waits on #1's report and #3 waits on #2's.
Spike #3 was started anyway, at the owner's explicit direction. That is a known, accepted risk.

---

## 4. How to run everything

```bash
cd spikes && ./run_all_tests.sh
```

Runs six suites — spikes #2, #4 (including the real `libapp.so` round-trip), #5, and #6.
Expect `All laptop-runnable spike suites passed.`

Spikes #1 and #3 are deliberately excluded: they need a physical Android device and a physical
iPhone respectively, plus custom engine builds.

Individual suites:

```bash
cd spikes/02-boot-canary-crash-rollback && cargo test
cd spikes/04-bidiff-pipeline && cargo test
cd spikes/05-build-fingerprint-checker/fingerprint_checker && dart test
cd spikes/06-manifest-signing-spec && cargo test
cd spikes/06-manifest-signing-spec/dart && dart test
```

Patch-size measurement (~5 minutes, four Android release builds):

```bash
cd spikes/04-bidiff-pipeline && ./tool/measure_patch_sizes.sh
```

### Toolchain

`flutter` and `dart` at `~/.local/bin`, Flutter 3.35.4 stable. Rust was installed during this
work and `. "$HOME/.cargo/env"` was appended to `~/.zshrc`. Android SDK present; `adb` at
`~/Library/Android/sdk/platform-tools/adb`.

---

## 5. Findings that change decisions

These are the results worth carrying forward. Each is backed by a test or a measurement, not by
reasoning.

### 5.1 Patch sizes are ~20–25% of snapshot size, not ~0.2%

Measured across four release builds of the same app:

| variant | what changed | patch | ratio |
|---|---|---:|---:|
| tiny | one string literal | 6,430 b | 0.23% |
| feature | 12 screens with state and logic | 775,500 b | 22.32% |
| large | 120 screens with state and logic | 841,657 b | 22.53% |

Patch size is **not** proportional to how much Dart changed. Ten times more new code moved the
ratio by two tenths of a percentage point. Nearly the whole cost is paid on the *first* real code
change, because adding code shifts offsets throughout the AOT snapshot and bidiff can no longer
match the unchanged regions.

**Plan on 20–25% of snapshot size for any patch that adds code.** A 30 MB snapshot means roughly
a 7 MB download, not 70 KB. Sub-1% patches are the special case: constant-only edits that leave
snapshot layout undisturbed.

Possible mitigation, untested: Shorebird diffs iOS patches against a stable base produced by
`aot_tools dump_blobs` rather than against the raw snapshot, plausibly aimed at exactly this.

### 5.2 A wrong base of equal length applies cleanly and corrupts silently

```
base:   "XXX quick brown fox jumps over the lazy dog"   ← wrong base
patch:  built for "the quick brown fox…" → "…cat…"
result: "XXX quick brown cat jumps over the lazy dog"   Ok(())
```

`bipatch` is a stream of copy-and-add instructions against whatever bytes it is handed. It has no
record of which file the patch was built from and carries no checksum of its own, so it cannot
detect this even in principle. A wrong base of a *different* length does fail, but only
incidentally — the patch reads past the end of the file. That is not a verification step.

**Consequence: the post-apply SHA-256 comparison is load-bearing, not defence in depth.** It is
the only thing standing between a mismatched base and a corrupted app snapshot. Any code path
that applies a patch and skips the hash check is a bug, however fast it looks. This is the
concrete justification for `hash_result` being a required field in the spike #6 manifest.

Pinned in `spikes/04-bidiff-pipeline/tests/failure_modes.rs`.

### 5.3 `isDebuggable = true` on release removes the AOT snapshot entirely

Spike #1's test app set this so the device harness could use `adb shell run-as`, with a comment
asserting it only affected the Android manifest flag. On Flutter 3.35.4 that is false:

| `isDebuggable` | APK contains under `lib/arm64-v8a/` |
|---|---|
| `true` | `libflutter.so` only — **no `libapp.so`** |
| absent | `libapp.so` and `libflutter.so` |

With the flag on there is no AOT snapshot in the APK at all — the exact artifact the spike exists
to redirect. A device run in that configuration would have measured nothing while appearing to
work: the APK builds, installs, and launches.

The line is now commented out and `tool/build_apks.sh` fails loudly if `libapp.so` is missing.
**The staging plan is unresolved, not fixed** — `run-as` needs a debuggable app, and debuggable
costs the snapshot. Three options are written up in that spike's runbook; having the app copy the
snapshot into its own storage on first launch is the recommended one, since it keeps the app
non-debuggable and exercises the path a shipping updater would use.

### 5.4 The signing spec is genuinely implementable independently

A Rust signer (`ed25519-dalek`) and a Dart verifier (`package:cryptography`), the latter written
from the spec text and golden vectors rather than from the Rust source, agree byte-for-byte on
the committed vectors. The Dart side passed on its first run.

That raised a fair question — is the cross-language check actually sensitive, or merely green? It
was tested: inserting a single space after the colon in the Dart canonicalizer turns 10 of the 50
tests red, including both golden-vector comparisons and every signature check. The agreement is
real.

Three deliberate design decisions, documented in `spikes/06-manifest-signing-spec/dart/README.md`:

- **An unsorted blacklist is rejected, not repaired.** Sorting before verifying would mean
  checking bytes the server never sent. A signer may normalize because it produces the bytes; a
  client may not, because it does not.
- **Unknown fields are rejected, not ignored**, so a future signer cannot add a security-relevant
  field that older clients quietly disregard.
- **`expires_at` is kept as the original wire string**, since that string is what was signed and
  re-rendering a parsed `DateTime` could produce different bytes.

### 5.5 Two measurement traps worth remembering

Both of these produced plausible-looking results that were wrong.

**Tree-shaking.** The first patch-size run reported the 12-screen and 120-screen variants as
byte-identical at 0.37% each. The generated screens were reachable only through
`generatedScreens.length`, so Dart's AOT compiler discarded the widget classes and both variants
compiled to the same snapshot. The table read fine and was measuring the same trivial delta three
times. The script now registers each screen as a named route and fails outright if two variants
that should differ come out identical.

**Happy-path-only tests.** Spike #4's original six tests all described a good patch against the
right base. Every one passed, and none of them would have caught finding 5.2.

Treat a surprisingly good result as a measurement bug until proven otherwise.

---

## 6. What to do next

In priority order.

### 6.1 Spike #1 on real hardware — the gate

Needs an Android device and a custom engine build (hours, and significant disk). Everything is
prepared: `engine-patch/0001-android-ota-snapshot-redirect.patch`, `tool/build_apks.sh`,
`artifacts/run_device_test.sh`, and the runbook's three-run A/B/C procedure.

**Decide the file-staging approach first** (see 5.3) — the original `run-as` plan cannot work as
written. Then run it and fill in the report-back section at the bottom of that runbook.

### 6.2 Open items on passing spikes

- **Spike #6:** public-key distribution and rotation is undecided. The verifier takes a key as a
  parameter; how a real client pins one, and what happens when it changes, is unanswered. Nothing
  calls the verifier yet — it is not wired into any download path.
- **Spike #2:** when the install path is wired up, re-hash the inflated snapshot against
  `hash_result` before marking a patch Installed. Also unresolved: no cross-process file locking,
  the same gap Shorebird's own updater has, where two Android processes sharing a state directory
  can race the boot canary.
- **Spike #5:** the APK-side plugin check is a DEX MVP, weaker than the semantic DEX differ in
  `shorebird/packages/dex/`. Expect false positives. The four real prebuilt APK testcases were
  removed as build output; only their text inputs are tracked. The suite does not depend on them.

### 6.3 Not yet

- **iOS linker / AOT-interpreter mixing** — do not scope until spike #3 succeeds.
- **Backend / control plane implementation** — planning is fine
  (`spikes/07-product-backend-plan/PLAN.md`); building waits on a spike #1 device pass. Serving
  patches to an app that cannot boot is wasted work.
- **Billing, dashboard, multi-tenancy** — Phase 2+.

---

## 7. Conventions

- **Report-backs are evidence, not summaries.** Every runbook ends with a report-back section.
  Fill it with actual output — logs, byte counts, error strings, timings — not "it worked".
  Record honest verdicts: PARTIAL and BLOCKED are used and meaningful.
- **Status headers must match reality.** Five runbooks once read "Not started" while holding
  working, passing code. Update line 3 of a runbook when its state changes.
- **Binaries are not tracked.** The root `.gitignore` excludes `target/`, `build/`, `.dart_tool/`,
  `*.apk`, `*.aab`, `*.so`. Text evidence is kept. The two `libapp*.so` files in spike #1 are a
  deliberate exception — they are spike #4's diff inputs and re-deriving them needs an engine
  build.
- **Commit messages carry the reasoning**, not just the change. `git log` is the record of why
  decisions were made.
- Prose in committed files is written normally, regardless of chat style.

---

## 8. Quick reference

| Question | File |
|---|---|
| How does the whole system work? | `REPO_MAP.md` |
| What is the safety design, and what bugs has it had? | `updater/docs/boot_state_machine.md` |
| What order do the spikes go in, and what gates what? | `spikes/README.md` |
| Where does the product go? | `spikes/07-product-backend-plan/PLAN.md` |
| What did we learn about patch sizes and failure modes? | `spikes/04-bidiff-pipeline/RESULTS.md` |
| Why is the signing spec shaped this way? | `spikes/06-manifest-signing-spec/dart/README.md` |
