const std = @import("std");

// Out-of-tree consumer of the airdb package. `zig build` (the default install
// step) only evaluates this file, so the check stays a configure-time
// assertion and does not compile the library. The exported-module set must be
// exactly {"airdb"}. `-Dpackage=` selects the dependency to check; the
// negative fixture uses it to prove the checker rejects an extra module.
pub fn build(b: *std.Build) void {
    const package = b.option([]const u8, "package", "Dependency to check (default: airdb)") orelse "airdb";
    const dep = b.dependency(package, .{});

    var count: usize = 0;
    var has_airdb = false;
    var keys: std.ArrayList(u8) = .empty;
    for (dep.builder.modules.keys()) |name| {
        count += 1;
        if (std.mem.eql(u8, name, "airdb")) has_airdb = true;
        if (keys.items.len != 0) keys.appendSlice(b.allocator, ", ") catch @panic("OOM");
        keys.appendSlice(b.allocator, name) catch @panic("OOM");
    }
    if (!has_airdb or count != 1) {
        std.debug.print(
            "airdb must export exactly {{\"airdb\"}}; exported modules: {{{s}}}\n",
            .{keys.items},
        );
        std.process.exit(1);
    }

    // Only the real package is pinned to the tree under test. The fixture is a
    // different tree by design, so it must reach the exact-set check alone.
    if (std.mem.eql(u8, package, "airdb")) pinPackageRoot(b, dep);

    // Proves the public module is retrievable under the name "airdb".
    const airdb_mod = dep.module("airdb");
    // Kept as a compile step, not the default, so a full consumer build remains
    // available without slowing `zig build test`.
    const exe = b.addExecutable(.{
        .name = "exportedModules",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "airdb", .module = airdb_mod }},
        }),
    });
    const compile_step = b.step("compile", "Compile a trivial consumer of airdb");
    compile_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
}

// The consumer's airdb dependency (zon path "../..") must be the same tree the
// parent `zig build test` runs in, which may be a paths-only packaging copy.
fn pinPackageRoot(b: *std.Build, dep: *std.Build.Dependency) void {
    const expected_raw = b.graph.environ_map.get("AIRDB_PACKAGE_ROOT") orelse
        fail("AIRDB_PACKAGE_ROOT is not set; the exported-module check must be run by `zig build test`");
    const actual_raw = dep.builder.root.toString(b.allocator) catch @panic("OOM");
    const expected = realPath(b, expected_raw);
    const actual = realPath(b, actual_raw);
    const same = if (@import("builtin").os.tag == .windows)
        std.ascii.eqlIgnoreCase(expected, actual)
    else
        std.mem.eql(u8, expected, actual);
    if (!same) {
        std.debug.print(
            "airdb dependency is not the package under test; dependency: {s}; package root: {s}\n",
            .{ actual, expected },
        );
        std.process.exit(1);
    }
}

fn realPath(b: *std.Build, path: []const u8) []const u8 {
    const cwd = std.process.currentPathAlloc(b.graph.io, b.allocator) catch @panic("cwd");
    const abs = std.fs.path.resolve(b.allocator, &.{ cwd, path }) catch @panic("OOM");
    return std.Io.Dir.realPathFileAbsoluteAlloc(b.graph.io, abs, b.allocator) catch |err|
        failFmt("cannot resolve {s}: {t}", .{ abs, err });
}

fn failFmt(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn fail(msg: []const u8) noreturn {
    std.debug.print("{s}\n", .{msg});
    std.process.exit(1);
}
