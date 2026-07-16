# Shorebird Source Study

Reference clones of Shorebird open-source repos for the OTA update service project.
Each subdirectory is an independent git clone (ignored here; see .gitignore).

- `updater/` — Rust runtime library (boot path, slots, patch apply)
- `shorebird/` — CLI monorepo (release/patch/promote tooling, Dart)
- `engine/` — Flutter engine fork (updater integration hooks)

See REPO_MAP.md for the full analysis.
