# Spike #3: iOS Interpreter Feasibility

**Status:** In progress — prep / **blocked on physical device** (also: disk ~23 GiB free, no depot_tools/ninja; custom SDK build not started)  
**Prerequisite:** Spike #2 report-back *(explicitly waived for this session start — risk accepted)*  
**Blocks:** Phase 0 exit / any iOS timeline commitment  
**Estimated effort:** 1–2 weeks time-boxed R&D  
**Risk level:** Highest — Shorebird's solution is closed-source  
**Track chosen:** **A** (Dart embedder harness) — see `notes/track-choice.md`

---

## Objective

Attempt the **minimal unknown**: on a **physical iOS device**, load a Dart function from an interpreter/bytecode representation, call it from AOT-compiled code, call back from interpreted code into AOT code, and survive a GC cycle between those calls.

If this spike **fails or stalls past the time-box**, do **not** commit to an iOS OTA timeline. Replan with Android-only delivery until a viable iOS path exists.

---

## Grounding (reference repo)

### What Shorebird does (not copyable from these repos)

Per [REPO_MAP.md §3](../../REPO_MAP.md):

- **iOS is not the ~60-line Android story.** The engine's iOS path detects `.vmcode`, memory-maps read-only, and delegates to a **forked Dart SDK** (`Shorebird_ReadLinkHeader`, `Dart_LoadELF` read-only mode).
- The **linker** (`aot-tools.dill`) that decides AOT vs interpreted per function is **closed-source** — not in `engine/`, `updater/`, or `shorebird/` clones.
- The Dart SDK fork (`shorebirdtech/dart-sdk`) is DEPS-pinned and absent from this workspace.

Engine-side iOS branch (for context only — you cannot rely on these symbols without the SDK fork):

```60:89:engine/runtime/dart_snapshot.cc
#if SHOREBIRD_USE_INTERPRETER
  auto patch_path = native_library_path.front();
  bool is_patch = patch_path.find(".vmcode") != std::string::npos;
  if (is_patch) {
    // ...
    leaked_elf = Dart_LoadELF(patch_path.c_str(), elf_file_offset, &error,
                              &ignored_vm_data, &ignored_vm_instrs,
                              &isolate_data, &isolate_instrs,
                              /* load as read-only, not rx */ false);
```

**This spike is independent R&D** — you are **not** reproducing Shorebird's linker. You are testing whether mixed execution is feasible at all on Apple's W^X constraints.

### Public starting points (no Shorebird IP)

| Approach | Notes |
|----------|-------|
| Dart VM embedding + `dart:ffi` | Call native from Dart; limited for AOT↔interp |
| Flutter `dart:ui` isolate model | Full app already AOT on iOS release |
| Experimental: kernel/bytecode in custom embedder | Requires Dart SDK build, not stock Flutter release |
| `dart run` / JIT on iOS | **Not available** — iOS forbids JIT in App Store apps |

Realistic spike scope: **custom Dart SDK / embedder experiment** outside a stock Flutter iOS release build, OR a reduced native harness linking `libdart` with both AOT snapshot and interpreter enabled — if your SDK checkout supports it.

---

## Hypothesis under test

```
H0: Mixed AOT + interpreted Dart calls with GC between them are feasible on device iOS.
H1: They are not feasible without multi-month Dart VM surgery (reject iOS timeline).
```

---

## Exact steps

### 0. Setup

```bash
cd spikes/03-ios-interpreter-feasibility
mkdir -p artifacts dart-sdk-fork harness
```

**Hard requirements:**

- Physical iPhone/iPad (not Simulator alone — memory protection differs)
- Apple Developer signing
- Xcode 15+
- Ability to build Dart SDK from source (`tools/build.py` or `ninja` flow)

**Time-box:** 10 working days. Day 10 → write report even if incomplete.

### 1. Document baseline (Day 1)

Build a **stock** Flutter iOS release app; confirm:

- No interpreter in release (`dart:mirrors`, `eval` unavailable)
- AOT snapshot in `App.framework/App`
- W^X: no writable+executable pages for JIT

