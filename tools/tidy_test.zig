//! Test suite for tools/tidy.zig, split out to keep tidy.zig itself under the 800-line size
//! floor it enforces on everything else. Pulled into the `zig build test` graph via the
//! `test { _ = @import("tidy_test.zig"); }` block at the end of tidy.zig — Zig collects test
//! declarations from every file reachable through an `@import`, so no build.zig change is
//! needed. Exercises only `tidy`'s `pub` surface; no file I/O happens here.

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const tidy = @import("tidy.zig");

/// Test fixture only: builds, at comptime, the source of a `total_lines`-line function named
/// `name` (declaration line, `total_lines - 2` filler statement lines, closing brace line).
fn comptime_function_source(comptime name: []const u8, comptime total_lines: u32) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        assert(total_lines >= 2);
        var src: []const u8 = "pub fn " ++ name ++ "() void {\n";
        var i: u32 = 0;
        while (i < total_lines - 2) : (i += 1) {
            src = src ++ "    _ = 0;\n";
        }
        src = src ++ "}\n";
        assert(std.mem.count(u8, src, "\n") == total_lines);
        return src;
    }
}

/// Test fixture only: builds, at comptime, a function containing one nested `if` block, so
/// that a naive "stop at the first closing brace" scanner disagrees with a correct
/// brace-depth scanner about where the function ends.
fn comptime_nested_function_source(
    comptime name: []const u8,
    comptime inner_filler_lines: u32,
    comptime outer_filler_lines: u32,
) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var src: []const u8 = "pub fn " ++ name ++ "() void {\n";
        src = src ++ "    if (true) {\n";
        var i: u32 = 0;
        while (i < inner_filler_lines) : (i += 1) src = src ++ "        _ = 0;\n";
        src = src ++ "    }\n";
        i = 0;
        while (i < outer_filler_lines) : (i += 1) src = src ++ "    _ = 0;\n";
        src = src ++ "}\n";
        return src;
    }
}

// -- check_line_lengths ------------------------------------------------------------------

