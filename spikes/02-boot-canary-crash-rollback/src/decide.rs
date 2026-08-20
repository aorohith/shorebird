//! The pure core of the boot canary.
//!
//! Every function here has the shape
//! `(clock, &Snapshot, caller inputs) -> Outcome<Decision>`: no filesystem,
//! no globals, no time source. `Outcome::next` is the state the caller must
//! persist; `Outcome::decision` is the value the engine acts on and the
//! value tests assert against.
//!
//! The I/O layer ([`crate::store`]) exists only to load a
//! `Snapshot`, call one of these, and write the diff back.

use crate::model::{BadReason, BootTarget, PatchId, PatchState, Snapshot};

#[cfg(test)]
use crate::model::Pointers;

/// A decision plus the state the caller must persist to enact it.
///
/// `next` is a whole desired `Snapshot` rather than a mutation list so the
/// caller can diff it against what it read; see [`crate::store::Store::commit`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Outcome<D> {
    pub decision: D,
    pub next: Snapshot,
}

impl<D> Outcome<D> {
    fn unchanged(decision: D, before: &Snapshot) -> Self {
        Outcome {
            decision,
            next: before.clone(),
        }
    }
}

/// Result of crash recovery at process start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Recovery {
    /// No breadcrumb on disk: the previous process either booted cleanly,
    /// never loaded a patch, or never ran at all.
    Clean,
    /// A breadcrumb survived a process death. `crashed` is tombstoned and
    /// we boot `fallback` from now on.
    RolledBack {
        crashed: PatchId,
        reason: BadReason,
        /// Copied out of the breadcrumb for logging/telemetry only.
        boot_started_at: Option<u64>,
        fallback: BootTarget,
    },
}

/// Result of `report_launch_start`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LaunchStart {
    /// Breadcrumb written. If the process dies before `report_launch_success`,
    /// the next `init()` tombstones this patch.
    Armed { patch: PatchId, at: u64 },
    /// The engine is loading the bundled base snapshot. No breadcrumb: base
    /// has no fallback and must never be tombstoned.
    SkippedBaseRelease,
    /// Same patch, breadcrumb already set — a duplicate call inside one
    /// process. Idempotent no-op; this is the Rust-side backstop for the
    /// C++ `std::once_flag`.
    AlreadyArmed { patch: PatchId },
    /// Something is inconsistent. No breadcrumb is written, so the worst
    /// case is "we fail to detect a crash", never "we tombstone a patch we
    /// weren't booting".
    Refused(RefuseReason),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RefuseReason {
    /// The engine claims to be loading a patch we didn't nominate.
    NotNextBootTarget {
        requested: PatchId,
        next_boot: Option<PatchId>,
    },
    /// The patch has no `Installed` record (unknown, or a `Bad` tombstone).
    PatchNotInstalled { requested: PatchId },
    /// A different patch is already mid-boot in this process.
    BootAlreadyInProgress {
        requested: PatchId,
        in_progress: PatchId,
    },
}

/// Result of `report_launch_success`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LaunchSuccess {
    /// Breadcrumb cleared and the patch promoted to `last_booted`.
    Promoted { patch: PatchId },
    /// No breadcrumb was set: nothing to confirm. Happens on a base-release
    /// boot and on a duplicate success call.
    NoBootInProgress,
    /// Breadcrumb cleared, but the patch was tombstoned meanwhile, so it is
    /// *not* promoted to `last_booted`. Prevents a `Bad` patch from becoming
    /// a future rollback target.
    ClearedWithoutPromotion { patch: PatchId },
}

/// Result of an explicit `report_launch_failure` from the engine.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LaunchFailure {
    MarkedBad {
        patch: PatchId,
        fallback: BootTarget,
    },
    NoBootInProgress,
}

/// Result of installing a patch and nominating it for the next boot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Install {
    /// Recorded `Installed` and set `next_boot`.
    Nominated { patch: PatchId },
    /// The patch is tombstoned for this release. Refused — a re-download of
    /// the same patch number cannot resurrect it.
    RefusedKnownBad { patch: PatchId },
}

