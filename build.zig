const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });

    const mod = b.addModule("airdb", .{
        .root_source_file = b.path("src/airdb.zig"),
        .target = target,
        .optimize = optimize,
        // The storage engine calls libc directly for durability and
        // multi-process coordination: fcntl(F_FULLFSYNC) on Darwin, plus
        // flock/getpid. macOS links libc implicitly; Linux requires it to be
        // requested explicitly.
        .link_libc = true,
    });

    // Test and bench helpers. createModule keeps it out of the package's
    // exported modules. A compilation imports this or `airdb`, never both.
    const internal_mod = b.createModule(.{
        .root_source_file = b.path("src/airdb_internal.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const lib_tests = b.addTest(.{
        .root_module = mod,
    });

    const int_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/storageTest.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "airdb_internal", .module = internal_mod },
        },
    });
    const int_tests = b.addTest(.{
        .root_module = int_test_mod,
    });

    // Public surface test: observes the real package module.
    const public_api_mod = b.createModule(.{
        .root_source_file = b.path("tests/publicApi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "airdb", .module = mod },
        },
    });
    const public_api_tests = b.addTest(.{ .root_module = public_api_mod });
    const run_public_api = b.addRunArtifact(public_api_tests);

    const run_lib = b.addRunArtifact(lib_tests);
    const run_int = b.addRunArtifact(int_tests);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_lib.step);
    test_step.dependOn(&run_int.step);
    test_step.dependOn(&run_public_api.step);

    // Inward-dependency architecture test. It reads src/ at run time, so it runs
    // from the repo root and is never cached.
    const arch_mod = b.createModule(.{
        .root_source_file = b.path("tests/architectureTest.zig"),
        .target = target,
        .optimize = optimize,
    });
    const arch_tests = b.addTest(.{ .root_module = arch_mod });
    const run_arch = b.addRunArtifact(arch_tests);
    run_arch.setCwd(b.path("."));
    run_arch.has_side_effects = true;
    test_step.dependOn(&run_arch.step);

    // Exported-module check: an out-of-tree consumer asserts the package
    // exposes only "airdb". Its own build runs with private cache dirs.
    const cwd = std.process.currentPathAlloc(b.graph.io, b.graph.arena) catch @panic("cwd");
    const check_dir = std.fs.path.resolve(b.graph.arena, &.{ cwd, "tests/exportedModules" }) catch
        @panic("exportedModules path");
    const run_exports = blk: {
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        run.setName("check exported modules");
        run.setCwd(b.path("tests/exportedModules"));
        run.setEnvironmentVariable("ZIG_LOCAL_CACHE_DIR", b.pathJoin(&.{ check_dir, ".zig-cache", "local" }));
        run.setEnvironmentVariable("ZIG_GLOBAL_CACHE_DIR", b.pathJoin(&.{ check_dir, ".zig-cache", "global" }));
        // Hashed into the consumer configure cache, unlike an environment variable.
        run.addArg(b.fmt("-Dpackage_root={s}", .{cwd}));
        run.has_side_effects = true;
        break :blk run;
    };
    test_step.dependOn(&run_exports.step);

    // Negative fixture: a package exporting {airdb, extra} must be rejected by
    // the same checker. It is not given -Dpackage_root (a different tree by
    // design) so only the exact-set assertion can make it fail.
    const run_fixture = blk: {
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "-Dpackage=fixture_extra" });
        run.setName("check exported modules rejects extra module");
        run.setCwd(b.path("tests/exportedModules"));
        run.setEnvironmentVariable("ZIG_LOCAL_CACHE_DIR", b.pathJoin(&.{ check_dir, ".zig-cache", "local-fixture" }));
        run.setEnvironmentVariable("ZIG_GLOBAL_CACHE_DIR", b.pathJoin(&.{ check_dir, ".zig-cache", "global-fixture" }));
        run.expectExitCode(1);
        run.expectStdErrMatch("airdb must export exactly {\"airdb\"}; exported modules: {airdb, extra}");
        run.has_side_effects = true;
        break :blk run;
    };
    test_step.dependOn(&run_fixture.step);

    // Proves the package-root pin fires: a wrong -Dpackage_root must be
    // rejected even when the exported set is exactly {"airdb"}.
    const wrong_root = std.fs.path.resolve(b.graph.arena, &.{ cwd, "tests" }) catch
        @panic("wrong package root");
    const run_wrong_root = blk: {
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        run.setName("check exported modules rejects wrong package root");
        run.setCwd(b.path("tests/exportedModules"));
        run.setEnvironmentVariable("ZIG_LOCAL_CACHE_DIR", b.pathJoin(&.{ check_dir, ".zig-cache", "local-wrong-root" }));
        run.setEnvironmentVariable("ZIG_GLOBAL_CACHE_DIR", b.pathJoin(&.{ check_dir, ".zig-cache", "global-wrong-root" }));
        run.addArg(b.fmt("-Dpackage_root={s}", .{wrong_root}));
        run.expectExitCode(1);
        // Path-free substring: Windows may differ in separators or CRLF after the phrase.
        run.expectStdErrMatch("airdb dependency is not the package under test");
        run.has_side_effects = true;
        break :blk run;
    };
    test_step.dependOn(&run_wrong_root.step);

    // Proves the pin is equality, not a prefix match: a -Dpackage_root that is
    // a strict prefix of the dependency path must still be rejected.
    const prefix_root = std.fs.path.resolve(b.graph.arena, &.{ cwd, ".." }) catch
        @panic("prefix package root");
    const run_prefix_root = blk: {
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        run.setName("check exported modules rejects prefix package root");
        run.setCwd(b.path("tests/exportedModules"));
        run.setEnvironmentVariable("ZIG_LOCAL_CACHE_DIR", b.pathJoin(&.{ check_dir, ".zig-cache", "local-prefix-root" }));
        run.setEnvironmentVariable("ZIG_GLOBAL_CACHE_DIR", b.pathJoin(&.{ check_dir, ".zig-cache", "global-prefix-root" }));
        run.addArg(b.fmt("-Dpackage_root={s}", .{prefix_root}));
        run.expectExitCode(1);
        // Path-free substring: Windows may differ in separators or CRLF after the phrase.
        run.expectStdErrMatch("airdb dependency is not the package under test");
        run.has_side_effects = true;
        break :blk run;
    };
    test_step.dependOn(&run_prefix_root.step);

    // Standalone performance harness. Not part of `test` so CI stays fast.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .imports = &.{.{ .name = "airdb_internal", .module = internal_mod }},
    });
    const bench_exe = b.addExecutable(.{ .name = "airdb-bench", .root_module = bench_mod });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run the performance benchmark suite");
    bench_step.dependOn(&run_bench.step);

    // Static library exposing the C ABI for language bindings. The library's
    // root is cApi.zig so its top-level `export fn` symbols are emitted (they
    // would be tree-shaken if reached only through a re-export).
    const ffi_mod = b.createModule(.{
        .root_source_file = b.path("src/cApi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const lib = b.addLibrary(.{
        .name = "airdb",
        .root_module = ffi_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);
    // The C header is installed alongside the library.
    lib.installHeader(b.path("include/airdb.h"), "airdb.h");

    // C smoke test: compile tests/cApiSmoke.c against include/airdb.h, link the
    // static library, and run it. Proves the C ABI is callable end to end. Its
    // fixed "/tmp/..." path is POSIX-only, so the run is skipped on Windows (the
    // ABI logic it exercises is platform-neutral).
    if (target.result.os.tag != .windows) {
        const c_smoke_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        c_smoke_mod.addCSourceFile(.{ .file = b.path("tests/cApiSmoke.c") });
        c_smoke_mod.addIncludePath(b.path("include"));
        c_smoke_mod.linkLibrary(lib);
        const c_smoke = b.addExecutable(.{
            .name = "cApiSmoke",
            .root_module = c_smoke_mod,
        });
        const run_c_smoke = b.addRunArtifact(c_smoke);
        test_step.dependOn(&run_c_smoke.step);
    }

    const packaging_check = b.option(bool, "packaging_check", "Check the installed C header and a .paths-only package tree") orelse true;
    if (packaging_check) {
        const check_mod = b.createModule(.{
            .root_source_file = b.path("tests/packagingCheck.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        });
        const check_exe = b.addExecutable(.{ .name = "packagingCheck", .root_module = check_mod });

        // The installed header must match include/airdb.h.
        const run_header = b.addRunArtifact(check_exe);
        run_header.setName("check installed airdb.h");
        run_header.addArg("header");
        run_header.addFileArg(b.path("include/airdb.h"));
        run_header.addDirectoryArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "" } });
        run_header.step.dependOn(b.getInstallStep());
        test_step.dependOn(&run_header.step);

        // A tree holding only the .paths entries must build and pass its tests.
        const run_paths = b.addRunArtifact(check_exe);
        run_paths.setName("check .paths-only package tree");
        run_paths.addArg("paths");
        run_paths.addFileArg(std.Build.LazyPath.zig_exe);
        run_paths.addDirectoryArg(b.path("."));
        run_paths.addDirectoryArg(.{ .relative = .{ .base = .local_cache, .sub_path = "" } });
        run_paths.addDirectoryArg(.{ .relative = .{ .base = .global_cache, .sub_path = "" } });
        inline for (@import("build.zig.zon").paths) |entry| run_paths.addArg(entry);
        run_paths.has_side_effects = true;
        test_step.dependOn(&run_paths.step);
    }
}
