//! Checks that the Zig snippets in the docs match `run` in
//! tests/usageExample.zig, and pins the 0.1.0 version.
//!
//! The build runs this binary with the repo root as its working directory.
//! Files that the packaged tree omits (docs/, CHANGELOG.md, Documentation/)
//! are skipped when absent. README.md and build.zig.zon are always checked.

const std = @import("std");

const testing = std.testing;
const Allocator = std.mem.Allocator;

const max_file_bytes = 1 << 20;

/// Drops carriage returns so Windows checkouts (CRLF) match the LF sources.
fn stripCr(allocator: Allocator, source: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, source, '\r') == null) return try allocator.dupe(u8, source);
    return std.mem.replaceOwned(u8, allocator, source, "\r", "");
}

fn readOptional(allocator: Allocator, path: []const u8) !?[]u8 {
    const cwd = std.Io.Dir.cwd();
    const raw = cwd.readFileAlloc(testing.io, path, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return try stripCr(allocator, raw);
}

fn readRequired(allocator: Allocator, path: []const u8) ![]u8 {
    return (try readOptional(allocator, path)) orelse {
        std.debug.print("missing required file: {s}\n", .{path});
        return error.FileNotFound;
    };
}

/// Trims whitespace and drops a trailing `//` comment.
fn normalise(line: []const u8) []const u8 {
    const code = if (std.mem.indexOf(u8, line, "//")) |at| line[0..at] else line;
    return std.mem.trim(u8, code, " \t\r");
}

const LineSet = std.StringHashMapUnmanaged(void);

/// Collects the normalised lines of `run` in the usage example.
fn runLines(arena: Allocator, source_raw: []const u8) !LineSet {
    const source = try stripCr(arena, source_raw);
    const start_marker = "pub fn run(";
    const start = std.mem.indexOf(u8, source, start_marker) orelse return error.RunNotFound;
    const end = std.mem.indexOfPos(u8, source, start, "\n}\n") orelse return error.RunNotFound;
    var set: LineSet = .empty;
    var lines = std.mem.splitScalar(u8, source[start..end], '\n');
    _ = lines.next(); // the signature
    while (lines.next()) |raw| {
        const line = normalise(raw);
        if (line.len == 0) continue;
        try set.put(arena, line, {});
        // A documented `_ = try x` stands for `const name = try x` in run.
        if (std.mem.startsWith(u8, line, "const ")) {
            if (std.mem.indexOf(u8, line, " = try ")) |at| {
                const alias = try std.fmt.allocPrint(arena, "_ = try {s}", .{line[at + " = try ".len ..]});
                try set.put(arena, alias, {});
            }
        }
    }
    // The import sits at the top of the example file.
    try set.put(arena, "const airdb = @import(\"airdb\");", {});
    return set;
}

/// Checks every Zig fence in `markdown` against `allowed`. Returns how many
/// fences were checked. A fence that mentions `b.dependency` is build.zig
/// consumer code and is skipped.
fn checkFences(allocator: Allocator, allowed: LineSet, markdown_raw: []const u8, name: []const u8) !usize {
    const markdown = try stripCr(allocator, markdown_raw);
    var checked: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, markdown, cursor, "```zig\n")) |open| {
        const body_start = open + "```zig\n".len;
        const close = std.mem.indexOfPos(u8, markdown, body_start, "\n```") orelse return error.UnclosedFence;
        cursor = close + 1;
        const body = markdown[body_start..close];
        if (std.mem.indexOf(u8, body, "b.dependency") != null) continue;
        checked += 1;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw| {
            const line = normalise(raw);
            if (line.len == 0) continue;
            // The docs show a literal path where run() takes `path`.
            const placeholder = "\"/abs/path/app.airdb\"";
            const substituted = try std.mem.replaceOwned(u8, testing.allocator, line, placeholder, "path");
            defer testing.allocator.free(substituted);
            if (!allowed.contains(substituted)) {
                std.debug.print("{s}: documented line not in run(): {s}\n", .{ name, line });
                return error.SnippetDrift;
            }
        }
    }
    return checked;
}

test "documented Zig snippets match run() in the usage example" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const example = try readRequired(arena, "tests/usageExample.zig");
    const allowed = try runLines(arena, example);

    const readme = try readRequired(arena, "README.md");
    const readme_fences = try checkFences(arena, allowed, readme, "README.md");
    try testing.expect(readme_fences >= 1);

    if (try readOptional(arena, "docs/usage.md")) |usage| {
        const usage_fences = try checkFences(arena, allowed, usage, "docs/usage.md");
        // create/open, write, read and query.
        try testing.expect(usage_fences >= 4);
    }
}

fn firstReleaseHeading(changelog: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, changelog, '\n');
    while (lines.next()) |raw| {
        if (std.mem.startsWith(u8, raw, "## [")) return std.mem.trim(u8, raw, " \t\r");
    }
    return null;
}

test "the package version is 0.1.0 everywhere it is reported" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const zon = try readRequired(arena, "build.zig.zon");
    try testing.expect(std.mem.indexOf(u8, zon, ".version = \"0.1.0\",") != null);

    if (try readOptional(arena, "CHANGELOG.md")) |changelog| {
        const heading = firstReleaseHeading(changelog) orelse return error.NoReleaseHeading;
        try testing.expect(std.mem.startsWith(u8, heading, "## [0.1.0]"));
    }

    if (try readOptional(arena, "Documentation/FormatStability.md")) |stability| {
        try testing.expect(std.mem.indexOf(u8, stability, "`build.zig.zon` reports version 0.1.0") != null);
    }
}

fn countNeedle(source: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, needle)) |at| {
        count += 1;
        cursor = at + needle.len;
    }
    return count;
}

test "usage example tests call run()" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = try readRequired(arena, "tests/usageExample.zig");
    try testing.expect(std.mem.indexOf(
        u8,
        source,
        "test \"the documented Zig usage example opens a database, writes, reads and queries\"",
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        source,
        "test \"run() is invoked and returns the first object key\"",
    ) != null);
    // `_ = &run` compiles the function but does not call it. Both tests must
    // contain a real `try run(` call.
    try testing.expectEqual(@as(usize, 2), countNeedle(source, "try run("));
}

fn withCrlf(allocator: Allocator, source: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, allocator, source, "\n", "\r\n");
}

test "snippet matching accepts CRLF line endings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const example = try withCrlf(arena, try readRequired(arena, "tests/usageExample.zig"));
    const allowed = try runLines(arena, example);

    const readme = try withCrlf(arena, try readRequired(arena, "README.md"));
    try testing.expect((try checkFences(arena, allowed, readme, "README.md")) >= 1);

    if (try readOptional(arena, "docs/usage.md")) |usage_lf| {
        const usage = try withCrlf(arena, usage_lf);
        try testing.expect((try checkFences(arena, allowed, usage, "docs/usage.md")) >= 4);
    }
}
