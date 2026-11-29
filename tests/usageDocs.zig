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

const import_line = "const airdb = @import(\"airdb\");";

/// Puts a line in a form that both `run` and the docs can match. A documented
/// `_ = try x` stands for `const name = try x` in `run`, so both map to the
/// first form. The docs show a literal path where `run` takes `path`.
fn canonical(arena: Allocator, line: []const u8) ![]const u8 {
    const placeholder = "\"/abs/path/app.airdb\"";
    const substituted = try std.mem.replaceOwned(u8, arena, line, placeholder, "path");
    if (std.mem.startsWith(u8, substituted, "const ")) {
        if (std.mem.indexOf(u8, substituted, " = try ")) |at| {
            return std.fmt.allocPrint(arena, "_ = try {s}", .{substituted[at + " = try ".len ..]});
        }
    }
    return substituted;
}

/// Lines that exist only to test `run`, never shown in the docs.
fn isTestOnly(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "try testing.expect") or
        std.mem.startsWith(u8, line, "return ");
}

/// The ordered, normalised documented lines of `run` in the usage example.
fn runLines(arena: Allocator, source_raw: []const u8) ![]const []const u8 {
    const source = try stripCr(arena, source_raw);
    const start_marker = "pub fn run(";
    const start = std.mem.indexOf(u8, source, start_marker) orelse return error.RunNotFound;
    const end = std.mem.indexOfPos(u8, source, start, "\n}\n") orelse return error.RunNotFound;
    var list: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, source[start..end], '\n');
    _ = lines.next(); // the signature
    while (lines.next()) |raw| {
        const line = normalise(raw);
        if (line.len == 0 or isTestOnly(line)) continue;
        try list.append(arena, try canonical(arena, line));
    }
    return list.items;
}

fn containsSlice(sequence: []const []const u8, slice: []const []const u8) bool {
    if (slice.len == 0) return true;
    if (slice.len > sequence.len) return false;
    var at: usize = 0;
    while (at + slice.len <= sequence.len) : (at += 1) {
        for (slice, 0..) |line, i| {
            if (!std.mem.eql(u8, sequence[at + i], line)) break;
        } else return true;
    }
    return false;
}

/// Checks every Zig fence in `markdown`. A fence that mentions `b.dependency`
/// is build.zig consumer code: it must set `.release` and not `.optimize`.
/// Every other fence must be a contiguous, in-order slice of `sequence`. A
/// leading import line is allowed. Returns how many fences were checked.
fn checkFences(allocator: Allocator, sequence: []const []const u8, markdown_raw: []const u8, name: []const u8) !usize {
    const markdown = try stripCr(allocator, markdown_raw);
    var checked: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, markdown, cursor, "```zig\n")) |open| {
        const body_start = open + "```zig\n".len;
        const close = std.mem.indexOfPos(u8, markdown, body_start, "\n```") orelse return error.UnclosedFence;
        cursor = close + 1;
        const body = markdown[body_start..close];
        checked += 1;
        if (std.mem.indexOf(u8, body, "b.dependency") != null) {
            if (std.mem.indexOf(u8, body, ".release =") == null or
                std.mem.indexOf(u8, body, ".optimize =") != null)
            {
                std.debug.print("{s}: b.dependency fence must set .release and not .optimize\n", .{name});
                return error.SnippetDrift;
            }
            continue;
        }
        var fence: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw| {
            const line = normalise(raw);
            if (line.len == 0) continue;
            if (fence.items.len == 0 and std.mem.eql(u8, line, import_line)) continue;
            try fence.append(allocator, try canonical(allocator, line));
        }
        if (!containsSlice(sequence, fence.items)) {
            std.debug.print("{s}: fence is not a contiguous, ordered slice of run():\n{s}\n", .{ name, body });
            return error.SnippetDrift;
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
        // dependency, create/open, write, read and query.
        try testing.expect(usage_fences >= 5);
        try checkFetchUrl(usage, try zonVersion(try readRequired(arena, "build.zig.zon")));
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
        try testing.expect((try checkFences(arena, allowed, usage, "docs/usage.md")) >= 5);
    }
}

