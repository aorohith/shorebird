# Spike #3 — Research notes (Dart 3.9.2 / Flutter 3.35.4)

**Date:** 2026-07-25  
**Installed Dart:** 3.9.2 revision `a29e08c72e2ce21813c1edf50cbcdfcac7a7acdd`  
**Headers:** `/Users/rohith/fvm/versions/3.35.4/bin/cache/dart-sdk/include/dart_api.h`

---

## Grounding (REPO_MAP §3)

iOS OTA hard problem is **not** the Flutter engine fork alone. Shorebird’s path:

- Engine detects `.vmcode`, maps **read-only**, calls into a **forked Dart SDK** (`Shorebird_ReadLinkHeader`, `Dart_LoadELF` RO mode).
- Function-level AOT vs interp split is **closed** (`aot-tools.dill`) — **out of scope** for this spike.
- This spike tests whether **any** public/custom-embedder mixed AOT+interpreted execution is feasible on Apple W^X — independent R&D, not Shorebird IP.

---

## Public embedding APIs present in Dart 3.9.2 headers

Exact symbols found in local `dart_api.h`:

| API | Role |
|-----|------|
| `Dart_IsBytecode(buffer, size)` | Detect bytecode binary |
| `Dart_LoadScriptFromBytecode(buffer, size)` | Load root script from bytecode |
| `Dart_LoadLibraryFromBytecode(handle)` | Load library from bytecode typed data |
| `Dart_IsPrecompiledRuntime()` | True if VM built with `DART_PRECOMPILED_RUNTIME` |
| `Dart_CreateIsolateGroup` / `…FromKernel` | AOT vs kernel isolate creation |
| `Dart_CreateAppAOTSnapshotAsElf` / `AsAssembly` | Produce AOT snapshots (host tooling) |
| `Dart_ExecuteGarbageCollection` | Force GC (success criterion #3) |

**Not in stock headers:** `Dart_LoadELF`, `Shorebird_*` — those are fork-specific / engine-adjacent, not stock Dart embedding.

---

## Build-time macros / product flags (research)

| Flag / macro | Kind | Notes |
|--------------|------|--------|
| `DART_PRECOMPILED_RUNTIME` | **Compile-time** | AOT-only VM (Flutter iOS release). No JIT. |
| `DART_DYNAMIC_MODULES` | **Compile-time** | Gates KBC bytecode reader/interpreter paths (`#if defined(DART_DYNAMIC_MODULES)` in `bytecode_reader.cc`). Required for hybrid AOT+bytecode. |
| `--interpreter` | **Runtime** (product/precompile category varies by rev) | Stock `dart --help --verbose` lists `interpreter: false (Use bytecode interpreter)`. On this install: `dart --interpreter` → **`Cannot generate bytecode as dynamic modules are disabled.`** |
| `--enable_interpreter` | Attempted | **Unrecognized** on Dart 3.9.2 stock CLI |
| Older docs mention `enable_interpreter` / `use_bytecode_compiler` | Historical | Flag names **change by revision** — verify against checked-out `runtime/vm/flag_list.h` for the pin you build |

Primary public direction for hybrid mode in current Dart: **dynamic modules + KBC interpreter**, not classic JIT on iOS.

---

## Tooling shipped in stock Dart 3.9.2

| Tool | Path / invocation | Status |
|------|-------------------|--------|
| `dart2bytecode` | `dartaotruntime …/snapshots/dart2bytecode.dart.snapshot` | **Works** — produced `artifacts/interp_lib.bytecode` |
| `gen_snapshot` | `bin/utils/gen_snapshot` | Present; AOT kinds: `app-aot-elf`, `app-aot-assembly`, `app-aot-macho-dylib` |
| `dartaotruntime` | Precompiled runtime | AOT host; **dynamic modules disabled** in this binary |
| Flutter iOS `gen_snapshot_arm64` | `bin/cache/artifacts/engine/ios-release/` | Present for App.framework generation |

`dart2bytecode` usage (verified):

```bash
dartaotruntime $DART_SDK/bin/snapshots/dart2bytecode.dart.snapshot \
  --platform $DART_SDK/lib/_internal/vm_platform_strong.dill \
  -o artifacts/interp_lib.bytecode \
  harness/dart/interp_lib.dart
```

---

## Key public references

- Embedding API (bytecode load): local `dart_api.h` (symbols above)
- Flag list (verify at pin): https://github.com/dart-lang/sdk/blob/3.9.2/runtime/vm/flag_list.h  
  (GitHub raw blob may be empty in some views; prefer googlesource or local checkout)
- Dynamic modules + standalone `--interpreter`: https://dart.googlesource.com/sdk/+/05c2f3b0b1e2239617c00e8951d3d9701fce556e  
  (“When dynamic modules are enabled, standalone VM can now run bytecode… `--interpreter`”)
- AOT + KBC hybrid history: https://github.com/dart-lang/sdk/issues/37755  
- Known AOT+dyn-modules footgun: https://github.com/dart-lang/sdk/issues/63381  
  (`DART_PRECOMPILED_RUNTIME && DART_DYNAMIC_MODULES` extractor/bytecode FATAL cases)
- Building Dart: https://github.com/dart-lang/sdk/wiki/Building  

---

## Implications for Track A

1. Stock Flutter iOS release **cannot** load/run app bytecode — dynamic modules off; release is closed-world AOT.
2. Host can **emit** bytecode today (`dart2bytecode`) — generation ≠ execution on device.
3. Next real work: checkout Dart SDK @ **3.9.2 / `a29e08c7…`**, install **depot_tools + ninja**, free **≥40 GiB**, build a product/runtime with **`DART_DYNAMIC_MODULES`** (and AOT precompiled runtime for hybrid), then link `harness/main.mm`.
4. iOS device still required for W^X / codesign kill criteria — macOS host hybrid would be useful smoke only, **not** a PASS.

---

## Explicit non-claims

- We have **not** demonstrated AOT→interp or interp→AOT calls.
- We have **not** survived GC across mode boundaries.
- We have **not** proven Apple W^X compliance for interpreted code pages (bytecode is data; interpreter is AOT native — still must run under device codesign / memory policy).
