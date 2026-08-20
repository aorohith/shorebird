//! On-disk data model for the boot canary.
//!
//! Deliberately smaller than Shorebird's `cache/lifecycle.rs`: a patch is
//! either `Installed` (bootable) or `Bad` (tombstoned forever, within this
//! release). Download/install progress is out of scope for this spike.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// Patch number within a release. Identity lives here rather than in the
/// artifact path so a `Bad` tombstone keeps meaning after the artifact
/// file is deleted.
pub type PatchId = u32;

/// Per-patch record, persisted at `{root}/patches/{id}/state.json`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum PatchState {
    /// Artifact is on disk and the patch is a legal boot target.
    Installed { artifact_path: PathBuf },
    /// Tombstone. Never booted again for this release, and never
    /// overwritten by a re-install (see [`crate::decide::decide_install`]).
    /// `artifact_path` is retained for diagnostics only.
    Bad {
        reason: BadReason,
        artifact_path: Option<PathBuf>,
        marked_at: u64,
    },
}

impl PatchState {
    pub fn is_installed(&self) -> bool {
        matches!(self, PatchState::Installed { .. })
    }

    pub fn is_bad(&self) -> bool {
        matches!(self, PatchState::Bad { .. })
    }

    pub fn artifact_path(&self) -> Option<&Path> {
        match self {
            PatchState::Installed { artifact_path } => Some(artifact_path),
            PatchState::Bad { artifact_path, .. } => artifact_path.as_deref(),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum BadReason {
    /// Breadcrumb was still set at the next `init()` — the prior process
    /// died between `report_launch_start` and `report_launch_success`.
    BootCrash,
    /// The engine explicitly called `report_launch_failure`.
    ReportedLaunchFailure,
}

/// Per-release pointers, persisted at `{root}/pointers.json`.
///
/// Mirrors `ReleasePointers` in `updater/library/src/cache/lifecycle.rs`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pointers {
    /// Boot target for the next launch. `None` means the bundled base
    /// release. Only ever set to a patch that was `Installed` at the time
    /// of writing — resolution re-checks that on every boot.
    pub next_boot: Option<PatchId>,

    /// Most recent patch that completed a full boot cycle on this device.
    /// The *only* rollback target we will ever consider besides base.
    pub last_booted: Option<PatchId>,

    /// Boot-in-progress breadcrumb. Set by `report_launch_start`, cleared
    /// by `report_launch_success` / `report_launch_failure`. Still set at
    /// `init()` means the prior boot crashed.
    pub currently_booting: Option<PatchId>,

    /// Unix seconds when `currently_booting` was set. Diagnostics only —
    /// no decision reads it (see README "Not covered").
    pub boot_started_at: Option<u64>,
}

/// Where the engine should load its Dart snapshot from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BootTarget {
    /// The `libapp.so` bundled in the APK. Always available, never
    /// tombstoned, never breadcrumbed.
    Base,
    Patch {
        id: PatchId,
        artifact_path: PathBuf,
    },
}

impl BootTarget {
    pub fn patch_id(&self) -> Option<PatchId> {
        match self {
            BootTarget::Base => None,
            BootTarget::Patch { id, .. } => Some(*id),
        }
    }

    /// The path the engine should hand to `application_library_path`, or
    /// `None` to keep the bundled snapshot. This is the spike runbook's
    /// `ota_next_boot_path()`.
    pub fn artifact_path(&self) -> Option<&Path> {
        match self {
            BootTarget::Base => None,
            BootTarget::Patch { artifact_path, .. } => Some(artifact_path),
        }
    }

    pub fn is_base(&self) -> bool {
        matches!(self, BootTarget::Base)
    }
}

/// A complete in-memory view of everything the state machine reads.
///
/// Every decision in [`crate::decide`] is a function of a `Snapshot` (plus
/// a clock and the caller's inputs), which is what makes the core testable
/// with no filesystem at all.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Snapshot {
    pub pointers: Pointers,
    /// Patch records that exist on disk. A patch absent from this map is
    /// "unknown" — never bootable, and (unlike `Bad`) re-installable.
    pub patches: BTreeMap<PatchId, PatchState>,
}

impl Snapshot {
    pub fn state_of(&self, id: PatchId) -> Option<&PatchState> {
        self.patches.get(&id)
    }

    /// `Some(target)` only when `id` has an `Installed` record. A `Bad`
    /// tombstone, an unreadable record, or no record at all all yield
    /// `None`, which is what keeps a tombstoned patch off every code path
    /// that could boot it.
    pub fn bootable(&self, id: PatchId) -> Option<BootTarget> {
        match self.state_of(id) {
            Some(PatchState::Installed { artifact_path }) => Some(BootTarget::Patch {
                id,
                artifact_path: artifact_path.clone(),
            }),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bootable_is_none_for_bad_patch() {
        let mut snapshot = Snapshot::default();
        snapshot.patches.insert(
            1,
            PatchState::Bad {
                reason: BadReason::BootCrash,
                artifact_path: Some("/tmp/libapp_patch.so".into()),
                marked_at: 10,
            },
        );
        assert_eq!(snapshot.bootable(1), None);
    }

    #[test]
    fn bootable_is_none_for_unknown_patch() {
        assert_eq!(Snapshot::default().bootable(9), None);
    }

    #[test]
    fn bootable_returns_artifact_path_for_installed_patch() {
        let mut snapshot = Snapshot::default();
        snapshot.patches.insert(
            1,
            PatchState::Installed {
                artifact_path: "/tmp/libapp_patch.so".into(),
            },
        );
        assert_eq!(
            snapshot.bootable(1),
            Some(BootTarget::Patch {
                id: 1,
                artifact_path: "/tmp/libapp_patch.so".into(),
            })
        );
    }

    #[test]
    fn base_target_has_no_patch_id_and_no_path() {
        assert_eq!(BootTarget::Base.patch_id(), None);
        assert_eq!(BootTarget::Base.artifact_path(), None);
        assert!(BootTarget::Base.is_base());
    }
}
