#!/usr/bin/env bash
#
# Spike #1 -- Android snapshot redirection: on-device test matrix.
#
# Runs the whole matrix from RUNBOOK.md step 3 against an attached device and
# asserts, from logcat, which Dart snapshot actually booted.
#
#   Run | APK bundles | alternate .so pushed | expected marker
#   ----+-------------+----------------------+----------------
#    A  | BASE        | (none)               | BASE
#    B  | BASE        | libapp_patch.so      | PATCH
#    C  | PATCH       | libapp_base.so       | BASE
#
# Runs B and C are the real proof: the marker printed at startup comes from the
# Dart AOT snapshot, so seeing PATCH out of an APK that bundles BASE means the
# engine booted Dart code from a file that was not in the APK.
#
# Usage:
#   ./run_device_test.sh                  # stock engine, prepend semantics
#   ./run_device_test.sh --mode env       # patched engine, clear+replace
#   ./run_device_test.sh --mode both
#   ./run_device_test.sh --serial <id>    # pick a device
#   ./run_device_test.sh --keep           # leave the app installed afterwards
#
# --mode shellarg (default) needs NO engine changes. It passes an extra
#   --aot-shared-library-name so the alternate snapshot is *prepended* to
#   Settings::application_library_path. Fails soft: if the alternate snapshot
#   cannot be loaded the engine silently uses the bundled one, which shows up
#   here as the wrong marker rather than a crash.
#
# --mode env needs an engine built with
#   engine-patch/0001-android-ota-snapshot-redirect.patch, and the APKs rebuilt
#   against it with --local-engine. It *clears and replaces*
#   application_library_path, exactly like Shorebird's Android branch. Fails
#   hard: a bad path means no snapshot at all and the process dies.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG="com.ota.spike.snapshot_redirect_test"
ACTIVITY="$PKG/.MainActivity"
ADB_BIN="${ADB:-adb}"
MODE="shellarg"
SERIAL=""
KEEP=0
BOOT_WAIT="${BOOT_WAIT:-12}"

RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLD=$'\033[1m'; RST=$'\033[0m'
die()  { echo "${RED}${BLD}FATAL:${RST} $*" >&2; exit 1; }
info() { echo "${BLD}==>${RST} $*"; }
warn() { echo "${YEL}WARN:${RST} $*" >&2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)   MODE="${2:-}"; shift 2 ;;
    --serial) SERIAL="${2:-}"; shift 2 ;;
    --keep)   KEEP=1; shift ;;
    -h|--help) sed -n '2,40p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown argument '$1' (try --help)" ;;
  esac
done
case "$MODE" in
  shellarg|env|both) ;;
  *) die "--mode must be one of: shellarg, env, both (got '$MODE')" ;;
esac

# ---------------------------------------------------------------- preflight --
command -v "$ADB_BIN" >/dev/null 2>&1 \
  || die "adb not found on PATH. Set ADB=/path/to/adb, e.g. ADB=\$ANDROID_HOME/platform-tools/adb"

"$ADB_BIN" start-server >/dev/null 2>&1

# Bash 3.2 (macOS /bin/bash) has no mapfile; build the array with a read loop.
DEVICES=()
while IFS= read -r _dev; do
  [[ -n "$_dev" ]] && DEVICES+=("$_dev")
done < <("$ADB_BIN" devices | awk 'NR>1 && $2=="device" {print $1}')
UNAUTH="$("$ADB_BIN" devices | awk 'NR>1 && $2=="unauthorized" {print $1}')"

if [[ -n "$UNAUTH" ]]; then
  die "device $UNAUTH is UNAUTHORIZED. Unlock the phone and accept the 'Allow USB debugging' prompt, then re-run."
