# Shorebird Source Map

Deep analysis of the three cloned Shorebird repos, current as of July 2026 checkouts.
Goal: understand exactly how Shorebird's OTA system works end-to-end, and identify
precisely where the open-source boundary ends and the closed-source IP begins.

**The three repos, and what each owns:**

| Repo | Language | Owns | License |
|---|---|---|---|
| `updater/` | Rust | On-device runtime: check, download, apply (bidiff), boot canary, rollback | MIT/Apache-2.0 |
| `shorebird/` | Dart | CLI (`release`/`patch`/`preview`), API client, protocol models, diff-gating | MIT/Apache-2.0 |
| `engine/` | C++ | Flutter engine fork: init hooks, snapshot-loading redirection, boot canary wiring | Flutter BSD-3-Clause |

**What is NOT in any of these repos (the closed-source core):**
- The `patch` bidiff executable's *build* is here (`updater/patch/`), but the CLI downloads a **prebuilt** copy from `download.shorebird.dev` rather than building it — the shipped binary isn't guaranteed identical to this source.
- `aot-tools.dill` — the iOS **linker** (function-level AOT/interpreter split) — is entirely closed-source, downloaded as a compiled `.dill`, keyed by engine revision. This is Shorebird's actual moat.
- Their Dart SDK fork (`shorebirdtech/dart-sdk`) is not present in these clones — it's DEPS-pinned and gclient-managed. All the iOS interpreter magic (`Shorebird_ReadLinkHeader`, `Shorebird_SetBaseSnapshots`, `Dart_LoadELF` read-only mode) lives there, not in the engine repo.
- The backend (api.shorebird.dev, auth.shorebird.dev, billing) — fully closed, cloud-only.

---

## 1. `updater/` — the Rust runtime (study this first)

**Role**: compiled to `libupdater.a`, statically linked into `libflutter.so`/`Flutter.framework`. Owns the entire on-device lifecycle: check → download → verify → apply → boot → canary → rollback.

### Core files, in reading order
1. **`library/src/cache/lifecycle.rs`** — the heart of the system. `PatchState` enum (`Downloading`/`Downloaded`/`Installed`/`Bad`), `ReleasePointers` (`next_boot_patch`, `last_booted_patch`, `currently_booting_patch`+`boot_started_at`), `decide_start()` (pure function: on-disk state × server offer → Fresh/Resume/Complete/Skip), `record_boot_start/success/failure`, `recompute_next_boot`.
2. **`library/src/updater.rs`** (~1200 lines + huge test suite) — orchestration: `init()` (line 192), `handle_prior_boot_failure_if_necessary` (225, crash recovery), `update_internal` (377), `download_and_install_patch` (496), `install_downloaded_patch` (580), `inflate()` (845, the zstd+bipatch apply pipeline), `report_launch_*` (1092–1204).
3. **`library/src/c_api/engine.rs`** — the engine-facing FFI: `shorebird_init`, `shorebird_next_boot_patch_path`, `shorebird_validate_next_boot_patch`, `shorebird_report_launch_start/success/failure`, `shorebird_start_update_thread`.
4. **`docs/boot_state_machine.md`** — the authoritative design doc, including the exact engine call sites and a documented false-rollback bug history (FlutterEngineGroup).

### The mechanism, precisely

**Patch identity**: no A/B slots. Instead, a monotonically increasing patch number, each with its own directory: `{app_storage_dir}/patches/{N}/{state.json, dlc.vmcode}`. One small `pointers.json` tracks which patch to boot next, which one booted successfully last, and (transiently) which one is currently attempting to boot.

**Apply (binary diff, not full-file replace)**: patches are `bidiff` diffs, zstd-compressed (magic `0x28B52FFD`). `inflate()` streams: zstd-decompress → pipe → `bipatch::Reader` applies the diff against the original base binary (read straight out of the APK via mmap on Android, or via engine-supplied `FileCallbacks` on iOS) → writes the reconstructed full snapshot to `patches/{N}/dlc.vmcode`. Then re-hashes and compares to the server's SHA-256 before marking `Installed`.

