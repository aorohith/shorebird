# Next 3 commands (when ready)

Do **not** start a multi-day SDK rebuild until disk and device are ready.

## 0. Unblock environment (manual)

1. Plug in a physical iPhone/iPad → Trust This Computer → confirm:
   ```bash
   xcrun xctrace list devices
   ```
2. Free disk to **≥40 GiB** on `/System/Volumes/Data` (currently ~23 GiB).
3. Install depot_tools + ninja (not present today).

## 1. Next three concrete commands (after 0)

```bash
# (1) Confirm device + signing still visible
xcrun xctrace list devices && security find-identity -v -p codesigning

# (2) Clone Dart SDK at the Flutter 3.35.4 pin (into dart-sdk-fork/, NOT engine/)
#     Prefer: fetch revision a29e08c72e2ce21813c1edf50cbcdfcac7a7acdd via gclient
#     Exact gclient recipe: follow https://github.com/dart-lang/sdk/wiki/Building
cd spikes/03-ios-interpreter-feasibility/dart-sdk-fork
# <gclient config / sync here — do not half-run without 40GiB free>

# (3) Host re-smoke bytecode (already green) + verify dyn-modules still off on stock VM
dartaotruntime "$(dirname $(which dart))/cache/dart-sdk/bin/snapshots/dart2bytecode.dart.snapshot" \
  --platform "$(dirname $(which dart))/cache/dart-sdk/lib/_internal/vm_platform_strong.dill" \
  -o artifacts/interp_lib.bytecode harness/dart/interp_lib.dart
```

After a successful custom SDK build with `DART_DYNAMIC_MODULES`, link `harness/main.mm` and deploy to the **physical** device — that is the first session that can move verdict off INCONCLUSIVE/prep.