/// Crash recovery. Called once at process start, *before* any boot target
/// is resolved.
///
/// A surviving breadcrumb is the only signal we act on. We do not consult
/// wall-clock age, artifact presence, or any other heuristic.
pub fn decide_init(now: u64, before: &Snapshot) -> Outcome<Recovery> {
    let Some(crashed) = before.pointers.currently_booting else {
        return Outcome::unchanged(Recovery::Clean, before);
    };
    let boot_started_at = before.pointers.boot_started_at;
    let (fallback, next) = roll_back(now, before, crashed, BadReason::BootCrash);
    Outcome {
        decision: Recovery::RolledBack {
            crashed,
            reason: BadReason::BootCrash,
            boot_started_at,
            fallback,
        },
        next,
    }
}

/// Resolve where to boot from, repairing pointers that no longer describe a
/// bootable patch.
///
/// `next_boot == None` means base, full stop — we never promote
/// `last_booted` back into an empty `next_boot` slot, because "boot base" is
/// a decision someone already made and re-deriving it could resurrect a
/// patch we deliberately stepped away from.
pub fn decide_next_boot(before: &Snapshot) -> Outcome<BootTarget> {
    let mut next = before.clone();
    // Drop a pointer to a patch whose record is gone entirely, so
    // pointers.json doesn't accumulate references to nothing. A `Bad`
    // record is kept: it's a useful breadcrumb and `bootable()` already
    // refuses to boot it.
    if let Some(last_booted) = next.pointers.last_booted {
        if next.state_of(last_booted).is_none() {
            next.pointers.last_booted = None;
        }
    }
    let target = match next.pointers.next_boot {
        Some(id) => next
            .bootable(id)
            .unwrap_or_else(|| narrow_fallback(&next, id)),
        None => BootTarget::Base,
    };
    next.pointers.next_boot = target.patch_id();
    Outcome {
        decision: target,
        next,
    }
}

/// Write the boot breadcrumb. Must be called at the moment the patched
/// snapshot is actually loaded — not when an engine object is constructed.
/// See the FlutterEngineGroup section of
/// `updater/docs/boot_state_machine.md`.
pub fn decide_launch_start(
    now: u64,
    before: &Snapshot,
    requested: &BootTarget,
) -> Outcome<LaunchStart> {
    let BootTarget::Patch { id, .. } = requested else {
        return Outcome::unchanged(LaunchStart::SkippedBaseRelease, before);
    };
    let id = *id;

    if let Some(in_progress) = before.pointers.currently_booting {
        let decision = if in_progress == id {
            LaunchStart::AlreadyArmed { patch: id }
        } else {
            LaunchStart::Refused(RefuseReason::BootAlreadyInProgress {
                requested: id,
                in_progress,
            })
        };
        return Outcome::unchanged(decision, before);
    }
    if !before.state_of(id).is_some_and(PatchState::is_installed) {
        return Outcome::unchanged(
            LaunchStart::Refused(RefuseReason::PatchNotInstalled { requested: id }),
            before,
        );
    }
    if before.pointers.next_boot != Some(id) {
        return Outcome::unchanged(
            LaunchStart::Refused(RefuseReason::NotNextBootTarget {
                requested: id,
                next_boot: before.pointers.next_boot,
            }),
            before,
        );
    }

    let mut next = before.clone();
    next.pointers.currently_booting = Some(id);
    next.pointers.boot_started_at = Some(now);
    Outcome {
        decision: LaunchStart::Armed { patch: id, at: now },
        next,
    }
}

/// Clear the breadcrumb and promote the patch to `last_booted`.
pub fn decide_launch_success(before: &Snapshot) -> Outcome<LaunchSuccess> {
    let Some(patch) = before.pointers.currently_booting else {
        return Outcome::unchanged(LaunchSuccess::NoBootInProgress, before);
    };
    let mut next = before.clone();
    next.pointers.currently_booting = None;
    next.pointers.boot_started_at = None;

    if !before.state_of(patch).is_some_and(PatchState::is_installed) {
        return Outcome {
            decision: LaunchSuccess::ClearedWithoutPromotion { patch },
            next,
        };
    }
    next.pointers.last_booted = Some(patch);
    Outcome {
        decision: LaunchSuccess::Promoted { patch },
        next,
    }
}

