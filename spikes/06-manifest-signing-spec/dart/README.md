# `ota_manifest` — Dart client verifier

Independent Dart implementation of the manifest and signing spec defined in
[../RUNBOOK.md](../RUNBOOK.md).

## Why this exists separately from the Rust code

Spike #6's hypothesis is that Ed25519 signing over a canonical JSON manifest is
"implementable and unit-testable on server and client **independently**". A single
implementation cannot test that claim — it can only test itself. Two implementations that
agree on the same committed bytes can.

So this package was written against the spec text and the golden vectors in
[../tests/vectors](../tests/vectors), not against [../src](../src). It reads the very same
vector files the Rust suite reads. If either side drifts from the spec, one of the two
suites goes red.

The Rust side signs (server role). This side only verifies (client role) — a client has no
business holding a signing key.

## Running

```bash
dart pub get
dart test
```

## What is checked, and in what order

`ManifestVerifier.verify` runs four gates, cheapest first:

1. **Structure** — every field present, correct types, integers not floats, `blacklist`
   ascending and duplicate-free, no unknown fields. A malformed document never reaches the
   crypto path.
2. **Expiry** — the boundary instant is inclusive, so a manifest is still valid at exactly
   the moment it names and invalid only after it.
3. **Replay** — optional, when the caller supplies the last sequence it accepted.
4. **Signature** — Ed25519 over the canonical bytes, last because it is the expensive one.

Failures are typed (`VerificationFailure`), because the caller genuinely needs to tell
"expired, ask again later" apart from "bad signature, stop".

## Three decisions worth knowing about

**An unsorted `blacklist` is rejected, not repaired.** Sorting it first would mean verifying
bytes the server never sent. A signer may normalize — `strictBlacklistOrder: false` — because
a signer produces the bytes. A client must not, because it does not.

**Unknown fields are rejected, not ignored.** Otherwise a future signer could add a
security-relevant field that older clients quietly disregard.

**`expires_at` is kept as the original string.** That string is what was signed. Re-rendering
a parsed `DateTime` could produce different bytes and break a valid signature.

## Not done here

The public key is supplied by the caller. How a real client obtains and pins it — and what
happens when it needs rotating — is not part of this spike.