**Boot canary — the core safety mechanism**: a "currently booting" breadcrumb is written to disk **immediately before** the engine loads the patched snapshot (`shorebird_report_launch_start`, called from the engine's `TryLoadFromPatch()` under a `std::once_flag`). If the Dart VM comes up successfully, `Shell::Shell()`'s constructor calls `shorebird_report_launch_success`, which clears the breadcrumb and promotes the patch to `last_booted_patch`. **If the process crashes before that call, the breadcrumb survives on disk.** The *next* process's `init()` sees the stale breadcrumb, marks that patch `Bad` (a permanent tombstone — never retried again for this release), and falls back to `last_booted_patch` (never a scan for "any bootable patch" — deliberately narrow).

**Signatures are opt-in**: without a `patch_public_key` in `shorebird.yaml`, there is **no cryptographic authenticity check at all** — only the SHA-256 hash the server sent over TLS. When configured, it's RSA-PKCS1-SHA256 over the *hex hash string* (not the file bytes directly), verified via `ring`.

**Disk layout**: everything written atomically (tmp-sibling + rename). A release-version change wipes an explicit allowlist of Shorebird-owned paths, but always preserves the per-device `client_id` UUID.

### Gotchas worth remembering
- No cross-process file locking — two Android processes sharing state dir can false-positive the boot canary.
- `release_profile = "z", lto, panic=abort"` — a panic in this library is fatal to the whole app; hence pervasive log-and-continue at the FFI boundary.
- Version pins: `ureq 3` (sync, rustls — avoids tokio for binary size), `bidiff`/`bipatch 1.0`, `comde 0.3` (zstd only), `ring 0.17`.

---

## 2. `shorebird/` — the CLI monorepo

**Role**: developer-facing tooling. `release`/`patch`/`preview` commands, the HTTP client for `api.shorebird.dev`, protocol models, and — critically — **the exact boundary where open source ends and downloaded closed binaries begin**.

### The closed-source boundary, exactly

`packages/shorebird_cli/lib/src/cache.dart` downloads two binaries at CLI-startup time, keyed by **engine revision**, from `storage.googleapis.com/download.shorebird.dev/shorebird/<engine-revision>/`:
- **`patch`** (or `patch.exe`) — the bidiff executable. Source *is* open (`updater/patch/`), but the CLI trusts a prebuilt download rather than building from that source, and **there is no checksum pinned for either binary** (`checksum => null` in the cache config).
- **`aot-tools.dill`** — the iOS **linker**. This is closed-source; no equivalent source exists in any of these three repos. It performs the function-level AOT/interpreter split (`aot_tools link --base=<release snapshot> --patch=out.aot ... --output=out.vmcode`), reporting a `link_percentage` (what fraction of code stayed native machine code vs. fell back to interpretation).

### Release flow (`release_command.dart`)
1. Resolve target Flutter version → fork revision (git ref `flutter_release/<version>` in a cloned `shorebirdtech/flutter`).
2. `flutter build appbundle`/`ipa` with that pinned fork.
3. Extract the **actual release version from the built artifact** (AAB manifest / Info.plist) — not from `pubspec.yaml` — so it exactly matches what the installed app reports at check-time.
4. Upload: per-arch `libapp.so` (Android) or the zipped `.xcarchive` (iOS), **plus a separate "supplement" artifact** (`obfuscation_map.json` and, for iOS, linker metadata: class table, dispatch table, field table). The supplement is what makes later patches linkable/obfuscation-aware.

### Patch flow (`patch_command.dart`)
1. Re-installs the **exact Flutter revision the target release used** (never "latest") — enforced both client- and server-side.
2. Downloads the release's primary artifact + supplement.
3. Rebuilds; if a supplement carries an obfuscation map, auto-injects `--obfuscate --extra-gen-snapshot-options=--load-obfuscation-map=...`.
4. **Android**: diff new `libapp.so` against downloaded release `libapp.so` via `patch` (bidiff).
5. **iOS**: two-stage — `gen_snapshot` produces a fresh AOT ELF from the new Dart kernel, then `aot_tools link` diffs it function-by-function against the release snapshot (using the supplement metadata), producing `out.vmcode` + a `link_percentage`. *Then* `patch` bidiffs `out.vmcode` against a stable "diff base" (`aot_tools dump_blobs`).
6. **Native/asset diff gate**: `PatchDiffChecker` + per-platform `ArchiveDiffer`s compare the new build against the release build. Android has a genuine **semantic DEX differ** (`packages/dex/`) that can tell "harmless version-string change" apart from a real native break. Any detected native/asset diff aborts unless `--allow-native-diffs`/`--allow-asset-diffs`.

### Gotchas worth remembering
- Two separate revision concepts: the CLI's own Flutter pin (`bin/internal/flutter.version`) vs. the **engine revision** (from the installed fork's `bin/internal/engine.version`) — artifact download URLs use the latter.
- iOS gates on `link_percentage` (warn <90%) — a VM-data-hash mismatch at link time almost always means `--dart-define`/`--obfuscate` flags differed between release and patch build.
- Auth: interactive login is loopback-server OAuth; CI uses `SHOREBIRD_TOKEN` (`sb_api_...` keys, legacy base64 CI tokens deprecated).
- `x-version` header + HTTP 426 lets the server force CLI upgrades — a clean pattern worth copying for protocol evolution.

---

## 3. `engine/` — the Flutter engine fork

**Role**: the smallest of the three repos in code size, and — contrary to intuition — **not where the hard iOS problem lives**. It's Flutter 3.27.4 (upstream commit `82bd5b7209`) plus **one squash commit**, `e4575c7403`, containing Shorebird's *entire* delta: **35 files, +1,947/−219 lines**. Of that, roughly 700–900 lines are the actual functional mechanism; the rest is `analyze_snapshot` packaging plumbing, a copied packaging script, and unit tests.