/// Engine-reported boot failure. Same transition as crash recovery, only the
/// tombstone reason differs.
pub fn decide_launch_failure(now: u64, before: &Snapshot) -> Outcome<LaunchFailure> {
    let Some(patch) = before.pointers.currently_booting else {
        return Outcome::unchanged(LaunchFailure::NoBootInProgress, before);
    };
    let (fallback, next) = roll_back(now, before, patch, BadReason::ReportedLaunchFailure);
    Outcome {
        decision: LaunchFailure::MarkedBad { patch, fallback },
        next,
    }
}

/// Record a freshly installed patch and nominate it for the next boot.
///
/// Stands in for the download/install pipeline this spike doesn't build.
/// The one rule it enforces is the one that matters here: a tombstone wins
/// over an install.
pub fn decide_install(
    before: &Snapshot,
    id: PatchId,
    artifact_path: impl Into<std::path::PathBuf>,
) -> Outcome<Install> {
    if before.state_of(id).is_some_and(PatchState::is_bad) {
        return Outcome::unchanged(Install::RefusedKnownBad { patch: id }, before);
    }
    let mut next = before.clone();
    next.patches.insert(
        id,
        PatchState::Installed {
            artifact_path: artifact_path.into(),
        },
    );
    next.pointers.next_boot = Some(id);
    Outcome {
        decision: Install::Nominated { patch: id },
        next,
    }
}

/// Tombstone `patch`, clear the breadcrumb, and pick the fallback.
///
/// Shared by crash recovery and explicit failure reporting so the two can't
/// drift apart.
fn roll_back(
    now: u64,
    before: &Snapshot,
    patch: PatchId,
    reason: BadReason,
) -> (BootTarget, Snapshot) {
    let mut next = before.clone();
    let artifact_path = before
        .state_of(patch)
        .and_then(PatchState::artifact_path)
        .map(std::path::Path::to_path_buf);
    next.patches.insert(
        patch,
        PatchState::Bad {
            reason,
            artifact_path,
            marked_at: now,
        },
    );
    next.pointers.currently_booting = None;
    next.pointers.boot_started_at = None;
    let fallback = narrow_fallback(&next, patch);
    next.pointers.next_boot = fallback.patch_id();
    (fallback, next)
}

