//! Atomic JSON persistence for the boot canary.
//!
//! Layout under `{root}/`:
//!
//! ```text
//! pointers.json
//! patches/{id}/state.json
//! ```
//!
//! Writes always go to a sibling `*.tmp` file and then `rename` into place so a
//! crash mid-write cannot leave a truncated `pointers.json` that would look
//! like a clean boot on the next launch.

use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Write};
use std::path::{Path, PathBuf};

use serde::de::DeserializeOwned;
use serde::Serialize;

use crate::model::{PatchId, Pointers, Snapshot};

/// Errors from loading or committing canary state.
#[derive(Debug)]
pub enum StoreError {
    Io {
        path: PathBuf,
        source: std::io::Error,
    },
    Corrupt {
        path: PathBuf,
        source: serde_json::Error,
    },
}

impl std::fmt::Display for StoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            StoreError::Io { path, source } => {
                write!(f, "I/O error at {}: {source}", path.display())
            }
            StoreError::Corrupt { path, source } => {
                write!(f, "corrupt JSON at {}: {source}", path.display())
            }
        }
    }
}

impl std::error::Error for StoreError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            StoreError::Io { source, .. } => Some(source),
            StoreError::Corrupt { source, .. } => Some(source),
        }
    }
}

/// Filesystem-backed canary store rooted at `root`.
#[derive(Clone, Debug)]
pub struct Store {
    root: PathBuf,
}

impl Store {
    pub fn open(root: impl Into<PathBuf>) -> Self {
        Store { root: root.into() }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn pointers_path(&self) -> PathBuf {
        self.root.join("pointers.json")
    }

    fn patch_state_path(&self, id: PatchId) -> PathBuf {
        self.root
            .join("patches")
            .join(id.to_string())
            .join("state.json")
    }

    /// Load the full in-memory snapshot. Missing `pointers.json` yields
    /// defaults (first launch). Corrupt JSON is an error — never treated as
    /// a clean boot, which would silently drop a surviving breadcrumb.
    pub fn load(&self) -> Result<Snapshot, StoreError> {
        let pointers = if self.pointers_path().exists() {
            read_json(&self.pointers_path())?
        } else {
            Pointers::default()
        };

        let mut patches = std::collections::BTreeMap::new();
        let patches_dir = self.root.join("patches");
        if patches_dir.is_dir() {
            for entry in fs::read_dir(&patches_dir).map_err(|source| StoreError::Io {
                path: patches_dir.clone(),
                source,
            })? {
                let entry = entry.map_err(|source| StoreError::Io {
                    path: patches_dir.clone(),
                    source,
                })?;
                let name = entry.file_name();
                let Some(id_str) = name.to_str() else {
                    continue;
                };
                let Ok(id) = id_str.parse::<PatchId>() else {
                    continue;
                };
                let state_path = self.patch_state_path(id);
                if state_path.exists() {
                    patches.insert(id, read_json(&state_path)?);
                }
            }
        }

        Ok(Snapshot { pointers, patches })
    }

    /// Persist `snapshot` atomically: each file is written to `*.tmp` then
    /// renamed. Removes patch records that are no longer present in
    /// `snapshot.patches`.
    pub fn commit(&self, snapshot: &Snapshot) -> Result<(), StoreError> {
        fs::create_dir_all(&self.root).map_err(|source| StoreError::Io {
            path: self.root.clone(),
            source,
        })?;

        write_json_atomic(&self.pointers_path(), &snapshot.pointers)?;

        for (&id, state) in &snapshot.patches {
            let path = self.patch_state_path(id);
            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent).map_err(|source| StoreError::Io {
                    path: parent.to_path_buf(),
                    source,
                })?;
            }
            write_json_atomic(&path, state)?;
        }

        // Drop tombstones/install records that the decision core removed.
        let patches_dir = self.root.join("patches");
        if patches_dir.is_dir() {
            for entry in fs::read_dir(&patches_dir).map_err(|source| StoreError::Io {
                path: patches_dir.clone(),
                source,
            })? {
                let entry = entry.map_err(|source| StoreError::Io {
                    path: patches_dir.clone(),
                    source,
                })?;
                let name = entry.file_name();
                let Some(id_str) = name.to_str() else {
                    continue;
                };
                let Ok(id) = id_str.parse::<PatchId>() else {
                    continue;
                };
                if !snapshot.patches.contains_key(&id) {
                    let dir = entry.path();
                    fs::remove_dir_all(&dir).map_err(|source| StoreError::Io {
                        path: dir,
                        source,
                    })?;
                }
            }
        }

        Ok(())
    }
}

fn temp_sibling_path(path: &Path) -> PathBuf {
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("state");
    path.with_file_name(format!("{file_name}.tmp"))
}

/// Write `value` as pretty JSON via `{path}.tmp` + rename.
pub fn write_json_atomic<S: Serialize>(path: &Path, value: &S) -> Result<(), StoreError> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|source| StoreError::Io {
            path: parent.to_path_buf(),
            source,
        })?;
    }

    let temp_path = temp_sibling_path(path);
    let file = File::create(&temp_path).map_err(|source| StoreError::Io {
        path: temp_path.clone(),
        source,
    })?;

    if let Err(err) = serialize_and_flush(value, file) {
        let _ = fs::remove_file(&temp_path);
        return Err(StoreError::Corrupt {
            path: temp_path,
            source: err,
        });
    }

    fs::rename(&temp_path, path).map_err(|source| StoreError::Io {
        path: temp_path,
        source,
    })?;
    Ok(())
}

