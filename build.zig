// build.zig
const std = @import("std");

// libuv source files - common to all platforms
const libuv_common_sources = [_][]const u8{
    "third_party/libuv/src/fs-poll.c",
    "third_party/libuv/src/idna.c",
    "third_party/libuv/src/inet.c",
    "third_party/libuv/src/random.c",
    "third_party/libuv/src/strscpy.c",
    "third_party/libuv/src/strtok.c",
    "third_party/libuv/src/thread-common.c",
    "third_party/libuv/src/threadpool.c",
    "third_party/libuv/src/timer.c",
    "third_party/libuv/src/uv-common.c",
    "third_party/libuv/src/uv-data-getter-setters.c",
    "third_party/libuv/src/version.c",
};

// libuv source files - Unix/POSIX platforms (Linux, macOS, BSD)
const libuv_unix_sources = [_][]const u8{
    "third_party/libuv/src/unix/async.c",
    "third_party/libuv/src/unix/core.c",
    "third_party/libuv/src/unix/dl.c",
    "third_party/libuv/src/unix/fs.c",
    "third_party/libuv/src/unix/getaddrinfo.c",
    "third_party/libuv/src/unix/getnameinfo.c",
    "third_party/libuv/src/unix/loop-watcher.c",
    "third_party/libuv/src/unix/loop.c",
    "third_party/libuv/src/unix/pipe.c",
    "third_party/libuv/src/unix/poll.c",
    "third_party/libuv/src/unix/process.c",
    "third_party/libuv/src/unix/random-devurandom.c",
    "third_party/libuv/src/unix/signal.c",
    "third_party/libuv/src/unix/stream.c",
    "third_party/libuv/src/unix/tcp.c",
    "third_party/libuv/src/unix/thread.c",
    "third_party/libuv/src/unix/tty.c",
    "third_party/libuv/src/unix/udp.c",
};

// libuv source files - macOS/Darwin specific
const libuv_darwin_sources = [_][]const u8{
    "third_party/libuv/src/unix/proctitle.c",
    "third_party/libuv/src/unix/bsd-ifaddrs.c",
    "third_party/libuv/src/unix/kqueue.c",
    "third_party/libuv/src/unix/random-getentropy.c",
    "third_party/libuv/src/unix/darwin-proctitle.c",
    "third_party/libuv/src/unix/darwin.c",
    "third_party/libuv/src/unix/fsevents.c",
};

// libuv source files - Linux specific
const libuv_linux_sources = [_][]const u8{
    "third_party/libuv/src/unix/proctitle.c",
    "third_party/libuv/src/unix/linux.c",
    "third_party/libuv/src/unix/procfs-exepath.c",
    "third_party/libuv/src/unix/random-getrandom.c",
    "third_party/libuv/src/unix/random-sysctl-linux.c",
};

// libuv source files - Windows specific
const libuv_windows_sources = [_][]const u8{
    "third_party/libuv/src/win/async.c",
    "third_party/libuv/src/win/core.c",
    "third_party/libuv/src/win/detect-wakeup.c",
    "third_party/libuv/src/win/dl.c",
    "third_party/libuv/src/win/error.c",
    "third_party/libuv/src/win/fs.c",
    "third_party/libuv/src/win/fs-event.c",
    "third_party/libuv/src/win/getaddrinfo.c",
    "third_party/libuv/src/win/getnameinfo.c",
    "third_party/libuv/src/win/handle.c",
    "third_party/libuv/src/win/loop-watcher.c",
    "third_party/libuv/src/win/pipe.c",
    "third_party/libuv/src/win/thread.c",
    "third_party/libuv/src/win/poll.c",
    "third_party/libuv/src/win/process.c",
    "third_party/libuv/src/win/process-stdio.c",
    "third_party/libuv/src/win/signal.c",
    "third_party/libuv/src/win/snprintf.c",
    "third_party/libuv/src/win/stream.c",
    "third_party/libuv/src/win/tcp.c",
    "third_party/libuv/src/win/tty.c",
    "third_party/libuv/src/win/udp.c",
    "third_party/libuv/src/win/util.c",
    "third_party/libuv/src/win/winapi.c",
    "third_party/libuv/src/win/winsock.c",
};

// libuv system libraries - Windows only
const libuv_windows_libs = [_][]const u8{
    "psapi",
    "user32",
    "advapi32",
    "iphlpapi",
    "userenv",
    "ws2_32",
    "dbghelp",
    "ole32",
    "shell32",
};

fn buildSqliteLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("src/zerver/sql/dialects/sqlite/c"));
    mod.addCSourceFile(.{
        .file = b.path("src/zerver/sql/dialects/sqlite/c/sqlite3.c"),
        .flags = &[_][]const u8{
            "-DSQLITE_ENABLE_JSON1",
            "-DSQLITE_THREADSAFE=1",
        },
    });
    return b.addLibrary(.{
        .linkage = .static,
        .name = "sqlite3",
        .root_module = mod,
    });
}

