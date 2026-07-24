#!/usr/bin/env bash
# Builds four real Flutter release APKs used as test-harness inputs:
#   base   - baseline app
#   twin   - identical source, clean rebuild        -> expect PASS vs base
#   dep    - base + pure-Dart dependency (crypto)   -> expect FAIL pubspec_lock
#   plugin - base + url_launcher (native plugin)    -> expect FAIL plugin_registrant
#
# Each output dir gets the apk plus sidecar build_meta.json / pubspec.lock, which
# is the "build-time metadata" contract the checker relies on for Dart SDK version.
set -euo pipefail

SPIKE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPS_DIR="$SPIKE_DIR/artifacts/testapps"
OUT_DIR="$SPIKE_DIR/artifacts/testcases/real"

mkdir -p "$APPS_DIR" "$OUT_DIR"

write_meta() {
  local dest="$1"
  flutter --version --machine >"$dest.raw.json"
  python3 - "$dest.raw.json" "$dest" <<'PY'
import json, sys
raw = json.load(open(sys.argv[1]))
json.dump({
    "flutter_version": raw.get("frameworkVersion"),
    "dart_version": raw.get("dartSdkVersion", "").split(" ")[0],
    "engine_revision": raw.get("engineRevision"),
}, open(sys.argv[2], "w"), indent=2)
PY
  rm -f "$dest.raw.json"
}

collect() {
  local app="$1" name="$2"
  local dest="$OUT_DIR/$name"
  mkdir -p "$dest"
  cp "$APPS_DIR/$app/build/app/outputs/flutter-apk/app-release.apk" "$dest/app-release.apk"
  cp "$APPS_DIR/$app/pubspec.lock" "$dest/pubspec.lock"
  write_meta "$dest/build_meta.json"
  echo "collected $name -> $dest"
}

cd "$APPS_DIR"

if [ ! -d fp_base ]; then
  flutter create --platforms=android --project-name fp_base fp_base
fi

echo "=== build 1/4: base ==="
(cd fp_base && flutter build apk --release)
collect fp_base base

echo "=== build 2/4: twin (clean rebuild of identical source) ==="
(cd fp_base && flutter clean >/dev/null && flutter build apk --release)
collect fp_base twin

echo "=== build 3/4: dependency bump (crypto) ==="
rm -rf fp_dep
cp -R fp_base fp_dep
(cd fp_dep && rm -rf build .dart_tool && flutter pub add crypto && flutter build apk --release)
collect fp_dep dep

echo "=== build 4/4: plugin add (url_launcher) ==="
rm -rf fp_plugin
cp -R fp_base fp_plugin
(cd fp_plugin && rm -rf build .dart_tool && flutter pub add url_launcher && flutter build apk --release)
collect fp_plugin plugin

echo "ALL_REAL_BUILDS_DONE"
ls -la "$OUT_DIR"/*