Record device model, iOS version, Flutter/Dart version in `artifacts/baseline.md`.

### 2. Choose experiment track (Day 1 — pick ONE)

#### Track A — Dart embedder harness (recommended for isolation)

Minimal C++ executable on device:

1. Fork/checkout Dart SDK at version matching your Flutter pin.
2. Build embedder with **both** AOT runtime and interpreter/bytecode support if compile flags allow (`DART_PRECOMPILED_RUNTIME` + experimental bytecode flags — consult Dart SDK docs for your revision; flag names change).
3. Load a **tiny AOT snapshot** (release-compiled `main.dart` with one function `int aotFn()`).
4. Load **bytecode** for a second compilation unit with `int interpFn()`.
5. Call sequence:
   - AOT `main` → calls into interpreted `interpFn`
   - `interpFn` → calls back into AOT `aotFn`
   - Allocate garbage (`List.generate(10000, (_) => Object())`) → trigger GC
   - Return to AOT, exit 0

#### Track B — Flutter engine injection (higher complexity)

Patch Flutter engine iOS embedder to load an experimental `.vmcode`-like blob. **Only pursue if Track A proves mixed calls work in isolation.**

### 3. Minimal Dart test program

**AOT unit (`aot_main.dart`):**

```dart
import 'dart:ffi';
import 'interop.dart'; // bindings to call interpreted entry

void main() {
  print('aot: start');
  final result = callInterpretedAdd(2, 3); // must cross mode boundary
  print('aot: interp returned $result');
  final back = aotMultiply(result, 4);
  print('aot: final $back');
  triggerGc();
}

int aotMultiply(int a, int b) => a * b;

void triggerGc() {
  List.generate(50000, (_) => List.filled(100, 42));
}
```

**Interpreted unit (`interp_lib.dart`):**

```dart
int interpretedAdd(int a, int b) {
  return aotCallback(a + b); // calls back into AOT
}

int aotCallback(int x); // linked at load time
```

Exact linking mechanism depends on Track A findings — document what you actually used.

### 4. Device run + instrumentation

- Deploy via Xcode to **physical device**
- Instruments: check for crash signature (`EXC_BAD_ACCESS`, `SIGKILL` from W^X)
- Log each boundary crossing with timestamps
- Confirm GC ran (add log in `Dart_ExecuteGarbageCollection` hook or post-GC weak ref test)

### 5. Kill criteria (stop early)

| Signal | Action |
|--------|--------|
| Cannot build interpreter + AOT in same process after 3 days | **STOP** — report FAIL |
| Any W^X / code signing rejection on device | **STOP** — report FAIL with Apple error |
| Boundary call crashes consistently | 2 more days max debugging, then **STOP** |
| GC crash only | 2 days max — if unresolved, **STOP** |
| Day 10 reached without pass | **STOP** — report INCONCLUSIVE/FAIL |

**Do not** start iOS linker design, `aot-tools` equivalent, or App Store integration during this spike.

---

## Code sketch (embedder pseudo-API)

```cpp
// harness/main.mm — illustrative, API names vary by SDK version
Dart_Isolate CreateAotIsolate(const uint8_t* snapshot_data, ...);
Dart_IsolateGroup LoadBytecodeModule(Dart_IsolateGroup group, const uint8_t* kernel_bytes, ...);

// Call interpreted function from AOT isolate
Dart_Handle entry = Dart_GetField(interop_lib, Dart_NewString("interpretedAdd"));
Dart_Handle result = Dart_Invoke(entry, 2, args);  // does this cross mode?

// Force GC
Dart_ExecuteGarbageCollection(isolate);
```

Consult actual Dart embedding API for your SDK revision — names and supported combinations differ.

---

## Environment / tooling

| Requirement | Required? |
|-------------|-----------|
| Physical iOS device | **Yes** — Simulator insufficient for W^X proof |
| Apple Developer account | **Yes** |
| Dart SDK source build | **Yes** |
| Stock Flutter app | Baseline only |
| Shorebird engine fork | No |
| Closed `aot-tools.dill` | No — out of scope |

---

## Success criteria