test "tidy: check_line_lengths returns empty slice for an empty source" {
    const violations = try tidy.check_line_lengths(testing.allocator, "src/empty.zig", "");
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_line_lengths returns empty slice when every line fits the limit" {
    const source = "const x = 1;\nconst y = 2;\n";
    const violations = try tidy.check_line_lengths(testing.allocator, "src/example.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_line_lengths treats an exactly-100-column line as not a violation" {
    const line = &@as([100]u8, @splat('a'));
    const source = line ++ "\n";
    const violations = try tidy.check_line_lengths(testing.allocator, "src/example.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_line_lengths flags an exactly-101-column line with correct line and length" {
    const line = &@as([101]u8, @splat('a'));
    const source = "short\n" ++ line ++ "\n";
    const violations = try tidy.check_line_lengths(testing.allocator, "src/example.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 2), violations[0].line);
    try testing.expectEqual(@as(u32, 101), violations[0].length);
    try testing.expectEqualStrings("src/example.zig", violations[0].path);
}

test "tidy: check_line_lengths flags only the offending line among several short ones" {
    const long_line = &@as([150]u8, @splat('b'));
    const source = "ok\n" ++ long_line ++ "\nok again\n";
    const violations = try tidy.check_line_lengths(testing.allocator, "src/example.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 2), violations[0].line);
    try testing.expectEqual(@as(u32, 150), violations[0].length);
}

test "tidy: check_line_lengths flags a too-long final line even with no trailing newline" {
    const long_line = &@as([120]u8, @splat('c'));
    const violations = try tidy.check_line_lengths(testing.allocator, "src/example.zig", long_line);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 1), violations[0].line);
    try testing.expectEqual(@as(u32, 120), violations[0].length);
}

// -- parse_baseline -----------------------------------------------------------------------

test "tidy: parse_baseline returns empty slice for empty input" {
    const entries = try tidy.parse_baseline(testing.allocator, "");
    defer testing.allocator.free(entries);
    try testing.expectEqual(@as(usize, 0), entries.len);
}

test "tidy: parse_baseline returns empty slice when input is only blank lines" {
    const entries = try tidy.parse_baseline(testing.allocator, "\n\n\n");
    defer testing.allocator.free(entries);
    try testing.expectEqual(@as(usize, 0), entries.len);
}

test "tidy: parse_baseline parses a single path:function:lines entry" {
    const entries = try tidy.parse_baseline(testing.allocator, "src/raft.zig:step:71\n");
    defer testing.allocator.free(entries);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("src/raft.zig", entries[0].path);
    try testing.expectEqualStrings("step", entries[0].name);
    try testing.expectEqual(@as(u32, 71), entries[0].lines_max);
}

test "tidy: parse_baseline skips blank lines interleaved between entries" {
    const text = "src/a.zig:f:71\n\nsrc/b.zig:g:80\n\n";
    const entries = try tidy.parse_baseline(testing.allocator, text);
    defer testing.allocator.free(entries);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("f", entries[0].name);
    try testing.expectEqualStrings("g", entries[1].name);
    try testing.expectEqual(@as(u32, 71), entries[0].lines_max);
    try testing.expectEqual(@as(u32, 80), entries[1].lines_max);
}

test "tidy: parse_baseline rejects a line missing the colon separator" {
    try testing.expectError(
        error.InvalidBaseline,
        tidy.parse_baseline(testing.allocator, "not_a_valid_baseline_line"),
    );
}

test "tidy: parse_baseline rejects a non-numeric lines field" {
    try testing.expectError(
        error.InvalidBaseline,
        tidy.parse_baseline(testing.allocator, "src/a.zig:f:seventy"),
    );
}

test "tidy: parse_baseline rejects a line with an extra colon-delimited field" {
    try testing.expectError(
        error.InvalidBaseline,
        tidy.parse_baseline(testing.allocator, "src/a.zig:f:71:extra"),
    );
}

// -- check_function_lengths ------------------------------------------------------------------

test "tidy: check_function_lengths accepts a single-line-body function" {
    const source = "fn f() void {}\n";
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &[_]tidy.BaselineEntry{},
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_function_lengths accepts a function at exactly the 70-line limit" {
    const source = comptime comptime_function_source("at_limit", 70);
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &[_]tidy.BaselineEntry{},
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_function_lengths flags a 71-line function with no baseline entry" {
    const source = comptime comptime_function_source("over_by_one", 71);
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &[_]tidy.BaselineEntry{},
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqualStrings("over_by_one", violations[0].name);
    try testing.expectEqual(@as(u32, 1), violations[0].line_start);
    try testing.expectEqual(@as(u32, 71), violations[0].lines);
}

test "tidy: check_function_lengths flags a 72-line function with no baseline entry" {
    // Off-by-one guard: only a *baseline-listed* function gets the 71-72 red zone
    // allowance. An unlisted function must still be flagged at 72, not just at 73+.
    const source = comptime comptime_function_source("red_zone_unlisted", 72);
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &[_]tidy.BaselineEntry{},
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqualStrings("red_zone_unlisted", violations[0].name);
    try testing.expectEqual(@as(u32, 72), violations[0].lines);
}

test "tidy: check_function_lengths flags a 73-line function with no baseline entry" {
    const source = comptime comptime_function_source("well_over", 73);
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &[_]tidy.BaselineEntry{},
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqualStrings("well_over", violations[0].name);
    try testing.expectEqual(@as(u32, 73), violations[0].lines);
}

test "tidy: check_function_lengths accepts a 71-line function with a covering baseline entry" {
    const source = comptime comptime_function_source("covered", 71);
    const baseline = [_]tidy.BaselineEntry{
        .{ .path = "src/example.zig", .name = "covered", .lines_max = 71 },
    };
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &baseline,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_function_lengths still flags a function past what its own baseline entry allows" {
    const source = comptime comptime_function_source("under_covered", 72);
    const baseline = [_]tidy.BaselineEntry{
        .{ .path = "src/example.zig", .name = "under_covered", .lines_max = 71 },
    };
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &baseline,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 72), violations[0].lines);
}

test "tidy: check_function_lengths caps baseline allowance at the red zone regardless of entry" {
    // Even a baseline entry declaring lines_max far above the red zone cap (1000) may not
    // authorize more than function_lines_red_zone_max (72) lines.
    const source = comptime comptime_function_source("over_cap", 73);
    const baseline = [_]tidy.BaselineEntry{
        .{ .path = "src/example.zig", .name = "over_cap", .lines_max = 1000 },
    };
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &baseline,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 73), violations[0].lines);
}

test "tidy: check_function_lengths ignores a baseline entry for a different path" {
    const source = comptime comptime_function_source("unmatched_path", 71);
    const baseline = [_]tidy.BaselineEntry{
        .{ .path = "src/other.zig", .name = "unmatched_path", .lines_max = 80 },
    };
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &baseline,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
}

