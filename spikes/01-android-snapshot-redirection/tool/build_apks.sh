#!/usr/bin/env bash
#
# Builds the two release APKs that the spike's test matrix needs. They come
# from identical source except for the single string literal in
# lib/build_marker.dart, so the only meaningful difference between
# libapp_base.so and libapp_patch.so is the compiled Dart code.
#
# Outputs into artifacts/:
#   app-base-release.apk    release APK whose bundled libapp.so says BASE
#   app-patch-release.apk   release APK whose bundled libapp.so says PATCH
#   libapp_base.so          arm64-v8a AOT snapshot, marker BASE
#   libapp_patch.so         arm64-v8a AOT snapshot, marker PATCH
#   SHA256SUMS.txt
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$HERE/test_app/snapshot_redirect_test"
ARTIFACTS="$HERE/artifacts"
MARKER_FILE="$APP/lib/build_marker.dart"
FLUTTER="${FLUTTER:-/Users/rohith/.local/bin/flutter}"
ABI="arm64-v8a"

mkdir -p "$ARTIFACTS"

set_marker() {
  cat > "$MARKER_FILE" <<EOF
/// Compile-time build marker. The spike build script rewrites this single
/// literal between the two otherwise-identical release builds so that the only
/// difference between libapp_base.so and libapp_patch.so is the Dart code.
const String kBuildId = '$1';
EOF
}

build_one() {
  local marker="$1" lower="$2" start elapsed
  echo "=============================================================="
  echo "Building marker=$marker"
  echo "=============================================================="
  set_marker "$marker"
  start=$(date +%s)
  ( cd "$APP" && "$FLUTTER" build apk --release --target-platform android-arm64 )
  elapsed=$(( $(date +%s) - start ))
  cp "$APP/build/app/outputs/flutter-apk/app-release.apk" "$ARTIFACTS/app-$lower-release.apk"
  rm -f "$ARTIFACTS/libapp.so"

  # Fail loudly if the APK carries no AOT snapshot. Setting isDebuggable on the
  # release build type suppresses AOT compilation on Flutter 3.35.4, and the
  # resulting APK has libflutter.so but no libapp.so. Without this check that
  # produced an empty artifact and a run that looked like it had succeeded.
  if ! unzip -Z1 "$APP/build/app/outputs/flutter-apk/app-release.apk" \
      | grep -qx "lib/$ABI/libapp.so"; then
    echo "FATAL: the release APK contains no lib/$ABI/libapp.so." >&2
    echo "       Contents under lib/:" >&2
    unzip -Z1 "$APP/build/app/outputs/flutter-apk/app-release.apk" \
      | grep '^lib/' >&2 || true
    echo "       Check that isDebuggable is not set on the release build" >&2
    echo "       type in android/app/build.gradle.kts." >&2
    exit 1
  fi

  unzip -o -j "$APP/build/app/outputs/flutter-apk/app-release.apk" \
    "lib/$ABI/libapp.so" -d "$ARTIFACTS" > /dev/null
  mv "$ARTIFACTS/libapp.so" "$ARTIFACTS/libapp_$lower.so"
  echo "marker=$marker built in ${elapsed}s -> artifacts/libapp_$lower.so"
}

build_one BASE base
build_one PATCH patch

# Leave the working tree on BASE so the checked-in source is unambiguous.
set_marker BASE

cd "$ARTIFACTS"
shasum -a 256 libapp_base.so libapp_patch.so app-base-release.apk app-patch-release.apk \
  > SHA256SUMS.txt

echo
echo "=== artifacts ==="
ls -l libapp_base.so libapp_patch.so app-base-release.apk app-patch-release.apk
echo
cat SHA256SUMS.txt
echo
if cmp -s libapp_base.so libapp_patch.so; then
  echo "FATAL: libapp_base.so and libapp_patch.so are identical; the marker did not take." >&2
  exit 1
fi
echo "OK: the two snapshots differ."
