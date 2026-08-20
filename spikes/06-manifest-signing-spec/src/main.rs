//! Spike CLI. Not a product surface — just enough to generate keys, produce the
//! committed test vectors, and eyeball canonical bytes by hand.

use std::path::{Path, PathBuf};

use ota_manifest::canonical::{canonical_bytes, canonical_hex, canonical_sha256};
use ota_manifest::encoding::b64url_encode;
use ota_manifest::manifest::{Manifest, SignedManifest};
use ota_manifest::signer::{
    generate_signing_key, public_key_of, sign_manifest, signing_key_from_b64url,
    signing_key_to_b64url, test_signing_key,
};
use ota_manifest::verifier::{verify_manifest, verifying_key_from_b64url};

const USAGE: &str = "\
ota_manifest — spike #6 manifest signing

USAGE:
  ota_manifest gen-keypair --out <prefix> [--test]
  ota_manifest canonicalize --manifest <file> [--hex]
  ota_manifest sign --key <file> --manifest <file> [--out <file>]
  ota_manifest verify --pubkey <file> --envelope <file>
  ota_manifest emit-vectors --out <dir>

NOTES:
  Keys are one line of unpadded base64url (32 raw bytes).
  --test derives the documented, reproducible TEST keypair instead of a random one.
";

fn main() {
    if let Err(err) = run() {
        eprintln!("error: {err}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let Some(command) = args.first() else {
        print!("{USAGE}");
        return Ok(());
    };

    match command.as_str() {
        "gen-keypair" => gen_keypair(&args),
        "canonicalize" => canonicalize(&args),
        "sign" => sign(&args),
        "verify" => verify(&args),
        "emit-vectors" => emit_vectors(&args),
        "-h" | "--help" | "help" => {
            print!("{USAGE}");
            Ok(())
        }
        other => Err(format!("unknown command {other:?}\n\n{USAGE}")),
    }
}

fn flag(args: &[String], name: &str) -> Option<String> {
    let index = args.iter().position(|a| a == name)?;
    args.get(index + 1).cloned()
}

fn required(args: &[String], name: &str) -> Result<String, String> {
    flag(args, name).ok_or_else(|| format!("missing required flag {name}"))
}

fn read_manifest(path: &str) -> Result<Manifest, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("reading {path}: {e}"))?;
    serde_json::from_str(&text).map_err(|e| format!("parsing {path}: {e}"))
}

fn read_key_line(path: &str) -> Result<String, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("reading {path}: {e}"))?;
    Ok(text.trim().to_string())
}

fn write(path: &Path, contents: impl AsRef<[u8]>) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("creating {parent:?}: {e}"))?;
    }
    std::fs::write(path, contents).map_err(|e| format!("writing {path:?}: {e}"))?;
    println!("wrote {}", path.display());
    Ok(())
}

fn gen_keypair(args: &[String]) -> Result<(), String> {
    let prefix = required(args, "--out")?;
    let use_test_key = args.iter().any(|a| a == "--test");
    let key = if use_test_key {
        test_signing_key()
    } else {
        generate_signing_key()
    };

    write(
        &PathBuf::from(format!("{prefix}_secret.key")),
        format!("{}\n", signing_key_to_b64url(&key)),
    )?;
    write(
        &PathBuf::from(format!("{prefix}_public.key")),
        format!("{}\n", b64url_encode(public_key_of(&key).as_bytes())),
    )?;
    Ok(())
}

fn canonicalize(args: &[String]) -> Result<(), String> {
    let manifest = read_manifest(&required(args, "--manifest")?)?;
    if args.iter().any(|a| a == "--hex") {
        println!("{}", canonical_hex(&manifest).map_err(|e| e.to_string())?);
    } else {
        let bytes = canonical_bytes(&manifest).map_err(|e| e.to_string())?;
        println!("{}", String::from_utf8_lossy(&bytes));
    }
    Ok(())
}

fn sign(args: &[String]) -> Result<(), String> {
    let manifest = read_manifest(&required(args, "--manifest")?)?;
    let key = signing_key_from_b64url(&read_key_line(&required(args, "--key")?)?)
        .map_err(|e| e.to_string())?;
    let envelope = sign_manifest(&manifest, &key).map_err(|e| e.to_string())?;
    let json = serde_json::to_string_pretty(&envelope).map_err(|e| e.to_string())?;

    match flag(args, "--out") {
        Some(path) => write(&PathBuf::from(path), format!("{json}\n"))?,
        None => println!("{json}"),
    }
    Ok(())
}

fn verify(args: &[String]) -> Result<(), String> {
    let envelope_path = required(args, "--envelope")?;
    let text = std::fs::read_to_string(&envelope_path)
        .map_err(|e| format!("reading {envelope_path}: {e}"))?;
    let envelope: SignedManifest =
        serde_json::from_str(&text).map_err(|e| format!("parsing {envelope_path}: {e}"))?;
    let key = verifying_key_from_b64url(&read_key_line(&required(args, "--pubkey")?)?)
        .map_err(|e| e.to_string())?;

    verify_manifest(&envelope, &key).map_err(|e| e.to_string())?;
    println!("OK: signature valid and manifest unexpired");
    Ok(())
}

/// Regenerates every committed vector from the two hand-written input manifests.
/// Deterministic: Ed25519 signatures and the TEST key derivation both are.
fn emit_vectors(args: &[String]) -> Result<(), String> {
    let dir = PathBuf::from(required(args, "--out")?);
    let key = test_signing_key();

    write(
        &dir.join("test_public_key.txt"),
        format!("{}\n", b64url_encode(public_key_of(&key).as_bytes())),
    )?;

    for (input, stem) in [
        ("manifest_001.json", "001"),
        ("manifest_002_nfd.json", "002"),
    ] {
        let manifest = read_manifest(dir.join(input).to_str().unwrap())?;
        let bytes = canonical_bytes(&manifest).map_err(|e| e.to_string())?;

        // Rule 3 / ambiguity #4: the raw canonical line, no trailing newline.
        write(&dir.join(format!("canonical_{stem}.txt")), &bytes)?;
        write(
            &dir.join(format!("canonical_{stem}.hex.txt")),
            format!("{}\n", canonical_hex(&manifest).map_err(|e| e.to_string())?),
        )?;
        write(
            &dir.join(format!("canonical_{stem}.sha256.txt")),
            format!(
                "{}\n",
                canonical_sha256(&manifest).map_err(|e| e.to_string())?
            ),
        )?;

        let envelope = sign_manifest(&manifest, &key).map_err(|e| e.to_string())?;
        write(
            &dir.join(format!("signed_{stem}.json")),
            format!(
                "{}\n",
                serde_json::to_string_pretty(&envelope).map_err(|e| e.to_string())?
            ),
        )?;
    }
    Ok(())
}