### The mechanism, precisely

**Init hooks** (one per platform, all funnel into `flutter::ConfigureShorebird` in the new `shell/common/shorebird/shorebird.cc`): Android hooks in via a widened JNI `nativeInit` signature reading `shorebird.yaml` out of `flutter_assets`; iOS hooks inside `FlutterDartProject.mm`'s settings-construction block; macOS/Linux/Windows each get their own embedder-API hook. All gated `#if FLUTTER_RELEASE` — **inert in debug/profile builds by design**.

**Snapshot redirection — two genuinely different mechanisms**:
- **Android (and desktop)**: trivially cheap. `ConfigureShorebird` just rewrites `Settings::application_library_path` to point at the downloaded `.so` before `DartSnapshot::VMSnapshotFromSettings` runs. Nothing else in the loader changes — `SearchMapping()` just `dlopen()`s a different path. **This is the whole Android snapshot-loading story.**
- **iOS**: the actual hard problem, and it's **not in the engine** — it's ~60 lines in `runtime/dart_snapshot.cc`'s `SearchMapping()` that detect a `.vmcode` file, memory-map it **read-only** (no executable pages — iOS forbids that), call into the Dart SDK fork (`Shorebird_ReadLinkHeader`, `Dart_LoadELF`) to resolve isolate-data/instructions symbols. The actual interpreter and function-level AOT/interp mixing logic lives in Shorebird's **Dart SDK fork**, which is DEPS-pinned and not present in any of these three repos.

**Boot canary wiring** (the engine's half of the mechanism whose Rust half is in `updater/`): `shorebird_report_launch_start()` is called from `TryLoadFromPatch()` (new file `runtime/shorebird/patch_cache.cc`) under a `std::once_flag`, right before the patched snapshot is actually loaded. `shorebird_report_launch_success()` is called from the `Shell::Shell()` constructor once the Dart VM is confirmed up — with an explicit `FIXME` comment admitting this is arguably too early (should really mean "the snapshot ran", not just "the VM booted").

**FFI export surface**: 11 `shorebird_*` symbols added to `libflutter.so`'s Android export list (and 15 to `flutter_windows.dll`'s) — this is how `package:shorebird_code_push` gets Dart-side FFI access without shipping its own native library.

### Gotchas worth remembering
- The squash commit's author date (Aug 2024) does **not** reflect what Flutter version it's actually built on (3.27.4, rebased later) — don't date the fork by the commit header.
- The engine fork alone is only ~1/4 of the real system: it DEPS-pins forks of the Dart SDK, buildroot, *and* the Rust updater crate. None of the Dart SDK fork (where the iOS interpreter magic actually lives) is visible in this repo.
- Base snapshot pointers are intentionally leaked statics — a comment admits this "will not play nicely with multi-engine support."

---

## Cross-repo takeaways for building something similar

1. **The Android story is almost embarrassingly simple**: redirect a settings path before snapshot resolution runs, mmap-diff-apply a bidiff patch against the on-disk `libapp.so`. This validates the v3 roadmap's Android-first, iOS-later sequencing completely — the engine-side Android work here is genuinely ~60 lines.
2. **The iOS hard problem is entirely in a forked Dart SDK, not the engine.** None of these three repos contain it. Budget Phase 0's iOS spike accordingly — you're not just forking the engine, you're forking the Dart SDK's snapshot/ELF-loading internals, which is a much deeper commitment.
3. **The real IP boundary is the linker (`aot-tools.dill`), not the engine fork.** The engine diff is small and mechanically simple; the *decision* of which functions can stay native machine code vs. must be interpreted is closed-source and undocumented here. This confirms §5.2/§6.3 of the architecture doc: budget the linker as the long pole, not the engine port.
4. **Boot-canary placement is subtle and has a documented history of bugs** (the FlutterEngineGroup false-rollback issue) — worth reading `docs/boot_state_machine.md` in full before implementing your own version of §4.5/§4.6.
5. **Slot design lesson**: Shorebird uses per-patch directories + pointers, not classic A/B slots. Simpler to reason about, and the "always fall back to `last_booted_patch`, never scan for any bootable patch" policy is a deliberate simplicity choice worth adopting.
6. **Signatures are optional in their design** — worth noting as a contrast to the mandatory Ed25519 signing this project's v3 architecture doc specifies (§8). Their default posture relies on TLS + server-side hash; explicit signing is opt-in via `shorebird.yaml`.
7. **The "release must exactly match patch's Flutter revision + obfuscation map" enforcement** (client- and server-side) directly validates §6.4 (build fingerprinting) of the architecture doc — this is proven necessary in production, not theoretical.