test "tidy: check_function_lengths ignores a baseline entry for a different function name" {
    const source = comptime comptime_function_source("unmatched_name", 71);
    const baseline = [_]tidy.BaselineEntry{
        .{ .path = "src/example.zig", .name = "some_other_fn", .lines_max = 80 },
    };
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &baseline,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
}

test "tidy: check_function_lengths counts through nested braces, not just to the first '}'" {
    // A scanner that stops at the first closing brace would end this function inside the
    // `if` block (well under 70 lines) instead of at its real, 71-line closing brace.
    const source = comptime comptime_nested_function_source("nested_over_limit", 30, 37);
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &[_]tidy.BaselineEntry{},
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqualStrings("nested_over_limit", violations[0].name);
    try testing.expectEqual(@as(u32, 71), violations[0].lines);
}

test "tidy: check_function_lengths reports the correct name and line_start among two functions" {
    const long_source = comptime comptime_function_source("second_long", 71);
    const source = "fn first_short() void {}\n\n" ++ long_source;
    const violations = try tidy.check_function_lengths(
        testing.allocator,
        "src/example.zig",
        source,
        &[_]tidy.BaselineEntry{},
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqualStrings("second_long", violations[0].name);
    try testing.expectEqual(@as(u32, 3), violations[0].line_start);
    try testing.expectEqual(@as(u32, 71), violations[0].lines);
}

// -- check_catch_unreachable -----------------------------------------------------------------

test "tidy: check_catch_unreachable flags a bare catch unreachable" {
    const source = "const x = f() catch unreachable;\n";
    const violations = try tidy.check_catch_unreachable(
        testing.allocator,
        "src/example.zig",
        source,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 1), violations[0].line);
}

test "tidy: check_catch_unreachable accepts a proof comment on the same line" {
    const source = "const x = f() catch unreachable; // proof: f never fails here\n";
    const violations = try tidy.check_catch_unreachable(
        testing.allocator,
        "src/example.zig",
        source,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_catch_unreachable accepts a proof comment on the previous line" {
    const source = "// proof: f never fails here\nconst x = f() catch unreachable;\n";
    const violations = try tidy.check_catch_unreachable(
        testing.allocator,
        "src/example.zig",
        source,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_catch_unreachable rejects a proof comment two lines before" {
    const source = "// proof: f never fails here\n\nconst x = f() catch unreachable;\n";
    const violations = try tidy.check_catch_unreachable(
        testing.allocator,
        "src/example.zig",
        source,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 3), violations[0].line);
}

test "tidy: check_catch_unreachable flags each offending line independently" {
    const source = "a() catch unreachable;\nb() catch unreachable; // proof: b is total\n";
    const violations = try tidy.check_catch_unreachable(
        testing.allocator,
        "src/example.zig",
        source,
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 1), violations[0].line);
}

// -- check_banned_pattern ---------------------------------------------------------------------

test "tidy: check_banned_pattern flags std.debug.print" {
    const source = "std.debug.print(\"x\", .{});\n";
    const violations = try tidy.check_banned_pattern(
        testing.allocator,
        "src/example.zig",
        source,
        "std.debug.print",
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 1), violations[0].line);
    try testing.expectEqualStrings("std.debug.print", violations[0].pattern);
}