| # | Criterion | Pass |
|---|-----------|------|
| 1 | Interpreted function invoked from AOT on **device** | Log shows correct return value |
| 2 | Interpreted code calls back into AOT function | Log shows AOT multiply/callback result |
| 3 | GC runs between cross-mode calls | No crash; heap log or weak ref cleared |
| 4 | Process exits cleanly | Exit code 0, no crash log |
| 5 | Documented SDK flags / APIs used | Reproducible notes in artifacts |

**Partial pass** (A→B works, GC crashes): report as **FAIL** for timeline purposes unless GC fix is trivial (<1 day).

---

## Outcomes and decisions

| Verdict | Owner action |
|---------|--------------|
| **PASS** | Proceed to plan iOS linker/SDK fork work (separate multi-month project) |
| **FAIL** | Android-only OTA; defer iOS indefinitely |
| **INCONCLUSIVE** | Replan: narrower sub-spike or external specialist review |

---

## Report back

```
Spike: #3 iOS interpreter feasibility
Date: 2026-07-25
Executor: Cursor agent (prep session)
Time-box end date: TBD (Day 10 clock not started for SDK rebuild — prep only)
Track chosen (A/B): A (Dart embedder harness)

### What was attempted
- Device model / iOS version: NONE connected (simulators iOS 26.4.1 available — insufficient for W^X)
- Dart SDK revision: stock 3.9.2 / a29e08c72e2ce21813c1edf50cbcdfcac7a7acdd (Flutter 3.35.4)
- Build flags: stock Flutter iOS --release --no-codesign; host dart2bytecode (dyn modules OFF in stock VM)
- Boundary call mechanism: NOT exercised — harness/main.mm is sketch only

### What actually happened
- AOT → interpreted call: NOT ATTEMPTED (blocked: no custom SDK with DART_DYNAMIC_MODULES; no device)
- Interpreted → AOT callback: NOT ATTEMPTED
- GC between calls: NOT ATTEMPTED
- Crashes / Apple errors (paste): n/a
- Baseline: stock Flutter iOS release build SUCCEEDED; App.framework/App is Mach-O arm64 AOT dylib (3.3MB)
- Host smoke: dart2bytecode → artifacts/interp_lib.bytecode OK; dart --interpreter FAIL ("dynamic modules are disabled")
- Signing: Apple Development identity present (team 2L58PD84S5); deploy untested without device

### Evidence
- artifacts/ paths:
  - artifacts/baseline.md
  - artifacts/research-notes.md
  - artifacts/interp_lib.bytecode
  - artifacts/aot_main.dill
  - harness/ios_baseline_app/build/ios/iphoneos/Runner.app (release, unsigned)
  - harness/main.mm, harness/dart/*.dart
  - notes/track-choice.md, notes/next-commands.md
- Xcode crash logs: none
- Relevant stdout: see baseline.md / research-notes.md

### Verdict
[ ] PASS — all success criteria
[ ] FAIL — iOS timeline not viable
[ ] INCONCLUSIVE — time-box hit
[x] STARTED-PREP / BLOCKED — success criteria not runnable yet (no physical device; SDK rebuild deferred)

Kill criteria: still in force — do not skip. Day-3 "cannot build AOT+interp same process" clock starts when SDK build is attempted, not during this prep session.

### Blockers / surprises
- No physical iPhone/iPad connected → BLOCKS criteria 1–4
- ~23 GiB free disk → unsafe for full Dart SDK gclient+out without freeing space first
- ninja / depot_tools missing
- Stock Dart ships dart2bytecode + Dart_Load*FromBytecode APIs but prebuilt VM has DART_DYNAMIC_MODULES disabled
- Started despite Spike #1/#2 incomplete (user-explicit) — sequencing risk only

### Recommended next step
1. Plug in physical iOS device; confirm in `xcrun xctrace list devices`
2. Free ≥40 GiB disk; install depot_tools + ninja
3. Follow notes/next-commands.md — checkout Dart @ 3.9.2 pin into dart-sdk-fork/, build with DART_DYNAMIC_MODULES, then link harness/main.mm and device-deploy
```
