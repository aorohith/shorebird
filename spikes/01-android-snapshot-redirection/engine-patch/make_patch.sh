#!/usr/bin/env bash
#
# Regenerates 0001-android-ota-snapshot-redirect.patch from
# upstream-reference/flutter_main.cc + hook_block.cc.inc, then verifies the
# result applies cleanly to a pristine copy of the upstream file.
#
# The patch is machine-generated rather than hand-written precisely so that its
# hunk offsets can never drift from real upstream source.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_OUT="$HERE/0001-android-ota-snapshot-redirect.patch"
UPSTREAM="$HERE/upstream-reference/flutter_main.cc"
REL="engine/src/flutter/shell/platform/android/flutter_main.cc"

# Byte-for-byte the file at https://github.com/flutter/flutter tag 3.35.4.
EXPECTED_SHA="e6b3ecf967a369e0b921cdeff463419a784bd7dc71483743746dfa4f71234f79"
ACTUAL_SHA="$(shasum -a 256 "$UPSTREAM" | cut -d' ' -f1)"
if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
  echo "FATAL: upstream reference sha256 mismatch." >&2
  echo "  expected $EXPECTED_SHA" >&2
  echo "  actual   $ACTUAL_SHA" >&2
  exit 1
fi

W="$HERE/.scratch"
V="$HERE/.verify"
trap 'rm -rf "$W" "$V"' EXIT
rm -rf "$W" "$V"
mkdir -p "$W/$(dirname "$REL")" "$V/$(dirname "$REL")"
cp "$UPSTREAM" "$W/$REL"
cp "$UPSTREAM" "$V/$REL"

cd "$W"
git init -q .
git config user.email "spike@ota.local"
git config user.name "OTA Spike"
git add -A
git commit -q -m "vendor upstream flutter_main.cc at flutter/flutter tag 3.35.4"

python3 - "$HERE/hook_block.cc.inc" "$REL" <<'PY'
import sys, pathlib
hook = pathlib.Path(sys.argv[1]).read_text()
p = pathlib.Path(sys.argv[2])
s = p.read_text()

def splice(text, anchor, before=None, after=None):
    n = text.count(anchor)
    assert n == 1, f"expected exactly 1 occurrence of {anchor!r}, found {n}"
    return text.replace(anchor, (before or "") + anchor + (after or ""))

s = splice(s, "#include <cstring>\n", before="#include <cstdlib>\n")
s = splice(s, "}  // anonymous namespace\n", before=hook + "\n")
s = splice(s, "  auto settings = SettingsFromCommandLine(command_line);\n", after="""
#if FLUTTER_RELEASE
  // Same lifecycle window Shorebird uses for ConfigureShorebird(): after
  // SettingsFromCommandLine() has populated application_library_path from the
  // --aot-shared-library-name flags FlutterLoader passes, and long before the
  // Shell (and thus DartSnapshot::VMSnapshotFromSettings) is built from these
  // settings at the end of this function.
  MaybeRedirectApplicationLibraryPath(settings);
#endif  // FLUTTER_RELEASE
""")
p.write_text(s)
PY

git add -A
git commit -q -F - <<'MSG'
[spike] Android: redirect application_library_path to an alternate libapp.so

Adds a release-only hook to the Android embedder that replaces
Settings::application_library_path with an alternate libapp.so path before the
Shell -- and therefore DartSnapshot::VMSnapshotFromSettings -- is created from
those settings.

This is the minimal engine integration behind an OTA / code-push mechanism and
mirrors the non-interpreter branch of Shorebird's ConfigureShorebird():

    settings.application_library_path.clear();
    settings.application_library_path.emplace_back(active_path);

The alternate path comes from the OTA_SNAPSHOT_PATH environment variable, set
via android.system.Os.setenv() from the embedding Activity before FlutterLoader
initialisation, or failing that from the debug.ota.snapshot_path Android system
property.

No symbol names and no snapshot formats change. The only mutation is to
application_library_path.
MSG

git format-patch -1 --stdout > "$PATCH_OUT"

cd "$V"
git init -q .
git add -A
git apply --check "$PATCH_OUT"
git apply "$PATCH_OUT"
cmp "$W/$REL" "$V/$REL"

echo "OK: $(basename "$PATCH_OUT") regenerated ($(wc -l < "$PATCH_OUT" | tr -d ' ') lines) and verified to apply cleanly."