fn buildLibuvLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Step.Compile {
    const os_tag = target.result.os.tag;
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("third_party/libuv/include"));
    mod.addIncludePath(b.path("third_party/libuv/src"));

    inline for (libuv_common_sources) |path| {
        mod.addCSourceFile(.{ .file = b.path(path), .flags = &[_][]const u8{} });
    }

    switch (os_tag) {
        .windows => {
            mod.addCMacro("WIN32_LEAN_AND_MEAN", "1");
            mod.addCMacro("_WIN32_WINNT", "0x0A00");
            mod.addCMacro("_CRT_DECLARE_NONSTDC_NAMES", "0");
            inline for (libuv_windows_sources) |path| {
                mod.addCSourceFile(.{ .file = b.path(path), .flags = &[_][]const u8{} });
            }
            inline for (libuv_windows_libs) |name| {
                mod.linkSystemLibrary(name, .{});
            }
        },
        .macos => {
            mod.addCMacro("_DARWIN_UNLIMITED_SELECT", "1");
            mod.addCMacro("_DARWIN_USE_64_BIT_INODE", "1");
            inline for (libuv_unix_sources) |path| {
                mod.addCSourceFile(.{ .file = b.path(path), .flags = &[_][]const u8{} });
            }
            inline for (libuv_darwin_sources) |path| {
                mod.addCSourceFile(.{ .file = b.path(path), .flags = &[_][]const u8{} });
            }
        },
        .linux => {
            mod.addCMacro("_GNU_SOURCE", "1");
            mod.addCMacro("_POSIX_C_SOURCE", "200112");
            inline for (libuv_unix_sources) |path| {
                mod.addCSourceFile(.{ .file = b.path(path), .flags = &[_][]const u8{} });
            }
            inline for (libuv_linux_sources) |path| {
                mod.addCSourceFile(.{ .file = b.path(path), .flags = &[_][]const u8{} });
            }
            mod.linkSystemLibrary("pthread", .{});
        },
        else => @panic("Unsupported platform: Zerver supports Windows, macOS, and Linux."),
    }

    return b.addLibrary(.{
        .linkage = .static,
        .name = "uv",
        .root_module = mod,
    });
}

