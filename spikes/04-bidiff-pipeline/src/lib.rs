use anyhow::{anyhow, Context, Result};
use std::fs;
use std::io::{BufReader, BufWriter, Cursor, Read, Seek, Write};
use std::path::Path;

/// First four bytes of every zstd frame.
pub const ZSTD_MAGIC: [u8; 4] = [0x28, 0xB5, 0x2F, 0xFD];

/// bidiff `older` -> `newer`, zstd-compressing the diff stream on the way out.
///
/// Mirrors `make_patch` in `updater/patch/src/lib.rs`, except errors are
/// returned instead of panicking.
pub fn make_patch<WS>(older: Vec<u8>, newer: Vec<u8>, patch: &mut WS) -> Result<()>
where
    WS: Write + Seek,
{
    use bidiff::DiffParams;
    use comde::com::Compressor;
    use comde::zstd::ZstdCompressor;

    let (mut patch_r, mut patch_w) = pipe::pipe();
    let diff_params = DiffParams::new(1, None).map_err(|e| anyhow!("bad diff params: {e}"))?;
    let differ = std::thread::spawn(move || {
        bidiff::simple_diff_with_params(&older[..], &newer[..], &mut patch_w, &diff_params)
    });

    let compressor = ZstdCompressor::new();
    let mut compatch_w = BufWriter::new(patch);
    compressor
        .compress(&mut compatch_w, &mut patch_r)
        .context("compressing patch stream")?;
    compatch_w.flush().context("flushing patch stream")?;

    differ
        .join()
        .map_err(|_| anyhow!("bidiff thread panicked"))?
        .context("bidiff failed")?;
    Ok(())
}

pub fn make_patch_files(older_path: &Path, newer_path: &Path, out_path: &Path) -> Result<u64> {
    let older = fs::read(older_path)
        .with_context(|| format!("reading older file {}", older_path.display()))?;
    let newer = fs::read(newer_path)
        .with_context(|| format!("reading newer file {}", newer_path.display()))?;

    let mut buf = Cursor::new(Vec::new());
    make_patch(older, newer, &mut buf)?;
    let bytes = buf.into_inner();

    fs::write(out_path, &bytes)
        .with_context(|| format!("writing patch to {}", out_path.display()))?;
    Ok(bytes.len() as u64)
}

/// zstd-decompress `patch` on a worker thread and stream it through
/// `bipatch::Reader` against `base`, mirroring `inflate()` in
/// `updater/library/src/updater.rs`.
pub fn apply_patch<RS, R, W>(base: RS, patch: R, out: &mut W) -> Result<u64>
where
    RS: Read + Seek,
    R: Read + Send + 'static,
    W: Write,
{
    use comde::de::Decompressor;
    use comde::zstd::ZstdDecompressor;

    let (patch_r, patch_w) = pipe::pipe();
    let decompressor = ZstdDecompressor::new();
    let decompress = std::thread::spawn(move || decompressor.copy(patch, patch_w));

    let mut reader = match bipatch::Reader::new(patch_r, base) {
        Ok(r) => r,
        Err(e) => {
            let decompress_err = match decompress.join() {
                Ok(Ok(_)) => None,
                Ok(Err(e)) => Some(e),
                Err(_) => None,
            };
            return Err(e).with_context(|| match decompress_err {
                Some(d) => format!("initializing bipatch reader (decompressor also failed: {d})"),
                None => "initializing bipatch reader".to_string(),
            });
        }
    };

    let written = std::io::copy(&mut reader, out).context("streaming patched output")?;

    decompress
        .join()
        .map_err(|_| anyhow!("decompression thread panicked"))?
        .context("zstd decompression failed")?;
    Ok(written)
}

pub fn apply_patch_files(base_path: &Path, patch_path: &Path, out_path: &Path) -> Result<u64> {
    let base = BufReader::new(
        fs::File::open(base_path)
            .with_context(|| format!("opening base file {}", base_path.display()))?,
    );
    let patch = BufReader::new(
        fs::File::open(patch_path)
            .with_context(|| format!("opening patch file {}", patch_path.display()))?,
    );
    let mut out = BufWriter::new(
        fs::File::create(out_path)
            .with_context(|| format!("creating output file {}", out_path.display()))?,
    );

    let written = apply_patch(base, patch, &mut out)?;
    out.flush().context("flushing output file")?;
    Ok(written)
}

pub fn sha256_bytes(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hex::encode(hasher.finalize())
}

pub fn sha256_file(path: &Path) -> Result<String> {
    use sha2::{Digest, Sha256};
    let mut file =
        fs::File::open(path).with_context(|| format!("opening {} for hashing", path.display()))?;
    let mut hasher = Sha256::new();
    std::io::copy(&mut file, &mut hasher).context("hashing file")?;
    Ok(hex::encode(hasher.finalize()))
}

#[derive(Debug, Clone)]
pub struct RoundtripReport {
    pub older_size: u64,
    pub newer_size: u64,
    pub patch_size: u64,
    pub newer_sha256: String,
    pub restored_sha256: String,
    pub zstd_magic_ok: bool,
}

impl RoundtripReport {
    pub fn matches(&self) -> bool {
        self.newer_sha256 == self.restored_sha256
    }

    /// Patch size as a percentage of the newer file's size.
    pub fn ratio_percent(&self) -> f64 {
        if self.newer_size == 0 {
            return 0.0;
        }
        (self.patch_size as f64 / self.newer_size as f64) * 100.0
    }
}

