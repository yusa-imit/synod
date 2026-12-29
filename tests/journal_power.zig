//! `examples/journal.zig` on a disk that is a model, so that its power can go off.
//!
//!     journal-power --dir DIR/data OPTIONS...

const std = @import("std");
const failures = @import("synod_failures");
const journal = @import("journal");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const path = for (args[0 .. args.len - 1], args[1..]) |name, value| {
        if (std.mem.eql(u8, name, "--dir")) break value;
    } else return error.Usage;
    return failures.power.run(journal.main, init, path);
}
