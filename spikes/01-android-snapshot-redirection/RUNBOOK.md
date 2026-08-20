# Spike #1: Android Snapshot Redirection

**Status:** In progress — engine patch, test app, and base/patch `libapp.so` artifacts built. Device run and report-back still pending.  
**Prerequisite:** None  
**Blocks:** Spike #2, Spike #3  
**Estimated effort:** 2–4 days (engine build + minimal test app)

---

## Objective

Prove that the Flutter engine can boot a Release Android app from an **alternate `libapp.so` on disk** by rewriting `Settings::application_library_path` before `DartSnapshot::VMSnapshotFromSettings` resolves snapshot symbols — without changing Dart snapshot loading logic beyond that path redirect.

This mirrors Shorebird's Android mechanism ([REPO_MAP.md §3](../../REPO_MAP.md)): ~60 lines of engine integration, not a full updater.

---

## Grounding (reference repo)

### Where snapshot resolution reads the path

In upstream-style Android Release builds, `DartSnapshot::VMSnapshotFromSettings` calls `ResolveVMData` / `ResolveVMInstructions`, which pass `settings.application_library_path` into `SearchMapping`:

```240:246:engine/runtime/dart_snapshot.cc
fml::RefPtr<const DartSnapshot> DartSnapshot::VMSnapshotFromSettings(
    const Settings& settings) {
  TRACE_EVENT0("flutter", "DartSnapshot::VMSnapshotFromSettings");
  auto snapshot =
      fml::MakeRefCounted<DartSnapshot>(ResolveVMData(settings),         //
                                        ResolveVMInstructions(settings)  //
```

```191:197:engine/runtime/dart_snapshot.cc
  return SearchMapping(
      settings.vm_snapshot_instr,           // embedder_mapping_callback
      settings.vm_snapshot_instr_path,      // file_path
      settings.application_library_path,    // native_library_path
      DartSnapshot::kVMInstructionsSymbol,  // native_library_symbol_name
      true                                  // is_executable
  );
```

`SearchMapping` ultimately `dlopen()`s the first path in `application_library_path` and resolves `kDartVmSnapshotData`, `kDartVmSnapshotInstructions`, `kDartIsolateSnapshotData`, `kDartIsolateSnapshotInstructions`.

### Shorebird's actual redirect (non-interpreter / Android)

In the cloned Shorebird engine fork, `ConfigureShorebird` runs **before** snapshot resolution and replaces the path list:

```230:245:engine/shell/common/shorebird/shorebird.cc
  char* c_active_path = shorebird_next_boot_patch_path();
  if (c_active_path != NULL) {
    std::string active_path = c_active_path;
    shorebird_free_string(c_active_path);
    FML_LOG(INFO) << "Shorebird updater: active path: " << active_path;

#if SHOREBIRD_USE_INTERPRETER
    // On iOS we add the patch to the front of the list ...
    settings.application_library_path.insert(
        settings.application_library_path.begin(), active_path);
#else
    settings.application_library_path.clear();
    settings.application_library_path.emplace_back(active_path);
#endif
```

For this spike, implement the `#else` branch only (Android/desktop path): **clear and replace** with the alternate `.so` path.

### Where to hook on Android

Shorebird hooks via platform init before the engine creates the VM. For a minimal spike, hook in the same lifecycle window:

1. Android JNI `FlutterJNI` / `nativeInit` path where `Settings` is assembled, **or**
2. Immediately before the first `DartSnapshot::VMSnapshotFromSettings(settings)` call in the embedder startup path.

