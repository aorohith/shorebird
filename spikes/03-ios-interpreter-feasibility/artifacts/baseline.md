# Spike #3 — Day 1 baseline

**Date:** 2026-07-25  
**Executor:** Cursor agent (session start)  
**Host:** Rohith’s MacBook Pro (arm64, macOS 26.5.2 / Darwin 25.5.0)

---

## Toolchain

| Item | Value |
|------|--------|
| Xcode | 26.4.1 (Build 17E202) |
| Flutter | 3.35.4 stable (`d693b4b9db`) @ `/Users/rohith/fvm/versions/3.35.4` |
| Engine revision | `c298091351` |
| Dart | 3.9.2 (`a29e08c72e2ce21813c1edf50cbcdfcac7a7acdd`) |
| CocoaPods | 1.16.2 |
| ninja / depot_tools | **Not installed** |
| Free disk (`/System/Volumes/Data`) | **~23 GiB** (88–89% full) — tight for full Dart SDK build |

---

## Devices

| Kind | Status |
|------|--------|
| Physical iPhone/iPad | **NONE connected** (`xcrun xctrace list devices`, `devicectl`, USB profiler) |
| Simulators | Available: iPhone 17 / 17 Pro / 17e / Air, several iPads (iOS 26.4.1) |
| Simulator for W^X proof | **Insufficient** — success criteria require physical device |

---

## Apple signing

| Item | Status |
|------|--------|
| Codesign identity | Present: `Apple Development: Rohith A O (K9TZQNF27C)` |
| Team | `2L58PD84S5` (Business Standard Limited) — from cert OU + profiles |
| Provisioning profiles | Present under `~/Library/Developer/Xcode/UserData/Provisioning Profiles/` (many) |
| Device deploy today | **Blocked** — no physical device attached |

Signing capability looks usable once a device is plugged in and trusted; not validated end-to-end in this session.

---

## Stock Flutter iOS release baseline

Command:

```bash
cd harness/ios_baseline_app
flutter build ios --release --no-codesign
```

Result: **SUCCESS** (~50s Xcode build)

| Artifact | Notes |
|----------|--------|
| `build/ios/iphoneos/Runner.app` | 13.4 MB |
| `…/App.framework/App` | Mach-O arm64 dylib, **3.3 MB** — AOT snapshot payload |
| `…/Flutter.framework/Flutter` | Mach-O arm64 dylib, **8.6 MB** |

Confirmations from stock release (expected; not surprising):

- Release is **AOT** (`App.framework/App` is precompiled native code, not a JIT snapshot).
- Stock Flutter iOS release has **no** general Dart interpreter / `dart:mirrors` / eval path for app code.
- **W^X on device was NOT measured** — no physical device. Simulator cannot satisfy kill/success criteria.

---

## Host-only compile smoke (not device proof)

| Step | Result |
|------|--------|
| `dart2bytecode` → `artifacts/interp_lib.bytecode` | OK (407 bytes) |
| `dart compile kernel` → `artifacts/aot_main.dill` | OK (~8.1 MB) |
| `dart --interpreter tiny.dart` on stock SDK | **FAIL**: `Cannot generate bytecode as dynamic modules are disabled.` |

Stock Dart 3.9.2 ship **includes** `dart2bytecode` + bytecode load APIs in headers, but the **prebuilt VM has dynamic modules disabled**, so interpreter execution of that bytecode is not available without a custom SDK build.

---

## Blockers for success criteria

1. **Physical iOS device** — hard block for criteria 1–4.
2. **Custom Dart SDK** with `DART_DYNAMIC_MODULES` (+ AOT/precompiled runtime for hybrid) — not started (disk + no depot_tools/ninja).
3. **Disk** — ~23 GiB free is risky for `gclient sync` + `out/` (often 20–40+ GiB). Free space before checkout.
4. Spike #1/#2 still pending — accepted per explicit user request; risk is sequencing/context, not a hard env block for Track A prep.
