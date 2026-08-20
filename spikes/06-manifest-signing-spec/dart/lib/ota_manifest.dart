/// Client-side verification of OTA update manifests.
///
/// This package implements the manifest and signing spec from the sibling
/// RUNBOOK.md, independently of the Rust implementation in ../src. The two
/// agree on the committed golden vectors in ../tests/vectors, which is the
/// evidence that the spec is a spec rather than a description of one program.
library;

export 'src/canonical.dart' show canonicalize, canonicalJsonString;
export 'src/manifest.dart' show Manifest, ManifestFormatException;
export 'src/verifier.dart'
    show
        ManifestVerifier,
        SignedManifest,
        VerificationException,
        VerificationFailure,
        decodeBase64Url;
