# Spike #5: Build-Fingerprint Checker

**Status:** Executed 2026-08-19 — PASS. 81 tests green, all six criteria met.  
**Prerequisite:** None (parallel with Phase 0)  
**Blocks:** Nothing  
**Estimated effort:** 1–2 days

---

## Objective

Write a standalone script/tool that, given **two Flutter build outputs** of the same app (release baseline vs candidate patch build), extracts and compares:

1. Dart SDK version  
2. `pubspec.lock` hash  
3. Platform-channel method signatures  
4. Plugin registrant hash  

Output: **pass/fail** with a human-readable reason for each failure.

This is the guardrail that prevents shipping a patch incompatible with the installed release ([REPO_MAP.md §2](../../REPO_MAP.md) — Shorebird enforces exact Flutter revision client- and server-side).

---

## Grounding (reference repo)

Shorebird CLI patterns (not a 1:1 copy — this spike is narrower and fingerprint-focused):

| Concern | Shorebird reference |
|---------|---------------------|
| Exact Flutter/engine revision on patch | `patch_command.dart` re-installs release's Flutter revision |
| Native/asset diff gate | [archive_differ.dart](../../shorebird/packages/shorebird_cli/lib/src/archive_analysis/archive_differ.dart) — `containsPotentiallyBreakingNativeDiffs` |
| Android semantic DEX diff | [packages/dex/](../../shorebird/packages/dex/) |
| Engine revision source | `bin/internal/engine.version` in Flutter checkout |

This spike **does not** diff full APKs/AABs — it extracts **fingerprints** only. Full archive diffing is Phase 1+ tooling.

---

## Exact steps

### 0. Setup

```bash
cd spikes/05-build-fingerprint-checker
mkdir -p artifacts
# Dart CLI recommended (matches Shorebird stack)
dart create -t console-full fingerprint_checker
cd fingerprint_checker
```

Deliverable binary: `dart run bin/fingerprint_checker.dart` or compiled exe.

### 1. CLI interface

```
fingerprint_checker compare \
  --baseline <path>   \   # release build dir OR apk/aab
  --candidate <path>  \   # patch build dir OR apk/aab
  [--platform android|ios] \
  [--verbose]
```

Exit codes: `0` = pass, `1` = fail, `2` = usage error.

Output (stdout):

```
PASS — all fingerprints match
```

or

```
FAIL — 2 mismatch(es):
  • dart_sdk_version: baseline=3.5.4 candidate=3.6.0
  • plugin_registrant: baseline=abc123 candidate=def456
```

### 2. Normalize inputs

Accept:

| Input type | Extract to temp dir |
|------------|---------------------|
| `build/app/outputs/flutter-apk/app-release.apk` | unzip |
| `build/app/outputs/bundle/release/app-release.aab` | bundletool / unzip `base/` |
| `build/ios/iphoneos/Runner.app` | direct directory |
| Raw `build/` folder | use as-is |

Helper: `artifacts/extract/` for unpacked contents.

### 3. Fingerprint extractors

#### 3a. Dart SDK version

Sources (try in order):

1. `flutter_assets/version.json` if present (`flutterVersion`, `dartVersion`)
2. Parse from `libapp.so` / snapshot metadata if tooling exists
3. Fallback: read `Engine.version` from build machine's Flutter used for that artifact — **document as build-time metadata requirement**

For spike: require builder to embed `artifacts/build_meta.json` alongside each build:

```json
{
  "flutter_version": "3.27.4",
  "dart_version": "3.6.2",
  "engine_revision": "82bd5b7209..."
}
```

Also attempt auto-extract from APK `META-INF/` or Shorebird-style supplement if available.

#### 3b. `pubspec.lock` hash

- Locate `pubspec.lock` copied into assets or supplied via `--lockfile PATH`
- SHA-256 of **canonicalized** content (strip trailing whitespace, normalize line endings)

```dart
String hashLockfile(File f) {
  final normalized = f.readAsStringSync().replaceAll('\r\n', '\n').trim();
  return sha256.convert(utf8.encode(normalized)).toString();
}
```

If lockfile not in artifact, require `--baseline-lockfile` / `--candidate-lockfile` CLI args.

#### 3c. Platform-channel method signatures

Platform channels are declared in Dart via `MethodChannel('name')` + `invokeMethod` and in native code via registrars.

**Pragmatic spike approach:**

1. Scan **native** registrant for channel names + method handler registration patterns:
   - Android: decompile `classes.dex` / use `packages/dex` patterns — extract `flutter/engine` plugin registration strings
   - iOS: strings in binary / `Runner.app/Frameworks/*.framework`

2. Simpler MVP: hash the **generated plugin registrant** source file from build:

   - `android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java`
   - `ios/Runner/GeneratedPluginRegistrant.m`

   Compare SHA-256 of registrant **as built into the artifact** (from extracted APK/IPA), not source tree.

```dart
// Android: find GeneratedPluginRegistrant in dex or extract from flutter_project
String fingerprintPluginRegistrant(Directory extracted) {
  final registrant = findFile(extracted, 'GeneratedPluginRegistrant.java') ??
      findInDex(extracted, 'GeneratedPluginRegistrant');
  return sha256of(registrant);
}
```

**Platform channels spike scope:** Hash entire registrant + list of `MethodChannel` string literals found in `libapp.so` strings table (strings dump). Mismatch on either → fail with diff count.

#### 3d. Plugin registrant hash

Same as 3c registrant file hash — listed separately in output for clarity. If using one combined hash, report under both labels with same value.

### 4. Compare logic

