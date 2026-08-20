# Track choice — Spike #3

**Decision: Track A — Dart embedder harness (recommended)**  
**Date:** 2026-07-25  
**Track B:** Deferred until Track A proves mixed calls in isolation.

---

## Why Track A

| Factor | Track A (embedder) | Track B (Flutter engine injection) |
|--------|--------------------|--------------------------------------|
| Isolation | Minimal surface: libdart + tiny snapshots | Touches engine iOS embedder + Flutter packaging |
| Matches kill criteria | Directly tests AOT↔interp + GC | Same tests buried under Flutter boot |
| Shorebird IP risk | Uses public Dart APIs / own SDK build | Easy to accidentally chase closed `.vmcode` path |
| Runbook preference | Explicitly recommended | Only if A proves mixed calls |
| Current blockers | Same: device + custom SDK + disk | Same, plus engine build complexity |

REPO_MAP §3: the iOS hard problem lives in a **Dart SDK fork**, not the engine’s ~60-line `.vmcode` branch. Track A attacks that layer directly.

---

## What Track A will actually build (when unblocked)

1. Custom Dart SDK @ Flutter’s Dart pin (3.9.2 / `a29e08c7…`) with `DART_DYNAMIC_MODULES` (+ precompiled/AOT runtime for hybrid).
2. Tiny AOT snapshot from `aot_main.dart` via `gen_snapshot`.
3. Bytecode from `interp_lib.dart` via `dart2bytecode` (already smoke-tested on host).
4. Native harness (`harness/main.mm`) loading both, crossing boundaries, forcing GC.
5. Deploy to **physical device** — Simulator is not success.

---

## Kill criteria (do not skip)

From RUNBOOK — stop early on:

- Cannot build interpreter + AOT in same process after **3 days** → FAIL
- Any W^X / codesign rejection on device → FAIL
- Boundary call crashes → ≤2 days debug, then STOP
- GC-only crash → ≤2 days, then STOP
- Day 10 without pass → INCONCLUSIVE/FAIL

**Do not** start iOS linker / `aot-tools` / App Store integration during this spike.
