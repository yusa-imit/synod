//! synod.adapters — Opt-in adapters: a Transport.
//!
//! Planned file (see docs/PRD.md):
//!   - `adapters/sirocco_transport.zig`
//!
//! The `LogStore` on a disk has landed as a module of its own, `synod_strata`
//! (`adapters/strata.zig`, ADR-010), since it depends on strata.
//!
//! Status: stub. Public declarations are added as PRD phases land.

const std = @import("std");

/// Module-level error set. Extend as functionality lands; keep names descriptive
/// (`error.ChecksumMismatch`, not `error.Invalid`).
pub const Error = error{
    NotImplemented,
};

test "adapters: module compiles" {
    std.testing.refAllDecls(@This());
}
