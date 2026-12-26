//! synod_strata — what synod keeps on a disk through strata. A module of its own, so that `synod`
//! depends on nothing (ADR-001) and only a program that uses this has strata in it.
//!
//! It imports `strata`, which the program adds itself, and so there is one strata in a program
//! that uses it for other things too:
//!
//!     const disk = synod_dependency.module("synod_strata");
//!     disk.addImport("strata", strata_dependency.module("strata"));
//!     exe.root_module.addImport("synod_strata", disk);

pub const DiskLog = @import("disk_log.zig").DiskLog;

test {
    _ = @import("disk_log.zig");
    _ = @import("disk_log_record.zig");
    _ = @import("disk_log_test.zig");
    _ = @import("disk_log_power_test.zig");
}
