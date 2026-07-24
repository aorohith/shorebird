use anyhow::{bail, Result};
use clap::{Parser, Subcommand};
use ota_patch_tool::{
    apply_patch_files, make_patch_files, sha256_file, verify_roundtrip_files, ZSTD_MAGIC,
};
use std::path::PathBuf;

#[derive(Parser)]
#[command(name = "ota_patch_tool", about = "bidiff + zstd patch pipeline (Spike #4)")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// bidiff older -> newer, zstd-compress, write patch.
    MakePatch {
        #[arg(long)]
        older: PathBuf,
        #[arg(long)]
        newer: PathBuf,
        #[arg(long)]
        out: PathBuf,
    },
    /// zstd-decompress a patch and bipatch it against base.
    ApplyPatch {
        #[arg(long)]
        base: PathBuf,
        #[arg(long)]
        patch: PathBuf,
        #[arg(long)]
        out: PathBuf,
    },
    /// make-patch + apply-patch + SHA-256 comparison, in memory.
    VerifyRoundtrip {
        #[arg(long)]
        older: PathBuf,
        #[arg(long)]
        newer: PathBuf,
    },
}

fn main() -> Result<()> {
    match Cli::parse().command {
        Command::MakePatch { older, newer, out } => {
            let newer_size = std::fs::metadata(&newer)?.len();
            let patch_size = make_patch_files(&older, &newer, &out)?;
            let magic = std::fs::read(&out)?;
            println!("patch:  {} ({} bytes)", out.display(), patch_size);
            println!("newer:  {} bytes", newer_size);
            println!(
                "ratio:  {:.4}% of newer",
                (patch_size as f64 / newer_size.max(1) as f64) * 100.0
            );
            println!(
                "magic:  {:02x?} (zstd {})",
                &magic[..4.min(magic.len())],
                if magic.len() >= 4 && magic[..4] == ZSTD_MAGIC {
                    "OK"
                } else {
                    "MISMATCH"
                }
            );
        }
        Command::ApplyPatch { base, patch, out } => {
            let written = apply_patch_files(&base, &patch, &out)?;
            println!("wrote:  {} ({} bytes)", out.display(), written);
            println!("sha256: {}", sha256_file(&out)?);
        }
        Command::VerifyRoundtrip { older, newer } => {
            let report = verify_roundtrip_files(&older, &newer)?;
            println!("older:     {} bytes", report.older_size);
            println!("newer:     {} bytes", report.newer_size);
            println!(
                "patch:     {} bytes ({:.4}% of newer)",
                report.patch_size,
                report.ratio_percent()
            );
            println!(
                "zstd magic: {}",
                if report.zstd_magic_ok { "OK" } else { "MISSING" }
            );
            println!("sha256 newer:    {}", report.newer_sha256);
            println!("sha256 restored: {}", report.restored_sha256);
            if !report.matches() {
                bail!("roundtrip MISMATCH");
            }
            println!("roundtrip: MATCH");
        }
    }
    Ok(())
}
