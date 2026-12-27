//! synod.adapters — Opt-in adapters: a Transport on sirocco.
//!
//! Planned file (see docs/PRD.md):
//!   - `adapters/sirocco_transport.zig`
//!
//! The `LogStore` on a disk has landed as a module of its own, `synod_strata`
//! (`adapters/strata.zig`, ADR-010), since it depends on strata. A `Transport` on `std.Io` is
//! `synod.tcp` (ADR-011).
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
