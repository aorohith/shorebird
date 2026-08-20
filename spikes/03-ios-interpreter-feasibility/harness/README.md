# harness/ — Track A starting code

| Path | Purpose | Status |
|------|---------|--------|
| `main.mm` | Embedder sketch using `Dart_LoadScriptFromBytecode` / GC | **Sketch only** — needs custom SDK libs |
| `dart/aot_main.dart` | AOT-side test program from runbook | Source ready; host kernel smoke OK |
| `dart/interp_lib.dart` | Interpreted unit | Source ready; **bytecode emitted** |
| `dart/interp_bridge.dart` | Placeholder AOT→interp bridge | Stub — replace with real invoke |
| `ios_baseline_app/` | Stock Flutter iOS release baseline | **Built** `--release --no-codesign` |

## TODOs before claiming progress on H0

- [ ] Custom Dart SDK with `DART_DYNAMIC_MODULES` (+ AOT hybrid)
- [ ] Link `main.mm` against that SDK
- [ ] Produce AOT isolate snapshot for `aot_main.dart` via `gen_snapshot`
- [ ] Resolve `aotCallback` / `callInterpretedAdd` across mode boundary for real
- [ ] Deploy to physical device; record W^X / codesign outcome
- [ ] Force GC between crossings; confirm no crash
