# Spike Runbooks — Phase 0 + Phase 1 Prep

Self-contained runbooks for validating (or killing) the load-bearing assumptions behind an OTA code-push system modeled on Shorebird. Each subdirectory holds one `RUNBOOK.md` that can be handed verbatim to another AI or engineer without this conversation's context.

**Grounding:** All runbooks cite concrete files in the cloned reference repos in this workspace (`engine/`, `updater/`, `shorebird/`). See [REPO_MAP.md](../REPO_MAP.md) for the end-to-end analysis.

---

## Sequencing

```mermaid
flowchart TD
    S1["#1 Android snapshot redirection"] --> S2["#2 Boot canary + crash rollback"]
    S2 --> S3["#3 iOS interpreter feasibility"]
    S3 -->|"fail or stall"| Replan["STOP: replan iOS timeline"]
    S3 -->|"succeeds"| Phase0Done["Phase 0 complete"]
    S4["#4 Bidiff pipeline"]
    S5["#5 Build-fingerprint checker"]
    S6["#6 Manifest + signing spec"]
    S4 -.->|"parallel, non-blocking"| Phase0Done
    S5 -.->|"parallel, non-blocking"| Phase0Done
    S6 -.->|"parallel, non-blocking"| Phase0Done
```

| Order | Spike | Blocks | Can run in parallel with |
|-------|-------|--------|--------------------------|
| 1 | [01-android-snapshot-redirection](01-android-snapshot-redirection/RUNBOOK.md) | #2, #3 | #4, #5, #6 |
| 2 | [02-boot-canary-crash-rollback](02-boot-canary-crash-rollback/RUNBOOK.md) | #3 | #4, #5, #6 |
| 3 | [03-ios-interpreter-feasibility](03-ios-interpreter-feasibility/RUNBOOK.md) | Phase 0 exit | #4, #5, #6 |
| 4 | [04-bidiff-pipeline](04-bidiff-pipeline/RUNBOOK.md) | nothing | #1–#6 |
| 5 | [05-build-fingerprint-checker](05-build-fingerprint-checker/RUNBOOK.md) | nothing | #1–#6 |
| 6 | [06-manifest-signing-spec](06-manifest-signing-spec/RUNBOOK.md) | nothing | #1–#6 |
| — | [07-product-backend-plan](07-product-backend-plan/PLAN.md) | nothing (planning only) | anytime — does **not** replace #1–#3 |

### Gating rules

1. **Do not start #2** until #1 has a written report-back (pass or fail with evidence).
2. **Do not start #3** until #2 has a written report-back.
3. **If #3 fails or stalls past its time-box**, stop and replan the iOS timeline. Do not commit to iOS linker/AOT-interpreter work (12–18 months per v3 roadmap) until #3 succeeds.
4. **#4–#6 do not depend on spike outcomes** — start them anytime, but do not block Phase 0 on them.
5. **#7 is planning only** — reading/writing the product+backend plan is fine anytime; do **not** implement a control plane until #1 has an on-device pass (prefer #1+#2). #7 does not unblock iOS linker or billing.

### Report-back cadence

After **each** spike, fill in the **Report back** section at the bottom of that spike's `RUNBOOK.md` and send the completed section to the project owner. Report what actually happened — logs, paths, timings, error strings — not just "it worked."

---

## Index

| # | Directory | Status | Hypothesis |
|---|-----------|--------|------------|
| 1 | [01-android-snapshot-redirection/](01-android-snapshot-redirection/) | **In progress** — needs a device | Engine can boot from an alternate `libapp.so` path by rewriting `Settings::application_library_path` before snapshot resolution. |
| 2 | [02-boot-canary-crash-rollback/](02-boot-canary-crash-rollback/) | **Partial** — logic proven, 41 tests | A disk breadcrumb written before patch load and cleared only after VM boot success enables crash detection and fallback to the bundled snapshot. |
| 3 | [03-ios-interpreter-feasibility/](03-ios-interpreter-feasibility/) | **Blocked** — no device, no disk | AOT ↔ interpreted Dart calls work on a physical iOS device with GC between them — the unknown that gates all iOS timeline promises. |
| 4 | [04-bidiff-pipeline/](04-bidiff-pipeline/) | **PASS** — 16 tests + real `.so` | bidiff → zstd → bipatch round-trips byte-for-byte to the newer file. |
| 5 | [05-build-fingerprint-checker/](05-build-fingerprint-checker/) | **PASS** — 81 tests | Two Flutter build outputs can be compared on SDK version, lockfile, channels, and plugin registrant to gate patch eligibility. |
| 6 | [06-manifest-signing-spec/](06-manifest-signing-spec/) | **PASS** — 62 Rust + 50 Dart | Ed25519 signing over a canonical JSON manifest is implementable and unit-testable on server and client independently. |
| 7 | [07-product-backend-plan/](07-product-backend-plan/) | Planning only | **Planning only — not an execution spike.** Product + backend MVP plan (CLI, API, storage, signing, phases). Does **not** unblock iOS linker or billing; does **not** authorize building a control plane until #1 (prefer #1+#2) device gates pass. See [PLAN.md](07-product-backend-plan/PLAN.md). |

---

## Running what can be run today

Spikes #2, #4, #5, and #6 need nothing but a laptop:

```bash
./run_all_tests.sh
```

That runs 4 suites plus the real `libapp.so` round-trip. It needs `cargo` and `dart` on PATH;
if `cargo` is missing, install it with `rustup` and re-open the shell.

Spikes #1 and #3 are deliberately excluded — they need a physical Android device and a
physical iPhone respectively, plus a custom engine build. Their procedures are in their own
runbooks.

---

## What NOT to hand off yet

Do **not** scope or start these until Phase 0 spikes (#1–#3) prove the client-side mechanism:

| Area | Why wait |
|------|----------|
| **iOS linker / AOT–interpreter mixing** | 12–18 months of specialist work; closed-source in Shorebird (`aot-tools.dill`). Only replan after spike #3 succeeds. |
| **Backend / control plane (implementation)** | Serving patches for an app that cannot boot is wasted work. **Planning** is allowed ([07-product-backend-plan](07-product-backend-plan/PLAN.md)); **building** waits on #1 device pass. |
| **Billing, dashboard, multi-tenancy** | Phase 2+; not now. Plan §7 Phase 2 only — no UI/billing work yet. |

---

## Workspace layout

Each spike lives under `spikes/NN-name/` with:

- `RUNBOOK.md` — objective, steps, code sketch, success criteria, report-back template
- (Optional, during execution) `artifacts/` — logs, APK paths, diff outputs; gitignored

Fresh forks/clones created during execution should live inside the spike directory (e.g. `spikes/01-android-snapshot-redirection/flutter-fork/`) so work stays isolated.

---

## Reference repos (already cloned)

| Path | Use |
|------|-----|
| [engine/](../engine/) | Shorebird Flutter engine fork — `ConfigureShorebird`, `dart_snapshot.cc` |
| [updater/](../updater/) | Rust runtime — boot canary FFI, bidiff apply, lifecycle state machine |
| [shorebird/](../shorebird/) | CLI — release/patch flows, diff gating patterns |
| [REPO_MAP.md](../REPO_MAP.md) | Cross-repo analysis and closed-source boundary |
