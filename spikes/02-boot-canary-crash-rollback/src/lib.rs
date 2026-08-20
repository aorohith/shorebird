//! Boot canary crash-rollback spike — decision core + atomic JSON store.
//!
//! Engine FFI / crash-injection wiring (`canary`) remains out of scope for
//! this host-side slice; see RUNBOOK.md.

pub mod decide;
pub mod model;
pub mod store;
