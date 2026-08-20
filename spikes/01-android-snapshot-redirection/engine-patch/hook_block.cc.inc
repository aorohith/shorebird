// --- OTA spike: alternate Dart snapshot redirection ------------------------
//
// Mirrors the non-interpreter (`#else`) branch of Shorebird's
// `ConfigureShorebird()`: replace `Settings::application_library_path` with a
// single alternate `libapp.so` *before* `DartSnapshot::VMSnapshotFromSettings`
// resolves `kDartVmSnapshotData` / `kDartVmSnapshotInstructions` /
// `kDartIsolateSnapshotData` / `kDartIsolateSnapshotInstructions` out of it.
//
// Nothing else about snapshot loading changes: no new symbol names, no
// snapshot-format changes. `SearchMapping()` in runtime/dart_snapshot.cc
// dlopen()s each entry of `application_library_path` in order and takes the
// first one whose symbols resolve, so a single-entry list forces the
// alternate library and makes a bad path a loud failure rather than a silent
// fallback to the bundled snapshot.
//
// The alternate path is taken from whichever of these is set first:
//   1. the `OTA_SNAPSHOT_PATH` environment variable, set from the embedding
//      Activity via `android.system.Os.setenv()` before FlutterLoader
//      initialisation, or
//   2. the `debug.ota.snapshot_path` Android system property, settable with
//      `adb shell setprop debug.ota.snapshot_path /path/to/libapp.so`.
//
// Release-only, matching Shorebird. Debug/JIT builds do not link an AOT
// snapshot, so redirecting there would be meaningless.
#if FLUTTER_RELEASE

constexpr char kOtaSnapshotPathEnvVar[] = "OTA_SNAPSHOT_PATH";
constexpr char kOtaSnapshotPathSysProp[] = "debug.ota.snapshot_path";

std::string GetOtaSnapshotPath() {
  const char* from_env = std::getenv(kOtaSnapshotPathEnvVar);
  if (from_env != nullptr && from_env[0] != '\0') {
    return std::string(from_env);
  }
  char prop_value[PROP_VALUE_MAX] = {0};
  if (__system_property_get(kOtaSnapshotPathSysProp, prop_value) > 0) {
    return std::string(prop_value);
  }
  return std::string();
}

void MaybeRedirectApplicationLibraryPath(Settings& settings) {
  const std::string ota_path = GetOtaSnapshotPath();
  if (ota_path.empty()) {
    FML_LOG(INFO) << "OTA spike: no override set, using bundled libapp.so.";
    return;
  }
  if (!fml::IsFile(ota_path)) {
    FML_LOG(ERROR) << "OTA spike: override '" << ota_path
                   << "' is not a readable file, ignoring it.";
    return;
  }
  for (const std::string& original : settings.application_library_path) {
    FML_LOG(INFO) << "OTA spike: original application_library_path entry: "
                  << original;
  }
  FML_LOG(INFO) << "OTA spike: redirecting application_library_path to "
                << ota_path;
  settings.application_library_path.clear();
  settings.application_library_path.emplace_back(ota_path);
}

#endif  // FLUTTER_RELEASE

// --- end OTA spike ---------------------------------------------------------