fn serialize_and_flush<S: Serialize, W: Write>(
    value: &S,
    writer: W,
) -> Result<(), serde_json::Error> {
    let mut buf_writer = BufWriter::new(writer);
    serde_json::to_writer_pretty(&mut buf_writer, value)?;
    // Surface flush errors instead of letting BufWriter::Drop swallow them.
    buf_writer
        .into_inner()
        .map_err(|e| serde_json::Error::io(e.into_error()))?;
    Ok(())
}

fn read_json<D: DeserializeOwned>(path: &Path) -> Result<D, StoreError> {
    let file = File::open(path).map_err(|source| StoreError::Io {
        path: path.to_path_buf(),
        source,
    })?;
    let reader = BufReader::new(file);
    serde_json::from_reader(reader).map_err(|source| StoreError::Corrupt {
        path: path.to_path_buf(),
        source,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{BadReason, PatchState, Pointers};

    fn installed(id: PatchId) -> PatchState {
        PatchState::Installed {
            artifact_path: format!("/data/app/libapp_patch_{id}.so").into(),
        }
    }

    #[test]
    fn load_missing_root_yields_default_snapshot() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path().join("ota_spike"));
        let snapshot = store.load().unwrap();
        assert_eq!(snapshot, Snapshot::default());
    }

    #[test]
    fn commit_then_load_roundtrips_pointers_and_patches() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path());

        let mut snapshot = Snapshot::default();
        snapshot.pointers = Pointers {
            next_boot: Some(1),
            last_booted: None,
            currently_booting: Some(1),
            boot_started_at: Some(1_700_000_000),
        };
        snapshot.patches.insert(1, installed(1));

        store.commit(&snapshot).unwrap();
        assert_eq!(store.load().unwrap(), snapshot);
        assert!(store.pointers_path().exists());
        assert!(!store
            .pointers_path()
            .with_file_name("pointers.json.tmp")
            .exists());
    }

    #[test]
    fn atomic_write_leaves_no_tmp_sibling_after_success() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("pointers.json");
        let pointers = Pointers {
            next_boot: Some(2),
            ..Default::default()
        };
        write_json_atomic(&path, &pointers).unwrap();
        assert!(path.exists());
        assert!(!dir.path().join("pointers.json.tmp").exists());
        let loaded: Pointers = read_json(&path).unwrap();
        assert_eq!(loaded, pointers);
    }

    #[test]
    fn atomic_overwrite_preserves_prior_bytes_until_rename() {
        // Simulate the critical property: destination is never truncated by
        // File::create. We write v1, then overwrite with v2, and confirm the
        // final file is complete v2 JSON (not empty / partial).
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("pointers.json");

        let v1 = Pointers {
            currently_booting: Some(1),
            boot_started_at: Some(10),
            ..Default::default()
        };
        write_json_atomic(&path, &v1).unwrap();

        let v2 = Pointers {
            currently_booting: None,
            boot_started_at: None,
            last_booted: Some(1),
            next_boot: Some(1),
        };
        write_json_atomic(&path, &v2).unwrap();

        let raw = fs::read_to_string(&path).unwrap();
        assert!(!raw.is_empty());
        let loaded: Pointers = serde_json::from_str(&raw).unwrap();
        assert_eq!(loaded, v2);
        assert!(serde_json::from_str::<Pointers>(&raw).is_ok());
    }

    #[test]
    fn corrupt_pointers_json_is_an_error_not_a_clean_default() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path());
        fs::write(store.pointers_path(), b"{not json").unwrap();

        let err = store.load().unwrap_err();
        assert!(
            matches!(err, StoreError::Corrupt { .. }),
            "expected Corrupt, got {err}"
        );
        assert!(err.to_string().contains("corrupt JSON"));
    }

    #[test]
    fn corrupt_patch_state_is_an_error() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path());
        let path = store.patch_state_path(7);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, b"[]").unwrap();

        // pointers missing → defaults, but patch state is corrupt.
        let err = store.load().unwrap_err();
        assert!(matches!(err, StoreError::Corrupt { .. }));
    }

    #[test]
    fn commit_removes_patch_dirs_no_longer_in_snapshot() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path());

        let mut snapshot = Snapshot::default();
        snapshot.patches.insert(1, installed(1));
        snapshot.patches.insert(2, installed(2));
        store.commit(&snapshot).unwrap();
        assert!(store.patch_state_path(2).exists());

        snapshot.patches.remove(&2);
        store.commit(&snapshot).unwrap();
        assert!(!store.root.join("patches/2").exists());
        assert!(store.patch_state_path(1).exists());
    }

    #[test]
    fn commit_persists_tombstones() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path());

        let mut snapshot = Snapshot::default();
        snapshot.patches.insert(
            1,
            PatchState::Bad {
                reason: BadReason::BootCrash,
                artifact_path: Some("/data/app/libapp_patch_1.so".into()),
                marked_at: 99,
            },
        );
        store.commit(&snapshot).unwrap();

        let loaded = store.load().unwrap();
        assert!(loaded.state_of(1).unwrap().is_bad());
    }

    #[test]
    fn crash_recovery_decision_survives_commit_and_reload() {
        use crate::decide::decide_init;

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path());

        let mut before = Snapshot::default();
        before.pointers = Pointers {
            next_boot: Some(1),
            currently_booting: Some(1),
            boot_started_at: Some(50),
            ..Default::default()
        };
        before.patches.insert(1, installed(1));
        store.commit(&before).unwrap();

        let loaded = store.load().unwrap();
        let outcome = decide_init(100, &loaded);
        store.commit(&outcome.next).unwrap();

        let after = store.load().unwrap();
        assert!(after.state_of(1).unwrap().is_bad());
        assert_eq!(after.pointers.currently_booting, None);
        assert_eq!(after.pointers.next_boot, None);
    }
}