/// The deliberately narrow fallback rule: the last patch we watched boot
/// cleanly *on this device*, or the base release. We never scan `patches/`
/// for some other installed patch — an unbooted patch has no evidence
/// behind it, and picking one turns a single bad patch into a sequence of
/// crash-loop candidates.
fn narrow_fallback(snapshot: &Snapshot, excluding: PatchId) -> BootTarget {
    match snapshot.pointers.last_booted {
        Some(last_booted) if last_booted != excluding => {
            snapshot.bootable(last_booted).unwrap_or(BootTarget::Base)
        }
        _ => BootTarget::Base,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_700_000_000;

    fn installed(id: PatchId) -> (PatchId, PatchState) {
        (
            id,
            PatchState::Installed {
                artifact_path: format!("/data/app/libapp_patch_{id}.so").into(),
            },
        )
    }

    fn tombstone(id: PatchId) -> (PatchId, PatchState) {
        (
            id,
            PatchState::Bad {
                reason: BadReason::BootCrash,
                artifact_path: Some(format!("/data/app/libapp_patch_{id}.so").into()),
                marked_at: NOW - 100,
            },
        )
    }

    fn snapshot(pointers: Pointers, patches: Vec<(PatchId, PatchState)>) -> Snapshot {
        Snapshot {
            pointers,
            patches: patches.into_iter().collect(),
        }
    }

    fn patch_target(id: PatchId) -> BootTarget {
        BootTarget::Patch {
            id,
            artifact_path: format!("/data/app/libapp_patch_{id}.so").into(),
        }
    }

    #[test]
    fn init_on_fresh_state_is_clean_and_changes_nothing() {
        let before = Snapshot::default();
        let outcome = decide_init(NOW, &before);
        assert_eq!(outcome.decision, Recovery::Clean);
        assert_eq!(outcome.next, before);
    }

    #[test]
    fn init_with_breadcrumb_rolls_back_to_base_when_no_prior_good_boot() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                last_booted: None,
                currently_booting: Some(1),
                boot_started_at: Some(NOW - 5),
            },
            vec![installed(1)],
        );
        let outcome = decide_init(NOW, &before);
        assert_eq!(
            outcome.decision,
            Recovery::RolledBack {
                crashed: 1,
                reason: BadReason::BootCrash,
                boot_started_at: Some(NOW - 5),
                fallback: BootTarget::Base,
            }
        );
        assert!(outcome.next.state_of(1).unwrap().is_bad());
        assert_eq!(outcome.next.pointers.next_boot, None);
        assert_eq!(outcome.next.pointers.currently_booting, None);
        assert_eq!(outcome.next.pointers.boot_started_at, None);
    }

    #[test]
    fn init_with_breadcrumb_rolls_back_to_previous_good_patch() {
        let before = snapshot(
            Pointers {
                next_boot: Some(2),
                last_booted: Some(1),
                currently_booting: Some(2),
                boot_started_at: Some(NOW - 5),
            },
            vec![installed(1), installed(2)],
        );
        let outcome = decide_init(NOW, &before);
        match outcome.decision {
            Recovery::RolledBack {
                crashed, fallback, ..
            } => {
                assert_eq!(crashed, 2);
                assert_eq!(fallback, patch_target(1));
            }
            other => panic!("expected rollback, got {other:?}"),
        }
        assert_eq!(outcome.next.pointers.next_boot, Some(1));
        assert!(outcome.next.state_of(2).unwrap().is_bad());
        assert!(outcome.next.state_of(1).unwrap().is_installed());
    }

    #[test]
    fn init_falls_back_to_base_when_last_booted_is_the_crashed_patch() {
        // Re-booting a patch that had previously succeeded, then crashing:
        // last_booted and the crashed patch are the same, so there is no
        // known-good patch left.
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                last_booted: Some(1),
                currently_booting: Some(1),
                boot_started_at: Some(NOW - 5),
            },
            vec![installed(1)],
        );
        let outcome = decide_init(NOW, &before);
        assert!(matches!(
            outcome.decision,
            Recovery::RolledBack {
                fallback: BootTarget::Base,
                ..
            }
        ));
        assert_eq!(outcome.next.pointers.next_boot, None);
        assert_eq!(
            outcome.next.pointers.last_booted,
            Some(1),
            "historical pointer preserved; the tombstone is what blocks the boot"
        );
    }

    #[test]
    fn init_falls_back_to_base_when_last_booted_is_tombstoned() {
        let before = snapshot(
            Pointers {
                next_boot: Some(2),
                last_booted: Some(1),
                currently_booting: Some(2),
                boot_started_at: Some(NOW - 5),
            },
            vec![tombstone(1), installed(2)],
        );
        let outcome = decide_init(NOW, &before);
        assert!(matches!(
            outcome.decision,
            Recovery::RolledBack {
                fallback: BootTarget::Base,
                ..
            }
        ));
    }

    #[test]
    fn init_never_scans_for_other_installed_patches() {
        // Patch 3 crashed; patch 7 is installed and perfectly bootable, but
        // nothing ever booted it, so it is NOT a fallback candidate.
        let before = snapshot(
            Pointers {
                next_boot: Some(3),
                last_booted: None,
                currently_booting: Some(3),
                boot_started_at: Some(NOW - 5),
            },
            vec![installed(3), installed(7)],
        );
        let outcome = decide_init(NOW, &before);
        assert!(matches!(
            outcome.decision,
            Recovery::RolledBack {
                fallback: BootTarget::Base,
                ..
            }
        ));
        assert_eq!(outcome.next.pointers.next_boot, None);
        assert!(
            outcome.next.state_of(7).unwrap().is_installed(),
            "the unrelated patch is left alone, just not chosen"
        );
    }

    #[test]
    fn init_is_idempotent_when_the_patch_is_already_tombstoned() {
        // Models a crash *between* the tombstone write and the pointer
        // write: the record says Bad but the breadcrumb survived.
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                last_booted: None,
                currently_booting: Some(1),
                boot_started_at: Some(NOW - 5),
            },
            vec![tombstone(1)],
        );
        let first = decide_init(NOW, &before);
        assert!(matches!(first.decision, Recovery::RolledBack { .. }));
        let second = decide_init(NOW, &first.next);
        assert_eq!(second.decision, Recovery::Clean);
        assert_eq!(second.next, first.next);
    }

    #[test]
    fn launch_start_arms_the_breadcrumb_for_the_nominated_patch() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                ..Default::default()
            },
            vec![installed(1)],
        );
        let outcome = decide_launch_start(NOW, &before, &patch_target(1));
        assert_eq!(outcome.decision, LaunchStart::Armed { patch: 1, at: NOW });
        assert_eq!(outcome.next.pointers.currently_booting, Some(1));
        assert_eq!(outcome.next.pointers.boot_started_at, Some(NOW));
    }

    #[test]
    fn launch_start_writes_no_breadcrumb_for_the_base_release() {
        // The FlutterEngineGroup guard, at the pure level: loading base can
        // never arm the canary, so a base boot that dies cannot tombstone
        // anything.
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                ..Default::default()
            },
            vec![installed(1)],
        );
        let outcome = decide_launch_start(NOW, &before, &BootTarget::Base);
        assert_eq!(outcome.decision, LaunchStart::SkippedBaseRelease);
        assert_eq!(outcome.next, before);
    }

    #[test]
    fn launch_start_twice_for_the_same_patch_is_idempotent() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                ..Default::default()
            },
            vec![installed(1)],
        );
        let first = decide_launch_start(NOW, &before, &patch_target(1));
        let second = decide_launch_start(NOW + 30, &first.next, &patch_target(1));
        assert_eq!(second.decision, LaunchStart::AlreadyArmed { patch: 1 });
        assert_eq!(
            second.next.pointers.boot_started_at,
            Some(NOW),
            "the original boot start time is not overwritten"
        );
    }

    #[test]
    fn launch_start_refuses_a_second_patch_while_one_is_booting() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                currently_booting: Some(1),
                boot_started_at: Some(NOW),
                ..Default::default()
            },
            vec![installed(1), installed(2)],
        );
        let outcome = decide_launch_start(NOW + 1, &before, &patch_target(2));
        assert_eq!(
            outcome.decision,
            LaunchStart::Refused(RefuseReason::BootAlreadyInProgress {
                requested: 2,
                in_progress: 1,
            })
        );
        assert_eq!(outcome.next, before);
    }

    #[test]
    fn launch_start_refuses_a_tombstoned_patch() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                ..Default::default()
            },
            vec![tombstone(1)],
        );
        let outcome = decide_launch_start(NOW, &before, &patch_target(1));
        assert_eq!(
            outcome.decision,
            LaunchStart::Refused(RefuseReason::PatchNotInstalled { requested: 1 })
        );
        assert_eq!(outcome.next, before);
    }

    #[test]
    fn launch_start_refuses_a_patch_we_did_not_nominate() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                ..Default::default()
            },
            vec![installed(1), installed(2)],
        );
        let outcome = decide_launch_start(NOW, &before, &patch_target(2));
        assert_eq!(
            outcome.decision,
            LaunchStart::Refused(RefuseReason::NotNextBootTarget {
                requested: 2,
                next_boot: Some(1),
            })
        );
        assert_eq!(outcome.next, before);
    }

    #[test]
    fn launch_success_promotes_and_clears() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                currently_booting: Some(1),
                boot_started_at: Some(NOW),
                ..Default::default()
            },
            vec![installed(1)],
        );
        let outcome = decide_launch_success(&before);
        assert_eq!(outcome.decision, LaunchSuccess::Promoted { patch: 1 });
        assert_eq!(outcome.next.pointers.last_booted, Some(1));
        assert_eq!(outcome.next.pointers.currently_booting, None);
        assert_eq!(outcome.next.pointers.boot_started_at, None);
        assert_eq!(outcome.next.pointers.next_boot, Some(1));
    }

    #[test]
    fn launch_success_without_a_start_is_a_no_op() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                ..Default::default()
            },
            vec![installed(1)],
        );
        let outcome = decide_launch_success(&before);
        assert_eq!(outcome.decision, LaunchSuccess::NoBootInProgress);
        assert_eq!(outcome.next, before);
    }

    #[test]
    fn launch_success_twice_is_a_no_op_the_second_time() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                currently_booting: Some(1),
                boot_started_at: Some(NOW),
                ..Default::default()
            },
            vec![installed(1)],
        );
        let first = decide_launch_success(&before);
        let second = decide_launch_success(&first.next);
        assert_eq!(second.decision, LaunchSuccess::NoBootInProgress);
        assert_eq!(second.next, first.next);
    }

    #[test]
    fn launch_success_does_not_promote_a_tombstoned_patch() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                currently_booting: Some(1),
                boot_started_at: Some(NOW),
                ..Default::default()
            },
            vec![tombstone(1)],
        );
        let outcome = decide_launch_success(&before);
        assert_eq!(
            outcome.decision,
            LaunchSuccess::ClearedWithoutPromotion { patch: 1 }
        );
        assert_eq!(outcome.next.pointers.last_booted, None);
        assert_eq!(outcome.next.pointers.currently_booting, None);
    }

    #[test]
    fn launch_failure_matches_crash_recovery_apart_from_the_reason() {
        let before = snapshot(
            Pointers {
                next_boot: Some(2),
                last_booted: Some(1),
                currently_booting: Some(2),
                boot_started_at: Some(NOW),
            },
            vec![installed(1), installed(2)],
        );
        let failure = decide_launch_failure(NOW, &before);
        assert_eq!(
            failure.decision,
            LaunchFailure::MarkedBad {
                patch: 2,
                fallback: patch_target(1),
            }
        );
        let crash = decide_init(NOW, &before);
        // Same resulting state modulo the tombstone reason.
        assert_eq!(failure.next.pointers, crash.next.pointers);
        assert!(matches!(
            failure.next.state_of(2),
            Some(PatchState::Bad {
                reason: BadReason::ReportedLaunchFailure,
                ..
            })
        ));
        assert!(matches!(
            crash.next.state_of(2),
            Some(PatchState::Bad {
                reason: BadReason::BootCrash,
                ..
            })
        ));
    }

    #[test]
    fn launch_failure_without_a_start_is_a_no_op() {
        let before = snapshot(Pointers::default(), vec![installed(1)]);
        let outcome = decide_launch_failure(NOW, &before);
        assert_eq!(outcome.decision, LaunchFailure::NoBootInProgress);
        assert_eq!(outcome.next, before);
    }

    #[test]
    fn next_boot_is_base_on_fresh_state() {
        let outcome = decide_next_boot(&Snapshot::default());
        assert_eq!(outcome.decision, BootTarget::Base);
        assert_eq!(outcome.next, Snapshot::default());
    }

    #[test]
    fn next_boot_returns_the_nominated_patch() {
        let before = snapshot(
            Pointers {
                next_boot: Some(1),
                ..Default::default()
            },
            vec![installed(1)],
        );
        assert_eq!(decide_next_boot(&before).decision, patch_target(1));
    }

    #[test]
    fn next_boot_repairs_a_pointer_at_a_tombstoned_patch() {
        let before = snapshot(
            Pointers {
                next_boot: Some(2),
                last_booted: Some(1),
                ..Default::default()
            },
            vec![installed(1), tombstone(2)],
        );
        let outcome = decide_next_boot(&before);
        assert_eq!(outcome.decision, patch_target(1));
        assert_eq!(outcome.next.pointers.next_boot, Some(1));
    }

    #[test]
    fn next_boot_repairs_a_pointer_at_an_unknown_patch() {
        let before = snapshot(
            Pointers {
                next_boot: Some(42),
                ..Default::default()
            },
            vec![],
        );
        let outcome = decide_next_boot(&before);
        assert_eq!(outcome.decision, BootTarget::Base);
        assert_eq!(outcome.next.pointers.next_boot, None);
    }

    #[test]
    fn next_boot_does_not_resurrect_last_booted_when_next_boot_is_unset() {
        let before = snapshot(
            Pointers {
                next_boot: None,
                last_booted: Some(1),
                ..Default::default()
            },
            vec![installed(1)],
        );
        assert_eq!(decide_next_boot(&before).decision, BootTarget::Base);
    }

    #[test]
    fn next_boot_clears_a_dangling_last_booted_pointer() {
        let before = snapshot(
            Pointers {
                next_boot: None,
                last_booted: Some(9),
                ..Default::default()
            },
            vec![],
        );
        let outcome = decide_next_boot(&before);
        assert_eq!(outcome.next.pointers.last_booted, None);
    }

    #[test]
    fn install_nominates_a_patch() {
        let outcome = decide_install(&Snapshot::default(), 1, "/data/app/libapp_patch_1.so");
        assert_eq!(outcome.decision, Install::Nominated { patch: 1 });
        assert_eq!(outcome.next.pointers.next_boot, Some(1));
        assert!(outcome.next.state_of(1).unwrap().is_installed());
    }

    #[test]
    fn install_refuses_to_resurrect_a_tombstoned_patch() {
        let before = snapshot(
            Pointers::default(),
            vec![tombstone(1)],
        );
        let outcome = decide_install(&before, 1, "/data/app/libapp_patch_1.so");
        assert_eq!(outcome.decision, Install::RefusedKnownBad { patch: 1 });
        assert_eq!(outcome.next, before);
    }

    #[test]
    fn repeated_crashes_converge_on_base_without_looping() {
        // Three patches installed, 1 known good. 3 crashes, we fall back to
        // 1; 1 then crashes too; from there we're on base and stay there.
        let mut state = snapshot(
            Pointers {
                next_boot: Some(3),
                last_booted: Some(1),
                currently_booting: None,
                boot_started_at: None,
            },
            vec![installed(1), installed(2), installed(3)],
        );

        // Boot 3 -> crash.
        state = decide_launch_start(NOW, &state, &patch_target(3)).next;
        let recovery = decide_init(NOW + 1, &state);
        assert!(matches!(
            recovery.decision,
            Recovery::RolledBack {
                crashed: 3,
                fallback: BootTarget::Patch { id: 1, .. },
                ..
            }
        ));
        state = recovery.next;

        // Boot 1 -> crash.
        let resolved = decide_next_boot(&state);
        assert_eq!(resolved.decision, patch_target(1));
        state = decide_launch_start(NOW + 2, &resolved.next, &patch_target(1)).next;
        let recovery = decide_init(NOW + 3, &state);
        assert!(matches!(
            recovery.decision,
            Recovery::RolledBack {
                crashed: 1,
                fallback: BootTarget::Base,
                ..
            }
        ));
        state = recovery.next;

        // Now on base. Any number of further inits stays on base and marks
        // nothing else bad — patch 2 was never a candidate.
        for i in 0..5 {
            let resolved = decide_next_boot(&state);
            assert_eq!(resolved.decision, BootTarget::Base);
            state = resolved.next;
            let start = decide_launch_start(NOW + 10 + i, &state, &BootTarget::Base);
            assert_eq!(start.decision, LaunchStart::SkippedBaseRelease);
            state = start.next;
            let recovery = decide_init(NOW + 20 + i, &state);
            assert_eq!(recovery.decision, Recovery::Clean);
            state = recovery.next;
        }
        assert!(state.state_of(1).unwrap().is_bad());
        assert!(state.state_of(3).unwrap().is_bad());
        assert!(
            state.state_of(2).unwrap().is_installed(),
            "patch 2 was never nominated, so it was never tried or blamed"
        );
    }
}