```dart
class Fingerprint {
  final String dartSdkVersion;
  final String pubspecLockHash;
  final String platformChannelSignature; // sorted JSON or hash
  final String pluginRegistrantHash;
}

CompareResult compare(Fingerprint baseline, Fingerprint candidate) {
  final mismatches = <String>[];
  if (baseline.dartSdkVersion != candidate.dartSdkVersion) { ... }
  // etc.
  return CompareResult(mismatches);
}
```

### 5. Test harness

Create two tiny Flutter apps (or one app, two builds):

| Case | How | Expected |
|------|-----|----------|
| Identical twin builds | Same commit, two builds | PASS |
| Dart SDK bump | Build candidate with different Flutter | FAIL `dart_sdk_version` |
| Dependency bump | Change `pubspec.lock` | FAIL `pubspec_lock` |
| Add plugin | Add `url_launcher` to candidate | FAIL `plugin_registrant` |

Store sample APKs or `build_meta.json` pairs in `artifacts/testcases/`.

---

## Code sketch

```dart
// bin/fingerprint_checker.dart
import 'dart:io';

void main(List<String> args) async {
  final parsed = parseArgs(args);
  final baseline = await extractFingerprints(parsed.baseline, parsed.platform);
  final candidate = await extractFingerprints(parsed.candidate, parsed.platform);
  final result = compare(baseline, candidate);

  if (result.isPass) {
    stdout.writeln('PASS — all fingerprints match');
    exit(0);
  }
  stdout.writeln('FAIL — ${result.mismatches.length} mismatch(es):');
  for (final m in result.mismatches) {
    stdout.writeln('  • $m');
  }
  exit(1);
}
```

Platform-channel signature helper:

```dart
Future<String> platformChannelSignature(Directory root) async {
  final channels = <String>{};
  // strings(1) on libapp.so or arm64-v8a/libapp.so
  final libapp = findLibApp(root);
  final dump = await Process.run('strings', [libapp.path]);
  final re = RegExp(r'flutter/[a-z0-9_./-]+', caseSensitive: false);
  for (final line in dump.stdout.toString().split('\n')) {
    if (line.startsWith('flutter/') || line.contains('MethodChannel')) {
      channels.add(line.trim());
    }
  }
  return sha256of(sorted(channels).join('\n'));
}
```

---

## Environment / tooling

| Requirement | Notes |
|-------------|-------|
| Dart SDK 3+ | CLI implementation |
| Flutter SDK | Build test apps |
| `strings` (binutils) | Optional, for channel scan |
| Android: `unzip`, optional `bundletool` | APK/AAB extract |
| iOS: macOS + built `.app` | Optional second platform |

No engine fork required.

---

## Success criteria

| # | Criterion | Pass |
|---|-----------|------|
| 1 | Twin builds → PASS | Exit 0, no mismatches |
| 2 | SDK version change → FAIL with reason | Named field in output |
| 3 | Lockfile change → FAIL | Named field |
| 4 | Plugin add → FAIL | `plugin_registrant` and/or `platform_channel` |
| 5 | Runs on Android APK inputs | Documented command + output |
| 6 | Unit tests for hash + compare logic | `dart test` green |

---

## Report back

```
Spike: #5 Build-fingerprint checker
Date: 2026-08-19
Executor: rohith

### What was attempted
- Tool path / language: spikes/05-build-fingerprint-checker/fingerprint_checker,
  Dart (CLI entry point at bin/fingerprint_checker.dart)
- Inputs supported: build output directory, and Android .apk
- Fingerprint sources used: Dart SDK / Flutter / engine build metadata,
  pubspec.lock, generated plugin registrant, and declared platform channels

### What actually happened
- Twin build test: PASS — two independent builds of the same source fingerprint
  identically and pass even under --strict, despite differing snapshot bytes
- SDK mismatch test: PASS — fails naming dart_sdk_version, and reports
  Flutter/engine drift separately as advisory warnings
- Lockfile mismatch test: PASS — fails naming pubspec_lock only, with no
  spurious extra mismatches
- Plugin mismatch test: PASS — detected on both input paths: via the registrant
  source file for a directory input, and via the DEX MVP path for an APK input

### Evidence
- dart test summary: 81 tests, all passed
- The same build fingerprints identically whether read as a directory or as an
  APK, which is the property the whole gate depends on
- Undeterminable Dart SDK metadata warns by default and becomes a hard failure
  under --strict, so a missing input cannot silently pass
- Usage errors exit 2 rather than being mistaken for a fingerprint verdict

### Verdict
[x] PASS
[ ] FAIL

All six success criteria are met.

### Blockers / surprises
- The four real prebuilt APKs under artifacts/testcases/real/ are deleted in the
  working tree. The suite still passes because it builds its own fixtures via
  lib/src/testing/fixture_builder.dart, but the real-APK regression inputs
  should either be regenerated or the deletions committed deliberately.
- The plugin check for APK inputs is described in the code as a DEX MVP. It is
  weaker than Shorebird's semantic DEX differ in shorebird/packages/dex/, which
  can distinguish a harmless version-string change from a genuine native break.
  Expect false positives until that gap is closed.

### Recommended next step
1. Decide the fate of artifacts/testcases/real/ — regenerate the APKs with
   tool/build_sdk_bump_apk.sh, or commit the removal.
2. Study shorebird/packages/dex/ and raise the APK-side plugin check from the
   DEX MVP to a semantic comparison, so harmless changes stop failing the gate.
3. Run the checker against the Spike #1 base/patch APK pair, which is the first
   real case where the answer needs to be "these are patch-compatible".
```