pub fn verify_roundtrip_bytes(older: Vec<u8>, newer: Vec<u8>) -> Result<RoundtripReport> {
    let older_size = older.len() as u64;
    let newer_size = newer.len() as u64;
    let newer_sha256 = sha256_bytes(&newer);

    let mut patch = Cursor::new(Vec::new());
    make_patch(older.clone(), newer, &mut patch)?;
    let patch = patch.into_inner();
    let zstd_magic_ok = patch.len() >= 4 && patch[..4] == ZSTD_MAGIC;

    let mut restored = Vec::new();
    apply_patch(Cursor::new(older), Cursor::new(patch.clone()), &mut restored)?;

    Ok(RoundtripReport {
        older_size,
        newer_size,
        patch_size: patch.len() as u64,
        newer_sha256,
        restored_sha256: sha256_bytes(&restored),
        zstd_magic_ok,
    })
}

pub fn verify_roundtrip_files(older_path: &Path, newer_path: &Path) -> Result<RoundtripReport> {
    let older = fs::read(older_path)
        .with_context(|| format!("reading older file {}", older_path.display()))?;
    let newer = fs::read(newer_path)
        .with_context(|| format!("reading newer file {}", newer_path.display()))?;
    verify_roundtrip_bytes(older, newer)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Byte-for-byte equivalence with the reference test in
    /// `updater/patch/src/lib.rs`, which locks in the diff params and the
    /// zstd compression level Shorebird ships.
    #[test]
    fn make_patch_matches_shorebird_reference_bytes() {
        let mut patch = Cursor::new(Vec::new());
        make_patch(b"hello world".to_vec(), b"hello world!".to_vec(), &mut patch).unwrap();
        assert_eq!(
            patch.into_inner(),
            vec![
                40, 181, 47, 253, 0, 128, 157, 0, 0, 104, 223, 177, 0, 0, 0, 16, 0, 0, 11, 0, 1,
                33, 0, 1, 0, 27, 64, 2
            ]
        );
    }

    #[test]
    fn roundtrip_small_strings() {
        let report =
            verify_roundtrip_bytes(b"hello world".to_vec(), b"hello world!".to_vec()).unwrap();
        assert!(report.zstd_magic_ok, "patch must start with zstd magic");
        assert!(
            report.matches(),
            "sha mismatch: {} != {}",
            report.newer_sha256,
            report.restored_sha256
        );
        assert_eq!(report.newer_size, 12);
    }

    /// Empty → empty is the extreme identical-files case from the runbook.
    /// Still produces a valid zstd-framed patch that restores to zero bytes.
    #[test]
    fn empty_files_roundtrip() {
        let report = verify_roundtrip_bytes(Vec::new(), Vec::new()).unwrap();
        assert!(report.zstd_magic_ok);
        assert!(report.matches());
        assert_eq!(report.newer_size, 0);
        assert!(report.patch_size > 0, "empty diff still needs a zstd frame");
    }

    /// Identical inputs still produce a non-empty patch: bidiff emits its
    /// 8-byte header plus a single "copy everything" control record, and the
    /// zstd frame adds its own header/checksum on top.
    #[test]
    fn identical_files_produce_minimal_patch() {
        let data = b"the quick brown fox jumps over the lazy dog".to_vec();
        let report = verify_roundtrip_bytes(data.clone(), data.clone()).unwrap();
        assert!(report.zstd_magic_ok);
        assert!(report.matches());
        assert!(
            report.patch_size < data.len() as u64,
            "patch ({} b) should be smaller than the input ({} b)",
            report.patch_size,
            data.len()
        );
        eprintln!(
            "identical-files patch: {} bytes for {} bytes of input",
            report.patch_size,
            data.len()
        );
    }

    #[test]
    fn large_file_small_delta_has_tiny_patch() {
        let older: Vec<u8> = (0..16 * 1024 * 1024).map(|i| (i % 251) as u8).collect();
        let mut newer = older.clone();
        newer[8_000_000..8_004_096].copy_from_slice(&[0xAB; 4096]);

        let report = verify_roundtrip_bytes(older, newer).unwrap();
        assert!(report.zstd_magic_ok);
        assert!(report.matches());
        assert!(
            report.ratio_percent() < 1.0,
            "expected patch < 1% of newer file, got {:.4}% ({} b / {} b)",
            report.ratio_percent(),
            report.patch_size,
            report.newer_size
        );
        eprintln!(
            "large-file patch: {} bytes vs {} bytes newer ({:.4}%)",
            report.patch_size,
            report.newer_size,
            report.ratio_percent()
        );
    }

    #[test]
    fn patch_and_apply_via_files() {
        let dir = tempfile::tempdir().unwrap();
        let older_path = dir.path().join("older.bin");
        let newer_path = dir.path().join("newer.bin");
        let patch_path = dir.path().join("test.patch");
        let restored_path = dir.path().join("restored.bin");

        let older: Vec<u8> = (0..256u32).flat_map(|_| 0..=255u8).collect();
        let mut newer = older.clone();
        newer[1000..1064].copy_from_slice(b"PATCHEDPATCHEDPATCHEDPATCHEDPATCHEDPATCHEDPATCHEDPATCHEDPATCHED!");
        fs::write(&older_path, &older).unwrap();
        fs::write(&newer_path, &newer).unwrap();

        make_patch_files(&older_path, &newer_path, &patch_path).unwrap();
        let patch_bytes = fs::read(&patch_path).unwrap();
        assert_eq!(patch_bytes[..4], ZSTD_MAGIC);

        apply_patch_files(&older_path, &patch_path, &restored_path).unwrap();
        assert_eq!(
            sha256_file(&newer_path).unwrap(),
            sha256_file(&restored_path).unwrap()
        );
    }
}
