const std = @import("std");

// Negative fixture: a package that exports {airdb, extra}. The exported-module
// checker must reject it.
pub fn build(b: *std.Build) void {
    _ = b.addModule("airdb", .{ .root_source_file = b.path("airdb.zig") });
    _ = b.addModule("extra", .{ .root_source_file = b.path("extra.zig") });
}
