/// Compile-time build marker. The spike build script rewrites this single
/// literal between the two otherwise-identical release builds so that the only
/// difference between libapp_base.so and libapp_patch.so is the Dart code.
const String kBuildId = 'PATCH';