fi
if [[ ${#DEVICES[@]} -eq 0 ]]; then
  echo >&2
  echo "${RED}${BLD}================================================================${RST}" >&2
  echo "${RED}${BLD} NO ANDROID DEVICE ATTACHED -- CANNOT RUN THE BOOT TEST${RST}" >&2
  echo "${RED}${BLD}================================================================${RST}" >&2
  echo >&2
  echo "  1. Plug in a physical arm64 device over USB." >&2
  echo "  2. Enable Developer options -> USB debugging." >&2
  echo "  3. Accept the 'Allow USB debugging' prompt on the phone." >&2
  echo "  4. Confirm with: $ADB_BIN devices   (must show 'device', not 'unauthorized')" >&2
  echo >&2
  echo "  An emulator works too, but must be an arm64-v8a image; the snapshots" >&2
  echo "  in this directory are arm64-v8a only." >&2
  echo >&2
  exit 1
fi
if [[ ${#DEVICES[@]} -gt 1 && -z "$SERIAL" ]]; then
  die "${#DEVICES[@]} devices attached (${DEVICES[*]}). Choose one with --serial <id>."
fi
[[ -z "$SERIAL" ]] && SERIAL="${DEVICES[0]}"

adb() { "$ADB_BIN" -s "$SERIAL" "$@"; }

for f in app-base-release.apk app-patch-release.apk libapp_base.so libapp_patch.so; do
  [[ -f "$HERE/$f" ]] || die "missing artifact $HERE/$f -- run ../tool/build_apks.sh first"
done

ABILIST="$(adb shell getprop ro.product.cpu.abilist | tr -d '\r')"
SDK="$(adb shell getprop ro.build.version.sdk | tr -d '\r')"
MODEL="$(adb shell getprop ro.product.model | tr -d '\r')"
info "device $SERIAL -- $MODEL, API $SDK, ABIs: $ABILIST"
[[ "$ABILIST" == *arm64-v8a* ]] \
  || die "device does not support arm64-v8a (abilist=$ABILIST). The snapshots here are arm64-v8a only."
[[ "$SDK" -ge 24 ]] || die "device API $SDK is below the minimum 24."
info "mode: $MODE"
echo

RESULTS=()
FAILURES=0

# --------------------------------------------------------------- primitives --

install_apk() {
  local apk="$1"
  info "installing $apk"
  adb install -r -d "$HERE/$apk" >/dev/null 2>&1 || {
    warn "incremental install failed; uninstalling and retrying clean"
    adb uninstall "$PKG" >/dev/null 2>&1
    adb install "$HERE/$apk" >/dev/null || die "adb install $apk failed"
  }
}

# Copies an alternate snapshot somewhere the app can dlopen() it. Internal
# storage is required: /sdcard is mounted noexec and /data/local/tmp is not
# readable by an untrusted app. Prefers `run-as` and falls back to dropping the
# file in the app's external files dir for MainActivity to stage inward.
#
# Echoes: "<intent-extra-name> <path>"
stage_snapshot() {
  local so="$1" name="$2"
  adb push "$HERE/$so" "/data/local/tmp/$name" >/dev/null 2>&1 \
    || die "adb push $so -> /data/local/tmp/$name failed"

  if adb shell "run-as $PKG cp /data/local/tmp/$name files/$name" >/dev/null 2>&1 \
     && adb shell "run-as $PKG test -f files/$name" >/dev/null 2>&1; then
    local size
    size="$(adb shell "run-as $PKG stat -c %s files/$name" 2>/dev/null | tr -d '\r')"
    info "staged via run-as -> /data/data/$PKG/files/$name ($size bytes)"
    echo "ota_snapshot_path /data/data/$PKG/files/$name"
    return 0
  fi

  warn "run-as staging unavailable; falling back to external-files staging"
  local ext="/sdcard/Android/data/$PKG/files"
  adb shell "mkdir -p $ext" >/dev/null 2>&1
  adb push "$HERE/$so" "$ext/$name" >/dev/null 2>&1 \
    || die "could not stage $so on the device by either route. Stage it manually into /data/data/$PKG/files/$name and re-run."
  info "staged via external files dir -> $ext/$name (app will copy it inward)"
  echo "ota_stage_from $ext/$name"
}

# run <label> <apk> <expected-marker> [stage-so] [stage-name]
run_case() {
  local label="$1" apk="$2" expect="$3" so="${4:-}" name="${5:-}"
  local log="$HERE/logcat_run_${label}.txt"
  local shot="$HERE/screenshot_run_${label}.png"

  echo
  echo "${BLD}--------------------------------------------------------------${RST}"
  echo "${BLD} RUN $label -- APK=$apk expect marker '$expect'${RST}"
  echo "${BLD}--------------------------------------------------------------${RST}"

  install_apk "$apk"
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  adb shell "run-as $PKG rm -f files/libapp_base.so files/libapp_patch.so" >/dev/null 2>&1
  adb shell "rm -f /sdcard/Android/data/$PKG/files/libapp_*.so" >/dev/null 2>&1

  local extras=()
  if [[ -n "$so" ]]; then
    local staged extra_name extra_val
    staged="$(stage_snapshot "$so" "$name")" || exit 1
    extra_name="${staged%% *}"
    extra_val="${staged#* }"
    extras+=(--es "$extra_name" "$extra_val" --es ota_mode "$MODE")
  fi

  adb logcat -c >/dev/null 2>&1
  info "launching ${extras[*]:-(no override)}"
  adb shell am start -W -n "$ACTIVITY" "${extras[@]}" >/dev/null 2>&1 \
    || die "am start failed for $ACTIVITY"

  info "waiting ${BOOT_WAIT}s for the Dart VM to boot"
  sleep "$BOOT_WAIT"

  adb logcat -d > "$log" 2>/dev/null
  adb exec-out screencap -p > "$shot" 2>/dev/null || rm -f "$shot"

  local seen crashed alive
  seen="$(grep -oE 'OTA_SPIKE_MARKER=[A-Z]+' "$log" | tail -1 | cut -d= -f2)"
  crashed="$(grep -cE 'FATAL EXCEPTION|Fatal signal|beginning of crash' "$log")"
  alive="$(adb shell pidof "$PKG" | tr -d '\r')"

  echo
  echo "  marker seen in logcat : ${seen:-<none>}"
  echo "  expected              : $expect"
  echo "  process alive         : ${alive:+yes (pid $alive)}${alive:-no}"
  echo "  crash lines in logcat : $crashed"
  echo "  logcat                : $log"
  [[ -f "$shot" ]] && echo "  screenshot            : $shot"

  echo
  echo "  --- redirect evidence ---"
  grep -E 'OTA_SPIKE_KOTLIN|OTA spike:|OTA_SPIKE_MARKER' "$log" | tail -20 | sed 's/^/  /' \
    || echo "  (none found)"

  if [[ "$seen" == "$expect" ]]; then
    echo
    echo "  ${GRN}${BLD}RUN $label: PASS${RST} (booted the '$expect' snapshot)"
    RESULTS+=("$label PASS  expected=$expect got=$seen")
  else
    echo
    echo "  ${RED}${BLD}RUN $label: FAIL${RST} (expected '$expect', saw '${seen:-<none>}')"
    if [[ -z "$seen" ]]; then
      echo "  ${YEL}No marker at all: the Dart VM probably never booted. Check $log"
      echo "  for 'Failed to resolve' / snapshot errors, and confirm the APK is a"
      echo "  release build (debug builds are JIT and never load libapp.so).${RST}"
    elif [[ "$MODE" == "shellarg" ]]; then
      echo "  ${YEL}Saw the bundled marker instead. With --mode shellarg the engine"
      echo "  falls back to the bundled snapshot when the alternate one cannot be"
      echo "  dlopen()ed, so this most likely means the staged file was unreadable,"
      echo "  the wrong ABI, or blocked by W^X on app-writable storage.${RST}"
    fi
    RESULTS+=("$label FAIL  expected=$expect got=${seen:-<none>}")
    FAILURES=$((FAILURES + 1))
  fi
}

# ------------------------------------------------------------------- matrix --

run_case A app-base-release.apk  BASE
run_case B app-base-release.apk  PATCH libapp_patch.so libapp_patch.so
run_case C app-patch-release.apk BASE  libapp_base.so  libapp_base.so

if [[ $KEEP -eq 0 ]]; then
  echo
  info "uninstalling $PKG (pass --keep to leave it installed)"
  adb uninstall "$PKG" >/dev/null 2>&1
fi

echo
echo "${BLD}==============================================================${RST}"
echo "${BLD} SUMMARY -- mode=$MODE device=$SERIAL ($MODEL, API $SDK)${RST}"
echo "${BLD}==============================================================${RST}"
for r in "${RESULTS[@]}"; do echo "  $r"; done
echo
if [[ $FAILURES -eq 0 ]]; then
  echo "  ${GRN}${BLD}ALL RUNS PASSED${RST}"
  echo
  echo "  Run A proves the app boots normally from its bundled snapshot."
  echo "  Runs B and C prove the engine booted Dart code from a libapp.so that"
  echo "  was not in the APK, purely by mutating application_library_path."
  exit 0
fi
echo "  ${RED}${BLD}$FAILURES of ${#RESULTS[@]} runs FAILED${RST}"
echo "  Logs: $HERE/logcat_run_*.txt"
exit 1