fn createLibuvHeaderModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) *std.Build.Module {
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("third_party/libuv/include/uv.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tc.addIncludePath(b.path("third_party/libuv/include"));
    tc.addIncludePath(b.path("third_party/libuv/src"));
    switch (target.result.os.tag) {
        .windows => {
            tc.defineCMacro("WIN32_LEAN_AND_MEAN", "1");
            tc.defineCMacro("_WIN32_WINNT", "0x0A00");
            tc.defineCMacro("_CRT_DECLARE_NONSTDC_NAMES", "0");
        },
        .macos => {
            tc.defineCMacro("_DARWIN_UNLIMITED_SELECT", "1");
            tc.defineCMacro("_DARWIN_USE_64_BIT_INODE", "1");
        },
        .linux => {
            tc.defineCMacro("_GNU_SOURCE", "1");
            tc.defineCMacro("_POSIX_C_SOURCE", "200112");
        },
        else => {},
    }
    return tc.createModule();
}

fn addTimedTestRun(
    b: *std.Build,
    timeout_runner: *std.Build.Step.Compile,
    artifact: *std.Build.Step.Compile,
    parents: []const *std.Build.Step,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(timeout_runner);
    run.has_side_effects = true;
    run.stdio = .inherit;
    run.addArtifactArg(artifact);
    for (parents) |parent| {
        parent.dependOn(&run.step);
    }
    return run;
}

pub fn build(b: *std.Build) void {
    comptime {
        const min_zig_version = std.SemanticVersion{ .major = 0, .minor = 17, .patch = 0 };
        const current_zig_version = std.SemanticVersion.parse(@import("builtin").zig_version_string) catch unreachable;
        if (current_zig_version.order(min_zig_version) == .lt) {
            @compileError("Zerver requires Zig version 0.17.0 or higher. Current version: " ++ @import("builtin").zig_version_string);
        }
    }

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Compile vendored C dependencies once as static libraries.
    const sqlite_lib = buildSqliteLib(b, target, optimize);
    const libuv_lib = buildLibuvLib(b, target, optimize);
    const uv_c_mod = createLibuvHeaderModule(b, target, optimize);

    // Core Zerver library module (public API surface).
    const zerver_mod = b.addModule("zerver", .{
        .root_source_file = b.path("src/zerver/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    zerver_mod.addImport("uv_c", uv_c_mod);
    zerver_mod.linkLibrary(libuv_lib);
    zerver_mod.linkLibrary(sqlite_lib);

    const bootstrap_helpers_mod = b.createModule(.{
        .root_source_file = b.path("src/zerver/bootstrap_helpers.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Static library artifact for `zig build docs` and downstream linking.
    const zerver_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zerver",
        .root_module = zerver_mod,
    });

    // ========================================================================
    // Executables
    // ========================================================================

    // Main Zerver server executable
    const main_exe = b.addExecutable(.{
        .name = "zerver_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    main_exe.root_module.addImport("zerver", zerver_mod);
    main_exe.root_module.addImport("uv_c", uv_c_mod);
    main_exe.root_module.linkLibrary(libuv_lib);
    main_exe.root_module.linkLibrary(sqlite_lib);
    b.installArtifact(main_exe);

    const run_cmd = b.addRunArtifact(main_exe);
    run_cmd.step.dependOn(b.getInstallStep());
    b.step("run", "Run the main Zerver server").dependOn(&run_cmd.step);

    // Blog CRUD flagship example
    const blog_exe = b.addExecutable(.{
        .name = "blog_crud_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/blog_crud.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    blog_exe.root_module.addImport("zerver", zerver_mod);
    blog_exe.root_module.linkLibrary(sqlite_lib);
    blog_exe.root_module.linkLibrary(libuv_lib);
    b.installArtifact(blog_exe);

    const blog_run_cmd = b.addRunArtifact(blog_exe);
    blog_run_cmd.step.dependOn(b.getInstallStep());
    b.step("run_blog", "Run the blog CRUD example").dependOn(&blog_run_cmd.step);

    // Slot-effect demo executable (uses canonical zerver module directly)
    const slot_effect_demo = b.addExecutable(.{
        .name = "slot_effect_demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/slot_effect_simple_demo.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    slot_effect_demo.root_module.addImport("zerver", zerver_mod);
    slot_effect_demo.root_module.linkLibrary(sqlite_lib);
    slot_effect_demo.root_module.linkLibrary(libuv_lib);
    b.installArtifact(slot_effect_demo);

    const slot_demo_run_cmd = b.addRunArtifact(slot_effect_demo);
    slot_demo_run_cmd.step.dependOn(b.getInstallStep());
    b.step("run_slot_demo", "Run the slot-effect pipeline demo").dependOn(&slot_demo_run_cmd.step);

    // Benchmarks (always compiled in ReleaseFast for honest, reproducible numbers)
    const bench_optimize: std.builtin.Optimize = .fast;
    const bench_sqlite_lib = buildSqliteLib(b, target, bench_optimize);
    const bench_libuv_lib = buildLibuvLib(b, target, bench_optimize);
    const bench_uv_c_mod = createLibuvHeaderModule(b, target, bench_optimize);
    const bench_zerver_mod = b.createModule(.{
        .root_source_file = b.path("src/zerver/root.zig"),
        .target = target,
        .optimize = bench_optimize,
        .link_libc = true,
    });
    bench_zerver_mod.addImport("uv_c", bench_uv_c_mod);
    bench_zerver_mod.linkLibrary(bench_libuv_lib);
    bench_zerver_mod.linkLibrary(bench_sqlite_lib);

    const bench_exe = b.addExecutable(.{
        .name = "zerver_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/bench.zig"),
            .target = target,
            .optimize = bench_optimize,
            .link_libc = true,
        }),
    });
    bench_exe.root_module.addImport("zerver", bench_zerver_mod);
    bench_exe.root_module.linkLibrary(bench_sqlite_lib);
    bench_exe.root_module.linkLibrary(bench_libuv_lib);

    const bench_run_cmd = b.addRunArtifact(bench_exe);
    bench_run_cmd.has_side_effects = true;
    b.step("bench", "Run Zerver benchmarks in ReleaseFast").dependOn(&bench_run_cmd.step);

    // Multi-process architecture: Zingest + Zupervisor
    const zingest_exe = b.addExecutable(.{
        .name = "zingest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zingest/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    zingest_exe.root_module.addImport("zerver", zerver_mod);
    zingest_exe.root_module.linkLibrary(libuv_lib);
    b.installArtifact(zingest_exe);

    const zingest_run_cmd = b.addRunArtifact(zingest_exe);
    zingest_run_cmd.step.dependOn(b.getInstallStep());
    b.step("run_zingest", "Run the Zingest HTTP ingest server").dependOn(&zingest_run_cmd.step);

    const zupervisor_exe = b.addExecutable(.{
        .name = "zupervisor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zupervisor/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    zupervisor_exe.root_module.addImport("zerver", zerver_mod);
    zupervisor_exe.root_module.linkLibrary(libuv_lib);
    zupervisor_exe.root_module.linkLibrary(sqlite_lib);
    b.installArtifact(zupervisor_exe);

    const zupervisor_run_cmd = b.addRunArtifact(zupervisor_exe);
    zupervisor_run_cmd.step.dependOn(b.getInstallStep());
    b.step("run_zupervisor", "Run the Zupervisor with hot reload").dependOn(&zupervisor_run_cmd.step);

    // ========================================================================
    // Test Suites
    // ========================================================================

    const timeout_runner = b.addExecutable(.{
        .name = "test_timeout_runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/test_timeout_runner.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const test_step = b.step("test", "Run all unit, reactor, zupervisor, and integration tests");
    const unit_step = b.step("unit_tests", "Run unit tests");
    const reactor_tests_step = b.step("reactor_tests", "Run reactor unit tests");
    const integration_step = b.step("integration_tests", "Run integration test suite");
    const zupervisor_tests_step = b.step("zupervisor_tests", "Run zupervisor slot-effect tests");

    test_step.dependOn(unit_step);
    test_step.dependOn(reactor_tests_step);
    test_step.dependOn(zupervisor_tests_step);
    test_step.dependOn(integration_step);

    // Consolidated unit test suite (compiles zerver once for fast, deterministic execution)
    const unit_suite = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/unit_suite.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    unit_suite.root_module.addImport("zerver", zerver_mod);
    unit_suite.root_module.linkLibrary(sqlite_lib);
    unit_suite.root_module.linkLibrary(libuv_lib);
    _ = addTimedTestRun(b, timeout_runner, unit_suite, &.{unit_step});

    // Bootstrap helper test (uses standalone bootstrap_helpers module without zerver)
    const bootstrap_init_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/unit/bootstrap_init_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    bootstrap_init_tests.root_module.addImport("bootstrap_helpers", bootstrap_helpers_mod);
    _ = addTimedTestRun(b, timeout_runner, bootstrap_init_tests, &.{unit_step});

    // Libuv smoke executable
    const libuv_smoke = b.addExecutable(.{
        .name = "libuv_smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/libuv_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    libuv_smoke.root_module.addImport("uv_c", uv_c_mod);
    libuv_smoke.root_module.linkLibrary(libuv_lib);
    const libuv_smoke_step = b.step("libuv_smoke", "Run the libuv smoke test");
    _ = addTimedTestRun(b, timeout_runner, libuv_smoke, &.{ reactor_tests_step, libuv_smoke_step });

    // Consolidated reactor unit test suite
    const reactor_suite = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/reactor_suite.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    reactor_suite.root_module.addImport("zerver", zerver_mod);
    reactor_suite.root_module.linkLibrary(libuv_lib);
    reactor_suite.root_module.linkLibrary(sqlite_lib);
    _ = addTimedTestRun(b, timeout_runner, reactor_suite, &.{reactor_tests_step});

    // Zupervisor slot-effect + Zingest IPC tests
    const zupervisor_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zupervisor/slot_effect_integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    zupervisor_tests.root_module.addImport("zerver", zerver_mod);
    zupervisor_tests.root_module.linkLibrary(sqlite_lib);
    zupervisor_tests.root_module.linkLibrary(libuv_lib);
    _ = addTimedTestRun(b, timeout_runner, zupervisor_tests, &.{zupervisor_tests_step});

    const zingest_ipc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zingest/ipc_client.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    zingest_ipc_tests.root_module.addImport("zerver", zerver_mod);
    zingest_ipc_tests.root_module.linkLibrary(libuv_lib);
    _ = addTimedTestRun(b, timeout_runner, zingest_ipc_tests, &.{zupervisor_tests_step});

    // HTTP / RFC integration tests
    const integration_test_files = [_][]const u8{
        "tests/integration/rfc9110_semantics_test.zig",
        "tests/integration/rfc9112_message_format_test.zig",
        "tests/integration/router_functionality_test.zig",
    };

    inline for (integration_test_files) |path| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        t.root_module.addImport("zerver", zerver_mod);
        t.root_module.linkLibrary(libuv_lib);
        t.root_module.linkLibrary(sqlite_lib);
        _ = addTimedTestRun(b, timeout_runner, t, &.{integration_step});
    }

    // ========================================================================
    // Developer Tooling Steps
    // ========================================================================

    const fmt_step = b.step("fmt", "Format all Zig files");
    const fmt = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("main.zig"),
            b.path("src"),
            b.path("examples"),
            b.path("benchmarks"),
            b.path("tests"),
            b.path("tools"),
        },
    });
    fmt_step.dependOn(&fmt.step);

    const docs_step = b.step("docs", "Generate API documentation into zig-out/docs");
    const install_docs = b.addInstallDirectory(.{
        .source_dir = zerver_lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    docs_step.dependOn(&install_docs.step);
}