test "tidy: check_banned_pattern flags std.time usage" {
    const source = "const now = std.time.milliTimestamp();\n";
    const violations = try tidy.check_banned_pattern(
        testing.allocator,
        "src/example.zig",
        source,
        "std.time.",
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
}

test "tidy: check_banned_pattern returns empty slice when the pattern is absent" {
    const source = "const x = 1;\nconst y = 2;\n";
    const violations = try tidy.check_banned_pattern(
        testing.allocator,
        "src/example.zig",
        source,
        "std.debug.print",
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

// -- std.Io core purity (ADR-002) -----------------------------------------------------------
//
// `docs/adr/0002-io-at-the-boundary.md` bans the substring `std.Io` in exactly five
// core-purity files, not across all of `src/` the way `std.debug.print`/`std.time.` are
// banned uniformly by `check_file()`. This is a *file-scoped* check, following the
// `wire_struct_names` precedent (a comptime list consulted by a check function) rather than a
// bare `check_banned_pattern` call applied to every file — see `core_purity_files` and
// `is_core_purity_file` above, and their wiring into `check_file()`'s `io_purity_violations`.

test "tidy: is_core_purity_file is true for exactly the five ADR-002 core-purity files" {
    const core_files = [_][]const u8{
        "src/raft.zig",
        "src/membership.zig",
        "src/detector.zig",
        "src/clock.zig",
        "src/log.zig",
    };
    try testing.expectEqual(@as(usize, 5), tidy.core_purity_files.len);
    for (core_files) |path| {
        try testing.expect(tidy.is_core_purity_file(path));
    }
}

test "tidy: is_core_purity_file excludes the std.Io-boundary files main/bench/driver/adapters" {
    try testing.expect(!tidy.is_core_purity_file("src/main.zig"));
    try testing.expect(!tidy.is_core_purity_file("bench/main.zig"));
    try testing.expect(!tidy.is_core_purity_file("src/driver.zig"));
    try testing.expect(!tidy.is_core_purity_file("src/adapters.zig"));
}

test "tidy: is_core_purity_file rejects a path that merely ends with a core-purity file name" {
    // Whole-path match only — a nested or differently-rooted path must not false-positive.
    try testing.expect(!tidy.is_core_purity_file("src/sub/raft.zig"));
    try testing.expect(!tidy.is_core_purity_file("raft.zig"));
}

test "tidy: is_core_purity_file covers every .zig file under the src/raft/ directory" {
    // Plan 003 item 2A-i: `src/raft/node.zig` must not escape the ADR-002 `std.Io` ban.
    const raft_files = [_][]const u8{
        "src/raft/node.zig",
        "src/raft/node_test.zig",
        "src/raft/progress.zig",
        "src/raft/fixtures.zig",
        "src/raft/x.zig",
    };
    for (raft_files) |path| {
        try testing.expect(tidy.is_core_purity_file(path));
    }
}

test "tidy: is_core_purity_file src/raft/ prefix is anchored and directory-exact" {
    // Sibling directory with a shared name prefix, and a differently-rooted copy.
    try testing.expect(!tidy.is_core_purity_file("src/raftx/a.zig"));
    try testing.expect(!tidy.is_core_purity_file("src/raft_extra/a.zig"));
    try testing.expect(!tidy.is_core_purity_file("other/src/raft/a.zig"));
    try testing.expect(!tidy.is_core_purity_file("raft/a.zig"));
    try testing.expect(!tidy.is_core_purity_file("tools/src/raft/a.zig"));
}

test "tidy: is_core_purity_file src/raft/ prefix matches only .zig files" {
    try testing.expect(!tidy.is_core_purity_file("src/raft/notes.txt"));
    try testing.expect(!tidy.is_core_purity_file("src/raft/node.zig.orig"));
    try testing.expect(!tidy.is_core_purity_file("src/raft/"));
    try testing.expect(!tidy.is_core_purity_file("src/raft"));
}

test "tidy: the whole-path core-purity list is unchanged by the src/raft/ prefix rule" {
    // The prefix is a second rule, not a sixth list entry: the exact list stays five long and
    // the near-miss `src/sub/raft.zig` stays outside both rules.
    try testing.expectEqual(@as(usize, 5), tidy.core_purity_files.len);
    try testing.expect(tidy.is_core_purity_file("src/raft.zig"));
    try testing.expect(!tidy.is_core_purity_file("src/sub/raft.zig"));
}

test "tidy: std.Io in a src/raft/x.zig fixture is flagged as a core-purity violation" {
    const path = "src/raft/x.zig";
    const source = "pub fn step(io: std.Io) void {\n    _ = io;\n}\n";
    try testing.expect(tidy.is_core_purity_file(path));
    const violations = try tidy.check_banned_pattern(testing.allocator, path, source, "std.Io");
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 1), violations[0].line);
    try testing.expectEqualStrings(path, violations[0].path);
}

test "tidy: check_banned_pattern flags std.Io in a src/raft.zig-shaped fixture" {
    const source =
        \\const std = @import("std");
        \\
        \\pub fn step(io: std.Io) void {
        \\    _ = io;
        \\}
        \\
    ;
    const violations = try tidy.check_banned_pattern(
        testing.allocator,
        "src/raft.zig",
        source,
        "std.Io",
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 3), violations[0].line);
    try testing.expectEqualStrings("std.Io", violations[0].pattern);
}