Study `engine/shell/platform/android/` for where `settings.application_library_path` is populated (typically from the APK's extracted `libapp.so` path).

---

## Exact steps

### 0. Setup workspace

```bash
cd spikes/01-android-snapshot-redirection
mkdir -p artifacts flutter-fork test_app
```

Pin Flutter to a stable tag matching your toolchain (recommend **3.27.x** to align with the cloned Shorebird engine baseline `82bd5b7209` / Flutter 3.27.4):

```bash
git clone --depth 1 --branch 3.27.4 https://github.com/flutter/flutter.git flutter-fork
cd flutter-fork
# Engine source via gclient — follow flutter.dev engine contribution docs
```

Alternatively, fork `flutter/engine` at the same tag and apply a minimal patch without pulling the full Shorebird squash commit.

### 1. Add the redirect hook (minimal ~60 lines)

Create something like `runtime/ota_snapshot_redirect.h` + `.cc` (names arbitrary):

```cpp
// Pseudolocation: call from Android embedder after Settings is built, before VM init.
void MaybeRedirectApplicationLibraryPath(flutter::Settings& settings) {
  const char* override_env = getenv("OTA_SNAPSHOT_PATH");
  if (override_env == nullptr || override_env[0] == '\0') {
    return;
  }
  FML_LOG(INFO) << "OTA spike: redirecting application_library_path to " << override_env;
  settings.application_library_path.clear();
  settings.application_library_path.emplace_back(override_env);
}
```

**Call site:** In the Android platform code path that leads to `DartVM` / snapshot creation — same window as `ConfigureShorebird` in Shorebird.

**Do not** pull in the full Shorebird updater crate for this spike. Path selection can be:

- Environment variable `OTA_SNAPSHOT_PATH` (simplest for adb testing), or
- A hard-coded path under `getFilesDir()` for the spike app.

Gate with `#if FLUTTER_RELEASE` if you want to match Shorebird's release-only behavior.

### 2. Build a minimal Flutter test app

```bash
cd ../test_app
flutter create --org com.ota.spike snapshot_redirect_test
```

App requirements:

- **Release-only** for the test (`flutter build apk --release`). Debug builds use JIT and will not exercise AOT snapshot loading the same way.
- Visible UI marker: e.g. a `Text` widget showing a `const String kBuildId = 'BASE'` vs `'PATCH'` compiled into each build.
- Log tag: print `kBuildId` in `main()` via `debugPrint` (visible in logcat even in release if you use `print` or Android log).

Build **two** release APKs from the same source with different `kBuildId`:

```dart
// lib/build_marker.dart — change between builds
const String kBuildId = 'BASE';  // then rebuild with 'PATCH'
```

Extract both `libapp.so` files:

```bash
# From each APK (paths vary by ABI)
unzip -j build/app/outputs/flutter-apk/app-release.apk lib/arm64-v8a/libapp.so -d artifacts/
mv artifacts/libapp.so artifacts/libapp_base.so
# repeat for PATCH build → artifacts/libapp_patch.so
```

### 3. Ship both snapshots; prove redirect boots the chosen one

**Test matrix:**

| Run | APK bundled libapp | `OTA_SNAPSHOT_PATH` (or hook target) | Expected UI / log |
|-----|-------------------|--------------------------------------|-------------------|
| A | BASE | *(unset — bundled path)* | `BASE` |
| B | BASE | path to `libapp_patch.so` on device | `PATCH` |
| C | PATCH | path to `libapp_base.so` on device | `BASE` |

Push alternate `.so` to device:

```bash
adb push artifacts/libapp_patch.so /data/local/tmp/libapp_patch.so
adb shell run-as com.ota.spike.snapshot_redirect_test \
  cp /data/local/tmp/libapp_patch.so files/libapp_patch.so
```

Launch with env (if using getenv hook — may require wrapping in native code or setting via `adb shell setprop` + reading in hook):

```bash
adb shell am start -n com.ota.spike.snapshot_redirect_test/.MainActivity \
  --es ota_snapshot_path "/data/data/com.ota.spike.snapshot_redirect_test/files/libapp_patch.so"
```

Adapt to however you pass the path (Intent extra read in Java/Kotlin before engine init is fine).

### 4. Capture evidence

Save to `artifacts/`:

- `logcat_run_B.txt` — must show redirect log line + `kBuildId=PATCH`
- Path of the `.so` that was `dlopen`'d (add a log in `SearchMapping` or your hook)
- Screenshot or `adb shell dumpsys` output showing the UI text

---

## Code sketch (Android Intent → Settings redirect)

Kotlin side (before `FlutterLoader` / engine start):

```kotlin
// MainActivity.kt — illustrative
class MainActivity : FlutterActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        intent.getStringExtra("ota_snapshot_path")?.let { path ->
            System.setProperty("OTA_SNAPSHOT_PATH", path)
        }
        return super.provideFlutterEngine(context)
    }
}
```

C++ hook reading the property in `MaybeRedirectApplicationLibraryPath` instead of `getenv`.

---

## Environment / tooling

| Requirement | Notes |
|-------------|-------|
| Flutter SDK (stable 3.27.x recommended) | Match engine tag |
| Android SDK + NDK | Engine build |
| Physical device or emulator API 24+ | arm64-v8a |
| `adb` | Log capture, file push |
| Disk space ~30 GB | Engine compile |
| Time | First engine build often 1–2 hours |

**Not required for this spike:** Rust updater, bidiff, network, iOS toolchain.

---

## Success criteria

| # | Criterion | Pass |
|---|-----------|------|
| 1 | Release app boots with bundled `libapp.so` (run A) | Process lives, UI shows `BASE` |
| 2 | Same APK boots from external `libapp_patch.so` (run B) | UI shows `PATCH`, log proves redirect path |
| 3 | Same APK boots from external `libapp_base.so` while APK contains PATCH (run C) | UI shows `BASE` — proves redirect overrides bundle |
| 4 | No engine changes to symbol names or snapshot format | Only `application_library_path` mutation |

**Fail** if: engine crashes at snapshot load, always uses bundled `.so` despite redirect, or redirect works only in debug/profile.

---

## Failure modes to document

- Wrong ABI (`arm64-v8a` vs `armeabi-v7a`)
- `.so` built with different engine/Dart version than embedded `libflutter.so`
- Redirect applied **after** `VMSnapshotFromSettings` already ran (too late)
- File permissions — app cannot read pushed `.so`
- **`isDebuggable` on the release build type — found the hard way, see below**

---

## Finding: `isDebuggable = true` silently removes the AOT snapshot

**Discovered 2026-08-20 while building variants for spike #4. Not yet reflected in a device
run, because no device run has happened.**

`android/app/build.gradle.kts` carried `isDebuggable = true` on the `release` build type, so
the harness could use `adb shell run-as` to stage an alternate snapshot into internal storage.
The comment next to it asserted this was safe — that it set only the Android manifest flag and
left the Flutter build mode alone.

That is false on Flutter 3.35.4. Building the same source twice, with and without the line:

| `isDebuggable` | APK contents under `lib/arm64-v8a/` |
|---|---|
| `true` | `libflutter.so` only — **no `libapp.so`** |
| absent | `libapp.so` and `libflutter.so` |

With the flag on there is no AOT snapshot in the APK at all, which is the exact artifact this
spike exists to redirect. A device run under that configuration would have been measuring
nothing, and the failure is silent: the APK builds, installs, and launches.

The tracked `libapp_base.so` and `libapp_patch.so` in `artifacts/` predate the flag and are
genuine AOT snapshots, so spike #4's measurements against them stand.

**What changed in response:**

- The line is commented out, with the real behaviour recorded next to it.
- `tool/build_apks.sh` now checks the APK for `lib/<abi>/libapp.so` and fails loudly with the
  archive listing if it is missing, so this cannot silently invalidate a run again.

**Still open — decide before the device run.** `adb shell run-as` needs a debuggable app, and
debuggable costs the AOT snapshot, so the original staging plan cannot work as written. Some
options, none yet tested:

1. Stage the alternate snapshot to a world-readable path (`/data/local/tmp`) via `adb push`
   and have the engine hook read it from there. Simplest, but does not exercise the real
   internal-storage path a shipping updater would use.
2. Have the app itself copy the snapshot into its own storage on first launch, from a location
   `adb push` can write. Keeps the app non-debuggable and exercises the real path.
3. Use a rooted device or an emulator image with `adb root`, where `adb push` can write
   directly into app-internal storage.

Option 2 is closest to production behaviour and is the recommended default.

---

## Report back

Copy this section, fill it in, and send to the project owner.

```
Spike: #1 Android snapshot redirection
Date:
Executor:

### What was attempted
- Flutter/engine tag forked:
- Hook location (file:line):
- Test app package name:
- How alternate .so path was supplied:

### What actually happened
- Run A (bundled): 
- Run B (redirect to PATCH): 
- Run C (redirect to BASE): 
- Engine build time:
- Relevant log lines (paste):

### Evidence
- artifacts/ paths:
- dlopen path confirmed (Y/N):

### Verdict
[ ] PASS — all success criteria met
[ ] FAIL — (describe)

### Blockers / surprises
-

### Recommended next step
-
```
