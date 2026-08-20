#!/usr/bin/env bash
# Runs every spike suite that can run on a laptop with no device attached.
# Spikes #1 and #3 are not included: they need an Android device and an iPhone
# respectively, plus a custom engine / Dart SDK build.
set -uo pipefail

[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
cd "$(dirname "$0")"
fail=0

run() { # run <label> <dir> <command...>
  local label=$1 dir=$2; shift 2
  echo
  echo "=============================================================="
  echo "  $label"
  echo "=============================================================="
  if (cd "$dir" && "$@"); then
    echo ">>> $label: OK"
  else
    echo ">>> $label: FAILED"
    fail=1
  fi
}

run "Spike #2  boot canary + rollback (Rust)" \
    02-boot-canary-crash-rollback cargo test

run "Spike #4  bidiff pipeline (Rust)" \
    04-bidiff-pipeline cargo test

run "Spike #4  bidiff against the real libapp.so pair" \
    04-bidiff-pipeline cargo run --release --quiet -- verify-roundtrip \
      --older ../01-android-snapshot-redirection/artifacts/libapp_base.so \
      --newer ../01-android-snapshot-redirection/artifacts/libapp_patch.so

run "Spike #5  build-fingerprint checker (Dart)" \
    05-build-fingerprint-checker/fingerprint_checker dart test

run "Spike #6  manifest + Ed25519 signing (Rust signer)" \
    06-manifest-signing-spec cargo test

run "Spike #6  independent Dart client verifier" \
    06-manifest-signing-spec/dart dart test

echo
if [ "$fail" -eq 0 ]; then
  echo "All laptop-runnable spike suites passed."
else
  echo "At least one suite failed — see the output above."
fi
exit "$fail"
