#!/usr/bin/env bash
# Builds the baseline app again with a *different, already-installed* Flutter
# SDK, producing the "Dart SDK bump" test case with real artifacts.
#
# Usage: tool/build_sdk_bump_apk.sh <path-to-other-flutter-bin/flutter>
set -euo pipefail

ALT_FLUTTER="${1:?usage: build_sdk_bump_apk.sh <path to flutter binary>}"
SPIKE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPS_DIR="$SPIKE_DIR/artifacts/testapps"
OUT_DIR="$SPIKE_DIR/artifacts/testcases/real/sdk"

mkdir -p "$OUT_DIR"
cd "$APPS_DIR"

rm -rf fp_sdk
cp -R fp_base fp_sdk
cd fp_sdk
rm -rf build .dart_tool

"$ALT_FLUTTER" --version
"$ALT_FLUTTER" build apk --release

cp build/app/outputs/flutter-apk/app-release.apk "$OUT_DIR/app-release.apk"
cp pubspec.lock "$OUT_DIR/pubspec.lock"
"$ALT_FLUTTER" --version --machine >"$OUT_DIR/raw.json"
python3 - "$OUT_DIR/raw.json" "$OUT_DIR/build_meta.json" <<'PY'
import json, sys
raw = json.load(open(sys.argv[1]))
json.dump({
    "flutter_version": raw.get("frameworkVersion"),
    "dart_version": raw.get("dartSdkVersion", "").split(" ")[0],
    "engine_revision": raw.get("engineRevision"),
}, open(sys.argv[2], "w"), indent=2)
PY
rm -f "$OUT_DIR/raw.json"

echo "SDK_BUMP_BUILD_DONE"
cat "$OUT_DIR/build_meta.json"