test "tidy: check_banned_pattern flags std.Io in each ADR-002 core-purity file" {
    const core_files = [_][]const u8{
        "src/raft.zig",
        "src/membership.zig",
        "src/detector.zig",
        "src/clock.zig",
        "src/log.zig",
    };
    const source = "const x = std.Io.Dir.cwd();\n";
    for (core_files) |path| {
        try testing.expect(tidy.is_core_purity_file(path));
        const violations = try tidy.check_banned_pattern(testing.allocator, path, source, "std.Io");
        defer testing.allocator.free(violations);
        try testing.expectEqual(@as(usize, 1), violations.len);
        try testing.expectEqualStrings(path, violations[0].path);
        try testing.expectEqualStrings("std.Io", violations[0].pattern);
    }
}

test "tidy: check_banned_pattern returns zero std.Io violations for a core-purity file with none" {
    const source =
        \\const std = @import("std");
        \\
        \\pub fn step(clock: Clock) void {
        \\    _ = clock;
        \\}
        \\
    ;
    const violations = try tidy.check_banned_pattern(
        testing.allocator,
        "src/raft.zig",
        source,
        "std.Io",
    );
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: a std.Io-boundary file like src/driver.zig is excluded despite containing std.Io" {
    // The key file-scoping behavior: the same substring that gets flagged in src/raft.zig
    // must NOT cause src/driver.zig to be treated as a core-purity file.
    const path = "src/driver.zig";
    try testing.expect(!tidy.is_core_purity_file(path));

    // Sanity: the substring really is present, so a non-scoped check (check_banned_pattern
    // called unconditionally, as std.debug.print/std.time. are) would have flagged it.
    const source = "pub fn run(io: std.Io) void {\n    _ = io;\n}\n";
    const unscoped = try tidy.check_banned_pattern(testing.allocator, path, source, "std.Io");
    defer testing.allocator.free(unscoped);
    try testing.expectEqual(@as(usize, 1), unscoped.len);
}

// -- check_wire_usize --------------------------------------------------------------------------

