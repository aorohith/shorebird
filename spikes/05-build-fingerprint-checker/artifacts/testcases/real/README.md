# Real-build test cases

Four Android builds of the same test app, differing in exactly one dimension each:

| Case | Differs from `base` by | Expected verdict |
|---|---|---|
| `twin` | nothing — rebuilt from identical source | PASS |
| `dep` | one dependency version bumped | FAIL on `pubspec_lock` |
| `plugin` | one Flutter plugin added | FAIL on `plugin_registrant` |

Each directory keeps the two text inputs the checker actually reads — `pubspec.lock` and
`build_meta.json`. The `app-release.apk` binaries are deliberately **not** tracked in git; they
are build output, and the root `.gitignore` excludes `*.apk`.

The test suite does not depend on these APKs. It builds its own fixtures via
`lib/src/testing/fixture_builder.dart`, so `dart test` is green on a fresh clone.

To regenerate the APKs for a manual end-to-end run against real Android artifacts:

```bash
../../../tool/build_sdk_bump_apk.sh
```

Then point the CLI at a pair, for example:

```bash
dart run bin/fingerprint_checker.dart compare \
  --release base/app-release.apk --candidate twin/app-release.apk
```
