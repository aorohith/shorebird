# Product + Backend Plan — Android-first OTA Code Push

**Status:** Planning only — not an execution spike  
**Date:** 2026-07-25  
**Does not unblock:** iOS linker / AOT–interpreter work, billing, dashboard UI  
**Does not authorize:** building a control plane until Phase 0 client go-live gates pass (see §3)

Grounding: [spikes/README.md](../README.md), [REPO_MAP.md](../../REPO_MAP.md), spikes #4–#6 runbooks (bidiff, fingerprint, Ed25519 manifest).

---

## 1. Product vision

Ship an **Android-first** over-the-air code-push product for Flutter apps: developers publish a store release once, then push signed Dart-snapshot patches that devices check, download, bidiff-apply, and boot safely with crash rollback. The client mechanism (engine snapshot redirect + updater lifecycle + canary) is the product; the backend exists only to authenticate uploads, store release/patch artifacts, gate incompatible builds, and serve signed manifests. **iOS is explicitly conditional** on spike #3 (interpreter feasibility): if #3 fails or stalls, the product ships Android-only and iOS timeline is replanned — no commitment to Shorebird-class linker work until that gate clears.

---

## 2. Non-goals / phase boundaries

Mirror [spikes/README.md — What NOT to hand off yet](../README.md#what-not-to-hand-off-yet). Do **not** scope or start these until Phase 0 client mechanism is proven:

| Area | Why wait |
|------|----------|
| **iOS linker / AOT–interpreter mixing** | 12–18 months of specialist work; Shorebird’s moat (`aot-tools.dill`) is closed. Only replan after spike #3 **succeeds**. |
| **Backend / control plane (implementation)** | Serving patches for an app that cannot boot is wasted work. **Planning** (this doc) is allowed; **building** waits on §3 gates. |
| **Billing, dashboard, multi-tenancy** | Phase 2+; not MVP. |
| **Full Shorebird feature parity** | No preview channels, percentage rollouts, org RBAC, or cross-platform release matrix in Phase 1. |
| **Opt-in / weak signing** | Unlike Shorebird’s default (TLS + SHA-256, RSA opt-in), **Ed25519 over canonical JSON is mandatory** for our MVP (spike #6). |

---

## 3. Go-live gates (tied to spike outcomes)

| Gate | Spike | Required outcome | Unlocks |
|------|-------|------------------|---------|
| **G1 — Android boot path** | #1 Android snapshot redirection | **On-device PASS**: patched `libapp.so` path boots and UI reflects patch marker | Start Phase 1 client+backend integration for Android |
| **G2 — Safe rollback** | #2 Boot canary + crash rollback | **On-device PASS**: crash before success → next launch falls back; success clears canary | Ship anything users might install (no silent bricking) |
| **G3 — iOS timeline** | #3 iOS interpreter feasibility | **PASS** → schedule iOS Phase 1.5+; **FAIL / stall past time-box** → **STOP**, Android-only product, replan iOS | Any public iOS date or linker investment |

**Current progress (2026-07-25):**

| Spike | Status | Gate impact |
|-------|--------|-------------|
| #4 Bidiff | PASS | Patch blob pipeline ready for backend storage |
| #5 Fingerprint | PASS (tests) | Publish-time gate implementable |
| #6 Ed25519 signing | PASS (tests) | Manifest sign/verify types ready to share with server |
| #2 Canary | Logic PASS; I/O + device pending | G2 still open |
| #1 Android redirect | Artifacts ready; on-device pending | **G1 still open — blocks backend build** |
| #3 iOS | Prep only | G3 open; does not block Android MVP |

**Rule:** Do not implement API servers, object-store wiring, or CLI↔API upload until **G1** is green. Prefer **G2** before any external/beta install. **G3** only affects iOS promises, not Android Phase 1.

---

## 4. MVP product surface

### 4.1 CLI (developer)

Minimal two-command surface (names illustrative; match Shorebird mental model):

| Command | Behavior |
|---------|----------|
| `ota release --platform android --artifact <apk\|aab>` | Extract version + per-arch `libapp.so` (+ fingerprint metadata); upload to API; create immutable **Release** row; store base artifacts; return `release_id` / version |
| `ota patch --release <version\|id> --artifact <apk\|aab>` | Rebuild/compare against stored release; run **fingerprint gate**; bidiff+zstd; upload patch blob; server builds + **Ed25519-signs** manifest; publish `patch_number` |

Out of MVP CLI: interactive OAuth, `preview`, force-upgrade `x-version` dance (optional later), iOS `ipa`/`xcarchive` flows.

### 4.2 Developer workflow

1. Build store APK/AAB with the **forked engine** (release Flutter revision pinned).
2. `ota release` → store ships that binary; backend holds base snapshot(s) + fingerprint snapshot.
3. Fix Dart-only bug → rebuild with **same** Flutter/SDK/lockfile/plugin fingerprints.
4. `ota patch` → fingerprint must **PASS** or publish aborts; bidiff uploaded; signed manifest becomes current offer for that release.
5. Iterate: new patches get monotonic `patch_number` / `manifest_seq`.

### 4.3 On-device app behavior

Aligned with [REPO_MAP.md](../../REPO_MAP.md) updater lifecycle (no A/B slots — per-patch dirs + pointers):

1. **Init** — read app config (API base URL, app id, **Ed25519 public key**, release version).
2. **Prior boot recovery** — if canary breadcrumb stale → mark patch `Bad`, fall back to `last_booted_patch` / bundled base.
3. **Check** — `GET` check-for-update with release version + last patch/seq → receive signed manifest (or 204/empty).
4. **Verify** — canonical JSON + Ed25519; reject expired / blacklisted / wrong `base_hash`.
5. **Download** — fetch patch blob; verify `hash_patch`.
6. **Apply** — zstd → bipatch against base `libapp.so` → write `dlc.vmcode`; verify `hash_result`.
7. **Boot** — engine redirects `application_library_path` (#1); report launch start/success (#2).
8. Background check may run after successful boot (thread), never blocking first paint hard-fail.

---

## 5. Backend MVP architecture

### 5.1 Auth

- **API keys first** (`ota_…` secret per app or per org-of-one).
- Header: `Authorization: Bearer <key>`.
- No OAuth, no user accounts UI in Phase 1.
- Keys scoped: `upload` (CLI) vs optional `read` (debug); device check/download are **unauthenticated** but rate-limited and keyed by `app_id` + release version (public knowledge once app is installed).

### 5.2 Data model (logical)

```
Org (optional, single-tenant OK initially)
  └── App
        id, name, api_key_hash, ed25519_public_key, created_at
        └── Release
              id, platform=android, version (store-exact), created_at
              fingerprint_blob (JSON: sdk, lockfile, channels, registrant, …)
              └── Artifact (base)
                    arch (arm64-v8a, …), object_key, sha256, size
              └── Patch
                    patch_number (monotonic per release)
                    object_key (compressed bidiff)
                    hash_patch, hash_result, base_hash
                    fingerprint_at_publish (audit)
                    expires_at, rollback, blacklist[]
                    manifest_seq, signature (or signed envelope stored/derived)
                    status: draft | published | yanked
```

### 5.3 Manifest + artifact storage

- **Postgres** (or equivalent): apps, releases, patches, API keys, manifest metadata.
- **S3-compatible object storage**: base `libapp.so` / archives, patch blobs.
- Signed envelope wire format from spike #6:

```json
{
  "manifest": {
    "manifest_seq": 42,
    "patch_number": 7,
    "base_hash": "sha256:…",
    "hash_patch": "sha256:…",
    "hash_result": "sha256:…",
    "expires_at": "2026-12-31T23:59:59Z",
    "rollback": false,
    "blacklist": [3, 5]
  },
  "signature": "base64url…"
}
```

### 5.4 Endpoints (MVP)

| Method | Path | Auth | Purpose |
|--------|------|------|---------|
| `POST` | `/v1/apps/{app_id}/releases` | API key | Upload release metadata + base artifact(s); store fingerprint |
| `POST` | `/v1/apps/{app_id}/releases/{release_id}/patches` | API key | Upload patch blob + candidate fingerprint; gate; sign; publish |
| `GET` | `/v1/apps/{app_id}/releases/{version}/update` | none (rate limit) | Check-for-update → signed manifest or empty |
| `GET` | `/v1/apps/{app_id}/artifacts/{…}` or signed URL | none / short-lived URL | Download patch (or base if needed) |

Optional later: report launch success/failure telemetry (not required for apply path).

### 5.5 Ed25519 signing fit

- **Server holds private key** (KMS / sealed env / file in Phase 1; never in CLI or app).
- **App embeds public key** in config (yaml / compile-time), matching spike #6 verifier.
- On successful patch publish: server computes hashes, builds `Manifest`, canonicalizes, signs → stores envelope; check-for-update returns that envelope.
- Client verifies before download/apply; post-apply compares `hash_result`.
- **Contrast with Shorebird:** their default is TLS + hash, RSA opt-in over hex string. Ours: **mandatory Ed25519 over canonical JSON** ([06 RUNBOOK](../06-manifest-signing-spec/RUNBOOK.md)).

### 5.6 Fingerprint gate at patch-publish

Reuse spike #5 checker semantics server-side (or CLI-preflight + server re-check):

- Compare candidate vs stored release fingerprint: Dart SDK version, `pubspec.lock` hash, platform channels, plugin registrant.
- **Mismatch → HTTP 409** with structured reasons; do not store/publish patch.
- Aligns with Shorebird’s “exact Flutter revision + native gate” lesson ([REPO_MAP.md §2](../../REPO_MAP.md)) without requiring full DEX/archive differ in MVP (that can remain CLI soft-warn later).

---

## 6. Suggested tech stack

| Option | Stack | Pros | Cons |
|--------|-------|------|------|
| **A (recommended)** | **Rust** (axum/actix) + **Postgres** + **S3-compatible** (MinIO/R2/GCS) | Share manifest/canonicalize/sign crates with spike #6; same language as updater/bidiff spikes; small binary deploy | Slightly slower CRUD scaffolding than Node |
| **B** | **Go** + Postgres + S3 | Fast HTTP/ops story; boring deploy | Re-implement or FFI/cgo call into Rust for signing; type drift risk vs #6 |

**Recommendation: Option A.** Solo/small team; reuse `ota_manifest` (spike #6) as a library crate for sign + canonical bytes; keep the control plane boring (one service, one DB, one bucket). Node is viable only if the team is JS-only — not preferred given existing Rust spike investment.

---

## 7. Phased backlog

### Phase 0 — remaining (client mechanism; **no backend build**)

- [ ] Spike #1 **on-device** pass → G1  
- [ ] Spike #2 I/O + **on-device** canary → G2  
- [ ] Spike #3 prep → execute → G3 decision (iOS timeline)  
- [ ] Keep #4–#6 artifacts as libraries/docs for Phase 1 (already PASS in tests)

### Phase 1 — Android OTA end-to-end with **minimal** backend

*Start only after G1 (prefer G1+G2).*

- [ ] Extract shared Rust crate from spike #6 into something the API can depend on  
- [ ] API: API keys, apps, releases, patches schema + migrations  
- [ ] Object storage upload/download (presigned URLs OK)  
- [ ] `release` + `patch` CLI talking to API  
- [ ] Fingerprint gate on `PATCH` publish  
- [ ] Device: check → verify → download → apply → boot → canary  
- [ ] One internal dogfood app on a physical Android device  

**Explicitly out of Phase 1:** dashboard UI, billing, multi-org, iOS upload paths, percentage rollout.

### Phase 2 — dashboard / billing (later)

- Web console: apps, releases, patch list, yank/blacklist, key rotate  
- Accounts, plans, usage metering  
- Hardening: KMS, audit logs, force CLI upgrade header  
- Only after Phase 1 dogfood is boringly reliable  

---

## 8. Rough effort estimates

| Work | Range | Notes |
|------|-------|-------|
| Phase 0 remaining (#1 device, #2 device, #3) | **1–4 weeks** | Dominated by device/engine; #3 time-boxed separately |
| Backend MVP (API + storage + auth + sign + fingerprint) | **1–2 weeks** | After G1; one engineer familiar with Rust |
| CLI release/patch wired to API | **3–7 days** | Thin Dart or Rust CLI |
| On-device updater integration vs minimal backend | **1–2 weeks** | Assuming #1/#2 mechanisms exist |
| Phase 1 dogfood harden | **1–2 weeks** | Crash loops, arch variants, expiry/blacklist |
| Phase 2 dashboard/billing | **4–8+ weeks** | Do not schedule until Phase 1 stable |
| iOS (if #3 PASS) | **months → 12–18 months** for linker-class work | Per spikes README; not in Phase 1 |

**First backend milestone after #1 device pass:** stand up Option A skeleton — Postgres schema + S3 bucket + `POST release` / `POST patch` (sign with #6 crate) / `GET update` returning a fixture-signed manifest — before full CLI polish. Prefer waiting for #2 device pass before inviting anyone else’s devices.

---

## 9. Risks

| Risk | Mitigation |
|------|------------|
| **App Store / Play policy** | Android sideload/OTA of Dart code is the primary path; **verify** current Google Play and (later) Apple policies before marketing “code push.” Do not assume Shorebird’s legal posture transfers. |
| **Engine fork maintenance** | Rebase cost every Flutter upgrade; pin supported Flutter versions narrowly in MVP; automate engine.version alignment in CLI. |
| **iOS unknown** | G3; fail-closed on timeline promises; Android product must stand alone. |
| **Security** | Private key on server only; mandatory verify on client; rate-limit check/download; yank + blacklist; short `expires_at` defaults; never log API keys. |
| **False canary / multi-process** | Known Shorebird gotcha (shared state dir); document single-engine assumption for MVP. |
| **Fingerprint false negatives** | MVP gate is necessary but not sufficient vs full native/asset differ; add archive differ before wide beta. |

---

## 10. Architecture diagram — check / download / apply / boot

```mermaid
sequenceDiagram
    participant App as Flutter app + updater
    participant Eng as Engine fork
    participant API as Backend API
    participant DB as Postgres
    participant S3 as Object storage

    Note over App,Eng: Boot path
    App->>App: init / recover stale canary
    App->>Eng: next_boot_patch path
    Eng->>Eng: redirect application_library_path
    Eng->>App: report_launch_start / success

    Note over App,S3: Update path
    App->>API: GET check-for-update (app, version, seq)
    API->>DB: latest published patch for release
    API-->>App: signed manifest envelope
    App->>App: Ed25519 verify + expiry/blacklist
    App->>API: GET download (or presigned URL)
    API->>S3: fetch patch blob
    S3-->>App: zstd bidiff bytes
    App->>App: bipatch vs base libapp.so
    App->>App: hash_result check → mark Installed
    App->>Eng: next cold start loads patch
```

```mermaid
flowchart LR
    CLI[CLI release/patch] -->|API key| API[Backend API]
    API --> DB[(Postgres)]
    API --> S3[(S3-compatible)]
    API -->|Ed25519 sign| Manifest[Signed manifest]
    Device[Android device] -->|check/download| API
    Device -->|verify apply boot| Eng[Engine + updater]
    S3 -.->|patch blobs / base so| Device
```

---

## Document control

- **This directory is planning only** — not a Phase 0 execution spike and not a substitute for #1–#3 report-backs.
- Implementation of servers, billing, or dashboards requires an explicit go-ahead after G1 (and preferably G2).
