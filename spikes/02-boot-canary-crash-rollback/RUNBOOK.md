# Spike #2: Boot Canary + Crash Rollback

**Status:** Executed 2026-08-19 — PARTIAL. Decision core + store proven by 41 unit tests; engine FFI and real crash injection blocked on Spike #1.  
**Prerequisite:** Spike #1 report-back (pass or fail with learnings)  
**Blocks:** Spike #3  
**Estimated effort:** 2–3 days (can layer on #1 engine fork + test app)

---

## Objective

Prove the **boot canary** safety mechanism: write a breadcrumb to disk immediately before loading a redirected snapshot; clear it only after the Dart VM confirms boot success. If the process dies with a stale breadcrumb, the **next launch** detects it and falls back to the original bundled snapshot.

This is the single most safety-critical mechanism in the product. Do not skip it.

---

## Grounding (reference repo)

### Shorebird's persisted state model

Per-patch lifecycle and pointers live in `updater/library/src/cache/lifecycle.rs`:

```125:145:updater/library/src/cache/lifecycle.rs
pub struct ReleasePointers {
    /// Boot target on next launch. Must reference a patch in `Installed`.
    /// `None` means base release.
    pub next_boot_patch: Option<usize>,

    /// Most recent patch that successfully booted on a prior run. Used as
    /// a fallback target when `next_boot_patch` becomes invalid.
    pub last_booted_patch: Option<usize>,

    /// Boot-in-progress breadcrumb. Set at `record_boot_start`, cleared
    /// at `record_boot_success` / `record_boot_failure`. If still set on
    /// next init, treat as a crashed boot.
    pub currently_booting_patch: Option<usize>,

    /// Unix timestamp (seconds) when `currently_booting_patch` was set.
    pub boot_started_at: Option<u64>,
}
```

Failed boots become permanent tombstones (`PatchState::Bad { reason: BootCrash }`).

### Init-time crash recovery

On next process start, `init()` calls crash recovery before choosing the boot path:

```192:221:updater/library/src/updater.rs
pub fn init(
    app_config: AppConfig,
    file_provider: Box<dyn ExternalFileProvider>,
    yaml: &str,
) -> Result<(), InitError> {
    // ...
    handle_prior_boot_failure_if_necessary()
}

/// If, at initialization time, we detect that we were in the process of booting a patch, report a
/// failure to boot for that patch and queue an event to report the failure.
pub fn handle_prior_boot_failure_if_necessary() -> Result<(), InitError> {
```

### Engine FFI surface

```187:220:updater/library/src/c_api/engine.rs
/// Tell the updater that we're launching from what it told us was the
/// next patch to boot from.
#[no_mangle]
pub extern "C" fn shorebird_report_launch_start() { ... }

/// Report that the app failed to launch.
#[no_mangle]
pub extern "C" fn shorebird_report_launch_failure() { ... }

/// Report that the app launched successfully. The Shell constructor calls
/// this once per process when the VM has finished booting
#[no_mangle]
pub extern "C" fn shorebird_report_launch_success() { ... }
```

### Boot lifecycle design doc

Authoritative flow and placement rationale: [updater/docs/boot_state_machine.md](../../updater/docs/boot_state_machine.md)

**Important nuance:** Shorebird moved `report_launch_start()` to run when the patched snapshot is **actually loaded** (not merely when `FlutterEngine` is constructed) to avoid false rollbacks with `FlutterEngineGroup`. For this spike, place the breadcrumb write **immediately before** redirecting/loading the alternate `.so`, and clear it **after** `DartVM` / first frame — document exact placement.

In the cloned engine fork, `shorebird_report_launch_start()` is still called from `ConfigureShorebird` ([shorebird.cc:267](../../engine/shell/common/shorebird/shorebird.cc)) — the design doc describes a tighter placement. **Your spike should use the tighter placement** (pre-load, not pre-engine-construct) even if the reference fork differs.

---

## Exact steps

### 0. Extend Spike #1 artifacts

Continue in `spikes/01-android-snapshot-redirection/` engine fork and test app, or copy them into:

```bash
spikes/02-boot-canary-crash-rollback/
```

You need: working snapshot redirect + BASE/PATCH `libapp.so` pair.

### 1. Implement minimal canary store (no full updater required)

Create a tiny persistence layer — JSON file under app files dir:

**Path:** `{app_files_dir}/ota_spike/pointers.json`

```json
{
  "next_boot_path": "/data/data/.../files/libapp_patch.so",
  "last_booted_path": null,
  "currently_booting_path": null,
  "boot_started_at": null
}
```

**API (C++ or Rust — keep it ~100 lines):**

| Function | When | Action |
|----------|------|--------|
| `ota_init()` | Process start, before redirect decision | If `currently_booting_path != null` → mark that path **bad**, set `next_boot_path` to bundled base, clear breadcrumb |
| `ota_report_launch_start(path)` | Immediately before loading `path` | Set `currently_booting_path = path`, `boot_started_at = now` |
| `ota_report_launch_success()` | After VM boot confirmed | Set `last_booted_path = currently_booting_path`, clear `currently_booting_path` |
| `ota_next_boot_path()` | During init after recovery | Return `next_boot_path` or null → use bundled |

Persist atomically: write `pointers.json.tmp` + rename.

**Bad-path set:** `{app_files_dir}/ota_spike/bad_paths.json` — array of paths that must never be retried this release.

### 2. Wire into engine startup (ordering matters)

```
Process start
  → ota_init()                    // crash recovery FIRST
  → path = ota_next_boot_path() ?? bundled_libapp
  → ota_report_launch_start(path) // breadcrumb BEFORE dlopen
  → settings.application_library_path = { path }
  → DartSnapshot::VMSnapshotFromSettings(settings)
  → ... VM runs ...
  → ota_report_launch_success()   // in Shell ctor or first isolate callback
```

### 3. Test scenario — happy path

1. Install APK with bundled BASE.
2. Set `next_boot_path` to PATCH `.so` on disk (via test hook or first-run copy).
3. Launch → UI shows PATCH.
4. Verify `currently_booting_path` is **null** after success.
5. Verify `last_booted_path` points at PATCH.

### 4. Test scenario — simulated crash (core test)

**Goal:** Kill process after breadcrumb write, before success clear.

Injection options (pick one):

| Method | How |
|--------|-----|
| A. Env flag | If `OTA_SPIKE_CRASH=1`, call `abort()` right after `ota_report_launch_start`, before VM init |
| B. Bad PATCH .so | Point at truncated/corrupt `.so` — engine fatal during load |
| C. Dart exit | PATCH app calls `exit(1)` at top of `main()` before success hook runs |

**Procedure:**

1. Configure `next_boot_path` = PATCH.
2. Launch with crash injection enabled.
3. Confirm process dies; inspect disk — `currently_booting_path` must still be set.
4. Launch again **without** crash injection.
5. **Pass:** app boots BASE (bundled), PATCH path in `bad_paths`, log shows crash recovery.

```bash
adb logcat | rg -i "ota_spike|crash_recovery|redirect"
```

### 5. Test scenario — no false rollback on double init (optional but valuable)

If your hook runs on `FlutterEngine` create without running the isolate (EngineGroup warmup pattern):

- Create engine without running → quit app.
- Confirm PATCH was **not** marked bad if launch never reached `report_launch_start` at snapshot load.

Document result — this is the FlutterEngineGroup bug class from [boot_state_machine.md](../../updater/docs/boot_state_machine.md).

### 6. Capture evidence

Save to `artifacts/`:

- `pointers_after_crash.json` — breadcrumb still set
- `pointers_after_recovery.json` — fallback to base, bad path recorded
- Logcat from both launches
- UI screenshot on recovery launch showing BASE

---

## Code sketch (crash recovery on init)

```cpp
void OtaInit(const std::string& bundled_path, const std::string& state_dir) {
  auto state = LoadPointers(state_dir);
  if (state.currently_booting_path.has_value()) {
    FML_LOG(WARNING) << "OTA spike: crash recovery for "
                       << *state.currently_booting_path;
    MarkBad(state_dir, *state.currently_booting_path);
    state.next_boot_path = bundled_path;  // narrow fallback: base release
    state.currently_booting_path = std::nullopt;
    SavePointers(state_dir, state);
  }
}
```

Success hook (after VM up):

```cpp
// shell/common/shell.cc or equivalent — after DartVM created
void OtaReportLaunchSuccess() {
  auto state = LoadPointers(g_state_dir);
  state.last_booted_path = state.currently_booting_path;
  state.currently_booting_path = std::nullopt;
  SavePointers(g_state_dir, state);
}
```

---

## Environment / tooling

Same as Spike #1, plus:

- Ability to inspect app-private storage (`run-as` or debuggable build for spike only)
- `adb shell kill` or crash injection flag

---

## Success criteria

| # | Criterion | Pass |
|---|-----------|------|
| 1 | Happy path: PATCH boots, breadcrumb cleared | `currently_booting_path == null` after launch |
| 2 | Crash path: stale breadcrumb after kill | JSON shows `currently_booting_path` set post-crash |
| 3 | Recovery: next launch uses bundled BASE | UI shows BASE; PATCH in bad set |
| 4 | PATCH never auto-retried after crash | Second manual attempt still skips PATCH unless cleared for test |
| 5 | Breadcrumb written **before** snapshot load | Log ordering proves this |

**Fail** if: recovery boot loops, always uses PATCH despite crash, or marks bad without stale breadcrumb.

---

## Report back

```
Spike: #2 Boot canary + crash rollback
Date: 2026-08-19
Executor: rohith
Builds on Spike #1 fork (Y/N): N — this is the host-side decision slice only.
  Engine FFI and real crash injection are explicitly out of scope for this run
  (see the module doc comment at src/lib.rs).

### What was attempted
- Canary file path: pointers.json inside the state root, written atomically
  (tmp sibling + rename); per-patch state under patches/{N}/
- launch_start placement (file:line): src/decide.rs — modelled as a pure
  decision function, not yet called from an engine call site
- launch_success placement (file:line): src/decide.rs — same
- Crash injection method: simulated in tests by committing a snapshot with an
  armed breadcrumb and then reloading, rather than by killing a real process

### What actually happened
- Happy path (PATCH boot + clear): PASS —
  `launch_success_promotes_and_clears`
- Crash launch (breadcrumb on disk?): PASS — the armed breadcrumb survives
  commit and reload (`crash_recovery_decision_survives_commit_and_reload`)
- Recovery launch (which .so booted?): PASS — a stale breadcrumb tombstones that
  patch permanently and the next boot target falls back toward base
  (`next_boot_repairs_a_pointer_at_a_tombstoned_patch`,
   `repeated_crashes_converge_on_base_without_looping`)
- False rollback test (EngineGroup / double init): PASS at the logic level —
  `launch_start_twice_for_the_same_patch_is_idempotent` and
  `launch_start_refuses_a_second_patch_while_one_is_booting` cover the shape of
  the FlutterEngineGroup bug documented in updater/docs/boot_state_machine.md.
  This is NOT yet proven against two real processes.

### Evidence
- cargo test: 41 passed, 0 failed
- Notable coverage: tombstones are permanent and never retried; a corrupt
  pointers.json is surfaced as an error rather than silently defaulting
  (`corrupt_pointers_json_is_an_error_not_a_clean_default`); atomic writes leave
  no tmp sibling behind on success and preserve prior bytes until rename.

### Verdict
[ ] PASS
[ ] FAIL
[x] PARTIAL — the decision core and the on-disk store are proven by unit tests.
    The success criteria that require a real device, a real engine build, and a
    real process crash are not yet exercised, because they depend on Spike #1
    landing an engine build on hardware.

### Blockers / surprises
- Depends on Spike #1 for the engine call sites; Spike #1 has not yet been run
  on a device, so the FFI half of this spike cannot be closed.
- No cross-process file locking is modelled here, which is the same gap called
  out for Shorebird's own updater in REPO_MAP.md. Two Android processes sharing
  a state directory can still race. Worth deciding deliberately rather than
  inheriting the gap by accident.

### Recommended next step
1. Land Spike #1 on a physical Android device.
2. Call the decide.rs entry points from the engine hook, arm the breadcrumb
   immediately before the patched snapshot is loaded, and clear it from the
   Shell constructor.
3. When the install path is wired up, re-hash the inflated snapshot and compare
   against the manifest's hash_result before marking a patch Installed. Spike #4
   showed that applying a patch to a wrong base of the same length succeeds with
   silently corrupt output, so the apply step's success tells you nothing about
   correctness. See ../04-bidiff-pipeline/tests/failure_modes.rs.
4. Re-run this section with a real forced crash (for example a Dart-side abort
   during the first frame) and record which .so the recovery boot actually used.
```