fn zonVersion(zon: []const u8) ![]const u8 {
    const key = ".version = \"";
    const at = std.mem.indexOf(u8, zon, key) orelse return error.NoZonVersion;
    const rest = zon[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return error.NoZonVersion;
    return rest[0..end];
}

/// The documented `zig fetch` URL must name the tag `v` + the zon version.
fn checkFetchUrl(usage: []const u8, version: []const u8) !void {
    const key = "zig fetch --save ";
    const at = std.mem.indexOf(u8, usage, key) orelse return error.NoFetchUrl;
    const rest = usage[at + key.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
    const url = rest[0..end];
    var buffer: [128]u8 = undefined;
    const tag = try std.fmt.bufPrint(&buffer, "/refs/tags/v{s}.tar.gz", .{version});
    if (!std.mem.endsWith(u8, url, tag)) {
        std.debug.print("fetch URL does not use tag v{s}: {s}\n", .{ version, url });
        return error.SnippetDrift;
    }
}

test "the documented fetch URL uses the zon version" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const version = try zonVersion(try readRequired(arena, "build.zig.zon"));
    if (try readOptional(arena, "docs/usage.md")) |usage| {
        try checkFetchUrl(usage, version);
        const stale = try std.mem.replaceOwned(u8, arena, usage, "/v0.1.0.tar.gz", "/v0.2.0.tar.gz");
        try testing.expectError(error.SnippetDrift, checkFetchUrl(stale, version));
    }
}

fn expectDrift(arena: Allocator, sequence: []const []const u8, fence: []const u8) !void {
    const markdown = try std.fmt.allocPrint(arena, "```zig\n{s}\n```\n", .{fence});
    try testing.expectError(error.SnippetDrift, checkFences(arena, sequence, markdown, "negative"));
}

test "checkFences rejects fences that drift from run()" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sequence = try runLines(arena, try readRequired(arena, "tests/usageExample.zig"));

    // A correct short fence passes, so the failures below are not blanket.
    const good_write =
        \\writeTransaction.setRoot(directoryReference, .typeDirectory);
        \\_ = try writeTransaction.commit();
    ;
    const good = try std.fmt.allocPrint(arena, "```zig\n{s}\n```\n", .{good_write});
    try testing.expectEqual(@as(usize, 1), try checkFences(arena, sequence, good, "positive"));

    // Wrong line: setRoot without the kind argument.
    try expectDrift(arena, sequence,
        \\writeTransaction.setRoot(directoryReference);
        \\_ = try writeTransaction.commit();
    );
    // Wrong values.
    try expectDrift(arena, sequence,
        \\.{ .int = 1 }, .{ .bytes = "Ada" }, .{ .int = 1816 },
    );
    try expectDrift(arena, sequence,
        \\.{ .predicate = .{ .comparison = .{ .property = 2, .operator = .eq, .value = .{ .int = 1816 } } } },
    );
    // Dropped line.
    try expectDrift(arena, sequence,
        \\var writeTransaction = try database.beginWrite();
        \\_ = try writeTransaction.commit();
    );
    // Reordered lines.
    try expectDrift(arena, sequence,
        \\_ = try writeTransaction.commit();
        \\writeTransaction.setRoot(directoryReference, .typeDirectory);
    );
    // A later line moved into an earlier fence.
    try expectDrift(arena, sequence,
        \\writeTransaction.setRoot(directoryReference, .typeDirectory);
        \\_ = try writeTransaction.commit();
        \\defer readTransaction.end();
    );
}

test "checkFences pins the b.dependency fence to .release" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sequence = try runLines(arena, try readRequired(arena, "tests/usageExample.zig"));
    const ok = "```zig\nconst a = b.dependency(\"airdb\", .{ .release = true });\n```\n";
    try testing.expectEqual(@as(usize, 1), try checkFences(arena, sequence, ok, "ok"));
    try expectDrift(arena, sequence, "const a = b.dependency(\"airdb\", .{ .optimize = optimize });");
    try expectDrift(arena, sequence, "const a = b.dependency(\"airdb\", .{ .release = true, .optimize = optimize });");
}