test "tidy: check_wire_usize flags a usize field inside a wire struct" {
    const source =
        \\pub const Entry = struct {
        \\    index: usize,
        \\    term: u64,
        \\};
        \\
    ;
    const violations = try tidy.check_wire_usize(testing.allocator, "src/types.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 2), violations[0].line);
    try testing.expectEqualStrings("Entry", violations[0].type_name);
}

test "tidy: check_wire_usize accepts an all-u64 wire struct" {
    const source =
        \\pub const HardState = struct {
        \\    term: u64,
        \\    voted_for: u64,
        \\};
        \\
    ;
    const violations = try tidy.check_wire_usize(testing.allocator, "src/types.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_wire_usize ignores usize fields outside the named wire structs" {
    const source =
        \\pub const Scratch = struct {
        \\    len: usize,
        \\};
        \\
    ;
    const violations = try tidy.check_wire_usize(testing.allocator, "src/types.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_wire_usize flags a usize field inside a wire union" {
    const source =
        \\pub const Message = union(enum) {
        \\    vote: struct { count: usize },
        \\};
        \\
    ;
    const violations = try tidy.check_wire_usize(testing.allocator, "src/types.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqualStrings("Message", violations[0].type_name);
}

test "tidy: check_wire_usize does not match a name that is a substring of another identifier" {
    const source =
        \\pub const EntrySet = struct {
        \\    count: usize,
        \\};
        \\
    ;
    const violations = try tidy.check_wire_usize(testing.allocator, "src/types.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}

test "tidy: check_wire_usize flags a usize field inside an extern wire struct" {
    // ADR-004: HardState is `extern struct` for byte-stable layout; the check must not treat
    // the `extern` modifier as an excuse to skip the struct.
    const source =
        \\pub const HardState = extern struct {
        \\    term: u64,
        \\    commit_index: usize,
        \\};
        \\
    ;
    const violations = try tidy.check_wire_usize(testing.allocator, "src/types.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqualStrings("HardState", violations[0].type_name);
}

test "tidy: check_wire_usize flags a usize field inside a packed wire struct" {
    const source =
        \\pub const HardState = packed struct {
        \\    term: u64,
        \\    commit_index: usize,
        \\};
        \\
    ;
    const violations = try tidy.check_wire_usize(testing.allocator, "src/types.zig", source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqualStrings("HardState", violations[0].type_name);
}

// -- has_module_header -------------------------------------------------------------------------

test "tidy: has_module_header accepts a file starting with //!" {
    try testing.expect(tidy.has_module_header("//! module doc\nconst x = 1;\n"));
}

test "tidy: has_module_header rejects a file with no header" {
    try testing.expect(!tidy.has_module_header("const x = 1;\n"));
}

test "tidy: has_module_header rejects a file whose first line is a regular comment" {
    try testing.expect(!tidy.has_module_header("// not a module header\nconst x = 1;\n"));
}

test "tidy: has_module_header rejects an empty file" {
    try testing.expect(!tidy.has_module_header(""));
}

// -- check_file_size_only (tools/*.zig + build.zig size-only widening) --------------------------
//
// `check_file()` runs both the size checks and the ban-list checks and is `src/`-only.
// `check_file_size_only()` widens size-only coverage to `tools/*.zig` and `build.zig` without
// widening the ban list — `tools/tidy.zig` and `tools/tidy_test.zig` both contain literal
// ban-list substrings (inside string fixtures/messages) that would false-positive if a
// substring-scanning ban-list check ever ran over them. These tests build real files under a
// `std.testing.tmpDir` because, unlike every checker above, `check_file_size_only` reads from an
// `Io.Dir` rather than taking `source` directly.

test "tidy: check_file_size_only detects a line-too-long violation in a tools/*.zig-shaped file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const long_comment = "// " ++ &@as([150]u8, @splat('a'));
    const source = "//! fixture module\n" ++ long_comment ++ "\nfn f() void {}\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "example.zig", .data = source });

    const had_violation = try tidy.check_file_size_only(
        testing.allocator,
        testing.io,
        tmp.dir,
        "example.zig",
        "tools/example.zig",
        &[_]tidy.BaselineEntry{},
    );
    try testing.expect(had_violation);
}

test "tidy: check_file_size_only detects a function-length violation with no covering baseline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fn_source = comptime comptime_function_source("too_long", 71);
    const source = "//! fixture module\n" ++ fn_source;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.zig", .data = source });

    const had_violation = try tidy.check_file_size_only(
        testing.allocator,
        testing.io,
        tmp.dir,
        "big.zig",
        "tools/big.zig",
        &[_]tidy.BaselineEntry{},
    );
    try testing.expect(had_violation);
}

test "tidy: check_file_size_only accepts an over-limit function when a baseline entry covers it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fn_source = comptime comptime_function_source("covered_by_baseline", 71);
    const source = "//! fixture module\n" ++ fn_source;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.zig", .data = source });

    const baseline = [_]tidy.BaselineEntry{
        .{ .path = "tools/big.zig", .name = "covered_by_baseline", .lines_max = 71 },
    };
    const had_violation = try tidy.check_file_size_only(
        testing.allocator,
        testing.io,
        tmp.dir,
        "big.zig",
        "tools/big.zig",
        &baseline,
    );
    try testing.expect(!had_violation);
}

test "tidy: check_file_size_only detects a missing //! module header" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const source = "fn short() void {}\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "no_header.zig", .data = source });

    const had_violation = try tidy.check_file_size_only(
        testing.allocator,
        testing.io,
        tmp.dir,
        "no_header.zig",
        "tools/no_header.zig",
        &[_]tidy.BaselineEntry{},
    );
    try testing.expect(had_violation);
}

test "tidy: check_file_size_only returns false for a clean, small, well-formed file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const source = "//! fixture module\nfn short() void {}\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "clean.zig", .data = source });

    const had_violation = try tidy.check_file_size_only(
        testing.allocator,
        testing.io,
        tmp.dir,
        "clean.zig",
        "tools/clean.zig",
        &[_]tidy.BaselineEntry{},
    );
    try testing.expect(!had_violation);
}

test "tidy: check_file_size_only does not flag ban-list-only content that check_file would reject" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Deliberate trap: a bare `catch unreachable` (no proof comment) and a `std.debug.print`
    // call, each of which check_file's ban-list checks would flag on their own — see the
    // sanity assertions against the pure checkers below. The file stays small, keeps a //!
    // header, and has no long line or long function, so check_file_size_only (which never runs
    // the ban-list) must report no violation for it. This is the whole reason
    // check_file_size_only exists instead of reusing check_file for tools/*.zig.
    const source =
        \\//! fixture module
        \\const x = f() catch unreachable;
        \\std.debug.print("hi", .{});
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ban_trap.zig", .data = source });

    // Sanity: prove the fixture really would trip check_file's ban-list checks, so a future
    // no-op implementation of check_file_size_only (e.g. one that always returns false) can't
    // make this test pass vacuously without the fixture being a real trap.
    const catch_violations = try tidy.check_catch_unreachable(
        testing.allocator,
        "tools/ban_trap.zig",
        source,
    );
    defer testing.allocator.free(catch_violations);
    try testing.expect(catch_violations.len > 0);
    const print_violations = try tidy.check_banned_pattern(
        testing.allocator,
        "tools/ban_trap.zig",
        source,
        "std.debug.print",
    );
    defer testing.allocator.free(print_violations);
    try testing.expect(print_violations.len > 0);

    const had_violation = try tidy.check_file_size_only(
        testing.allocator,
        testing.io,
        tmp.dir,
        "ban_trap.zig",
        "tools/ban_trap.zig",
        &[_]tidy.BaselineEntry{},
    );
    try testing.expect(!had_violation);
}

test "tidy: check_file_size_only propagates an error for a file that does not exist" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try testing.expectError(error.FileNotFound, tidy.check_file_size_only(
        testing.allocator,
        testing.io,
        tmp.dir,
        "missing.zig",
        "tools/missing.zig",
        &[_]tidy.BaselineEntry{},
    ));
}

// -- Simulator purity (ADR-008, plan 004 item 2) -------------------------------------------

/// The ADR-008 list, spelled out here so the tidy constant is checked against the contract.
const adr_sim_banned = [_][]const u8{
    "std.time.",    "std.fs.",    "std.net.",      "std.Thread",
    "std.process.", "std.posix.", "std.os.",       "std.crypto.random",
    "std.Random",   "Io.Clock",   "Io.Dir",        "Io.File",
    "Io.net",       "Io.Mutex",   "Io.Group",      "Io.Threaded",
    "io.sleep",     "io.async",   "io.concurrent",
};

/// Test fixture only: total violations of every `sim_banned_patterns` entry in `source`.
fn sim_violation_count(source: []const u8) !usize {
    var total: usize = 0;
    inline for (tidy.sim_banned_patterns) |pattern| {
        const path = "src/sim/x.zig";
        const found = try tidy.check_banned_pattern(testing.allocator, path, source, pattern);
        defer testing.allocator.free(found);
        total += found.len;
    }
    return total;
}

test "tidy: sim_purity_dir is the anchored src/sim/ prefix" {
    try testing.expectEqualStrings("src/sim/", tidy.sim_purity_dir);
}

test "tidy: sim_banned_patterns is exactly the ADR-008 list, in order" {
    try testing.expectEqual(adr_sim_banned.len, tidy.sim_banned_patterns.len);
    inline for (tidy.sim_banned_patterns, 0..) |pattern, i| {
        try testing.expectEqualStrings(adr_sim_banned[i], pattern);
    }
}

test "tidy: is_sim_purity_file is true for src/sim.zig and every .zig under src/sim/" {
    const paths = [_][]const u8{
        "src/sim.zig",         "src/sim/prng.zig",   "src/sim/clock.zig",
        "src/sim/network.zig", "src/sim/x_test.zig", "src/sim/deeper/a.zig",
    };
    for (paths) |path| try testing.expect(tidy.is_sim_purity_file(path));
}

test "tidy: is_sim_purity_file prefix is anchored and directory-exact" {
    try testing.expect(!tidy.is_sim_purity_file("src/simx/a.zig"));
    try testing.expect(!tidy.is_sim_purity_file("src/sim_extra/a.zig"));
    try testing.expect(!tidy.is_sim_purity_file("other/src/sim/a.zig"));
    try testing.expect(!tidy.is_sim_purity_file("sim/a.zig"));
    try testing.expect(!tidy.is_sim_purity_file("tools/src/sim/a.zig"));
    try testing.expect(!tidy.is_sim_purity_file("src/sub/sim.zig"));
    try testing.expect(!tidy.is_sim_purity_file("sim.zig"));
    try testing.expect(!tidy.is_sim_purity_file("src/simulation.zig"));
}

test "tidy: is_sim_purity_file matches only .zig files under the directory" {
    try testing.expect(!tidy.is_sim_purity_file("src/sim/notes.txt"));
    try testing.expect(!tidy.is_sim_purity_file("src/sim/a.zig.orig"));
    try testing.expect(!tidy.is_sim_purity_file("src/sim/"));
    try testing.expect(!tidy.is_sim_purity_file("src/sim"));
}

test "tidy: sim purity does not make raft files simulator files or the reverse" {
    try testing.expect(!tidy.is_sim_purity_file("src/raft.zig"));
    try testing.expect(!tidy.is_sim_purity_file("src/raft/node.zig"));
    try testing.expect(!tidy.is_core_purity_file("src/sim.zig"));
    try testing.expect(!tidy.is_core_purity_file("src/sim/network.zig"));
}

test "tidy: std.time in a src/sim/ fixture is flagged by the sim patterns" {
    const path = "src/sim/x.zig";
    const source = "pub fn now() i64 {\n    return std.time.milliTimestamp();\n}\n";
    try testing.expect(tidy.is_sim_purity_file(path));
    const violations = try tidy.check_banned_pattern(testing.allocator, path, source, "std.time.");
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 2), violations[0].line);
    try testing.expectEqual(@as(usize, 1), try sim_violation_count(source));
}

test "tidy: every ADR-008 banned pattern is flagged once in a sim fixture line" {
    inline for (adr_sim_banned) |pattern| {
        const source = "const x = " ++ pattern ++ "foo;\n";
        try testing.expect((try sim_violation_count(source)) >= 1);
    }
}

test "tidy: std.Io is not banned in simulator files" {
    const source =
        \\pub fn step(simulation: *Simulation, io: std.Io) Error!void {
        \\    var writer: *std.Io.Writer = undefined;
        \\    _ = .{ simulation, io, writer };
        \\}
        \\
    ;
    try testing.expectEqual(@as(usize, 0), try sim_violation_count(source));
}

test "tidy: a clean sim fixture has no violations and every banned line is counted" {
    try testing.expectEqual(@as(usize, 0), try sim_violation_count("const a = 1;\n"));
    const dirty = "const a = std.Random.DefaultPrng;\nconst b = std.Thread.spawn;\n";
    try testing.expectEqual(@as(usize, 2), try sim_violation_count(dirty));
}

// -- Simulator purity: bare tokens and comment lines (plan 004 item 2 review) --------------

const adr_sim_tokens = [_][]const u8{
    "std.time", "std.crypto", "std.c.", "std.os",   "std.posix",
    "std.fs",   "io.random",  "io.now", "@cImport",
};

/// Test fixture only: the violations `check_sim_purity` finds in `source`, freed by the caller.
fn sim_purity_of(source: []const u8) ![]tidy.BannedPatternViolation {
    return tidy.check_sim_purity(testing.allocator, "src/sim/x.zig", source);
}

test "tidy: sim_banned_tokens is exactly the review list, in order" {
    try testing.expectEqual(adr_sim_tokens.len, tidy.sim_banned_tokens.len);
    inline for (tidy.sim_banned_tokens, 0..) |token, i| {
        try testing.expectEqualStrings(adr_sim_tokens[i], token);
    }
}

test "tidy: check_sim_purity flags an aliased std.time that the dotted pattern misses" {
    const source = "const t = std.time;\nconst now = t.milliTimestamp();\n";
    const violations = try sim_purity_of(source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
    try testing.expectEqual(@as(u32, 1), violations[0].line);
    try testing.expectEqual(@as(usize, 0), try sim_violation_count(source));
}

test "tidy: check_sim_purity flags every bare token once per line" {
    inline for (adr_sim_tokens) |token| {
        const source = "const x = " ++ token ++ "foo;\n";
        const violations = try sim_purity_of(source);
        defer testing.allocator.free(violations);
        try testing.expectEqual(@as(usize, 1), violations.len);
    }
    const doubled = "const a = std.time.Instant; const b = std.Thread;\n";
    const violations = try sim_purity_of(doubled);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 1), violations.len);
}

test "tidy: check_sim_purity ignores comment lines but not code with a trailing comment" {
    const comments =
        \\//! Never calls std.time.milliTimestamp.
        \\/// Not std.Random, not std.fs, not @cImport.
        \\    // io.now would be wrong here
        \\const ok = 1;
        \\
    ;
    const quiet = try sim_purity_of(comments);
    defer testing.allocator.free(quiet);
    try testing.expectEqual(@as(usize, 0), quiet.len);
    const trailing = "const t = std.crypto; // trailing\n";
    const loud = try sim_purity_of(trailing);
    defer testing.allocator.free(loud);
    try testing.expectEqual(@as(usize, 1), loud.len);
    try testing.expectEqual(@as(u32, 1), loud[0].line);
}

test "tidy: check_sim_purity leaves std.Io alone and a clean file clean" {
    const source = "fn step(io: std.Io) void {\n    _ = io;\n}\nconst c = std.testing.io;\n";
    const violations = try sim_purity_of(source);
    defer testing.allocator.free(violations);
    try testing.expectEqual(@as(usize, 0), violations.len);
}
