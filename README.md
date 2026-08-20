# Shorebird Source Study

Research workspace for building an over-the-air (OTA) code-push service for Flutter apps —
the ability to ship a Dart-level bug fix to installed apps without going through Play Store
or App Store review.

It contains two things: reference clones of Shorebird's open-source repos, read to understand
how a working system does this, and a set of spikes that test the load-bearing assumptions
independently.

## Reference clones

Each is an independent git clone, not tracked here (see `.gitignore`).

| Path | Language | Owns |
|---|---|---|
| `updater/` | Rust | On-device runtime: check, download, apply, boot canary, rollback |
| `shorebird/` | Dart | CLI — release/patch/preview, API client, diff gating |
| `engine/` | C++ | Flutter engine fork: init hooks, snapshot redirection |

[REPO_MAP.md](REPO_MAP.md) is the full cross-repo analysis, including where the open-source
boundary ends and the closed-source core begins. Read it before the spikes.

The short version: the Android mechanism is roughly 60 lines of engine change, and the real
intellectual property is not the engine fork — it is the iOS linker (`aot-tools.dill`) and
the forked Dart SDK behind it, neither of which is in any of these repos.

## Spikes

[spikes/](spikes/) holds seven runbooks, each testing one assumption. See
[spikes/README.md](spikes/README.md) for sequencing, gating rules, and current status.

Everything that runs without a phone attached:

```bash
cd spikes && ./run_all_tests.sh
```

Two results worth knowing without reading further:

- **Binary diffing works and is cheap.** A 2.8 MB Flutter release snapshot with a small Dart
  change ships as a 6.4 KB patch that rebuilds byte-for-byte — and the pipeline produces
  output identical to Shorebird's own reference vector.
- **The signing spec is genuinely a spec.** A Rust signer and an independently written Dart
  verifier, using different crypto libraries, agree on the same golden vectors.

What is *not* proven: nothing has booted from a redirected snapshot on real hardware yet.
Spike #1 is the gate, and until it passes on an Android device the rest is theory.

## Toolchain

`flutter`, `dart`, `cargo` (via `rustup`), and the Android SDK. Spike #1 additionally needs a
custom engine build and a physical Android device; spike #3 needs a physical iPhone, roughly
40 GiB free, and `depot_tools`.
