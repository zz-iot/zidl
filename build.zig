const std = @import("std");
const builtin = @import("builtin");

/// Directories containing `jni.h`/`jni_md.h` for the JDK backing `java_path`
/// (the `java` executable's own path, e.g. from `b.findProgram`).
const JniIncludeDirs = struct { base: []const u8, platform: []const u8 };

/// Locates the JDK's JNI include directories by resolving `java_path` (which
/// may be a `PATH`/`update-alternatives`-style symlink chain) back to a real
/// `$JAVA_HOME/bin/java`, then checking `$JAVA_HOME/include/jni.h` exists.
/// Returns null if it can't be found (e.g. a JRE-only install with no JNI
/// headers) — callers should skip the JNI-dependent test, not fail the build.
fn findJniIncludeDir(b: *std.Build, java_path: []const u8) ?JniIncludeDirs {
    const io = b.graph.io;
    const resolved = std.Io.Dir.realPathFileAbsoluteAlloc(io, java_path, b.allocator) catch
        (b.allocator.dupeSentinel(u8, java_path, 0) catch return null);
    const bin_dir = std.fs.path.dirname(resolved) orelse return null;
    const java_home = std.fs.path.dirname(bin_dir) orelse return null;
    const base = std.fs.path.join(b.allocator, &.{ java_home, "include" }) catch return null;
    const platform_name = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "win32",
        else => return null,
    };
    const platform = std.fs.path.join(b.allocator, &.{ base, platform_name }) catch return null;
    const jni_h = std.fs.path.join(b.allocator, &.{ base, "jni.h" }) catch return null;
    std.Io.Dir.cwd().access(io, jni_h, .{}) catch return null;
    return .{ .base = base, .platform = platform };
}

fn findPythonIncludeDir(b: *std.Build, python_path: []const u8) ?[]const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(
        &.{ python_path, "-B", "-c", "import sysconfig; print(sysconfig.get_path('include'))" },
        &code,
        .ignore,
    ) catch return null;
    if (code != 0) return null;
    const inc = std.mem.trim(u8, out, " \r\n\t");
    if (inc.len == 0) return null;
    const py_h = std.fs.path.join(b.allocator, &.{ inc, "Python.h" }) catch return null;
    std.Io.Dir.cwd().access(b.graph.io, py_h, .{}) catch return null;
    return inc;
}

fn findPythonWindowsLib(b: *std.Build, python_path: []const u8) ?[]const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(
        &.{
            python_path,
            "-B",
            "-c",
            "import os, sys; p = os.path.join(sys.base_prefix, 'libs', 'python3.lib'); print(p if os.path.isfile(p) else '')",
        },
        &code,
        .ignore,
    ) catch return null;
    if (code != 0) return null;
    const lib = std.mem.trim(u8, out, " \r\n\t");
    if (lib.len == 0) return null;
    std.Io.Dir.cwd().access(b.graph.io, lib, .{}) catch return null;
    return lib;
}

fn versionFromZon(comptime zon: []const u8) []const u8 {
    const needle = ".version = \"";
    const idx = (std.mem.indexOf(u8, zon, needle) orelse
        @compileError("version field not found in build.zig.zon")) + needle.len;
    const end = std.mem.indexOfScalarPos(u8, zon, idx, '"') orelse
        @compileError("version field not terminated in build.zig.zon");
    return zon[idx..end];
}

const JavaCdrRuntime = struct {
    jar: std.Build.LazyPath,
    python: []const u8,
};

fn addJavaCdrRuntime(b: *std.Build) JavaCdrRuntime {
    const python = b.findProgram(.{ .names = &.{ "python3", "python" } }) orelse "python3";
    const javac = b.findProgram(.{ .names = &.{"javac"} }) orelse "javac";
    const version = comptime versionFromZon(@embedFile("build.zig.zon"));
    const name = b.fmt("zidl-cdr-java-{s}.jar", .{version});
    const builder = b.addSystemCommand(&.{python});
    builder.addFileArg(b.path("packages/zidl-cdr-java/build.py"));
    builder.addArgs(&.{ "build", "--javac", javac, "--version", version, "--output" });
    const jar = builder.addOutputFileArg(name);
    builder.addFileInput(b.path("packages/zidl-cdr-java/src/main/java/io/zidl/cdr/Cdr.java"));
    builder.addFileInput(b.path("packages/zidl-cdr-java/src/main/java/io/zidl/cdr/Float128.java"));
    builder.addFileInput(b.path("packages/zidl-cdr-java/src/main/java/io/zidl/cdr/CdrCannotConstructException.java"));
    builder.addFileInput(b.path("LICENSE"));
    const install = b.addInstallFile(jar, b.fmt("share/java/{s}", .{name}));
    b.step("java-runtime", "Build and install the standalone Java CDR JAR").dependOn(&install.step);
    return .{ .jar = jar, .python = python };
}

fn addPythonCdrRuntime(b: *std.Build) void {
    const python = b.findProgram(.{ .names = &.{ "python3", "python" } }) orelse "python3";
    const version = comptime versionFromZon(@embedFile("build.zig.zon"));
    const pep440 = b.allocator.dupe(u8, version) catch @panic("OOM");
    if (std.mem.indexOfScalar(u8, pep440, '-')) |first_dash| {
        pep440[first_dash] = '+';
        std.mem.replaceScalar(u8, pep440[first_dash + 1 ..], '-', '.');
    }
    const name = b.fmt("zidl_cdr-{s}-py3-none-any.whl", .{pep440});
    const builder = b.addSystemCommand(&.{ python, "-B" });
    builder.addFileArg(b.path("packages/zidl-cdr-python/build.py"));
    builder.addArgs(&.{ "wheel", "--version", version, "--output" });
    const whl = builder.addOutputFileArg(name);
    const py_inputs = [_][]const u8{
        "packages/zidl-cdr-python/README.md",
        "packages/zidl-cdr-python/src/zidl_cdr/__init__.py",
        "packages/zidl-cdr-python/src/zidl_cdr/constants.py",
        "packages/zidl-cdr-python/src/zidl_cdr/errors.py",
        "packages/zidl-cdr-python/src/zidl_cdr/fixed.py",
        "packages/zidl-cdr-python/src/zidl_cdr/float128.py",
        "packages/zidl-cdr-python/src/zidl_cdr/key_hash.py",
        "packages/zidl-cdr-python/src/zidl_cdr/py.typed",
        "packages/zidl-cdr-python/src/zidl_cdr/reader.py",
        "packages/zidl-cdr-python/src/zidl_cdr/writer.py",
        "LICENSE",
    };
    for (py_inputs) |path| builder.addFileInput(b.path(path));
    const install = b.addInstallFile(whl, b.fmt("share/python/{s}", .{name}));
    b.step("python-runtime", "Build and install the standalone Python CDR wheel").dependOn(&install.step);
}

fn javaCommand(b: *std.Build, args: []const []const u8, runtime: JavaCdrRuntime) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{runtime.python});
    run.addFileArg(b.path("packages/zidl-cdr-java/build.py"));
    run.addArg("run");
    run.addArg("--runtime");
    run.addFileArg(runtime.jar);
    run.addArg("--");
    run.addArgs(args);
    return run;
}

/// Runs zidl for a code-generation step. With `-Dkcov-generators=<dir>` the
/// run goes through kcov, reporting into `<dir>`, and always re-runs, so a
/// cached step cannot skip its coverage. Every such run is also a dependency
/// of `coverage-generators`.
const Generators = struct {
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    kcov_dir: ?[]const u8,
    /// The absolute source root kcov includes and strips.
    root: []const u8,
    step: *std.Build.Step,

    fn kcovCommand(self: Generators, dir: []const u8) [5][]const u8 {
        return .{
            "kcov",
            self.b.fmt("--include-path={s}/src,{s}/packages", .{ self.root, self.root }),
            self.b.fmt("--strip-path={s}", .{self.root}),
            "--exclude-line=unreachable,@panic",
            dir,
        };
    }

    fn run(self: Generators) *std.Build.Step.Run {
        const b = self.b;
        const r = if (self.kcov_dir) |dir| blk: {
            const k = b.addSystemCommand(&self.kcovCommand(dir));
            k.addArtifactArg(self.exe);
            k.has_side_effects = true;
            break :blk k;
        } else b.addRunArtifact(self.exe);
        self.step.dependOn(&r.step);
        return r;
    }
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const coverage = b.option(bool, "coverage", "Use LLVM for kcov-compatible test debug information") orelse false;
    const sanitize_thread = b.option(bool, "sanitize-thread", "Enable ThreadSanitizer") orelse false;
    const verbose_tests = b.option(bool, "verbose-tests", "Show successful integration test output") orelse false;
    const runtimes = @import("build/runtime.zig").add(b, b.path("."), target, optimize, sanitize_thread);
    const cdr_library = @import("packages/zidl-cdr/c_api_build.zig").add(b, b.path("packages/zidl-cdr"), runtimes.codec, target, .Debug, sanitize_thread, true);
    // Allocation failpoint executables replace global new/delete. TSan defines
    // those same symbols; keep these single-threaded tests and their archive
    // unsanitized, while the normal runtime/consumer tests retain TSan coverage.
    const allocation_cdr_library = if (sanitize_thread) blk: {
        const uninstrumented = @import("build/runtime.zig").add(b, b.path("."), target, .Debug, false);
        break :blk @import("packages/zidl-cdr/c_api_build.zig").add(b, b.path("packages/zidl-cdr"), uninstrumented.codec, target, .Debug, false, true);
    } else cdr_library;
    b.modules.put(b.allocator, "zidl_cdr", runtimes.codec) catch @panic("OOM");
    {
        // The CDR instance benchmark (docs/design/cdr-specialized-instances.md).
        const fast = @import("build/runtime.zig").add(b, b.path("."), target, .ReleaseFast, false);
        const fast_lib = @import("packages/zidl-cdr/c_api_build.zig").add(b, b.path("packages/zidl-cdr"), fast.codec, target, .ReleaseFast, false, true);
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("bench/cdr/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
            .imports = &.{.{ .name = "zidl_cdr", .module = fast.codec }},
        });
        bench_mod.addCSourceFile(.{ .file = b.path("bench/cdr/bench_c.c"), .flags = &.{ "-std=c99", "-O2" } });
        bench_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        bench_mod.linkLibrary(fast_lib);
        const bench = b.addExecutable(.{ .name = "bench-cdr", .root_module = bench_mod });
        b.step("bench-cdr", "Benchmark the CDR writer and reader instances (ReleaseFast)").dependOn(&b.addRunArtifact(bench).step);
    }
    b.modules.put(b.allocator, "zidl_bindings", runtimes.bindings) catch @panic("OOM");

    const zidl_xtypes_mod = b.addModule("zidl_xtypes", .{
        .root_source_file = b.path("packages/zidl-xtypes/src/root.zig"),
        .target = target,
        .sanitize_thread = sanitize_thread,
    });

    const mod = b.addModule("zidl", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .sanitize_thread = sanitize_thread,
        .imports = &.{
            .{ .name = "zidl_xtypes", .module = zidl_xtypes_mod },
        },
    });

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version_string", b.fmt("zidl {s}", .{comptime versionFromZon(@embedFile("build.zig.zon"))}));

    const exe = b.addExecutable(.{
        .name = "zidl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl", .module = mod },
                .{ .name = "build_options", .module = build_options.createModule() },
            },
        }),
    });
    b.installArtifact(exe);

    const java_cdr = addJavaCdrRuntime(b);
    addPythonCdrRuntime(b);

    // ── run ───────────────────────────────────────────────────────────────────
    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // Code generation under kcov, for the coverage job: integration tests
    // that generate code run the zidl executable, which kcov only measures
    // when it runs it. Pass -Dcoverage=true too, for kcov-readable debug
    // information, and run with -j1: kcov merges every run into one report.
    const kcov_generators = b.option([]const u8, "kcov-generators", "Run code-generation steps' zidl under kcov, reporting into this directory");
    const kcov_root = b.option([]const u8, "kcov-root", "Absolute source root kcov includes and strips (required with -Dkcov-generators)") orelse "";
    if (kcov_generators != null and kcov_root.len == 0) @panic("-Dkcov-generators requires -Dkcov-root=<absolute source root>");
    const gens: Generators = .{
        .b = b,
        .exe = exe,
        .kcov_dir = kcov_generators,
        .root = kcov_root,
        .step = b.step("coverage-generators", "Run every code-generation step (under kcov with -Dkcov-generators)"),
    };

    // ── unit tests ────────────────────────────────────────────────────────────
    const mod_tests = b.addTest(.{ .name = "zidl-mod", .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{ .name = "zidl-exe", .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run unit tests + Zig integration tests");
    const unit_step = b.step("test-unit", "Run the unit tests only");
    unit_step.dependOn(&run_mod_tests.step);
    unit_step.dependOn(&run_exe_tests.step);
    if (b.findProgram(.{ .names = &.{"cargo"} })) |cargo| {
        const rust_runtime_tests = b.step("test-rust-runtime", "Test standalone pure-Rust CDR runtime");
        test_step.dependOn(rust_runtime_tests);
        const rust_test_inputs = [_][]const u8{
            "packages/zidl-cdr-rust/Cargo.toml",
            "packages/zidl-cdr-rust/README.md",
            "packages/zidl-cdr-rust/src/lib.rs",
            "packages/zidl-cdr-rust/src/error.rs",
            "packages/zidl-cdr-rust/src/constants.rs",
            "packages/zidl-cdr-rust/src/md5.rs",
            "packages/zidl-cdr-rust/src/fixed.rs",
            "packages/zidl-cdr-rust/src/writer.rs",
            "packages/zidl-cdr-rust/src/reader.rs",
            "packages/zidl-cdr-rust/src/key_hash.rs",
            "packages/zidl-cdr-rust/tests/wire_vectors.rs",
        };

        const run_rust_std = b.addSystemCommand(&.{ cargo, "test", "--offline", "--manifest-path" });
        run_rust_std.addFileArg(b.path("packages/zidl-cdr-rust/Cargo.toml"));
        run_rust_std.addArgs(&.{ "--target-dir", "build-tmp/rust-cdr-target" });
        for (rust_test_inputs) |path| run_rust_std.addFileInput(b.path(path));
        rust_runtime_tests.dependOn(&run_rust_std.step);

        const run_rust_nostd = b.addSystemCommand(&.{ cargo, "test", "--offline", "--no-default-features", "--manifest-path" });
        run_rust_nostd.addFileArg(b.path("packages/zidl-cdr-rust/Cargo.toml"));
        run_rust_nostd.addArgs(&.{ "--target-dir", "build-tmp/rust-cdr-target" });
        for (rust_test_inputs) |path| run_rust_nostd.addFileInput(b.path(path));
        run_rust_nostd.step.dependOn(&run_rust_std.step);
        rust_runtime_tests.dependOn(&run_rust_nostd.step);
    }
    const binary128_step = b.step("test-binary128", "Check generated binary128 bindings against wire vectors");
    test_step.dependOn(binary128_step);
    const binary128_idl = b.path("test/integration/binary128/wide.idl");
    // Pure-Rust zidl_cdr, for the C-ABI mirror round trip further down.
    var shared_zidl_cdr_rlib: ?std.Build.LazyPath = null;
    if (b.findProgram(.{ .names = &.{"rustc"} })) |rustc| {
        const rust_exe_suffix = if (b.graph.host.result.os.tag == .windows) ".exe" else "";
        const rust_cdr_tests = b.step("test-rust-cdr", "Test zidl -b rust generated CDR, known-answer vectors, and split files");
        test_step.dependOn(rust_cdr_tests);

        // Compile pure-Rust zidl_cdr once as an rlib for generated-code integration tests.
        const build_zidl_cdr_rlib = b.addSystemCommand(&.{
            rustc,
            "--edition=2021",
            "--crate-type=rlib",
            "--crate-name=zidl_cdr",
            "--cfg",
            "feature=\"std\"",
        });
        build_zidl_cdr_rlib.addFileArg(b.path("packages/zidl-cdr-rust/src/lib.rs"));
        build_zidl_cdr_rlib.addArg("-o");
        const zidl_cdr_rlib = build_zidl_cdr_rlib.addOutputFileArg("libzidl_cdr.rlib");
        const rust_rt_srcs = [_][]const u8{
            "packages/zidl-cdr-rust/src/error.rs",
            "packages/zidl-cdr-rust/src/constants.rs",
            "packages/zidl-cdr-rust/src/md5.rs",
            "packages/zidl-cdr-rust/src/fixed.rs",
            "packages/zidl-cdr-rust/src/writer.rs",
            "packages/zidl-cdr-rust/src/reader.rs",
            "packages/zidl-cdr-rust/src/key_hash.rs",
        };
        for (rust_rt_srcs) |p| build_zidl_cdr_rlib.addFileInput(b.path(p));
        shared_zidl_cdr_rlib = zidl_cdr_rlib;

        {
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "rust", "-o" });
            const dir = gen.addOutputDirectoryArg("binary128-rust");
            gen.addFileArg(binary128_idl);
            const lib = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=wide" });
            lib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            lib.addFileArg(dir.path(b, "wide.rs"));
            lib.addArg("-o");
            const wide_rlib = lib.addOutputFileArg("libwide.rlib");
            const test_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            test_bin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            test_bin.addPrefixedFileArg("--extern=wide=", wide_rlib);
            test_bin.addPrefixedDirectoryArg("-Ldependency=", zidl_cdr_rlib.dirname());
            test_bin.addFileInput(b.path("test/integration/binary128/vectors.txt"));
            test_bin.addFileArg(b.path("test/integration/binary128/test_rust.rs"));
            test_bin.addArg("-o");
            const run = std.Build.Step.Run.create(b, "run binary128 Rust vectors");
            run.addFileArg(test_bin.addOutputFileArg(b.fmt("test_binary128_rust{s}", .{rust_exe_suffix})));
            binary128_step.dependOn(&run.step);
        }

        // 1. xcdr_known_answer vectors (XCDR1 & XCDR2 exact wire parity)
        {
            const gen_ka = gens.run();
            gen_ka.addArgs(&.{ "-b", "rust", "-o" });
            const gen_ka_dir = gen_ka.addOutputDirectoryArg("rust-xcdr-ka");
            gen_ka.addFileArg(b.path("test/integration/xcdr_known_answer/ka.idl"));

            const build_ka_lib = b.addSystemCommand(&.{
                rustc,
                "--edition=2021",
                "--crate-type=rlib",
                "--crate-name=ka",
            });
            build_ka_lib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            build_ka_lib.addFileArg(gen_ka_dir.path(b, "ka.rs"));
            build_ka_lib.addArg("-o");
            const ka_rlib = build_ka_lib.addOutputFileArg("libka.rlib");

            const build_ka_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            build_ka_bin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            build_ka_bin.addPrefixedFileArg("--extern=ka=", ka_rlib);
            build_ka_bin.addFileArg(b.path("test/integration/xcdr_known_answer/test_rust.rs"));
            build_ka_bin.addArg("-o");
            const ka_bin = build_ka_bin.addOutputFileArg(b.fmt("test_rust_ka{s}", .{rust_exe_suffix}));

            const run_ka = std.Build.Step.Run.create(b, "run test_rust_ka");
            run_ka.addFileArg(ka_bin);
            run_ka.addFileArg(b.path("test/integration/xcdr_known_answer/vectors.txt"));
            rust_cdr_tests.dependOn(&run_ka.step);
        }

        // 2. Full feature suite, --no-typesupport (zero zidl_cdr dep), and --split-files
        {
            const gen_feat = gens.run();
            gen_feat.addArgs(&.{ "-b", "rust", "-o" });
            const gen_feat_dir = gen_feat.addOutputDirectoryArg("rust-features");
            gen_feat.addFileArg(b.path("test/integration/python_cdr/features.idl"));

            const build_feat_lib = b.addSystemCommand(&.{
                rustc,
                "--edition=2021",
                "--crate-type=rlib",
                "--crate-name=features",
            });
            build_feat_lib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            build_feat_lib.addFileArg(gen_feat_dir.path(b, "features.rs"));
            build_feat_lib.addArg("-o");
            const feat_rlib = build_feat_lib.addOutputFileArg("libfeatures.rlib");

            const build_feat_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            build_feat_bin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            build_feat_bin.addPrefixedFileArg("--extern=features=", feat_rlib);
            build_feat_bin.addFileArg(b.path("test/integration/rust_cdr/test_features.rs"));
            build_feat_bin.addArg("-o");
            const feat_bin = build_feat_bin.addOutputFileArg(b.fmt("test_rust_features{s}", .{rust_exe_suffix}));

            const run_feat = std.Build.Step.Run.create(b, "run test_rust_features");
            run_feat.addFileArg(feat_bin);
            rust_cdr_tests.dependOn(&run_feat.step);

            // --no-typesupport compiles with zero zidl_cdr dependency
            const gen_decl = gens.run();
            gen_decl.addArgs(&.{ "-b", "rust", "--no-typesupport", "-o" });
            const gen_decl_dir = gen_decl.addOutputDirectoryArg("rust-features-decl");
            gen_decl.addFileArg(b.path("test/integration/python_cdr/features.idl"));

            const build_decl_lib = b.addSystemCommand(&.{
                rustc,
                "--edition=2021",
                "--crate-type=rlib",
                "--crate-name=features_decl",
            });
            build_decl_lib.addFileArg(gen_decl_dir.path(b, "features.rs"));
            build_decl_lib.addArg("-o");
            _ = build_decl_lib.addOutputFileArg("libfeatures_decl.rlib");
            rust_cdr_tests.dependOn(&build_decl_lib.step);

            // --split-files compiles cleanly via generated mod.rs
            const gen_split = gens.run();
            gen_split.addArgs(&.{ "-b", "rust", "--split-files", "-o" });
            const gen_split_dir = gen_split.addOutputDirectoryArg("rust-features-split");
            gen_split.addFileArg(b.path("test/integration/python_cdr/features.idl"));

            const build_split_lib = b.addSystemCommand(&.{
                rustc,
                "--edition=2021",
                "--crate-type=rlib",
                "--crate-name=features_split",
            });
            build_split_lib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            build_split_lib.addFileArg(gen_split_dir.path(b, "mod.rs"));
            build_split_lib.addArg("-o");
            _ = build_split_lib.addOutputFileArg("libfeatures_split.rlib");
            rust_cdr_tests.dependOn(&build_split_lib.step);
        }

        // @external members, whole and split, against their inline twins.
        {
            const rust_external_step = b.step("test-rust-external", "Compile and exercise Rust @external members");
            rust_cdr_tests.dependOn(rust_external_step);
            for ([_]bool{ false, true }) |split| {
                const gen = gens.run();
                gen.addArgs(&.{ "-b", "rust" });
                if (split) gen.addArg("--split-files");
                gen.addArg("-o");
                const dir = gen.addOutputDirectoryArg(if (split) "rust-external-split" else "rust-external");
                gen.addFileArg(b.path("test/integration/external/fixture.idl"));
                const lib = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=fixture" });
                lib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
                lib.addFileArg(dir.path(b, if (split) "mod.rs" else "fixture.rs"));
                lib.addArg("-o");
                const fixture_rlib = lib.addOutputFileArg("libfixture.rlib");
                const test_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
                test_bin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
                test_bin.addPrefixedFileArg("--extern=fixture=", fixture_rlib);
                test_bin.addPrefixedDirectoryArg("-Ldependency=", zidl_cdr_rlib.dirname());
                test_bin.addFileArg(b.path("test/integration/external/test.rs"));
                test_bin.addArg("-o");
                const run = std.Build.Step.Run.create(b, if (split) "run Rust external (split)" else "run Rust external");
                run.addFileArg(test_bin.addOutputFileArg(b.fmt("test_rust_external{s}", .{rust_exe_suffix})));
                run.expectStdOutEqual("external Rust: all checks passed\n");
                rust_external_step.dependOn(&run.step);
            }
        }

        // 3. --generate-interfaces compiled C-ABI entity, rich marshaling, and C-vs-Rust layout probes
        // Guarded on non-Windows hosts because Zig's default Windows target uses the MinGW ABI
        // while rustc on Windows defaults to MSVC, so static C archives are not ABI-compatible across the two.
        const rust_iface_tests = b.step("test-rust-interfaces", "Test zidl -b rust --generate-interfaces against native C");
        if (target.result.os.tag != .windows) {
            test_step.dependOn(rust_iface_tests);
            {
                // Entity + handle retirement + foreign-thread callback + panic containment
                const gen_ent_c = gens.run();
                gen_ent_c.addArgs(&.{ "-b", "c", "--no-typesupport", "--generate-interfaces", "-o" });
                const gen_ent_c_dir = gen_ent_c.addOutputDirectoryArg("rust-entity-c");
                gen_ent_c.addFileArg(b.path("test/integration/java/entity.idl"));

                const gen_ent_rs = gens.run();
                gen_ent_rs.addArgs(&.{
                    "-b",
                    "rust",
                    "--no-typesupport",
                    "--generate-interfaces",
                    "--handle-retire-hook",
                    "entity_retire",
                    "--handle-retire-query",
                    "entity_is_retired",
                    "--listener-failure-report",
                    "entity_listener_failed",
                    "-o",
                });
                const gen_ent_rs_dir = gen_ent_rs.addOutputDirectoryArg("rust-entity-rs");
                gen_ent_rs.addFileArg(b.path("test/integration/java/entity.idl"));

                const ent_native_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
                ent_native_mod.addCSourceFile(.{ .file = b.path("test/integration/rust/entity_native.c"), .flags = &.{ "-std=c11", "-fno-sanitize=undefined", "-fno-stack-protector" } });
                ent_native_mod.addIncludePath(gen_ent_c_dir);
                const ent_native_lib = b.addLibrary(.{ .name = "rust_entity_native", .linkage = .static, .root_module = ent_native_mod });

                const build_ent_rlib = b.addSystemCommand(&.{
                    rustc,
                    "--edition=2021",
                    "--crate-type=rlib",
                    "--crate-name=entity",
                });
                build_ent_rlib.addFileArg(gen_ent_rs_dir.path(b, "entity.rs"));
                build_ent_rlib.addArg("-o");
                const ent_rlib = build_ent_rlib.addOutputFileArg("libentity.rlib");

                const build_ent_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
                build_ent_bin.addPrefixedFileArg("--extern=entity=", ent_rlib);
                build_ent_bin.addPrefixedDirectoryArg("-Lnative=", ent_native_lib.getEmittedBinDirectory());
                build_ent_bin.addArg("-lstatic:+whole-archive=rust_entity_native");
                build_ent_bin.step.dependOn(&ent_native_lib.step);
                build_ent_bin.addFileArg(b.path("test/integration/rust/test_entity.rs"));
                build_ent_bin.addArg("-o");
                const ent_bin = build_ent_bin.addOutputFileArg("test_rust_entity");

                const run_ent = std.Build.Step.Run.create(b, "run test_rust_entity");
                run_ent.addFileArg(ent_bin);
                rust_iface_tests.dependOn(&run_ent.step);
            }
            {
                // Rich @standalone + struct/seq/wstring/array/optional/callback + C-vs-Rust layout probe
                const gen_rich_c = gens.run();
                gen_rich_c.addArgs(&.{ "-b", "c", "--no-typesupport", "--generate-interfaces", "-o" });
                const gen_rich_c_dir = gen_rich_c.addOutputDirectoryArg("rust-rich-c");
                gen_rich_c.addFileArg(b.path("test/integration/python/rich.idl"));

                const gen_rich_rs = gens.run();
                gen_rich_rs.addArgs(&.{
                    "-b",
                    "rust",
                    "--no-typesupport",
                    "--generate-interfaces",
                    "-o",
                });
                const gen_rich_rs_dir = gen_rich_rs.addOutputDirectoryArg("rust-rich-rs");
                gen_rich_rs.addFileArg(b.path("test/integration/python/rich.idl"));

                const rich_native_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
                rich_native_mod.addCSourceFiles(.{
                    .files = &.{
                        "test/integration/python/rich_native.c",
                        "test/integration/rust/rich_layout_probe.c",
                    },
                    .flags = &.{ "-std=c11", "-fno-sanitize=undefined", "-fno-stack-protector" },
                });
                rich_native_mod.addIncludePath(gen_rich_c_dir);
                rich_native_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
                const rich_native_lib = b.addLibrary(.{ .name = "rust_rich_native", .linkage = .static, .root_module = rich_native_mod });

                const build_rich_rlib = b.addSystemCommand(&.{
                    rustc,
                    "--edition=2021",
                    "--crate-type=rlib",
                    "--crate-name=rich",
                });
                build_rich_rlib.addFileArg(gen_rich_rs_dir.path(b, "rich.rs"));
                build_rich_rlib.addArg("-o");
                const rich_rlib = build_rich_rlib.addOutputFileArg("librich.rlib");

                const build_rich_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
                build_rich_bin.addPrefixedFileArg("--extern=rich=", rich_rlib);
                build_rich_bin.addPrefixedDirectoryArg("-Lnative=", rich_native_lib.getEmittedBinDirectory());
                build_rich_bin.addArg("-lstatic:+whole-archive=rust_rich_native");
                build_rich_bin.step.dependOn(&rich_native_lib.step);
                build_rich_bin.addFileArg(b.path("test/integration/rust/test_rich.rs"));
                build_rich_bin.addArg("-o");
                const rich_bin = build_rich_bin.addOutputFileArg("test_rust_rich");

                const run_rich = std.Build.Step.Run.create(b, "run test_rust_rich");
                run_rich.addFileArg(rich_bin);
                rust_iface_tests.dependOn(&run_rich.step);
            }
        }
    }
    if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| {
        const import_tests = b.step("test-transitive-imports", "Test recursive IDL imports and generated headers");
        test_step.dependOn(import_tests);
        const run_import_tests = b.addSystemCommand(&.{ python, "-B" });
        run_import_tests.addFileArg(b.path("test/integration/transitive_imports.py"));
        run_import_tests.addArtifactArg(exe);
        run_import_tests.addDirectoryArg(b.path("packages/zidl-cdr/include"));
        run_import_tests.addArg(b.findProgram(.{ .names = &.{ "cc", "clang", "gcc" } }) orelse "");
        run_import_tests.addArg(b.findProgram(.{ .names = &.{ "c++", "clang++", "g++" } }) orelse "");
        if (gens.kcov_dir) |dir| {
            run_import_tests.addArgs(&gens.kcovCommand(dir));
            run_import_tests.has_side_effects = true;
        }
        gens.step.dependOn(&run_import_tests.step);
        import_tests.dependOn(&run_import_tests.step);

        const py_runtime_tests = b.step("test-python-runtime", "Test standalone Python CDR runtime");
        test_step.dependOn(py_runtime_tests);
        const run_py_tests = b.addSystemCommand(&.{ python, "-B" });
        run_py_tests.addFileArg(b.path("packages/zidl-cdr-python/test.py"));
        const py_test_inputs = [_][]const u8{
            "packages/zidl-cdr-python/build.py",
            "packages/zidl-cdr-python/README.md",
            "packages/zidl-cdr-python/src/zidl_cdr/__init__.py",
            "packages/zidl-cdr-python/src/zidl_cdr/constants.py",
            "packages/zidl-cdr-python/src/zidl_cdr/errors.py",
            "packages/zidl-cdr-python/src/zidl_cdr/fixed.py",
            "packages/zidl-cdr-python/src/zidl_cdr/float128.py",
            "packages/zidl-cdr-python/src/zidl_cdr/key_hash.py",
            "packages/zidl-cdr-python/src/zidl_cdr/py.typed",
            "packages/zidl-cdr-python/src/zidl_cdr/reader.py",
            "packages/zidl-cdr-python/src/zidl_cdr/writer.py",
            "test/integration/xcdr_known_answer/vectors.txt",
            "LICENSE",
        };
        for (py_test_inputs) |path| run_py_tests.addFileInput(b.path(path));
        py_runtime_tests.dependOn(&run_py_tests.step);

        const py_cdr_tests = b.step("test-python-cdr", "Test zidl -b python generated CDR and known-answer vectors");
        test_step.dependOn(py_cdr_tests);
        {
            const gen_ka = gens.run();
            gen_ka.addArgs(&.{ "-b", "python", "-o" });
            const gen_ka_dir = gen_ka.addOutputDirectoryArg("python-xcdr-ka");
            gen_ka.addFileArg(b.path("test/integration/xcdr_known_answer/ka.idl"));

            const run_ka = b.addSystemCommand(&.{ python, "-B" });
            run_ka.addFileArg(b.path("test/integration/xcdr_known_answer/test_python.py"));
            run_ka.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run_ka.addDirectoryArg(gen_ka_dir);
            run_ka.addFileArg(b.path("test/integration/xcdr_known_answer/vectors.txt"));
            for (py_test_inputs) |path| run_ka.addFileInput(b.path(path));
            py_cdr_tests.dependOn(&run_ka.step);
        }
        {
            const gen_feat = gens.run();
            gen_feat.addArgs(&.{ "-b", "python", "-o" });
            const gen_feat_dir = gen_feat.addOutputDirectoryArg("python-features");
            gen_feat.addFileArg(b.path("test/integration/python_cdr/features.idl"));

            const gen_decl = gens.run();
            gen_decl.addArgs(&.{ "-b", "python", "--no-typesupport", "-o" });
            const gen_decl_dir = gen_decl.addOutputDirectoryArg("python-features-decl");
            gen_decl.addFileArg(b.path("test/integration/python_cdr/features.idl"));

            const run_feat = b.addSystemCommand(&.{ python, "-B" });
            run_feat.addFileArg(b.path("test/integration/python_cdr/test_features.py"));
            run_feat.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run_feat.addDirectoryArg(gen_feat_dir);
            run_feat.addDirectoryArg(gen_decl_dir);
            for (py_test_inputs) |path| run_feat.addFileInput(b.path(path));
            py_cdr_tests.dependOn(&run_feat.step);
        }

        const py_win_lib: ?[]const u8 = if (builtin.os.tag == .windows) findPythonWindowsLib(b, python) else null;
        if (findPythonIncludeDir(b, python)) |py_inc| if (builtin.os.tag != .windows or py_win_lib != null) {
            const py_iface_tests = b.step("test-python-interfaces", "Compile and run Python abi3 C extension interface tests");
            test_step.dependOn(py_iface_tests);
            const ext_suffix = if (builtin.os.tag == .windows) ".pyd" else ".abi3.so";

            // 1) Entity boxing, @shared_c_abi_box identity cache, handle retirement,
            //    @retired_result, and callback trampolines (including foreign thread).
            {
                const gen_c = gens.run();
                gen_c.addArgs(&.{ "-b", "c", "--no-typesupport", "--generate-interfaces", "-o" });
                const c_dir = gen_c.addOutputDirectoryArg("py-integ-entity-c");
                gen_c.addFileArg(b.path("test/integration/java/entity.idl"));

                const gen_py = gens.run();
                gen_py.addArgs(&.{
                    "-b",                        "python",
                    "--no-typesupport",          "--generate-interfaces",
                    "--handle-retire-hook",      "entity_retire",
                    "--handle-retire-query",     "entity_is_retired",
                    "--listener-failure-report", "entity_listener_failed",
                    "--python-init-hook",        "entity_py_test_init",
                    "-o",
                });
                const py_dir = gen_py.addOutputDirectoryArg("py-integ-entity-py");
                gen_py.addFileArg(b.path("test/integration/java/entity.idl"));

                const ext_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = .Debug,
                    .link_libc = true,
                });
                const cflags = &.{ "-Wall", "-Wextra", "-Werror", "-DZIDL_PY_EXPORT_RUNTIME" };
                ext_mod.addCSourceFile(.{ .file = py_dir.path(b, "entity_py.c"), .flags = cflags });
                ext_mod.addCSourceFile(.{ .file = b.path("test/integration/python/entity_native.c"), .flags = cflags });
                ext_mod.addIncludePath(c_dir);
                ext_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
                ext_mod.addIncludePath(.{ .cwd_relative = py_inc });
                if (py_win_lib) |win_lib| ext_mod.addObjectFile(.{ .cwd_relative = win_lib });
                const ext_lib = b.addLibrary(.{ .name = "_entity_py", .linkage = .dynamic, .root_module = ext_mod });
                ext_lib.linker_allow_shlib_undefined = true;

                const stage = b.addWriteFiles();
                _ = stage.addCopyFile(ext_lib.getEmittedBin(), b.fmt("_entity_py{s}", .{ext_suffix}));
                _ = stage.addCopyFile(py_dir.path(b, "entity.py"), "entity.py");

                const run_entity = b.addSystemCommand(&.{ python, "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); exec(open(sys.argv[2], encoding='utf-8').read(), {'__name__': '__main__'})" });
                run_entity.addDirectoryArg(stage.getDirectory());
                run_entity.addFileArg(b.path("test/integration/python/test_entity.py"));
                py_iface_tests.dependOn(&run_entity.step);
            }

            // 2) @standalone context manager, @static, struct/sequence/scalar in/out/inout,
            //    and --python-package packaging.
            {
                const gen_c = gens.run();
                gen_c.addArgs(&.{ "-b", "c", "--no-typesupport", "--generate-interfaces", "-o" });
                const c_dir = gen_c.addOutputDirectoryArg("py-integ-rich-c");
                gen_c.addFileArg(b.path("test/integration/python/rich.idl"));

                const gen_py = gens.run();
                gen_py.addArgs(&.{
                    "-b",                "python",
                    "--no-typesupport",  "--generate-interfaces",
                    "--python-package",  "mypkg",
                    "--python-c-module", "mypkg._rich_py",
                    "-o",
                });
                const py_dir = gen_py.addOutputDirectoryArg("py-integ-rich-py");
                gen_py.addFileArg(b.path("test/integration/python/rich.idl"));

                const ext_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = .Debug,
                    .link_libc = true,
                });
                const cflags = &.{ "-Wall", "-Wextra", "-Werror" };
                ext_mod.addCSourceFile(.{ .file = py_dir.path(b, "rich_py.c"), .flags = cflags });
                ext_mod.addCSourceFile(.{ .file = b.path("test/integration/python/rich_native.c"), .flags = cflags });
                ext_mod.addIncludePath(c_dir);
                ext_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
                ext_mod.addIncludePath(.{ .cwd_relative = py_inc });
                if (py_win_lib) |win_lib| ext_mod.addObjectFile(.{ .cwd_relative = win_lib });
                const ext_lib = b.addLibrary(.{ .name = "_rich_py", .linkage = .dynamic, .root_module = ext_mod });
                ext_lib.linker_allow_shlib_undefined = true;

                const stage = b.addWriteFiles();
                _ = stage.addCopyFile(py_dir.path(b, "__init__.py"), "mypkg/__init__.py");
                _ = stage.addCopyFile(py_dir.path(b, "rich.py"), "mypkg/rich.py");
                _ = stage.addCopyFile(ext_lib.getEmittedBin(), b.fmt("mypkg/_rich_py{s}", .{ext_suffix}));

                const run_rich = b.addSystemCommand(&.{ python, "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); exec(open(sys.argv[2], encoding='utf-8').read(), {'__name__': '__main__'})" });
                run_rich.addDirectoryArg(stage.getDirectory());
                run_rich.addFileArg(b.path("test/integration/python/test_rich.py"));
                py_iface_tests.dependOn(&run_rich.step);
            }
        };
    }
    const java_validation_step = b.step("test-java-cdr-validation", "Test Java CDR validation and output modes");
    test_step.dependOn(java_validation_step);
    if (b.findProgram(.{ .names = &.{"javac"} })) |javac| {
        if (b.findProgram(.{ .names = &.{"java"} })) |java| {
            const runtime_tests = b.step("test-java-runtime", "Test standalone Java CDR API");
            test_step.dependOn(runtime_tests);
            const compile_runtime_test = javaCommand(b, &.{ javac, "--release", "8", "-Xlint:-options", "-Xlint:all", "-Werror", "-d" }, java_cdr);
            const runtime_classes = compile_runtime_test.addOutputDirectoryArg("java-runtime-test-classes");
            compile_runtime_test.addFileArg(b.path("packages/zidl-cdr-java/src/test/java/io/zidl/cdr/CdrTest.java"));
            compile_runtime_test.addFileArg(b.path("packages/zidl-cdr-java/src/test/java/io/zidl/cdr/HelperTest.java"));
            const run_runtime_test = javaCommand(b, &.{ java, "-cp" }, java_cdr);
            run_runtime_test.addDirectoryArg(runtime_classes);
            run_runtime_test.addArg("io.zidl.cdr.CdrTest");
            runtime_tests.dependOn(&run_runtime_test.step);
            const run_helpers = javaCommand(b, &.{ java, "-cp" }, java_cdr);
            run_helpers.addDirectoryArg(runtime_classes);
            run_helpers.addArg("io.zidl.cdr.HelperTest");
            runtime_tests.dependOn(&run_helpers.step);
            {
                const gen = gens.run();
                gen.addArgs(&.{ "-b", "java", "-o" });
                const generated = gen.addOutputDirectoryArg("java-wide-defaults");
                gen.addFileArg(b.path("test/integration/defaults/wide_defaults.idl"));
                const compile_java = javaCommand(b, &.{ javac, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
                const classes = compile_java.addOutputDirectoryArg("classes");
                compile_java.addFileArg(generated.path(b, "Wide_defaults.java"));
                compile_java.addFileArg(b.path("test/integration/defaults/WideDefaultsTest.java"));
                const run = javaCommand(b, &.{ java, "-cp" }, java_cdr);
                run.addDirectoryArg(classes);
                run.addArg("WideDefaultsTest");
                java_validation_step.dependOn(&run.step);
            }
            // javac requires the split filename to match the prefixed public class.
            for ([_]bool{ false, true }) |split| {
                const gen = gens.run();
                gen.addArgs(&.{ "-b", "java", "--type-prefix", "Pfx", "--generate-interfaces" });
                if (split) gen.addArg("--split-files");
                gen.addArg("-o");
                const generated = gen.addOutputDirectoryArg("java-prefix");
                gen.addFileArg(b.path("test/integration/java_cdr_validation/prefix.idl"));
                const compile_java = javaCommand(b, &.{ javac, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
                _ = compile_java.addOutputDirectoryArg("classes");
                if (split) {
                    compile_java.addFileArg(generated.path(b, "PrefixCdrUtils.java"));
                    compile_java.addFileArg(generated.path(b, "PfxMsg.java"));
                    compile_java.addFileArg(generated.path(b, "PfxService.java"));
                    compile_java.addFileArg(generated.path(b, "PfxServiceImpl.java"));
                } else {
                    compile_java.addFileArg(generated.path(b, "Prefix.java"));
                    compile_java.addFileArg(generated.path(b, "PfxServiceImpl.java"));
                }
                java_validation_step.dependOn(&compile_java.step);
            }
            for (0..3) |mode| {
                const split = mode != 0;
                const prefix: []const u8 = switch (mode) {
                    0 => "Validation$JavaValidation$",
                    1 => "javavalidation.",
                    else => "",
                };
                const gen = gens.run();
                gen.addArgs(&.{ "-b", "java" });
                if (split) gen.addArg("--split-files");
                if (mode == 1) gen.addArgs(&.{ "--java-package", "javavalidation" });
                gen.addArg("-o");
                const generated = gen.addOutputDirectoryArg(b.fmt("java-validation-{d}", .{mode}));
                gen.addFileArg(b.path("test/integration/java_cdr_validation/validation.idl"));
                const compile_java = javaCommand(b, &.{ javac, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
                const classes = compile_java.addOutputDirectoryArg("classes");
                if (split) {
                    compile_java.addFileArg(generated.path(b, "ValidationCdrUtils.java"));
                    for ([_][]const u8{ "Narrow", "App", "AppText", "Parent", "Mut", "MutText", "AppChoice", "MutChoice", "Numbers", "Words", "WordArray", "Dict", "Bounded", "BoundedMap", "Empty", "EmptyValues", "NestedValues", "BooleanValues", "FixedValues", "Flags", "OptionalValues", "OptionalArrays", "MutableOptionalArrays", "BaseOptionalArray", "DerivedOptionalArray", "ArrayMaps", "SmallDisc", "MedDisc", "CharDiscUnion", "WcharDiscUnion", "SmallEnumUnion", "MedEnumUnion", "OptionalCharsAndScalars", "MethodNames" }) |name| {
                        compile_java.addFileArg(generated.path(b, b.fmt("{s}.java", .{name})));
                    }
                } else compile_java.addFileArg(generated.path(b, "Validation.java"));
                compile_java.addFileArg(b.path("test/integration/java_cdr_validation/ValidationTest.java"));
                compile_java.addFileArg(b.path("test/integration/java_cdr_validation/FrameTest.java"));
                compile_java.addFileArg(b.path("test/integration/java_cdr_validation/MemberTest.java"));
                compile_java.addFileArg(b.path("test/integration/java_cdr_validation/CollectionTest.java"));
                compile_java.addFileArg(b.path("test/integration/java_cdr_validation/ParityTest.java"));
                const run = javaCommand(b, &.{ java, "-Xmx32m", "-cp" }, java_cdr);
                run.addDirectoryArg(classes);
                run.addArgs(&.{ "ValidationTest", prefix });
                java_validation_step.dependOn(&run.step);
                const frames = javaCommand(b, &.{ java, "-Xmx32m", "-cp" }, java_cdr);
                frames.addDirectoryArg(classes);
                frames.addArgs(&.{ "FrameTest", prefix });
                java_validation_step.dependOn(&frames.step);
                const members = javaCommand(b, &.{ java, "-Xmx32m", "-cp" }, java_cdr);
                members.addDirectoryArg(classes);
                members.addArgs(&.{ "MemberTest", prefix });
                java_validation_step.dependOn(&members.step);
                const collections = javaCommand(b, &.{ java, "-Xmx32m", "-cp" }, java_cdr);
                collections.addDirectoryArg(classes);
                collections.addArgs(&.{ "CollectionTest", prefix });
                java_validation_step.dependOn(&collections.step);
                const parity = javaCommand(b, &.{ java, "-Xmx32m", "-cp" }, java_cdr);
                parity.addDirectoryArg(classes);
                parity.addArgs(&.{ "ParityTest", prefix });
                java_validation_step.dependOn(&parity.step);
            }
        }
    }
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const package_step = b.step("test-runtime-packages", "Check canonical codec and binding runtime packages");
    test_step.dependOn(package_step);
    for ([_]*std.Build.Module{ runtimes.codec, runtimes.bindings }) |runtime_module| {
        const runtime_tests = b.addTest(.{ .root_module = runtime_module, .use_llvm = if (coverage or sanitize_thread) true else null });
        package_step.dependOn(&b.addRunArtifact(runtime_tests).step);
    }

    const authoring_step = b.step("test-authoring", "Test generated strict presence-aware authoring records");
    const authoring_gen = gens.run();
    authoring_gen.addArgs(&.{ "-b", "zig", "--single-file", "--zig-generate-authoring", "--no-typesupport", "--no-typeobject-support", "-o" });
    const authoring_dir = authoring_gen.addOutputDirectoryArg("authoring-config");
    authoring_gen.addFileArg(b.path("test/integration/authoring/config.idl"));
    const authoring_schema = b.createModule(.{
        .root_source_file = authoring_dir.path(b, "config.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
    });
    const authoring_feature_gen = gens.run();
    authoring_feature_gen.addArgs(&.{ "-b", "zig", "--single-file", "--zig-generate-authoring", "--no-typesupport", "--no-typeobject-support", "-D", "AUTHORING_FEATURE", "-o" });
    const authoring_feature_dir = authoring_feature_gen.addOutputDirectoryArg("authoring-config-feature");
    authoring_feature_gen.addFileArg(b.path("test/integration/authoring/config.idl"));
    const authoring_feature = b.createModule(.{
        .root_source_file = authoring_feature_dir.path(b, "config.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
    });
    const authoring_test = b.addTest(.{ .name = "authoring-test", .use_llvm = if (coverage or sanitize_thread) true else null, .root_module = b.createModule(.{
        .root_source_file = b.path("test/integration/authoring/test.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
        .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings }, .{ .name = "authoring_types", .module = authoring_schema }, .{ .name = "authoring_feature", .module = authoring_feature } },
    }) });
    const authoring_run = b.addRunArtifact(authoring_test);
    authoring_step.dependOn(&authoring_run.step);
    test_step.dependOn(&authoring_run.step);

    var typesupport_emit: ?*std.Build.Step = null;
    // This prototype's real dynamic-load hosts are Linux-only. Do not make
    // other platforms' existing test suites depend on an unported loader host.
    if (target.result.os.tag == .linux and b.graph.host.result.os.tag == .linux) {
        const typesupport_library_tests = @import("test/integration/typesupport_library/build.zig").addTests(
            b,
            b.path("test/integration/typesupport_library"),
            exe.getEmittedBin(),
            target,
            optimize,
            verbose_tests,
            coverage,
        );
        test_step.dependOn(typesupport_library_tests.tests);
        typesupport_emit = typesupport_library_tests.emit;
    }

    // ── Zig integration tests ─────────────────────────────────────────────────
    // These use the committed golden types.zig and run CDR round-trip + vtable tests.

    // Share the same runtime module with generated wire-library consumers.
    const ts_header = b.addTranslateC(.{
        .root_source_file = b.path("packages/zidl-typesupport/include/zidl_typesupport.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    _ = b.addModule("zidl_typesupport", .{
        .root_source_file = b.path("packages/zidl-typesupport/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtimes.codec },                     .{ .name = "zidl_bindings", .module = runtimes.bindings },
            .{ .name = "zidl_typesupport_c", .module = ts_header.createModule() },
        },
    });

    const golden_zig_mod = b.createModule(.{
        .root_source_file = b.path("test/golden/zig/types.zig"),
        .target = target,
        .sanitize_thread = sanitize_thread,
        .imports = &.{
            .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
        },
    });

    const stub_mod = b.createModule(.{
        .root_source_file = b.path("test/integration/zig/stub_impl.zig"),
        .target = target,
        .sanitize_thread = sanitize_thread,
        .imports = &.{
            .{ .name = "types", .module = golden_zig_mod },
            .{ .name = "zidl_cdr", .module = runtimes.codec },
            .{ .name = "zidl_bindings", .module = runtimes.bindings },
        },
    });

    const zig_integration_tests = b.addTest(.{
        .name = "zidl-integ",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/integration/zig/test.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
                .{ .name = "types", .module = golden_zig_mod },    .{ .name = "stub_impl", .module = stub_mod },
            },
        }),
    });
    const run_zig_integration = b.addRunArtifact(zig_integration_tests);
    test_step.dependOn(&run_zig_integration.step);

    {
        const gen_selection_fixture = gens.run();
        gen_selection_fixture.addArgs(&.{ "-b", "zig", "-o" });
        const selection_fixture_dir = gen_selection_fixture.addOutputDirectoryArg("zig-selection-gen");
        gen_selection_fixture.addFileArg(b.path("test/integration/zig_selection/fixture.idl"));

        const selection_fixture_mod = b.createModule(.{
            .root_source_file = selection_fixture_dir.path(b, "fixture.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
            },
        });

        const selection_tests = b.addTest(.{
            .name = "zidl-selection",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/zig_selection/test.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtimes.codec },       .{ .name = "zidl_bindings", .module = runtimes.bindings },
                    .{ .name = "fixture", .module = selection_fixture_mod },
                },
            }),
        });
        const run_selection = b.addRunArtifact(selection_tests);
        test_step.dependOn(&run_selection.step);
    }

    // Compile and run the full C++ condition hierarchy and raw-op adapters.
    // Keep this in the default tests: signature text checks alone cannot catch
    // incompatible native_handle return types or incorrect shared_ptr upcasts.
    {
        const step = b.step("test-cpp-conditions", "Test generated C++ entity, condition and loan adapters");
        test_step.dependOn(step);
        const gen_c = gens.run();
        gen_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
        const c_dir = gen_c.addOutputDirectoryArg("cpp-conditions-c");
        gen_c.addFileArg(b.path("test/integration/cpp_conditions/dcps.idl"));
        const gen_cpp = gens.run();
        gen_cpp.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "--cpp-generate-impl", "--handle-retire-hook", "test_retire", "--handle-retire-query", "test_is_retired", "--listener-failure-report", "test_listener_failed", "-o" });
        const cpp_dir = gen_cpp.addOutputDirectoryArg("cpp-conditions-cpp");
        gen_cpp.addFileArg(b.path("test/integration/cpp_conditions/dcps.idl"));
        const gen_topic = gens.run();
        gen_topic.addArgs(&.{ "-b", "cpp", "--generate-views", "-o" });
        const topic_dir = gen_topic.addOutputDirectoryArg("cpp-conditions-topic");
        gen_topic.addFileArg(b.path("test/integration/cpp_conditions/topic.idl"));
        // Compile the keyed codec with std::pmr containers too.
        const gen_keyed = gens.run();
        gen_keyed.addArgs(&.{ "-b", "cpp", "--cpp-pmr-containers", "-o" });
        const keyed_dir = gen_keyed.addOutputDirectoryArg("cpp-conditions-keyed");
        gen_keyed.addFileArg(b.path("test/integration/cpp_conditions/keyed.idl"));
        // Built twice: as usual, and without RTTI or exceptions, which the
        // generated C++ must also compile and work under.
        const variants = [_]struct { name: []const u8, flags: []const []const u8 }{
            .{ .name = "zidl-cpp-conditions", .flags = &.{ "-std=c++17", "-Wall", "-Werror" } },
            .{ .name = "zidl-cpp-conditions-no-rtti-no-exceptions", .flags = &.{ "-std=c++17", "-Wall", "-Werror", "-fno-rtti", "-fno-exceptions" } },
        };
        for (variants) |variant| {
            const conditions_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .sanitize_thread = sanitize_thread,
                .link_libc = true,
                .link_libcpp = true,
            });
            conditions_mod.addCSourceFile(.{
                .file = b.path("test/integration/cpp_conditions/test.cpp"),
                .flags = variant.flags,
            });
            conditions_mod.addCSourceFile(.{
                .file = cpp_dir.path(b, "dcps_impl.cpp"),
                .flags = variant.flags,
            });
            conditions_mod.addCSourceFile(.{
                .file = topic_dir.path(b, "topic_cdr.cpp"),
                .flags = variant.flags,
            });
            conditions_mod.addCSourceFile(.{
                .file = keyed_dir.path(b, "keyed_cdr.cpp"),
                .flags = variant.flags,
            });
            linkCdr(conditions_mod, cdr_library);
            conditions_mod.addIncludePath(topic_dir);
            conditions_mod.addIncludePath(keyed_dir);
            conditions_mod.addIncludePath(cpp_dir);
            conditions_mod.addIncludePath(c_dir);
            conditions_mod.addIncludePath(b.path("test/integration/cpp_conditions"));
            conditions_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            const conditions_test = b.addExecutable(.{ .name = variant.name, .root_module = conditions_mod });
            step.dependOn(&b.addRunArtifact(conditions_test).step);
        }
    }

    // ── @standalone construction, end to end ──────────────────────────────────
    // A Zig provider exports standalone.idl's constructors through the
    // generated exportCAbi; a Zig test calls them through their C
    // signatures, and a C++ test through the generated binding (ownership,
    // destructor and finalizer, family identity).
    {
        const dir = "test/integration/standalone/";
        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--zig-provider-module", "provider", "--no-typesupport", "--no-typeobject-support", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("standalone-zig");
        gen_zig.addFileArg(b.path(dir ++ "standalone.idl"));
        const standalone_mod = b.createModule(.{
            .root_source_file = zig_dir.path(b, "standalone.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const provider_mod = b.createModule(.{
            .root_source_file = b.path(dir ++ "provider.zig"),
            .target = target,
            .optimize = .Debug,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
            .imports = &.{ .{ .name = "standalone", .module = standalone_mod }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        // The generated Zig statics and constructors call the provider.
        standalone_mod.addImport("provider", provider_mod);
        const zig_test = b.addTest(.{ .name = "zidl-standalone-zig", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "zig_test.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
            .imports = &.{
                .{ .name = "provider", .module = provider_mod },
                .{ .name = "standalone", .module = standalone_mod },
                .{ .name = "zidl_bindings", .module = runtimes.bindings },
            },
        }) });
        test_step.dependOn(&b.addRunArtifact(zig_test).step);

        const provider_lib = b.addLibrary(.{ .linkage = .static, .name = "standalone-provider", .root_module = provider_mod });
        const gen_c = gens.run();
        gen_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport", "-o" });
        const c_dir = gen_c.addOutputDirectoryArg("standalone-c");
        gen_c.addFileArg(b.path(dir ++ "standalone.idl"));
        // With and without the retire hook: without it, the wrapper alone
        // must keep a released object from being released again.
        const variants = [_]struct { name: []const u8, gen_args: []const []const u8, flags: []const []const u8 }{
            .{
                .name = "zidl-standalone-cpp",
                .gen_args = &.{ "--handle-retire-hook", "test_retire", "--handle-retire-query", "test_retire_is_retired" },
                .flags = &.{ "-std=c++17", "-Wall", "-Werror" },
            },
            .{
                .name = "zidl-standalone-cpp-no-retire-hook",
                .gen_args = &.{},
                .flags = &.{ "-std=c++17", "-Wall", "-Werror", "-DSTANDALONE_NO_RETIRE_HOOK" },
            },
        };
        for (variants) |variant| {
            const gen_cpp = gens.run();
            gen_cpp.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "--cpp-generate-impl", "--no-typesupport" });
            gen_cpp.addArgs(variant.gen_args);
            gen_cpp.addArg("-o");
            const cpp_dir = gen_cpp.addOutputDirectoryArg(variant.name);
            gen_cpp.addFileArg(b.path(dir ++ "standalone.idl"));
            const cpp_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .sanitize_thread = sanitize_thread,
                .link_libc = true,
                .link_libcpp = true,
            });
            cpp_mod.addCSourceFile(.{ .file = b.path(dir ++ "test.cpp"), .flags = variant.flags });
            cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "standalone_impl.cpp"), .flags = variant.flags });
            cpp_mod.addIncludePath(cpp_dir);
            cpp_mod.addIncludePath(c_dir);
            cpp_mod.addIncludePath(b.path(dir));
            cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            cpp_mod.linkLibrary(provider_lib);
            // The conversions allocate and free C values through zidl-cdr.
            linkCdr(cpp_mod, cdr_library);
            const cpp_test = b.addExecutable(.{ .name = variant.name, .root_module = cpp_mod });
            test_step.dependOn(&b.addRunArtifact(cpp_test).step);
        }
    }

    // ── PL_CDR retention / strict-mode compile-and-run check ──────────────────
    // src/backend/zig.zig's PL_CDR tests only substring-match. This generates
    // test/integration/zig_pl_cdr/fixture.idl with --zig-pl-cdr, compiles the
    // output, and round-trips it (retention, replay, strict must-understand,
    // deinit/clone of unknown_params).
    {
        const gen_pl_cdr = gens.run();
        gen_pl_cdr.addArgs(&.{ "-b", "zig", "--zig-pl-cdr", "--no-typeobject-support", "-o" });
        const pl_cdr_dir = gen_pl_cdr.addOutputDirectoryArg("zig-pl-cdr-gen");
        gen_pl_cdr.addFileArg(b.path("test/integration/zig_pl_cdr/fixture.idl"));

        const pl_cdr_fixture_mod = b.createModule(.{
            .root_source_file = pl_cdr_dir.path(b, "fixture.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
            },
        });

        const pl_cdr_tests = b.addTest(.{
            .name = "zidl-pl-cdr",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/zig_pl_cdr/test.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtimes.codec },    .{ .name = "zidl_bindings", .module = runtimes.bindings },
                    .{ .name = "fixture", .module = pl_cdr_fixture_mod },
                },
            }),
        });
        const run_pl_cdr = b.addRunArtifact(pl_cdr_tests);
        test_step.dependOn(&run_pl_cdr.step);
    }

    // ── Union deinit/error-safety compile-and-run check ───────────────────────
    // src/backend/zig.zig's union codegen tests only substring-match. This
    // generates test/integration/zig_union_safety/fixture.idl, compiles the
    // output, and exercises a mid-decode failure on a heap-owning case to
    // catch a regression in the generated deserializeInto/deinit interaction
    // (the discriminant must not be committed before the payload it now
    // points at is known to actually be there).
    {
        const gen_union_safety = gens.run();
        gen_union_safety.addArgs(&.{ "-b", "zig", "--no-typeobject-support", "-o" });
        const union_safety_dir = gen_union_safety.addOutputDirectoryArg("zig-union-safety-gen");
        gen_union_safety.addFileArg(b.path("test/integration/zig_union_safety/fixture.idl"));

        const union_safety_fixture_mod = b.createModule(.{
            .root_source_file = union_safety_dir.path(b, "fixture.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
            },
        });

        const union_safety_tests = b.addTest(.{
            .name = "zidl-union-safety",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/zig_union_safety/test.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtimes.codec },          .{ .name = "zidl_bindings", .module = runtimes.bindings },
                    .{ .name = "fixture", .module = union_safety_fixture_mod },
                },
            }),
        });
        const run_union_safety = b.addRunArtifact(union_safety_tests);
        test_step.dependOn(&run_union_safety.step);
        const union_safety_step = b.step("test-zig-union-safety", "Compile and exercise Zig union codecs and cleanup");
        test_step.dependOn(union_safety_step);
        union_safety_step.dependOn(&run_union_safety.step);
        // Arrays of unbounded sequences across the C ABI's mirrors.
        {
            const gen_c_api = gens.run();
            gen_c_api.addArgs(&.{ "-b", "zig", "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator", "--no-typeobject-support", "-o" });
            const c_api_dir = gen_c_api.addOutputDirectoryArg("zig-union-safety-c-api-gen");
            gen_c_api.addFileArg(b.path("test/integration/zig_union_safety/anon_c_api.idl"));
            const c_api_tests = b.addTest(.{
                .name = "zidl-union-safety-c-api",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("test/integration/zig_union_safety/anon_c_api.zig"),
                    .target = target,
                    .link_libc = true,
                    .sanitize_thread = sanitize_thread,
                    .imports = &.{
                        .{ .name = "zidl_bindings", .module = runtimes.bindings },
                        .{ .name = "fixture", .module = b.createModule(.{
                            .root_source_file = c_api_dir.path(b, "anon_c_api.zig"),
                            .target = target,
                            .link_libc = true,
                            .sanitize_thread = sanitize_thread,
                            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
                        }) },
                    },
                }),
            });
            union_safety_step.dependOn(&b.addRunArtifact(c_api_tests).step);
        }
        // Lifecycle/default construction is also emitted without wire codecs.
        for ([_]bool{ false, true }) |split| {
            const declarations = gens.run();
            declarations.addArgs(&.{ "-b", "zig", "--no-typesupport", "--no-typeobject-support" });
            if (split) declarations.addArg("--split-files");
            declarations.addArg("-o");
            const dir = declarations.addOutputDirectoryArg(if (split) "union-declarations-split" else "union-declarations");
            declarations.addFileArg(b.path("test/integration/zig_union_safety/fixture.idl"));
            const fixture_mod = b.createModule(.{
                .root_source_file = dir.path(b, "fixture.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
            });
            const tests = b.addTest(.{ .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/zig_union_safety/construction.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{.{ .name = "fixture", .module = fixture_mod }},
            }) });
            union_safety_step.dependOn(&b.addRunArtifact(tests).step);
        }
    }

    // ── @external members (Zig) ──────────────────────────────────────────────
    // test/integration/external/fixture.idl's external members, against
    // inline twins: the same bytes in both encodings and byte orders, types
    // that contain themselves, ownership, clones, and decodes that fail.
    {
        const gen_external = gens.run();
        gen_external.addArgs(&.{ "-b", "zig", "--zig-pl-cdr", "-o" });
        const external_dir = gen_external.addOutputDirectoryArg("zig-external-gen");
        gen_external.addFileArg(b.path("test/integration/external/fixture.idl"));
        const external_fixture_mod = b.createModule(.{
            .root_source_file = external_dir.path(b, "fixture.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const external_tests = b.addTest(.{
            .name = "zidl-zig-external",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/external/test.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "fixture", .module = external_fixture_mod } },
            }),
        });
        const external_step = b.step("test-zig-external", "Compile and exercise Zig @external members");
        external_step.dependOn(&b.addRunArtifact(external_tests).step);
        test_step.dependOn(external_step);

        // The same fixture in C, whole and with `--split-files`: split headers
        // of types that point at each other must not include each other.
        const c_external_step = b.step("test-c-external", "Compile and exercise C @external members");
        const external_c_stems = [_][]const u8{
            "X_Leaf",          "X_Node",        "X_Wrap",          "X_WrapInline",    "X_List",
            "X_FinalExt",      "X_FinalInline", "X_AppExt",        "X_AppInline",     "X_MutExt",
            "X_MutInline",     "X_MutPartial",  "X_KeyedExt",      "X_KeyedInline",   "X_CaseExt",
            "X_CaseInline",    "X_MutCaseExt",  "X_MutCaseInline", "X_MutCaseNone",   "X_MutDefaultExt",
            "X_ArrExt",        "X_ArrInline",   "X_ArrCaseExt",    "X_ArrCaseInline", "X_LeafLonger",
            "X_MutCaseLonger", "X_PlExt",       "X_PlPartial",     "X_MutArrCaseExt", "X_MutArrCaseInline",
            "X_ManyExt",       "X_ManyInline",  "X_Fault",         "X_FaultInline",
        };
        for ([_]bool{ false, true }) |split| {
            const gen_c = gens.run();
            gen_c.addArgs(if (split) &.{ "-b", "c", "--split-files", "-o" } else &.{ "-b", "c", "-o" });
            const c_dir = gen_c.addOutputDirectoryArg(if (split) "c-external-split" else "c-external");
            gen_c.addFileArg(b.path("test/integration/external/fixture.idl"));
            const c_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .sanitize_thread = sanitize_thread,
                .link_libc = true,
            });
            const flags: []const []const u8 = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            c_mod.addCSourceFile(.{ .file = b.path("test/integration/external/test.c"), .flags = flags });
            if (split) {
                for (external_c_stems) |stem| c_mod.addCSourceFile(.{ .file = c_dir.path(b, b.fmt("{s}_cdr.c", .{stem})), .flags = flags });
                c_mod.addIncludePath(b.addWriteFiles().add("fixture.h", "#include \"fixture_all.h\"\n").dirname());
            } else c_mod.addCSourceFile(.{ .file = c_dir.path(b, "fixture_cdr.c"), .flags = flags });
            linkCdr(c_mod, cdr_library);
            c_mod.addIncludePath(c_dir);
            c_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            const c_test = b.addExecutable(.{ .name = if (split) "zidl-c-external-split" else "zidl-c-external", .root_module = c_mod });
            const run_c_test = b.addRunArtifact(c_test);
            if (!verbose_tests) run_c_test.expectStdOutMatch("external C: all checks passed");
            c_external_step.dependOn(&run_c_test.step);
        }
        test_step.dependOn(c_external_step);

        // And in C++, whole and split: split headers declare the types their
        // external members point at, and include theirs last.
        const cpp_external_step = b.step("test-cpp-external", "Compile and exercise C++ @external members");
        for ([_]bool{ false, true }) |split| {
            const gen_cpp = gens.run();
            gen_cpp.addArgs(if (split) &.{ "-b", "cpp", "--split-files", "-o" } else &.{ "-b", "cpp", "-o" });
            const cpp_dir = gen_cpp.addOutputDirectoryArg(if (split) "cpp-external-split" else "cpp-external");
            gen_cpp.addFileArg(b.path("test/integration/external/fixture.idl"));
            // It counts allocations through its own global new/delete, which
            // TSan defines too: built unsanitized, as the failpoint tests are.
            const cpp_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
                .link_libcpp = true,
            });
            const flags: []const []const u8 = if (split)
                &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror", "-DSPLIT" }
            else
                &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
            cpp_mod.addCSourceFile(.{ .file = b.path("test/integration/external/test.cpp"), .flags = flags });
            if (split) {
                for (external_c_stems) |stem| cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, b.fmt("{s}_cdr.cpp", .{stem})), .flags = flags });
            } else cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "fixture_cdr.cpp"), .flags = flags });
            linkCdr(cpp_mod, allocation_cdr_library);
            cpp_mod.addIncludePath(cpp_dir);
            cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            const cpp_test = b.addExecutable(.{ .name = if (split) "zidl-cpp-external-split" else "zidl-cpp-external", .root_module = cpp_mod });
            const run_cpp_test = b.addRunArtifact(cpp_test);
            if (!verbose_tests) run_cpp_test.expectStdOutMatch("external C++: all checks passed");
            cpp_external_step.dependOn(&run_cpp_test.step);
        }
        // Without the codec: a union's special members are in its header.
        for ([_]bool{ false, true }) |split| {
            const gen_cpp = gens.run();
            gen_cpp.addArgs(if (split) &.{ "-b", "cpp", "--no-typesupport", "--split-files", "-o" } else &.{ "-b", "cpp", "--no-typesupport", "-o" });
            const cpp_dir = gen_cpp.addOutputDirectoryArg(if (split) "cpp-header-only-split" else "cpp-header-only");
            gen_cpp.addFileArg(b.path("test/integration/external/fixture.idl"));
            const cpp_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true });
            const flags: []const []const u8 = if (split)
                &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror", "-DSPLIT" }
            else
                &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
            cpp_mod.addCSourceFile(.{ .file = b.path("test/integration/external/header_only.cpp"), .flags = flags });
            cpp_mod.addIncludePath(cpp_dir);
            cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            const header_only = b.addExecutable(.{ .name = if (split) "zidl-cpp-header-only-split" else "zidl-cpp-header-only", .root_module = cpp_mod });
            const run_header_only = b.addRunArtifact(header_only);
            run_header_only.expectExitCode(0);
            cpp_external_step.dependOn(&run_header_only.step);
        }
        test_step.dependOn(cpp_external_step);
    }

    // ── Sequence-element compile-and-run checks (Zig, C, C++) ───────────────
    // Sequences of struct/union elements (and aliases of them) exercise
    // allocator forwarding, element ownership, declaration order and linkage
    // that the codegen unit tests only substring-match. Generate
    // test/integration/sequence_elements/fixture.idl for each backend, compile
    // it with warnings as errors and run the round-trip, partial-decode and
    // allocation-failure checks. See fixture.idl for the regressions covered.
    {
        const seq_idl = b.path("test/integration/sequence_elements/fixture.idl");

        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "--no-typeobject-support", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("sequence-elements-zig");
        gen_zig.addFileArg(seq_idl);

        const zig_fixture_mod = b.createModule(.{
            .root_source_file = zig_dir.path(b, "fixture.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
            },
        });
        const zig_tests = b.addTest(.{
            .name = "zidl-sequence-elements",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/sequence_elements/test.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
                    .{ .name = "fixture", .module = zig_fixture_mod },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(zig_tests).step);

        const gen_c = gens.run();
        gen_c.addArgs(&.{ "-b", "c", "-o" });
        const c_dir = gen_c.addOutputDirectoryArg("sequence-elements-c");
        gen_c.addFileArg(seq_idl);
        const c_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
        });
        c_mod.addCSourceFile(.{
            .file = b.path("test/integration/sequence_elements/test.c"),
            .flags = &.{ "-std=c99", "-Wall", "-Werror" },
        });
        c_mod.addCSourceFile(.{
            .file = c_dir.path(b, "fixture_cdr.c"),
            .flags = &.{ "-std=c99", "-Wall", "-Werror" },
        });
        linkCdr(c_mod, cdr_library);
        c_mod.addIncludePath(c_dir);
        c_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const c_test = b.addExecutable(.{ .name = "zidl-sequence-elements-c", .root_module = c_mod });
        const run_c_test = b.addRunArtifact(c_test);
        if (!verbose_tests) run_c_test.expectStdOutMatch("sequence_elements C: all checks passed");
        test_step.dependOn(&run_c_test.step);

        // The same C test against `--split-files` output (one header and
        // `_cdr.c` per type): split headers must not re-declare types their
        // dependency headers provide, and unions / sequence typedefs need
        // their own `_cdr.c`. `fixture.h` is shimmed onto `fixture_all.h`.
        const gen_c_split = gens.run();
        gen_c_split.addArgs(&.{ "-b", "c", "--split-files", "-o" });
        const c_split_dir = gen_c_split.addOutputDirectoryArg("sequence-elements-c-split");
        gen_c_split.addFileArg(seq_idl);
        const c_split_shim = b.addWriteFiles().add("fixture.h", "#include \"fixture_all.h\"\n");
        const c_split_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
        });
        c_split_mod.addCSourceFile(.{
            .file = b.path("test/integration/sequence_elements/test.c"),
            .flags = &.{ "-std=c99", "-Wall", "-Werror" },
        });
        // Every type in fixture.idl that gets a `_cdr.c` in split mode
        // (structs, unions, unbounded sequence typedefs). A stale entry fails
        // the build; a missing one fails the link.
        const split_cdr_stems = [_][]const u8{
            "Point",                  "Named",                "Choice",
            "AliasHolder",            "NamedHolder",          "ChoiceHolder",
            "ColorHolder",            "AppendableHolder",     "MutableHolder",
            "SeqCase",                "NamedSeq",             "UnboundedHolder",
            "TypedefUnboundedHolder", "TypedefBoundedHolder", "Outer",
            "LabelList",              "AliasElementHolder",   "OptionalHolder",
            "PeopleCase",
        };
        for (split_cdr_stems) |stem| {
            c_split_mod.addCSourceFile(.{
                .file = c_split_dir.path(b, b.fmt("{s}_cdr.c", .{stem})),
                .flags = &.{ "-std=c99", "-Wall", "-Werror" },
            });
        }
        linkCdr(c_split_mod, cdr_library);
        c_split_mod.addIncludePath(c_split_shim.dirname());
        c_split_mod.addIncludePath(c_split_dir);
        c_split_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const c_split_test = b.addExecutable(.{ .name = "zidl-sequence-elements-c-split", .root_module = c_split_mod });
        const run_c_split_test = b.addRunArtifact(c_split_test);
        if (!verbose_tests) run_c_split_test.expectStdOutMatch("sequence_elements C: all checks passed");
        test_step.dependOn(&run_c_split_test.step);

        const gen_cpp = gens.run();
        gen_cpp.addArgs(&.{ "-b", "cpp", "-o" });
        const cpp_dir = gen_cpp.addOutputDirectoryArg("sequence-elements-cpp");
        gen_cpp.addFileArg(seq_idl);
        const cpp_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
            .link_libcpp = true,
        });
        cpp_mod.addCSourceFile(.{
            .file = b.path("test/integration/sequence_elements/test.cpp"),
            .flags = &.{ "-std=c++17", "-Wall", "-Werror" },
        });
        cpp_mod.addCSourceFile(.{
            .file = cpp_dir.path(b, "fixture_cdr.cpp"),
            .flags = &.{ "-std=c++17", "-Wall", "-Werror" },
        });
        linkCdr(cpp_mod, cdr_library);
        cpp_mod.addIncludePath(cpp_dir);
        cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const cpp_test = b.addExecutable(.{ .name = "zidl-sequence-elements-cpp", .root_module = cpp_mod });
        const run_cpp_test = b.addRunArtifact(cpp_test);
        if (!verbose_tests) run_cpp_test.expectStdOutMatch("sequence_elements C++: all checks passed");
        test_step.dependOn(&run_cpp_test.step);
    }

    // Canonical key holders: independent RTPS bytes and type-maximum hash policy.
    {
        const key_step = b.step("test-canonical-keys", "Check native canonical key holders and type-aware hashes");
        test_step.dependOn(key_step);
        const dir = "test/integration/canonical_keys/";
        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("canonical-keys-zig");
        gen_zig.addFileArg(b.path(dir ++ "keys.idl"));
        gen_zig.addFileInput(b.path(dir ++ "array_keys.idl"));
        gen_zig.addFileInput(b.path(dir ++ "variable_keys.idl"));
        const fixture = b.createModule(.{
            .root_source_file = zig_dir.path(b, "keys.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const tests = b.addTest(.{ .name = "zidl-canonical-keys", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "test.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings }, .{ .name = "fixture", .module = fixture } },
        }) });
        key_step.dependOn(&b.addRunArtifact(tests).step);
        for ([_][]const u8{ "c", "cpp" }) |lang| {
            const cpp = std.mem.eql(u8, lang, "cpp");
            const gen = gens.run();
            gen.addArgs(&.{ "-b", lang, "-o" });
            const generated = gen.addOutputDirectoryArg(b.fmt("canonical-keys-{s}", .{lang}));
            gen.addFileArg(b.path(dir ++ "keys.idl"));
            gen.addFileInput(b.path(dir ++ "array_keys.idl"));
            gen.addFileInput(b.path(dir ++ "variable_keys.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = cpp });
            const flags: []const []const u8 = if (cpp) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" } else &.{ "-std=c99", "-Wall", "-Werror" };
            m.addCSourceFile(.{ .file = b.path(if (cpp) dir ++ "test.cpp" else dir ++ "test.c"), .flags = flags });
            m.addCSourceFile(.{ .file = generated.path(b, if (cpp) "keys_cdr.cpp" else "keys_cdr.c"), .flags = flags });
            linkCdr(m, cdr_library);
            m.addIncludePath(generated);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            const app = b.addExecutable(.{ .name = b.fmt("zidl-canonical-keys-{s}", .{lang}), .root_module = m });
            const run = b.addRunArtifact(app);
            run.addFileArg(b.path(dir ++ "vectors.txt"));
            for ([_][]const u8{ "wire_ids.txt", "wide_wire.txt", "key_wire.txt", "array_vectors.txt", "variable_vectors.txt" }) |name| run.addFileInput(b.path(b.fmt("{s}{s}", .{ dir, name })));
            key_step.dependOn(&run.step);
        }
        const maybe_javac = b.findProgram(.{ .names = &.{"javac"} });
        const maybe_java = b.findProgram(.{ .names = &.{"java"} });
        if (maybe_javac != null and maybe_java != null) {
            for ([_]bool{ false, true }) |split| {
                const gen = gens.run();
                gen.addArgs(&.{ "-b", "java" });
                if (split) gen.addArgs(&.{ "--split-files", "--java-package", "canonicalkeys" });
                gen.addArg("-o");
                const generated = gen.addOutputDirectoryArg(if (split) "canonical-keys-java-split" else "canonical-keys-java");
                gen.addFileArg(b.path(dir ++ "keys.idl"));
                gen.addFileInput(b.path(dir ++ "array_keys.idl"));
                gen.addFileInput(b.path(dir ++ "variable_keys.idl"));
                const compile_java = javaCommand(b, &.{ maybe_javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
                const classes = compile_java.addOutputDirectoryArg(if (split) "canonical-keys-java-split-classes" else "canonical-keys-java-classes");
                if (split) {
                    for ([_][]const u8{ "KeysCdrUtils", "Align", "Nested", "Example", "Bounded16", "Bounded17", "Unbounded", "Seq16", "Seq17", "InnerNoKeys", "UnkeyedNested", "ArrayKey", "SeqAgg", "Choice", "UnionKey", "Wide16", "Wide17", "Base", "Derived", "Sequential", "Hashed", "AutoBase", "AutoDerived", "IdChoice", "UnionDefault", "WideSeq", "SelectedInner", "SelectedOuter", "ArrayEnum", "ArrayEnum8", "ArrayEnum16", "ArrayMask8", "ArrayMask64", "EnumArray16", "EnumArray20", "EnumGrid", "MaskArray16", "MaskArray17", "NarrowArray", "Enum16Array", "Mask64Array", "PrimitiveGrid", "EnumSeq16", "EnumSeq20", "MaskSeq16", "MaskSeq17", "Enum8Seq17", "Enum16Seq16", "Mask64Seq16", "EnumUnboundedSeq", "PrimitiveSeq16", "EnumSeqAlign", "TextArray", "TextGrid", "TextSeq", "PlainItem", "ItemSeq", "ItemArray", "NestedSeq", "ArraySeq", "VariableChoice", "UnionSeq", "StringEnvelope", "WideArray" }) |name| {
                        compile_java.addFileArg(generated.path(b, b.fmt("{s}.java", .{name})));
                    }
                } else compile_java.addFileArg(generated.path(b, "Keys.java"));
                compile_java.addFileArg(b.path(dir ++ "KeysTest.java"));
                const run = javaCommand(b, &.{ maybe_java.?, "-cp" }, java_cdr);
                run.addDirectoryArg(classes);
                run.addArg("KeysTest");
                run.addFileArg(b.path(dir ++ "vectors.txt"));
                for ([_][]const u8{ "wire_ids.txt", "wide_wire.txt", "key_wire.txt", "array_vectors.txt", "variable_vectors.txt" }) |name| run.addFileInput(b.path(b.fmt("{s}{s}", .{ dir, name })));
                run.addArg(if (split) "canonicalkeys." else "Keys$Canonical$");
                key_step.dependOn(&run.step);
            }
        }
    }

    // Generated-code validation: patch errors and allocation-free span/sequence checks.
    {
        const validation_step = b.step("test-cdr-validation", "Check generated patch errors, wide strings and sequence allocation validation");
        test_step.dependOn(validation_step);
        const fixture_dir = "test/integration/cdr_validation/";
        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("cdr-validation-zig");
        gen_zig.addFileArg(b.path(fixture_dir ++ "validation.idl"));
        const fixture = b.createModule(.{
            .root_source_file = zig_dir.path(b, "validation.zig"),
            .target = target,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const validation_tests = b.addTest(.{
            .name = "zidl-cdr-validation",
            .root_module = b.createModule(.{
                .root_source_file = b.path(fixture_dir ++ "test.zig"),
                .target = target,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
                    .{ .name = "fixture", .module = fixture },
                },
            }),
        });
        validation_step.dependOn(&b.addRunArtifact(validation_tests).step);
        for ([_][]const u8{ "c", "cpp" }) |lang| {
            const cpp = std.mem.eql(u8, lang, "cpp");
            const gen = gens.run();
            gen.addArgs(&.{ "-b", lang, "-o" });
            const dir = gen.addOutputDirectoryArg(b.fmt("cdr-validation-{s}", .{lang}));
            gen.addFileArg(b.path(fixture_dir ++ "validation.idl"));
            gen.addFileArg(b.path(fixture_dir ++ "sequences.idl"));
            const validation_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
                .link_libcpp = cpp,
            });
            const flags: []const []const u8 = if (cpp)
                &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" }
            else
                &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            validation_mod.addCSourceFile(.{ .file = b.path(if (cpp) fixture_dir ++ "test.cpp" else fixture_dir ++ "test.c"), .flags = flags });
            // Redirect only generated calls. Test injectors forward to the actual
            // runtime by default, and return OVERFLOW when failure is requested.
            const generated_flags = b.allocator.alloc([]const u8, flags.len + 4) catch @panic("OOM");
            @memcpy(generated_flags[0..flags.len], flags);
            generated_flags[flags.len] = "-Dzidl_cdr_patch_dheader_checked=validation_patch_dheader";
            generated_flags[flags.len + 1] = "-Dzidl_cdr_patch_emheader_checked=validation_patch_emheader";
            // Mutable aggregates patch their headers in these runtime calls.
            generated_flags[flags.len + 2] = "-Dzidl_cdr_end_mutable_write=validation_end_mutable";
            generated_flags[flags.len + 3] = "-Dzidl_cdr_end_member_write=validation_end_member";
            validation_mod.addCSourceFile(.{
                .file = dir.path(b, if (cpp) "validation_cdr.cpp" else "validation_cdr.c"),
                .flags = generated_flags,
            });
            validation_mod.addCSourceFile(.{
                .file = dir.path(b, if (cpp) "sequences_cdr.cpp" else "sequences_cdr.c"),
                .flags = flags,
            });
            linkCdr(validation_mod, if (cpp) allocation_cdr_library else cdr_library);
            validation_mod.addIncludePath(dir);
            validation_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            const validation_exe = b.addExecutable(.{ .name = b.fmt("zidl-cdr-validation-{s}", .{lang}), .root_module = validation_mod });
            validation_step.dependOn(&b.addRunArtifact(validation_exe).step);
        }
    }

    // A C listener callback struct is defined after the types its callbacks
    // take, in single-file and split headers, for C and C++ consumers.
    {
        const step = b.step("test-c-listener-params", "Compile and call C listener callbacks over aliased, array, union, bitset and native parameters");
        test_step.dependOn(step);
        const fixture = "test/integration/c_listener_params/";
        for ([_]bool{ false, true }) |split| {
            // The imported file's own header(s), which the importing header
            // includes and must not repeat.
            const imp = gens.run();
            imp.addArgs(&.{ "-b", "c", "--generate-interfaces" });
            if (split) imp.addArg("--split-files");
            imp.addArg("-o");
            const imp_dir = imp.addOutputDirectoryArg(if (split) "c-listener-params-imported-split" else "c-listener-params-imported");
            imp.addFileArg(b.path(fixture ++ "imported.idl"));
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "c", "--generate-interfaces" });
            if (split) gen.addArg("--split-files");
            gen.addArg("-I");
            gen.addDirectoryArg(b.path(fixture));
            gen.addFileInput(b.path(fixture ++ "imported.idl"));
            gen.addArg("-o");
            const dir = gen.addOutputDirectoryArg(if (split) "c-listener-params-split" else "c-listener-params");
            gen.addFileArg(b.path(fixture ++ "listeners.idl"));
            for ([_]bool{ false, true }) |cpp| {
                const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = cpp });
                // Split: the listener's own header, included alone.
                const header = if (split) "-DLISTENER_HEADER=\"Q_Listener.h\"" else "-DLISTENER_HEADER=\"listeners.h\"";
                m.addCSourceFile(.{
                    .file = b.path(fixture ++ "test.c"),
                    // -pedantic: C99 rejects a repeated typedef only there.
                    .flags = if (cpp) &.{ "-std=c++11", "-Wall", "-Wextra", "-pedantic", "-Werror", header } else &.{ "-std=c99", "-Wall", "-Wextra", "-pedantic", "-Werror", header },
                    .language = if (cpp) .cpp else .c,
                });
                m.addIncludePath(dir);
                m.addIncludePath(imp_dir);
                m.addIncludePath(b.path("packages/zidl-cdr/include"));
                const check = b.addExecutable(.{ .name = b.fmt("c-listener-params-{s}-{s}", .{ if (split) "split" else "single", if (cpp) "cpp" else "c" }), .root_module = m });
                step.dependOn(&b.addRunArtifact(check).step);
            }
        }
    }

    // C bounded string aliases must remain inline storage in C and C++ consumers.
    {
        const step = b.step("test-c-bounded-typedefs", "Check bounded string typedef storage and decoding");
        test_step.dependOn(step);
        const fixture = "test/integration/c_bounded_typedefs/";
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "c", "-o" });
        const dir = gen.addOutputDirectoryArg("c-bounded-typedefs");
        gen.addFileArg(b.path(fixture ++ "types.idl"));
        for ([_]bool{ false, true }) |cpp| {
            const consumer_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
                .link_libcpp = cpp,
            });
            consumer_mod.addCSourceFile(.{ .file = b.path(if (cpp) fixture ++ "test.cpp" else fixture ++ "test.c"), .flags = if (cpp)
                &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti" }
            else
                &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" } });
            consumer_mod.addCSourceFile(.{ .file = dir.path(b, "types_cdr.c"), .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" } });
            consumer_mod.addIncludePath(dir);
            consumer_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(consumer_mod, cdr_library);
            const check = b.addExecutable(.{ .name = if (cpp) "bounded-typedefs-cpp" else "bounded-typedefs-c", .root_module = consumer_mod });
            step.dependOn(&b.addRunArtifact(check).step);
        }
    }

    {
        const step = b.step("test-cpp-split-namespaces", "Compile and link C++ module namespaces in split output");
        test_step.dependOn(step);
        for (0..4) |mode| {
            const split = mode >= 2;
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "cpp" });
            if (mode % 2 == 1) gen.addArg("--cpp-pmr-containers");
            if (split) gen.addArg("--split-files");
            gen.addArg("-o");
            const dir = gen.addOutputDirectoryArg(b.fmt("cpp-split-namespaces-{d}", .{mode}));
            gen.addFileArg(b.path("test/integration/cpp_split_namespaces/shapes.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
            const flags: []const []const u8 = if (split) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror", "-DSPLIT" } else &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
            m.addCSourceFile(.{ .file = b.path("test/integration/cpp_split_namespaces/test.cpp"), .flags = flags });
            if (split) {
                for ([_][]const u8{ "Top", "First_Nested_Data", "First_Nested_Value", "First_Nested_Packet", "Second_Nested_Data", "Second_Nested_Packet" }) |name| m.addCSourceFile(.{ .file = dir.path(b, b.fmt("{s}_cdr.cpp", .{name})), .flags = flags });
            } else m.addCSourceFile(.{ .file = dir.path(b, "shapes_cdr.cpp"), .flags = flags });
            m.addIncludePath(dir);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(m, cdr_library);
            const app = b.addExecutable(.{ .name = b.fmt("cpp-split-namespaces-{d}", .{mode}), .root_module = m });
            step.dependOn(&b.addRunArtifact(app).step);
        }
    }

    // The C++ backend targets C++11, except where docs/backend_cpp.md says C++17.
    {
        const step = b.step("test-cpp11", "Check generated C++ and the runtime header as C++11");
        test_step.dependOn(step);
        const flags: []const []const u8 = &.{ "-std=c++11", "-pedantic-errors", "-Wall", "-Wextra", "-Werror" };
        const split_flags: []const []const u8 = &.{ "-std=c++11", "-pedantic-errors", "-Wall", "-Wextra", "-Werror", "-DSPLIT" };
        const keys_dir = "test/integration/canonical_keys/";
        const Case = struct { name: []const u8, idl: []const u8, main: []const u8, sources: []const []const u8, split: bool = false, keys: bool = false };
        for ([_]Case{
            .{ .name = "cpp11", .idl = "test/integration/cpp11/types.idl", .main = "test/integration/cpp11/test.cpp", .sources = &.{"types_cdr.cpp"} },
            .{ .name = "cpp11-split", .idl = "test/integration/cpp11/types.idl", .main = "test/integration/cpp11/test.cpp", .sources = &.{ "CXX11_Base_cdr.cpp", "CXX11_Choice_cdr.cpp", "CXX11_Extended_cdr.cpp", "CXX11_Patch_cdr.cpp", "CXX11_Record_cdr.cpp", "CXX11_Tree_cdr.cpp", "CXX11_Fork_cdr.cpp" }, .split = true },
            .{ .name = "cpp11-canonical-keys", .idl = keys_dir ++ "keys.idl", .main = keys_dir ++ "test.cpp", .sources = &.{"keys_cdr.cpp"}, .keys = true },
        }) |case| {
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "cpp" });
            if (case.split) gen.addArg("--split-files");
            gen.addArg("-o");
            const dir = gen.addOutputDirectoryArg(case.name);
            gen.addFileArg(b.path(case.idl));
            if (case.keys) for ([_][]const u8{ "array_keys.idl", "variable_keys.idl" }) |name| gen.addFileInput(b.path(b.fmt("{s}{s}", .{ keys_dir, name })));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
            const case_flags = if (case.split) split_flags else flags;
            m.addCSourceFile(.{ .file = b.path(case.main), .flags = case_flags });
            for (case.sources) |name| m.addCSourceFile(.{ .file = dir.path(b, name), .flags = case_flags });
            m.addIncludePath(dir);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(m, cdr_library);
            const run = b.addRunArtifact(b.addExecutable(.{ .name = b.fmt("zidl-{s}", .{case.name}), .root_module = m }));
            if (case.keys) {
                run.addFileArg(b.path(keys_dir ++ "vectors.txt"));
                for ([_][]const u8{ "wire_ids.txt", "wide_wire.txt", "key_wire.txt", "array_vectors.txt", "variable_vectors.txt" }) |name| run.addFileInput(b.path(b.fmt("{s}{s}", .{ keys_dir, name })));
            }
            step.dependOn(&run.step);
        }
    }

    {
        const step = b.step("test-java-union-lifecycle", "Check Java union construction and arm selection");
        test_step.dependOn(step);
        const javac = b.findProgram(.{ .names = &.{"javac"} });
        const java = b.findProgram(.{ .names = &.{"java"} });
        if (javac != null and java != null) for (0..6) |mode| {
            const split = mode % 3 != 0;
            const packaged = mode % 3 == 1;
            const codecs = mode < 3;
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "java" });
            if (split) gen.addArg("--split-files");
            if (packaged) gen.addArgs(&.{ "--java-package", "lifecycle" });
            if (!codecs) gen.addArg("--no-typesupport");
            gen.addArg("-o");
            const dir = gen.addOutputDirectoryArg(b.fmt("java-union-lifecycle-{d}", .{mode}));
            gen.addFileArg(b.path("test/integration/java_union_lifecycle/lifecycle.idl"));
            const compile = javaCommand(b, &.{ javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile.addOutputDirectoryArg("classes");
            if (!split) compile.addFileArg(dir.path(b, "Lifecycle.java")) else {
                if (codecs) compile.addFileArg(dir.path(b, "LifecycleCdrUtils.java"));
                for ([_][]const u8{ "Kind", "Leaf", "EnumValue", "DefaultValue", "LeafDefault", "NoDefault", "BooleanFinal", "BooleanAppendable", "BooleanMutable", "WideValue", "ArrayValue", "EnumArray", "Recursive", "GenericArray", "Holder" }) |name| compile.addFileArg(dir.path(b, b.fmt("{s}.java", .{name})));
            }
            compile.addFileArg(b.path("test/integration/java_union_lifecycle/LifecycleTest.java"));
            const run = javaCommand(b, &.{ java.?, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addArg("LifecycleTest");
            run.addArg(if (!split) "Lifecycle$Life$" else if (packaged) "lifecycle." else "");
            run.addArg(if (codecs) "true" else "false");
            step.dependOn(&run.step);
        };
    }

    {
        const step = b.step("test-native-boolean-union", "Check warning-clean boolean union dispatch and lifecycle");
        test_step.dependOn(step);
        const dir = "test/integration/native_boolean_union/";
        for (0..6) |mode| {
            const cpp = mode % 3 != 0;
            const pmr = mode % 3 == 2;
            const split = mode >= 3;
            const gen = gens.run();
            gen.addArgs(&.{ "-b", if (cpp) "cpp" else "c" });
            if (pmr) gen.addArg("--cpp-pmr-containers");
            if (split) gen.addArg("--split-files");
            gen.addArg("-o");
            const out = gen.addOutputDirectoryArg(b.fmt("native-boolean-union-{d}", .{mode}));
            gen.addFileArg(b.path(dir ++ "bools.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = cpp });
            const flags: []const []const u8 = if (cpp) (if (split) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror", "-DSPLIT" } else &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" }) else (if (split) &.{ "-std=c99", "-Wall", "-Wextra", "-Werror", "-DSPLIT" } else &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" });
            m.addCSourceFile(.{ .file = b.path(if (cpp) dir ++ "test.cpp" else dir ++ "test.c"), .flags = flags });
            if (split) {
                for ([_][]const u8{ "FinalValue", "AppendValue", "MutableValue", "Exhaustive" }) |name| m.addCSourceFile(.{ .file = out.path(b, b.fmt("BoolSafety_{s}_cdr.{s}", .{ name, if (cpp) "cpp" else "c" })), .flags = flags });
            } else m.addCSourceFile(.{ .file = out.path(b, if (cpp) "bools_cdr.cpp" else "bools_cdr.c"), .flags = flags });
            m.addIncludePath(out);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(m, cdr_library);
            const app = b.addExecutable(.{ .name = b.fmt("boolean-union-{d}", .{mode}), .root_module = m });
            step.dependOn(&b.addRunArtifact(app).step);
        }
    }

    {
        const map_step = b.step("test-c-maps", "Check primitive C map storage, wire bytes and allocation failures");
        test_step.dependOn(map_step);
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "c", "-o" });
        const generated = gen.addOutputDirectoryArg("c-maps");
        gen.addFileArg(b.path("test/integration/c_maps/maps.idl"));
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
        const flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
        consumer.addCSourceFile(.{ .file = b.path("test/integration/c_maps/test.c"), .flags = flags });
        consumer.addCSourceFile(.{ .file = generated.path(b, "maps_cdr.c"), .flags = flags });
        consumer.addIncludePath(generated);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(consumer, cdr_library);
        const app = b.addExecutable(.{ .name = "c-maps", .root_module = consumer });
        map_step.dependOn(&b.addRunArtifact(app).step);
        const owning = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
        owning.addCSourceFile(.{ .file = b.path("test/integration/c_maps/nonprimitive.c"), .flags = flags });
        owning.addCSourceFile(.{ .file = generated.path(b, "maps_cdr.c"), .flags = flags });
        owning.addIncludePath(generated);
        owning.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(owning, cdr_library);
        const owning_app = b.addExecutable(.{ .name = "c-maps-owning", .root_module = owning });
        map_step.dependOn(&b.addRunArtifact(owning_app).step);
        const cpp_consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
        cpp_consumer.addCSourceFile(.{ .file = b.path("test/integration/c_maps/test.cpp"), .flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti" } });
        cpp_consumer.addCSourceFile(.{ .file = generated.path(b, "maps_cdr.c"), .flags = flags });
        cpp_consumer.addIncludePath(generated);
        cpp_consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(cpp_consumer, cdr_library);
        const cpp_app = b.addExecutable(.{ .name = "c-maps-cpp", .root_module = cpp_consumer });
        map_step.dependOn(&b.addRunArtifact(cpp_app).step);
    }

    {
        const views_step = b.step("test-c-views", "Check generated C view types decode in place across encodings");
        test_step.dependOn(views_step);
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "c", "--generate-views", "-o" });
        const generated = gen.addOutputDirectoryArg("c-views");
        gen.addFileArg(b.path("test/integration/c_views/views.idl"));
        const gen_wide = gens.run();
        gen_wide.addArgs(&.{ "-b", "c", "-o" });
        const wide = gen_wide.addOutputDirectoryArg("c-wide-defaults");
        gen_wide.addFileArg(b.path("test/integration/defaults/wide_defaults.idl"));
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
        const flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Wgnu-empty-struct", "-Werror" };
        consumer.addCSourceFile(.{ .file = b.path("test/integration/c_views/test.c"), .flags = flags });
        consumer.addCSourceFile(.{ .file = generated.path(b, "views_cdr.c"), .flags = flags });
        consumer.addCSourceFile(.{ .file = wide.path(b, "wide_defaults_cdr.c"), .flags = flags });
        consumer.addIncludePath(generated);
        consumer.addIncludePath(wide);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(consumer, cdr_library);
        const app = b.addExecutable(.{ .name = "c-views", .root_module = consumer });
        views_step.dependOn(&b.addRunArtifact(app).step);
    }

    {
        const builders_step = b.step("test-c-builders", "Check generated C builder types write the struct's bytes across encodings");
        test_step.dependOn(builders_step);
        const gen_views = gens.run();
        gen_views.addArgs(&.{ "-b", "c", "--generate-views", "-o" });
        const views = gen_views.addOutputDirectoryArg("c-builders-views");
        gen_views.addFileArg(b.path("test/integration/c_views/views.idl"));
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "c", "--generate-views", "-o" });
        const generated = gen.addOutputDirectoryArg("c-builders");
        gen.addFileArg(b.path("test/integration/c_builders/builders.idl"));
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
        const flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Wgnu-empty-struct", "-Werror" };
        consumer.addCSourceFile(.{ .file = b.path("test/integration/c_builders/test.c"), .flags = flags });
        consumer.addCSourceFile(.{ .file = views.path(b, "views_cdr.c"), .flags = flags });
        consumer.addCSourceFile(.{ .file = generated.path(b, "builders_cdr.c"), .flags = flags });
        consumer.addIncludePath(views);
        consumer.addIncludePath(generated);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(consumer, cdr_library);
        const app = b.addExecutable(.{ .name = "c-builders", .root_module = consumer });
        builders_step.dependOn(&b.addRunArtifact(app).step);
    }

    {
        const views_step = b.step("test-cpp-views", "Check generated C++ view types decode in place across encodings");
        test_step.dependOn(views_step);
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "cpp", "--generate-views", "-o" });
        const generated = gen.addOutputDirectoryArg("cpp-views");
        gen.addFileArg(b.path("test/integration/c_views/views.idl"));
        const gen_named = gens.run();
        gen_named.addArgs(&.{ "-b", "cpp", "--generate-views", "-o" });
        const named = gen_named.addOutputDirectoryArg("cpp-views-named");
        gen_named.addFileArg(b.path("test/integration/cpp_views/named.idl"));
        const gen_wide = gens.run();
        gen_wide.addArgs(&.{ "-b", "cpp", "-o" });
        const wide = gen_wide.addOutputDirectoryArg("cpp-wide-defaults");
        gen_wide.addFileArg(b.path("test/integration/defaults/wide_defaults.idl"));
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
        const flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
        consumer.addCSourceFile(.{ .file = b.path("test/integration/cpp_views/test.cpp"), .flags = flags });
        consumer.addCSourceFile(.{ .file = generated.path(b, "views_cdr.cpp"), .flags = flags });
        consumer.addCSourceFile(.{ .file = named.path(b, "named_cdr.cpp"), .flags = flags });
        consumer.addCSourceFile(.{ .file = wide.path(b, "wide_defaults_cdr.cpp"), .flags = flags });
        consumer.addIncludePath(generated);
        consumer.addIncludePath(named);
        consumer.addIncludePath(wide);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(consumer, cdr_library);
        const app = b.addExecutable(.{ .name = "cpp-views", .root_module = consumer });
        views_step.dependOn(&b.addRunArtifact(app).step);
    }

    {
        const builders_step = b.step("test-cpp-builders", "Check generated C++ builder types write the struct's bytes across encodings");
        test_step.dependOn(builders_step);
        const gen_views = gens.run();
        gen_views.addArgs(&.{ "-b", "cpp", "--generate-views", "-o" });
        const views = gen_views.addOutputDirectoryArg("cpp-builders-views");
        gen_views.addFileArg(b.path("test/integration/c_views/views.idl"));
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "cpp", "--generate-views", "-o" });
        const generated = gen.addOutputDirectoryArg("cpp-builders");
        gen.addFileArg(b.path("test/integration/c_builders/builders.idl"));
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
        const flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
        consumer.addCSourceFile(.{ .file = b.path("test/integration/cpp_builders/test.cpp"), .flags = flags });
        consumer.addCSourceFile(.{ .file = views.path(b, "views_cdr.cpp"), .flags = flags });
        consumer.addCSourceFile(.{ .file = generated.path(b, "builders_cdr.cpp"), .flags = flags });
        consumer.addIncludePath(views);
        consumer.addIncludePath(generated);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(consumer, cdr_library);
        const app = b.addExecutable(.{ .name = "cpp-builders", .root_module = consumer });
        builders_step.dependOn(&b.addRunArtifact(app).step);
    }

    {
        const step = b.step("test-zig-callback-mirrors", "Check a generated Zig @callback takes a mirrored struct param and its handler gets the struct");
        test_step.dependOn(step);
        const idl = b.path("test/integration/zig_callback_mirrors/report.idl");
        const gen_plain = gens.run();
        gen_plain.addArgs(&.{ "-b", "zig", "--zig-generate-toml-config", "-o" });
        const plain_out = gen_plain.addOutputDirectoryArg("zig-callback-mirrors-plain");
        gen_plain.addFileArg(idl);
        const gen_c_api = gens.run();
        gen_c_api.addArgs(&.{ "-b", "zig", "--zig-generate-toml-config", "--zig-generate-c-api", "-o" });
        const c_api_out = gen_c_api.addOutputDirectoryArg("zig-callback-mirrors-c-api");
        gen_c_api.addFileArg(idl);
        const imports: []const std.Build.Module.Import = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } };
        const plain = b.createModule(.{ .root_source_file = plain_out.path(b, "report.zig"), .target = target, .imports = imports });
        const c_api = b.createModule(.{ .root_source_file = c_api_out.path(b, "report.zig"), .target = target, .link_libc = true, .imports = imports });
        const tests = b.addTest(.{ .name = "zig-callback-mirrors", .root_module = b.createModule(.{ .root_source_file = b.path("test/integration/zig_callback_mirrors/test.zig"), .target = target, .link_libc = true, .imports = &.{ .{ .name = "plain", .module = plain }, .{ .name = "c_api", .module = c_api }, .{ .name = "zidl_cdr", .module = runtimes.codec } } }) });
        step.dependOn(&b.addRunArtifact(tests).step);
    }

    {
        const step = b.step("test-zig-reserved-names", "Compile and call Zig interfaces whose parameters Zig reserves the names of");
        test_step.dependOn(step);
        for ([_]bool{ false, true }) |c_api| {
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--no-typeobject-support" });
            if (c_api) gen.addArg("--zig-generate-c-api");
            gen.addArg("-o");
            const out = gen.addOutputDirectoryArg(if (c_api) "zig-reserved-names-c-api" else "zig-reserved-names");
            gen.addFileArg(b.path("test/integration/zig_reserved_names/names.idl"));
            const fixture = b.createModule(.{ .root_source_file = out.path(b, "names.zig"), .target = target, .link_libc = c_api, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } } });
            const tests = b.addTest(.{ .name = if (c_api) "zig-reserved-names-c-api" else "zig-reserved-names", .root_module = b.createModule(.{ .root_source_file = b.path("test/integration/zig_reserved_names/test.zig"), .target = target, .link_libc = c_api, .imports = &.{.{ .name = "names", .module = fixture }} }) });
            step.dependOn(&b.addRunArtifact(tests).step);
        }
    }

    {
        const step = b.step("test-zig-generation", "Compile and exercise split Zig types and codecs");
        test_step.dependOn(step);
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "zig", "--split-files", "-o" });
        const out = gen.addOutputDirectoryArg("zig-generation");
        gen.addFileArg(b.path("test/integration/zig_generation/schema.idl"));
        const fixture = b.createModule(.{ .root_source_file = out.path(b, "schema.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } } });
        const tests = b.addTest(.{ .name = "zig-generation", .root_module = b.createModule(.{ .root_source_file = b.path("test/integration/zig_generation/test.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "schema", .module = fixture } } }) });
        step.dependOn(&b.addRunArtifact(tests).step);
    }

    {
        const step = b.step("test-zig-wide-strings", "Check generated Zig structs own, clone and free wide strings");
        test_step.dependOn(step);
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "zig", "--generate-views", "-o" });
        const out = gen.addOutputDirectoryArg("zig-wide-strings");
        gen.addFileArg(b.path("test/integration/zig_wide_strings/wide.idl"));
        const fixture = b.createModule(.{ .root_source_file = out.path(b, "wide.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } } });
        const tests = b.addTest(.{ .name = "zig-wide-strings", .root_module = b.createModule(.{ .root_source_file = b.path("test/integration/zig_wide_strings/test.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "fixture", .module = fixture } } }) });
        step.dependOn(&b.addRunArtifact(tests).step);
    }

    {
        const step = b.step("test-zig-views", "Check generated Zig view types decode in place");
        test_step.dependOn(step);
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "zig", "--generate-views", "-o" });
        const out = gen.addOutputDirectoryArg("zig-views");
        gen.addFileArg(b.path("test/integration/c_views/views.idl"));
        const fixture = b.createModule(.{ .root_source_file = out.path(b, "views.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } } });
        const tests = b.addTest(.{ .name = "zig-views", .root_module = b.createModule(.{ .root_source_file = b.path("test/integration/zig_views/test.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "fixture", .module = fixture } } }) });
        step.dependOn(&b.addRunArtifact(tests).step);
    }

    {
        const step = b.step("test-zig-builders", "Check generated Zig builder types write the struct's bytes");
        test_step.dependOn(step);
        const gen_views = gens.run();
        gen_views.addArgs(&.{ "-b", "zig", "--generate-views", "-o" });
        const views_out = gen_views.addOutputDirectoryArg("zig-builders-views");
        gen_views.addFileArg(b.path("test/integration/c_views/views.idl"));
        const views = b.createModule(.{ .root_source_file = views_out.path(b, "views.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } } });
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "zig", "--generate-views", "-o" });
        const out = gen.addOutputDirectoryArg("zig-builders");
        gen.addFileArg(b.path("test/integration/c_builders/builders.idl"));
        const builders = b.createModule(.{ .root_source_file = out.path(b, "builders.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } } });
        const tests = b.addTest(.{ .name = "zig-builders", .root_module = b.createModule(.{ .root_source_file = b.path("test/integration/zig_builders/test.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "views", .module = views }, .{ .name = "builders", .module = builders } } }) });
        step.dependOn(&b.addRunArtifact(tests).step);
    }

    {
        const step = b.step("test-skip-admission", "Check structural traversal and projection are distinct from admission");
        test_step.dependOn(step);
        const dir = "test/integration/skip_admission/";
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "zig", "-o" });
        const out = gen.addOutputDirectoryArg("skip-admission-zig");
        gen.addFileArg(b.path(dir ++ "shapes.idl"));
        const fixture = b.createModule(.{ .root_source_file = out.path(b, "shapes.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } } });
        const tests = b.addTest(.{ .name = "skip-admission", .root_module = b.createModule(.{ .root_source_file = b.path(dir ++ "test.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "fixture", .module = fixture } } }) });
        step.dependOn(&b.addRunArtifact(tests).step);
        for ([_][]const u8{ "c", "cpp" }) |lang| {
            const cpp = std.mem.eql(u8, lang, "cpp");
            const g = gens.run();
            g.addArgs(&.{ "-b", lang, "-o" });
            const generated = g.addOutputDirectoryArg(b.fmt("skip-admission-{s}", .{lang}));
            g.addFileArg(b.path(dir ++ "shapes.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = cpp });
            const flags: []const []const u8 = if (cpp) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" } else &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            m.addCSourceFile(.{ .file = b.path(if (cpp) dir ++ "test.cpp" else dir ++ "test.c"), .flags = flags });
            m.addCSourceFile(.{ .file = generated.path(b, if (cpp) "shapes_cdr.cpp" else "shapes_cdr.c"), .flags = flags });
            m.addIncludePath(generated);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(m, cdr_library);
            const app = b.addExecutable(.{ .name = b.fmt("skip-admission-{s}", .{lang}), .root_module = m });
            step.dependOn(&b.addRunArtifact(app).step);
        }
        const javac = b.findProgram(.{ .names = &.{"javac"} });
        const java = b.findProgram(.{ .names = &.{"java"} });
        if (javac != null and java != null) {
            const g = gens.run();
            g.addArgs(&.{ "-b", "java", "-o" });
            const generated = g.addOutputDirectoryArg("skip-admission-java");
            g.addFileArg(b.path(dir ++ "shapes.idl"));
            const compile = javaCommand(b, &.{ javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile.addOutputDirectoryArg("classes");
            compile.addFileArg(generated.path(b, "Shapes.java"));
            compile.addFileArg(b.path(dir ++ "AdmissionTest.java"));
            const run = javaCommand(b, &.{ java.?, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addArg("AdmissionTest");
            step.dependOn(&run.step);
        }
    }

    {
        const step = b.step("test-checked-sample-processing", "Check native admission callbacks and allocation failure publication");
        test_step.dependOn(step);
        for (0..3) |mode| {
            const cpp = mode != 0;
            const gen = gens.run();
            gen.addArgs(&.{ "-b", if (cpp) "cpp" else "c" });
            if (mode == 2) gen.addArg("--cpp-pmr-containers");
            gen.addArg("-o");
            const dir = gen.addOutputDirectoryArg(b.fmt("checked-sample-processing-{d}", .{mode}));
            gen.addFileArg(b.path("test/integration/checked_sample_processing/shapes.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = cpp });
            const flags: []const []const u8 = if (cpp) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" } else &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            m.addCSourceFile(.{ .file = b.path(if (cpp) "test/integration/checked_sample_processing/test.cpp" else "test/integration/checked_sample_processing/test.c"), .flags = flags });
            m.addCSourceFile(.{ .file = dir.path(b, if (cpp) "shapes_cdr.cpp" else "shapes_cdr.c"), .flags = flags });
            m.addIncludePath(dir);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(m, if (cpp) allocation_cdr_library else cdr_library);
            const app = b.addExecutable(.{ .name = b.fmt("checked-sample-processing-{d}", .{mode}), .root_module = m });
            step.dependOn(&b.addRunArtifact(app).step);
        }
    }

    // STL storage failures must stay inside generated C++ codec entry points.
    {
        const allocation_step = b.step("test-cpp-codec-allocation", "Inject C++ codec allocation failures");
        test_step.dependOn(allocation_step);
        for ([_]bool{ false, true }) |pmr| {
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "cpp", "-o" });
            const dir = gen.addOutputDirectoryArg(if (pmr) "allocation-pmr" else "allocation-stl");
            if (pmr) gen.addArg("--cpp-pmr-containers");
            gen.addFileArg(b.path("test/integration/cpp_allocation/fixture.idl"));
            const allocation_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
                .link_libcpp = true,
            });
            const flags: []const []const u8 = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
            allocation_mod.addCSourceFile(.{ .file = b.path("test/integration/cpp_allocation/test.cpp"), .flags = flags });
            allocation_mod.addCSourceFile(.{ .file = dir.path(b, "fixture_cdr.cpp"), .flags = flags });
            allocation_mod.addIncludePath(dir);
            allocation_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(allocation_mod, allocation_cdr_library);
            const allocation_exe = b.addExecutable(.{ .name = if (pmr) "cpp-codec-allocation-pmr" else "cpp-codec-allocation-stl", .root_module = allocation_mod });
            allocation_step.dependOn(&b.addRunArtifact(allocation_exe).step);
            const no_exceptions_mod = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
                .link_libcpp = true,
            });
            const no_exceptions_flags: []const []const u8 = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti" };
            no_exceptions_mod.addCSourceFile(.{ .file = b.path("test/integration/cpp_allocation/no_exceptions.cpp"), .flags = no_exceptions_flags });
            no_exceptions_mod.addCSourceFile(.{ .file = dir.path(b, "fixture_cdr.cpp"), .flags = no_exceptions_flags });
            no_exceptions_mod.addIncludePath(dir);
            no_exceptions_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(no_exceptions_mod, cdr_library);
            const no_exceptions_exe = b.addExecutable(.{ .name = if (pmr) "cpp-codec-no-exceptions-pmr" else "cpp-codec-no-exceptions-stl", .root_module = no_exceptions_mod });
            allocation_step.dependOn(&b.addRunArtifact(no_exceptions_exe).step);
        }
    }

    // Subprocess plugin protocol and runner end-to-end checks.
    {
        const plugin_step = b.step("test-plugins", "Check subprocess plugin protocol and CLI flags");
        test_step.dependOn(plugin_step);
        const demo_plugin = b.addExecutable(.{
            .name = "zidl-gen-demo",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/plugins/zidl_gen_demo.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
            }),
        });
        const plugin_runner = b.addExecutable(.{
            .name = "zidl-plugin-test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/plugins/test.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
            }),
        });
        const run_plugin_tests = b.addRunArtifact(plugin_runner);
        run_plugin_tests.addFileArg(exe.getEmittedBin());
        run_plugin_tests.addFileArg(demo_plugin.getEmittedBin());
        run_plugin_tests.addFileArg(b.path("test/integration/plugins/sample.idl"));
        plugin_step.dependOn(&run_plugin_tests.step);

        // Also exercise the plugin CLI path directly through `gens.run()` so
        // `-Dkcov-generators` records coverage for `main.zig` and `runner.zig`.
        const gen_plugin_cov = gens.run();
        gen_plugin_cov.addArgs(&.{ "-b", "zig", "-o" });
        _ = gen_plugin_cov.addOutputDirectoryArg("plugin-cov-out");
        gen_plugin_cov.addArgs(&.{ "--plugin", "demo", "--plugin-opt", "demo:tag=cov", "--plugin-path" });
        gen_plugin_cov.addPrefixedFileArg("demo=", demo_plugin.getEmittedBin());
        gen_plugin_cov.addFileArg(b.path("test/integration/plugins/sample.idl"));
        plugin_step.dependOn(&gen_plugin_cov.step);
    }

    // Inherited wire frames and recursive key-value projection.
    {
        const projection_step = b.step("test-key-projection", "Check inherited frames and recursive key-only values");
        test_step.dependOn(projection_step);
        const dir = "test/integration/key_projection/";
        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("key-projection-zig");
        gen_zig.addFileArg(b.path(dir ++ "shapes.idl"));
        const fixture = b.createModule(.{
            .root_source_file = zig_dir.path(b, "shapes.zig"),
            .target = target,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const tests = b.addTest(.{ .name = "zidl-key-projection", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "test.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings }, .{ .name = "fixture", .module = fixture } },
        }) });
        projection_step.dependOn(&b.addRunArtifact(tests).step);
        for ([_][]const u8{ "c", "cpp" }) |lang| {
            const cpp = std.mem.eql(u8, lang, "cpp");
            const gen = gens.run();
            gen.addArgs(&.{ "-b", lang, "-o" });
            const generated = gen.addOutputDirectoryArg(b.fmt("key-projection-{s}", .{lang}));
            gen.addFileArg(b.path(dir ++ "shapes.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = cpp });
            const flags: []const []const u8 = if (cpp) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" } else &.{ "-std=c99", "-Wall", "-Werror" };
            m.addCSourceFile(.{ .file = b.path(if (cpp) dir ++ "test.cpp" else dir ++ "test.c"), .flags = flags });
            m.addCSourceFile(.{ .file = generated.path(b, if (cpp) "shapes_cdr.cpp" else "shapes_cdr.c"), .flags = flags });
            linkCdr(m, cdr_library);
            m.addIncludePath(generated);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            const app = b.addExecutable(.{ .name = b.fmt("zidl-key-projection-{s}", .{lang}), .root_module = m });
            const run = b.addRunArtifact(app);
            run.addFileArg(b.path(dir ++ "vectors.txt"));
            projection_step.dependOn(&run.step);
        }
        const maybe_javac = b.findProgram(.{ .names = &.{"javac"} });
        const maybe_java = b.findProgram(.{ .names = &.{"java"} });
        if (maybe_javac != null and maybe_java != null) {
            for ([_]bool{ false, true }) |split| {
                const gen = gens.run();
                gen.addArgs(&.{ "-b", "java" });
                if (split) gen.addArgs(&.{ "--split-files", "--java-package", "keyprojection" });
                gen.addArg("-o");
                const generated = gen.addOutputDirectoryArg(if (split) "key-projection-java-split" else "key-projection-java");
                gen.addFileArg(b.path(dir ++ "shapes.idl"));
                const compile_java = javaCommand(b, &.{ maybe_javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
                const classes = compile_java.addOutputDirectoryArg(if (split) "key-projection-java-split-classes" else "key-projection-java-classes");
                if (split) {
                    for ([_][]const u8{ "ShapesCdrUtils", "FBase", "FMid", "FDerived", "ABase", "ADerived", "MBase", "MDerived", "Bridge", "RootBridge", "PlainBase", "InheritedBridge", "RootInherited", "MutBridge", "RootMut", "AppBridge", "RootArray", "RootSeq" }) |name| {
                        compile_java.addFileArg(generated.path(b, b.fmt("{s}.java", .{name})));
                    }
                } else compile_java.addFileArg(generated.path(b, "Shapes.java"));
                compile_java.addFileArg(b.path(dir ++ "ProjectionTest.java"));
                const run = javaCommand(b, &.{ maybe_java.?, "-cp" }, java_cdr);
                run.addDirectoryArg(classes);
                run.addArg("ProjectionTest");
                run.addFileArg(b.path(dir ++ "vectors.txt"));
                run.addArg(if (split) "keyprojection." else "Shapes$Projection$");
                projection_step.dependOn(&run.step);
            }
        }
        if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| {
            const gen_py = gens.run();
            gen_py.addArgs(&.{ "-b", "python", "-o" });
            const py_dir = gen_py.addOutputDirectoryArg("key-projection-python");
            gen_py.addFileArg(b.path(dir ++ "shapes.idl"));
            const run_py = b.addSystemCommand(&.{ python, "-B" });
            run_py.addFileArg(b.path(dir ++ "test_projection.py"));
            run_py.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run_py.addDirectoryArg(py_dir);
            run_py.addFileArg(b.path(dir ++ "vectors.txt"));
            for ([_][]const u8{
                "packages/zidl-cdr-python/src/zidl_cdr/__init__.py",
                "packages/zidl-cdr-python/src/zidl_cdr/constants.py",
                "packages/zidl-cdr-python/src/zidl_cdr/errors.py",
                "packages/zidl-cdr-python/src/zidl_cdr/fixed.py",
                "packages/zidl-cdr-python/src/zidl_cdr/float128.py",
                "packages/zidl-cdr-python/src/zidl_cdr/key_hash.py",
                "packages/zidl-cdr-python/src/zidl_cdr/reader.py",
                "packages/zidl-cdr-python/src/zidl_cdr/writer.py",
            }) |path| run_py.addFileInput(b.path(path));
            projection_step.dependOn(&run_py.step);
        }
    }

    // Exceptions generated as their final structs in Java and Python, against
    // their inline twins (test-rust-external and test-zig-external check the
    // others).
    {
        const dir = "test/integration/external/";
        const exception_step = b.step("test-exceptions-java-python", "Check Java and Python exceptions encode as their final structs");
        test_step.dependOn(exception_step);
        const maybe_javac = b.findProgram(.{ .names = &.{"javac"} });
        const maybe_java = b.findProgram(.{ .names = &.{"java"} });
        if (maybe_javac != null and maybe_java != null) {
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "java", "-o" });
            const generated = gen.addOutputDirectoryArg("exceptions-java");
            gen.addFileArg(b.path(dir ++ "fixture.idl"));
            const compile_java = javaCommand(b, &.{ maybe_javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile_java.addOutputDirectoryArg("exceptions-java-classes");
            compile_java.addFileArg(generated.path(b, "Fixture.java"));
            compile_java.addFileArg(b.path(dir ++ "ExceptionTest.java"));
            const run = javaCommand(b, &.{ maybe_java.?, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addArg("ExceptionTest");
            run.expectExitCode(0);
            exception_step.dependOn(&run.step);

            // Split files: the fixture's top-level type `List` must not
            // clash with java.util.List.
            const gen_split = gens.run();
            gen_split.addArgs(&.{ "-b", "java", "--split-files", "--java-package", "fixture", "-o" });
            const split_dir = gen_split.addOutputDirectoryArg("exceptions-java-split");
            gen_split.addFileArg(b.path(dir ++ "fixture.idl"));
            const compile_split = javaCommand(b, &.{ maybe_javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            _ = compile_split.addOutputDirectoryArg("exceptions-java-split-classes");
            for ([_][]const u8{ "FixtureCdrUtils", "List", "Leaf", "Fault" }) |name| compile_split.addFileArg(split_dir.path(b, b.fmt("{s}.java", .{name})));
            exception_step.dependOn(&compile_split.step);
        }
        if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| {
            const gen_py = gens.run();
            gen_py.addArgs(&.{ "-b", "python", "-o" });
            const py_dir = gen_py.addOutputDirectoryArg("exceptions-python");
            gen_py.addFileArg(b.path(dir ++ "fixture.idl"));
            const run_py = b.addSystemCommand(&.{ python, "-B" });
            run_py.addFileArg(b.path(dir ++ "test.py"));
            run_py.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run_py.addDirectoryArg(py_dir);
            for ([_][]const u8{
                "packages/zidl-cdr-python/src/zidl_cdr/__init__.py",
                "packages/zidl-cdr-python/src/zidl_cdr/constants.py",
                "packages/zidl-cdr-python/src/zidl_cdr/errors.py",
                "packages/zidl-cdr-python/src/zidl_cdr/fixed.py",
                "packages/zidl-cdr-python/src/zidl_cdr/float128.py",
                "packages/zidl-cdr-python/src/zidl_cdr/key_hash.py",
                "packages/zidl-cdr-python/src/zidl_cdr/reader.py",
                "packages/zidl-cdr-python/src/zidl_cdr/writer.py",
            }) |path| run_py.addFileInput(b.path(path));
            run_py.expectExitCode(0);
            exception_step.dependOn(&run_py.step);
        }
    }

    // Mutable struct and union framing: PL_CDR and PL_CDR2.
    {
        const mutable_step = b.step("test-mutable-wire", "Check mutable struct and union framing in both encoding versions");
        test_step.dependOn(mutable_step);
        const dir = "test/integration/mutable_wire/";
        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("mutable-wire-zig");
        gen_zig.addFileArg(b.path(dir ++ "shapes.idl"));
        const fixture = b.createModule(.{
            .root_source_file = zig_dir.path(b, "shapes.zig"),
            .target = target,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const tests = b.addTest(.{ .name = "zidl-mutable-wire", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "test.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings }, .{ .name = "fixture", .module = fixture } },
        }) });
        mutable_step.dependOn(&b.addRunArtifact(tests).step);
        for ([_][]const u8{ "c", "cpp" }) |lang| {
            const cpp = std.mem.eql(u8, lang, "cpp");
            const gen = gens.run();
            gen.addArgs(&.{ "-b", lang, "-o" });
            const generated = gen.addOutputDirectoryArg(b.fmt("mutable-wire-{s}", .{lang}));
            gen.addFileArg(b.path(dir ++ "shapes.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = cpp });
            const flags: []const []const u8 = if (cpp) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" } else &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            m.addCSourceFile(.{ .file = b.path(if (cpp) dir ++ "test.cpp" else dir ++ "test.c"), .flags = flags });
            m.addCSourceFile(.{ .file = generated.path(b, if (cpp) "shapes_cdr.cpp" else "shapes_cdr.c"), .flags = flags });
            linkCdr(m, cdr_library);
            m.addIncludePath(generated);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            const run = b.addRunArtifact(b.addExecutable(.{ .name = b.fmt("zidl-mutable-wire-{s}", .{lang}), .root_module = m }));
            run.addFileArg(b.path(dir ++ "vectors.txt"));
            run.addFileArg(b.path(dir ++ "reference.txt"));
            run.addFileInput(b.path(dir ++ "test.c"));
            mutable_step.dependOn(&run.step);
        }
        if (b.findProgram(.{ .names = &.{"rustc"} })) |rustc| {
            const exe_suffix = if (b.graph.host.result.os.tag == .windows) ".exe" else "";
            const runtime = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=zidl_cdr", "--cfg", "feature=\"std\"" });
            runtime.addFileArg(b.path("packages/zidl-cdr-rust/src/lib.rs"));
            for ([_][]const u8{ "error", "constants", "md5", "fixed", "writer", "reader", "key_hash" }) |name| {
                runtime.addFileInput(b.path(b.fmt("packages/zidl-cdr-rust/src/{s}.rs", .{name})));
            }
            runtime.addArg("-o");
            const runtime_rlib = runtime.addOutputFileArg("libzidl_cdr.rlib");
            const gen_rs = gens.run();
            gen_rs.addArgs(&.{ "-b", "rust", "-o" });
            const rs_dir = gen_rs.addOutputDirectoryArg("mutable-wire-rust");
            gen_rs.addFileArg(b.path(dir ++ "shapes.idl"));
            const lib = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=shapes" });
            lib.addPrefixedFileArg("--extern=zidl_cdr=", runtime_rlib);
            lib.addFileArg(rs_dir.path(b, "shapes.rs"));
            lib.addArg("-o");
            const shapes_rlib = lib.addOutputFileArg("libshapes.rlib");
            const test_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            test_bin.addPrefixedFileArg("--extern=zidl_cdr=", runtime_rlib);
            test_bin.addPrefixedFileArg("--extern=shapes=", shapes_rlib);
            test_bin.addPrefixedDirectoryArg("-Ldependency=", runtime_rlib.dirname());
            test_bin.addFileInput(b.path(dir ++ "vectors.txt"));
            test_bin.addFileInput(b.path(dir ++ "reference.txt"));
            test_bin.addFileArg(b.path(dir ++ "test_rust.rs"));
            test_bin.addArg("-o");
            const run_rs = std.Build.Step.Run.create(b, "run mutable wire Rust vectors");
            run_rs.addFileArg(test_bin.addOutputFileArg(b.fmt("test_mutable_wire_rust{s}", .{exe_suffix})));
            mutable_step.dependOn(&run_rs.step);
        }
        if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| {
            const gen_py = gens.run();
            gen_py.addArgs(&.{ "-b", "python", "-o" });
            const py_dir = gen_py.addOutputDirectoryArg("mutable-wire-python");
            gen_py.addFileArg(b.path(dir ++ "shapes.idl"));
            const run_py = b.addSystemCommand(&.{ python, "-B" });
            run_py.addFileArg(b.path(dir ++ "test_python.py"));
            run_py.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run_py.addDirectoryArg(py_dir);
            run_py.addFileArg(b.path(dir ++ "vectors.txt"));
            run_py.addFileArg(b.path(dir ++ "reference.txt"));
            for ([_][]const u8{ "__init__", "constants", "errors", "fixed", "float128", "key_hash", "reader", "writer" }) |name| {
                run_py.addFileInput(b.path(b.fmt("packages/zidl-cdr-python/src/zidl_cdr/{s}.py", .{name})));
            }
            mutable_step.dependOn(&run_py.step);
        }
        const maybe_javac = b.findProgram(.{ .names = &.{"javac"} });
        const maybe_java = b.findProgram(.{ .names = &.{"java"} });
        if (maybe_javac != null and maybe_java != null) {
            for ([_]bool{ false, true }) |split| {
                const gen = gens.run();
                gen.addArgs(&.{ "-b", "java" });
                if (split) gen.addArgs(&.{ "--split-files", "--java-package", "mutablewire" });
                gen.addArg("-o");
                const generated = gen.addOutputDirectoryArg(if (split) "mutable-wire-java-split" else "mutable-wire-java");
                gen.addFileArg(b.path(dir ++ "shapes.idl"));
                const compile_java = javaCommand(b, &.{ maybe_javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
                const classes = compile_java.addOutputDirectoryArg(if (split) "mutable-wire-java-split-classes" else "mutable-wire-java-classes");
                if (split) {
                    for ([_][]const u8{ "ShapesCdrUtils", "Pair", "Leaf", "Sample", "Holder", "Choice", "Wrapper" }) |name| {
                        compile_java.addFileArg(generated.path(b, b.fmt("{s}.java", .{name})));
                    }
                } else compile_java.addFileArg(generated.path(b, "Shapes.java"));
                compile_java.addFileArg(b.path(dir ++ "MutableTest.java"));
                const run = javaCommand(b, &.{ maybe_java.?, "-cp" }, java_cdr);
                run.addDirectoryArg(classes);
                run.addArg("MutableTest");
                run.addFileArg(b.path(dir ++ "vectors.txt"));
                run.addFileArg(b.path(dir ++ "reference.txt"));
                run.addArg(if (split) "mutablewire." else "Shapes$MutableWire$");
                mutable_step.dependOn(&run.step);
            }
        }
    }

    // Type evolution: readers of assignable types decode writers' values.
    {
        const evolution_step = b.step("test-type-evolution", "Check readers decode assignable writers' values with missing members' defaults");
        test_step.dependOn(evolution_step);
        const dir = "test/integration/type_evolution/";
        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "--generate-views", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("type-evolution-zig");
        gen_zig.addFileArg(b.path(dir ++ "evolution.idl"));
        const fixture = b.createModule(.{
            .root_source_file = zig_dir.path(b, "evolution.zig"),
            .target = target,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const tests = b.addTest(.{ .name = "zidl-type-evolution", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "test.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "fixture", .module = fixture } },
        }) });
        evolution_step.dependOn(&b.addRunArtifact(tests).step);
        for ([_][]const u8{ "c", "cpp" }) |lang| {
            const cpp = std.mem.eql(u8, lang, "cpp");
            const gen = gens.run();
            gen.addArgs(&.{ "-b", lang, "--generate-views", "-o" });
            const generated = gen.addOutputDirectoryArg(b.fmt("type-evolution-{s}", .{lang}));
            gen.addFileArg(b.path(dir ++ "evolution.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = cpp });
            const flags: []const []const u8 = if (cpp) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" } else &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            m.addCSourceFile(.{ .file = b.path(if (cpp) dir ++ "test.cpp" else dir ++ "test.c"), .flags = flags });
            m.addCSourceFile(.{ .file = generated.path(b, if (cpp) "evolution_cdr.cpp" else "evolution_cdr.c"), .flags = flags });
            linkCdr(m, cdr_library);
            m.addIncludePath(generated);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            const run = b.addRunArtifact(b.addExecutable(.{ .name = b.fmt("zidl-type-evolution-{s}", .{lang}), .root_module = m }));
            run.addFileArg(b.path(dir ++ "vectors.txt"));
            run.addFileInput(b.path(dir ++ "test.c"));
            evolution_step.dependOn(&run.step);
        }
        if (b.findProgram(.{ .names = &.{"rustc"} })) |rustc| {
            const exe_suffix = if (b.graph.host.result.os.tag == .windows) ".exe" else "";
            const runtime = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=zidl_cdr", "--cfg", "feature=\"std\"" });
            runtime.addFileArg(b.path("packages/zidl-cdr-rust/src/lib.rs"));
            for ([_][]const u8{ "error", "constants", "md5", "fixed", "writer", "reader", "key_hash" }) |name| {
                runtime.addFileInput(b.path(b.fmt("packages/zidl-cdr-rust/src/{s}.rs", .{name})));
            }
            runtime.addArg("-o");
            const runtime_rlib = runtime.addOutputFileArg("libzidl_cdr.rlib");
            const gen_rs = gens.run();
            gen_rs.addArgs(&.{ "-b", "rust", "-o" });
            const rs_dir = gen_rs.addOutputDirectoryArg("type-evolution-rust");
            gen_rs.addFileArg(b.path(dir ++ "evolution.idl"));
            const lib = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=evolution" });
            lib.addPrefixedFileArg("--extern=zidl_cdr=", runtime_rlib);
            lib.addFileArg(rs_dir.path(b, "evolution.rs"));
            lib.addArg("-o");
            const evolution_rlib = lib.addOutputFileArg("libevolution.rlib");
            const test_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            test_bin.addPrefixedFileArg("--extern=zidl_cdr=", runtime_rlib);
            test_bin.addPrefixedFileArg("--extern=evolution=", evolution_rlib);
            test_bin.addPrefixedDirectoryArg("-Ldependency=", runtime_rlib.dirname());
            test_bin.addFileArg(b.path(dir ++ "test_rust.rs"));
            test_bin.addArg("-o");
            const run_rs = std.Build.Step.Run.create(b, "run type evolution Rust vectors");
            run_rs.addFileArg(test_bin.addOutputFileArg(b.fmt("test_type_evolution_rust{s}", .{exe_suffix})));
            run_rs.addFileArg(b.path(dir ++ "vectors.txt"));
            evolution_step.dependOn(&run_rs.step);
        }
        if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| {
            const gen_py = gens.run();
            gen_py.addArgs(&.{ "-b", "python", "-o" });
            const py_dir = gen_py.addOutputDirectoryArg("type-evolution-python");
            gen_py.addFileArg(b.path(dir ++ "evolution.idl"));
            const run_py = b.addSystemCommand(&.{ python, "-B" });
            run_py.addFileArg(b.path(dir ++ "test_python.py"));
            run_py.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run_py.addDirectoryArg(py_dir);
            run_py.addFileArg(b.path(dir ++ "vectors.txt"));
            for ([_][]const u8{ "__init__", "constants", "errors", "fixed", "float128", "key_hash", "reader", "writer" }) |name| {
                run_py.addFileInput(b.path(b.fmt("packages/zidl-cdr-python/src/zidl_cdr/{s}.py", .{name})));
            }
            evolution_step.dependOn(&run_py.step);
        }
        const maybe_javac = b.findProgram(.{ .names = &.{"javac"} });
        const maybe_java = b.findProgram(.{ .names = &.{"java"} });
        if (maybe_javac != null and maybe_java != null) {
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "java", "-o" });
            const generated = gen.addOutputDirectoryArg("type-evolution-java");
            gen.addFileArg(b.path(dir ++ "evolution.idl"));
            const compile_java = javaCommand(b, &.{ maybe_javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile_java.addOutputDirectoryArg("type-evolution-java-classes");
            compile_java.addFileArg(generated.path(b, "Evolution.java"));
            compile_java.addFileArg(b.path(dir ++ "EvolutionTest.java"));
            const run = javaCommand(b, &.{ maybe_java.?, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addArg("EvolutionTest");
            run.addFileArg(b.path(dir ++ "vectors.txt"));
            run.addArg("Evolution$TypeEvolution$");
            evolution_step.dependOn(&run.step);
        }
    }

    // Optional member framing and scoped alignment.
    {
        const projection_step = b.step("test-optional-wire", "Check optional member framing and scoped alignment");
        test_step.dependOn(projection_step);
        const dir = "test/integration/optional_wire/";
        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("optional-wire-zig");
        gen_zig.addFileArg(b.path(dir ++ "shapes.idl"));
        const fixture = b.createModule(.{
            .root_source_file = zig_dir.path(b, "shapes.zig"),
            .target = target,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const tests = b.addTest(.{ .name = "zidl-optional-wire", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "test.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings }, .{ .name = "fixture", .module = fixture } },
        }) });
        projection_step.dependOn(&b.addRunArtifact(tests).step);
        for ([_][]const u8{ "c", "cpp" }) |lang| {
            const cpp = std.mem.eql(u8, lang, "cpp");
            const gen = gens.run();
            gen.addArgs(&.{ "-b", lang, "-o" });
            const generated = gen.addOutputDirectoryArg(b.fmt("optional-wire-{s}", .{lang}));
            gen.addFileArg(b.path(dir ++ "shapes.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = cpp });
            const flags: []const []const u8 = if (cpp) &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" } else &.{ "-std=c99", "-Wall", "-Werror" };
            m.addCSourceFile(.{ .file = b.path(if (cpp) dir ++ "test.cpp" else dir ++ "test.c"), .flags = flags });
            m.addCSourceFile(.{ .file = generated.path(b, if (cpp) "shapes_cdr.cpp" else "shapes_cdr.c"), .flags = flags });
            linkCdr(m, cdr_library);
            m.addIncludePath(generated);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            const app = b.addExecutable(.{ .name = b.fmt("zidl-optional-wire-{s}", .{lang}), .root_module = m });
            const run = b.addRunArtifact(app);
            run.addFileArg(b.path(dir ++ "vectors.txt"));
            projection_step.dependOn(&run.step);
        }
        const maybe_javac = b.findProgram(.{ .names = &.{"javac"} });
        const maybe_java = b.findProgram(.{ .names = &.{"java"} });
        if (maybe_javac != null and maybe_java != null) {
            for ([_]bool{ false, true }) |split| {
                const gen = gens.run();
                gen.addArgs(&.{ "-b", "java" });
                if (split) gen.addArgs(&.{ "--split-files", "--java-package", "optionalwire" });
                gen.addArg("-o");
                const generated = gen.addOutputDirectoryArg(if (split) "optional-wire-java-split" else "optional-wire-java");
                gen.addFileArg(b.path(dir ++ "shapes.idl"));
                const compile_java = javaCommand(b, &.{ maybe_javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
                const classes = compile_java.addOutputDirectoryArg(if (split) "optional-wire-java-split-classes" else "optional-wire-java-classes");
                if (split) {
                    for ([_][]const u8{ "ShapesCdrUtils", "Pair", "Values", "Inner", "Base", "Derived" }) |name| {
                        compile_java.addFileArg(generated.path(b, b.fmt("{s}.java", .{name})));
                    }
                } else compile_java.addFileArg(generated.path(b, "Shapes.java"));
                compile_java.addFileArg(b.path(dir ++ "OptionalTest.java"));
                const run = javaCommand(b, &.{ maybe_java.?, "-cp" }, java_cdr);
                run.addDirectoryArg(classes);
                run.addArg("OptionalTest");
                run.addFileArg(b.path(dir ++ "vectors.txt"));
                run.addArg(if (split) "optionalwire." else "Shapes$OptionalWire$");
                projection_step.dependOn(&run.step);
            }
        }
    }

    {
        const array_step = b.step("test-cpp-optional-arrays", "Compile and exercise C++ optional arrays");
        test_step.dependOn(array_step);
        for ([_]bool{ false, true }) |pmr| {
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "cpp" });
            if (pmr) gen.addArg("--cpp-pmr-containers");
            gen.addArg("-o");
            const generated = gen.addOutputDirectoryArg(if (pmr) "optional-arrays-pmr" else "optional-arrays-stl");
            gen.addFileArg(b.path("test/integration/cpp_optional_arrays/shapes.idl"));
            const consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
            const flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
            consumer.addCSourceFile(.{ .file = b.path("test/integration/cpp_optional_arrays/test.cpp"), .flags = flags });
            consumer.addCSourceFile(.{ .file = generated.path(b, "shapes_cdr.cpp"), .flags = flags });
            consumer.addIncludePath(generated);
            consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(consumer, cdr_library);
            const app = b.addExecutable(.{ .name = if (pmr) "optional-arrays-pmr" else "optional-arrays-stl", .root_module = consumer });
            array_step.dependOn(&b.addRunArtifact(app).step);
        }
    }

    {
        const wchar_step = b.step("test-cpp-wchar", "Compile and exercise C++ wchar structs and unions");
        test_step.dependOn(wchar_step);
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "cpp", "-o" });
        const generated = gen.addOutputDirectoryArg("cpp-wchar");
        gen.addFileArg(b.path("test/integration/cpp_wchar/wchar.idl"));
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
        const flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
        consumer.addCSourceFile(.{ .file = b.path("test/integration/cpp_wchar/test.cpp"), .flags = flags });
        consumer.addCSourceFile(.{ .file = generated.path(b, "wchar_cdr.cpp"), .flags = flags });
        consumer.addIncludePath(generated);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(consumer, cdr_library);
        const app = b.addExecutable(.{ .name = "cpp-wchar", .root_module = consumer });
        wchar_step.dependOn(&b.addRunArtifact(app).step);
    }

    {
        const admission_step = b.step("test-native-union-admission", "Check native mutable union member admission and ownership");
        test_step.dependOn(admission_step);
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "c", "-o" });
        const generated = gen.addOutputDirectoryArg("union-admission-c");
        gen.addFileArg(b.path("test/integration/native_union_admission/shapes.idl"));
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
        const flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
        consumer.addCSourceFile(.{ .file = b.path("test/integration/native_union_admission/test.c"), .flags = flags });
        consumer.addCSourceFile(.{ .file = generated.path(b, "shapes_cdr.c"), .flags = flags });
        consumer.addIncludePath(generated);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        linkCdr(consumer, cdr_library);
        const app = b.addExecutable(.{ .name = "union-admission-c", .root_module = consumer });
        admission_step.dependOn(&b.addRunArtifact(app).step);
        for ([_]bool{ false, true }) |pmr| {
            const cpp_gen = gens.run();
            cpp_gen.addArgs(&.{ "-b", "cpp" });
            if (pmr) cpp_gen.addArg("--cpp-pmr-containers");
            cpp_gen.addArg("-o");
            const dir = cpp_gen.addOutputDirectoryArg(if (pmr) "union-admission-pmr" else "union-admission-stl");
            cpp_gen.addFileArg(b.path("test/integration/native_union_admission/shapes.idl"));
            const cpp_consumer = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
            const cpp_flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
            cpp_consumer.addCSourceFile(.{ .file = b.path("test/integration/native_union_admission/test.cpp"), .flags = cpp_flags });
            cpp_consumer.addCSourceFile(.{ .file = dir.path(b, "shapes_cdr.cpp"), .flags = cpp_flags });
            cpp_consumer.addIncludePath(dir);
            cpp_consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(cpp_consumer, allocation_cdr_library);
            const cpp_app = b.addExecutable(.{ .name = if (pmr) "union-admission-pmr" else "union-admission-stl", .root_module = cpp_consumer });
            admission_step.dependOn(&b.addRunArtifact(cpp_app).step);
        }
    }

    {
        const step = b.step("test-java-union-admission", "Check Java mutable union admission in all output modes");
        test_step.dependOn(step);
        const javac = b.findProgram(.{ .names = &.{"javac"} });
        const java = b.findProgram(.{ .names = &.{"java"} });
        if (javac != null and java != null) for (0..3) |mode| {
            const gen = gens.run();
            gen.addArgs(&.{ "-b", "java" });
            if (mode != 0) gen.addArg("--split-files");
            if (mode == 1) gen.addArgs(&.{ "--java-package", "admission" });
            gen.addArg("-o");
            const dir = gen.addOutputDirectoryArg(b.fmt("union-admission-java-{d}", .{mode}));
            gen.addFileArg(b.path("test/integration/native_union_admission/java_shapes.idl"));
            const compile = javaCommand(b, &.{ javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile.addOutputDirectoryArg("classes");
            if (mode == 0) compile.addFileArg(dir.path(b, "Java_shapes.java")) else {
                compile.addFileArg(dir.path(b, "Java_shapesCdrUtils.java"));
                for ([_][]const u8{ "Value", "DefaultFirst", "Tag", "EnumValue", "NoDefault", "BooleanValue", "LongValue", "SmallTag", "SmallValue" }) |name| compile.addFileArg(dir.path(b, b.fmt("{s}.java", .{name})));
            }
            compile.addFileArg(b.path("test/integration/native_union_admission/AdmissionTest.java"));
            const run = javaCommand(b, &.{ java.?, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addArg("AdmissionTest");
            run.addArg(if (mode == 0) "Java_shapes$Admission$" else if (mode == 1) "admission." else "");
            step.dependOn(&run.step);
        };
    }

    {
        const step = b.step("test-map-admission", "Check map wire framing and admission across C++, Java and Zig");
        test_step.dependOn(step);
        const dir = "test/integration/map_admission/";
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "zig", "-o" });
        const generated = gen.addOutputDirectoryArg("map-admission-zig");
        gen.addFileArg(b.path(dir ++ "shapes.idl"));
        const fixture = b.createModule(.{ .root_source_file = generated.path(b, "shapes.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } } });
        const tests = b.addTest(.{ .name = "map-admission", .root_module = b.createModule(.{ .root_source_file = b.path(dir ++ "test.zig"), .target = target, .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "fixture", .module = fixture } } }) });
        step.dependOn(&b.addRunArtifact(tests).step);
        for ([_]bool{ false, true }) |pmr| {
            const g = gens.run();
            g.addArgs(&.{ "-b", "cpp" });
            if (pmr) g.addArg("--cpp-pmr-containers");
            g.addArg("-o");
            const out = g.addOutputDirectoryArg(if (pmr) "map-admission-pmr" else "map-admission-stl");
            g.addFileArg(b.path(dir ++ "shapes.idl"));
            const m = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true, .link_libcpp = true });
            const flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-Werror" };
            m.addCSourceFile(.{ .file = b.path(dir ++ "test.cpp"), .flags = flags });
            m.addCSourceFile(.{ .file = out.path(b, "shapes_cdr.cpp"), .flags = flags });
            m.addIncludePath(out);
            m.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(m, allocation_cdr_library);
            const app = b.addExecutable(.{ .name = if (pmr) "map-pmr" else "map-stl", .root_module = m });
            step.dependOn(&b.addRunArtifact(app).step);
        }
        const javac = b.findProgram(.{ .names = &.{"javac"} });
        const java = b.findProgram(.{ .names = &.{"java"} });
        if (javac != null and java != null) {
            const g = gens.run();
            g.addArgs(&.{ "-b", "java", "-o" });
            const out = g.addOutputDirectoryArg("map-admission-java");
            g.addFileArg(b.path(dir ++ "shapes.idl"));
            const compile = javaCommand(b, &.{ javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile.addOutputDirectoryArg("classes");
            compile.addFileArg(out.path(b, "Shapes.java"));
            compile.addFileArg(b.path(dir ++ "MapTest.java"));
            const run = javaCommand(b, &.{ java.?, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addArg("MapTest");
            step.dependOn(&run.step);
        }
    }

    {
        const step = b.step("test-codec-diagnostics", "Check unsupported codecs fail before single/split output");
        test_step.dependOn(step);
        const run = b.addSystemCommand(&.{"python3"});
        run.addFileArg(b.path("test/integration/codec_diagnostics/test.py"));
        run.addArtifactArg(exe);
        step.dependOn(&run.step);
    }

    {
        const step = binary128_step;
        const gen = gens.run();
        gen.addArgs(&.{ "-b", "zig", "-o" });
        const dir = gen.addOutputDirectoryArg("binary128-zig");
        gen.addFileArg(binary128_idl);
        const imports: []const std.Build.Module.Import = &.{
            .{ .name = "zidl_cdr", .module = runtimes.codec },
            .{ .name = "zidl_bindings", .module = runtimes.bindings },
        };
        const wide = b.createModule(.{
            .root_source_file = dir.path(b, "wide.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = imports,
        });
        const binary128_tests = b.addTest(.{
            .name = "zidl-binary128-zig",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/binary128/test.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtimes.codec },
                    .{ .name = "wide", .module = wide },
                },
            }),
        });
        step.dependOn(&b.addRunArtifact(binary128_tests).step);

        const vectors = b.path("test/integration/binary128/vectors.txt");
        for ([_][]const u8{ "c", "cpp" }) |language| {
            const cpp = std.mem.eql(u8, language, "cpp");
            const native_gen = gens.run();
            native_gen.addArgs(&.{ "-b", language, "-o" });
            const native_dir = native_gen.addOutputDirectoryArg(b.fmt("binary128-{s}", .{language}));
            native_gen.addFileArg(binary128_idl);
            const module = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .optimize = .Debug,
                .sanitize_thread = sanitize_thread,
                .link_libc = true,
                .link_libcpp = cpp,
            });
            module.addCSourceFile(.{
                .file = b.path(if (cpp) "test/integration/binary128/test_native.cpp" else "test/integration/binary128/test_native.c"),
                .flags = if (cpp) &.{ "-std=c++17", "-Wall", "-Werror" } else &.{ "-std=c99", "-Wall", "-Werror", "-pedantic-errors" },
            });
            module.addCSourceFile(.{
                .file = native_dir.path(b, if (cpp) "wide_cdr.cpp" else "wide_cdr.c"),
                .flags = if (cpp) &.{ "-std=c++17", "-Wall", "-Werror" } else &.{ "-std=c99", "-Wall", "-Werror", "-pedantic-errors" },
            });
            module.addIncludePath(native_dir);
            module.addIncludePath(b.path("packages/zidl-cdr/include"));
            linkCdr(module, cdr_library);
            const run = b.addRunArtifact(b.addExecutable(.{ .name = b.fmt("zidl-binary128-{s}", .{language}), .root_module = module }));
            run.addFileArg(vectors);
            step.dependOn(&run.step);
        }
        if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| {
            const py_gen = gens.run();
            py_gen.addArgs(&.{ "-b", "python", "-o" });
            const py_dir = py_gen.addOutputDirectoryArg("binary128-python");
            py_gen.addFileArg(binary128_idl);
            const run = b.addSystemCommand(&.{ python, "-B" });
            run.addFileArg(b.path("test/integration/binary128/test_python.py"));
            run.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run.addDirectoryArg(py_dir);
            run.addFileArg(vectors);
            step.dependOn(&run.step);
        }
        const javac = b.findProgram(.{ .names = &.{"javac"} });
        const java = b.findProgram(.{ .names = &.{"java"} });
        if (javac != null and java != null) {
            const java_gen = gens.run();
            java_gen.addArgs(&.{ "-b", "java", "-o" });
            const java_dir = java_gen.addOutputDirectoryArg("binary128-java");
            java_gen.addFileArg(binary128_idl);
            const compile = javaCommand(b, &.{ javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile.addOutputDirectoryArg("binary128-java-classes");
            compile.addFileArg(java_dir.path(b, "Wide.java"));
            compile.addFileArg(b.path("test/integration/binary128/WideTest.java"));
            const run = javaCommand(b, &.{ java.?, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addArg("WideTest");
            run.addFileArg(vectors);
            step.dependOn(&run.step);
        }
    }

    // Cross-check Zig's generated C ABI against an independently generated C header.
    {
        const dir = "test/integration/binary128_c_abi/";
        const source = b.path(dir ++ "wide_abi.idl");
        const variants = [_]struct { name: []const u8, gen_args: []const []const u8, flags: []const []const u8, cdr_allocator: bool = false }{
            .{ .name = "zidl-binary128-c-abi", .gen_args = &.{}, .flags = &.{ "-std=c11", "-Wall", "-Werror" } },
            .{
                .name = "zidl-binary128-c-abi-prefixed",
                .cdr_allocator = true,
                .gen_args = &.{ "--type-prefix", "Test_" },
                .flags = &.{ "-std=c11", "-Wall", "-Werror", "-DWIDE_ABI_PREFIXED", "-DWIDE_ABI_CDR_ALLOCATOR" },
            },
        };
        for (variants) |variant| {
            const zig_gen = gens.run();
            zig_gen.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--no-typesupport", "--no-typeobject-support" });
            zig_gen.addArgs(variant.gen_args);
            if (variant.cdr_allocator) zig_gen.addArg("--zig-generate-c-api-cdr-allocator");
            zig_gen.addArg("-o");
            const zig_dir = zig_gen.addOutputDirectoryArg(b.fmt("{s}-zig", .{variant.name}));
            zig_gen.addFileArg(source);
            const zig_module = b.createModule(.{
                .root_source_file = zig_dir.path(b, "wide_abi.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
            });
            const provider = b.addLibrary(.{
                .name = b.fmt("{s}-provider", .{variant.name}),
                .linkage = .static,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(dir ++ "provider.zig"),
                    .target = target,
                    .sanitize_thread = sanitize_thread,
                    .link_libc = true,
                    .imports = &.{ .{ .name = "wide_abi", .module = zig_module }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
                }),
            });
            const c_gen = gens.run();
            c_gen.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport" });
            c_gen.addArgs(variant.gen_args);
            c_gen.addArg("-o");
            const c_dir = c_gen.addOutputDirectoryArg(b.fmt("{s}-c", .{variant.name}));
            c_gen.addFileArg(source);
            const consumer = b.createModule(.{
                .root_source_file = null,
                .target = target,
                .sanitize_thread = sanitize_thread,
                .link_libc = true,
            });
            consumer.addCSourceFile(.{ .file = b.path(dir ++ "test.c"), .flags = variant.flags });
            consumer.addIncludePath(c_dir);
            consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
            consumer.linkLibrary(provider);
            if (variant.cdr_allocator) linkCdr(consumer, cdr_library);
            const test_exe = b.addExecutable(.{ .name = variant.name, .root_module = consumer });
            binary128_step.dependOn(&b.addRunArtifact(test_exe).step);
        }
    }

    // ── Maps across the Zig C ABI (test/integration/c_abi_maps/README.md) ───
    // The Zig mirrors against the translated C header, then a C program
    // round-trips each map through a Zig provider's exported C API.
    {
        const maps_step = b.step("test-c-abi-maps", "Check the Zig C ABI's map mirrors against the C header, and round-trip maps through a Zig provider from C, C++, Rust, Python and Java");
        test_step.dependOn(maps_step);
        const dir = "test/integration/c_abi_maps/";
        const source = b.path(dir ++ "maps.idl");
        const zig_gen = gens.run();
        zig_gen.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator", "--no-typesupport", "--no-typeobject-support", "-o" });
        const zig_dir = zig_gen.addOutputDirectoryArg("c-abi-maps-zig");
        zig_gen.addFileArg(source);
        const zig_module = b.createModule(.{
            .root_source_file = zig_dir.path(b, "maps.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const c_gen = gens.run();
        c_gen.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport", "-o" });
        const c_dir = c_gen.addOutputDirectoryArg("c-abi-maps-c");
        c_gen.addFileArg(source);
        const header = b.addTranslateC(.{
            .root_source_file = c_dir.path(b, "maps.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        header.addIncludePath(b.path("packages/zidl-cdr/include"));
        const layout_test = b.addTest(.{ .name = "zidl-c-abi-maps-layout", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "layout.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
            .imports = &.{
                .{ .name = "maps", .module = zig_module },
                .{ .name = "maps_c", .module = header.createModule() },
            },
        }) });
        linkCdr(layout_test.root_module, cdr_library);
        maps_step.dependOn(&b.addRunArtifact(layout_test).step);

        const Provider = struct {
            fn add(owner: *std.Build, maps: *std.Build.Module, bindings: *std.Build.Module, t: std.Build.ResolvedTarget, tsan: bool) *std.Build.Step.Compile {
                return owner.addLibrary(.{
                    .name = "zidl-c-abi-maps-provider",
                    .linkage = .static,
                    .root_module = owner.createModule(.{
                        .root_source_file = owner.path(dir ++ "provider.zig"),
                        .target = t,
                        .sanitize_thread = tsan,
                        .link_libc = true,
                        // Python links it into an extension module.
                        .pic = true,
                        .imports = &.{ .{ .name = "maps", .module = maps }, .{ .name = "zidl_bindings", .module = bindings } },
                    }),
                });
            }
        };
        const provider = Provider.add(b, zig_module, runtimes.bindings, target, sanitize_thread);
        // Rust, Python and Java link the provider into code their own
        // toolchains build, without ThreadSanitizer's runtime: under
        // -Dsanitize-thread they get an uninstrumented provider and zidl-cdr.
        const foreign_cdr = allocation_cdr_library;
        const foreign_provider = if (sanitize_thread) blk: {
            const rt = @import("build/runtime.zig").add(b, b.path("."), target, .Debug, false);
            const maps = b.createModule(.{
                .root_source_file = zig_dir.path(b, "maps.zig"),
                .target = target,
                .imports = &.{ .{ .name = "zidl_cdr", .module = rt.codec }, .{ .name = "zidl_bindings", .module = rt.bindings } },
            });
            break :blk Provider.add(b, maps, rt.bindings, target, false);
        } else provider;
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .sanitize_thread = sanitize_thread, .link_libc = true });
        consumer.addCSourceFile(.{ .file = b.path(dir ++ "test.c"), .flags = &.{ "-std=c11", "-Wall", "-Werror" } });
        consumer.addIncludePath(c_dir);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        consumer.linkLibrary(provider);
        linkCdr(consumer, cdr_library);
        maps_step.dependOn(&b.addRunArtifact(b.addExecutable(.{ .name = "zidl-c-abi-maps-c", .root_module = consumer })).step);

        // anon.idl's anonymous maps, which Java does not pass yet, through a
        // provider of their own: from C, and from Rust below.
        const anon_source = b.path(dir ++ "anon.idl");
        const anon_zig_gen = gens.run();
        anon_zig_gen.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator", "--no-typesupport", "--no-typeobject-support", "-o" });
        const anon_zig_dir = anon_zig_gen.addOutputDirectoryArg("c-abi-maps-anon-zig");
        anon_zig_gen.addFileArg(anon_source);
        const AnonProvider = struct {
            fn add(owner: *std.Build, anon_dir: std.Build.LazyPath, rt: anytype, t: std.Build.ResolvedTarget, tsan: bool) *std.Build.Step.Compile {
                const anon = owner.createModule(.{
                    .root_source_file = anon_dir.path(owner, "anon.zig"),
                    .target = t,
                    .sanitize_thread = tsan,
                    .imports = &.{ .{ .name = "zidl_cdr", .module = rt.codec }, .{ .name = "zidl_bindings", .module = rt.bindings } },
                });
                return owner.addLibrary(.{
                    .name = "zidl-c-abi-maps-anon-provider",
                    .linkage = .static,
                    .root_module = owner.createModule(.{
                        .root_source_file = owner.path(dir ++ "anon_provider.zig"),
                        .target = t,
                        .sanitize_thread = tsan,
                        .link_libc = true,
                        .pic = true,
                        .imports = &.{ .{ .name = "anon", .module = anon }, .{ .name = "zidl_bindings", .module = rt.bindings } },
                    }),
                });
            }
        };
        const anon_provider = AnonProvider.add(b, anon_zig_dir, runtimes, target, sanitize_thread);
        const anon_foreign_provider = if (sanitize_thread)
            AnonProvider.add(b, anon_zig_dir, @import("build/runtime.zig").add(b, b.path("."), target, .Debug, false), target, false)
        else
            anon_provider;
        const anon_c_gen = gens.run();
        anon_c_gen.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport", "-o" });
        const anon_c_dir = anon_c_gen.addOutputDirectoryArg("c-abi-maps-anon-c");
        anon_c_gen.addFileArg(anon_source);
        const anon_consumer = b.createModule(.{ .root_source_file = null, .target = target, .sanitize_thread = sanitize_thread, .link_libc = true });
        anon_consumer.addCSourceFile(.{ .file = b.path(dir ++ "test_anon.c"), .flags = &.{ "-std=c11", "-Wall", "-Werror" } });
        anon_consumer.addIncludePath(anon_c_dir);
        anon_consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        anon_consumer.linkLibrary(anon_provider);
        linkCdr(anon_consumer, cdr_library);
        maps_step.dependOn(&b.addRunArtifact(b.addExecutable(.{ .name = "zidl-c-abi-maps-anon-c", .root_module = anon_consumer })).step);

        // C++'s --cpp-generate-impl classes over the same provider.
        const cpp_gen = gens.run();
        cpp_gen.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "--cpp-generate-impl", "-o" });
        const cpp_dir = cpp_gen.addOutputDirectoryArg("c-abi-maps-cpp");
        cpp_gen.addFileArg(source);
        const flags: []const []const u8 = &.{ "-std=c++17", "-Wall", "-Werror" };
        const cpp_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = true });
        cpp_mod.addCSourceFile(.{ .file = b.path(dir ++ "test.cpp"), .flags = flags });
        cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "maps_impl.cpp"), .flags = flags });
        cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "maps_cdr.cpp"), .flags = flags });
        cpp_mod.addIncludePath(cpp_dir);
        cpp_mod.addIncludePath(c_dir);
        cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        cpp_mod.linkLibrary(provider);
        linkCdr(cpp_mod, cdr_library);
        const cpp_run = b.addRunArtifact(b.addExecutable(.{ .name = "zidl-c-abi-maps-cpp", .root_module = cpp_mod }));
        cpp_run.expectExitCode(0);
        maps_step.dependOn(&cpp_run.step);

        // Rust's C-ABI binding over the same provider.
        if (shared_zidl_cdr_rlib) |zidl_cdr_rlib| if (target.result.os.tag != .windows) if (b.findProgram(.{ .names = &.{"rustc"} })) |rustc| {
            const rs_gen = gens.run();
            rs_gen.addArgs(&.{ "-b", "rust", "--no-typesupport", "--generate-interfaces", "--rust-c-api-cdr-allocator", "-o" });
            const rs_dir = rs_gen.addOutputDirectoryArg("c-abi-maps-rust");
            rs_gen.addFileArg(source);
            const rlib = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=maps", "-Aimproper_ctypes" });
            rlib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            rlib.addFileArg(rs_dir.path(b, "maps.rs"));
            rlib.addArg("-o");
            const maps_rlib = rlib.addOutputFileArg("libmaps.rlib");
            const bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            bin.addPrefixedFileArg("--extern=maps=", maps_rlib);
            bin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            bin.addPrefixedDirectoryArg("-Ldependency=", zidl_cdr_rlib.dirname());
            bin.addPrefixedDirectoryArg("-Lnative=", foreign_provider.getEmittedBinDirectory());
            bin.addArg("-lstatic:+whole-archive=zidl-c-abi-maps-provider");
            // The provider frees through zidl-cdr's registered allocator.
            bin.addPrefixedDirectoryArg("-Lnative=", foreign_cdr.getEmittedBinDirectory());
            bin.addArg("-lstatic=zidl_cdr");
            bin.addArg("-lc");
            bin.step.dependOn(&foreign_provider.step);
            bin.step.dependOn(&foreign_cdr.step);
            bin.addFileArg(b.path(dir ++ "test.rs"));
            bin.addArg("-o");
            const rust_round_trip = bin.addOutputFileArg("test_rust_c_abi_maps");
            const run = std.Build.Step.Run.create(b, "run test_rust_c_abi_maps");
            run.addFileArg(rust_round_trip);
            run.expectStdOutEqual("rust c_abi_maps: all checks passed\n");
            maps_step.dependOn(&run.step);

            const anon_gen = gens.run();
            anon_gen.addArgs(&.{ "-b", "rust", "--no-typesupport", "--generate-interfaces", "--rust-c-api-cdr-allocator", "-o" });
            const anon_rs_dir = anon_gen.addOutputDirectoryArg("c-abi-maps-anon-rust");
            anon_gen.addFileArg(anon_source);
            const anon_rlib_cmd = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=anon", "-Aimproper_ctypes" });
            anon_rlib_cmd.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            anon_rlib_cmd.addFileArg(anon_rs_dir.path(b, "anon.rs"));
            anon_rlib_cmd.addArg("-o");
            const anon_rlib = anon_rlib_cmd.addOutputFileArg("libanon.rlib");
            const anon_bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            anon_bin.addPrefixedFileArg("--extern=anon=", anon_rlib);
            anon_bin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            anon_bin.addPrefixedDirectoryArg("-Ldependency=", zidl_cdr_rlib.dirname());
            anon_bin.addPrefixedDirectoryArg("-Lnative=", anon_foreign_provider.getEmittedBinDirectory());
            anon_bin.addArg("-lstatic:+whole-archive=zidl-c-abi-maps-anon-provider");
            anon_bin.addPrefixedDirectoryArg("-Lnative=", foreign_cdr.getEmittedBinDirectory());
            anon_bin.addArg("-lstatic=zidl_cdr");
            anon_bin.addArg("-lc");
            anon_bin.step.dependOn(&anon_foreign_provider.step);
            anon_bin.step.dependOn(&foreign_cdr.step);
            anon_bin.addFileArg(b.path(dir ++ "test_anon.rs"));
            anon_bin.addArg("-o");
            const anon_round_trip = anon_bin.addOutputFileArg("test_rust_c_abi_maps_anon");
            const anon_run = std.Build.Step.Run.create(b, "run test_rust_c_abi_maps_anon");
            anon_run.addFileArg(anon_round_trip);
            anon_run.expectStdOutEqual("rust c_abi_maps anon: all checks passed\n");
            maps_step.dependOn(&anon_run.step);
        };

        // Python's: an abi3 extension holding the provider.
        if (target.result.os.tag != .windows) if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| if (findPythonIncludeDir(b, python)) |py_inc| {
            const py_gen = gens.run();
            py_gen.addArgs(&.{ "-b", "python", "--no-typesupport", "--generate-interfaces", "--python-c-api-cdr-allocator", "-o" });
            const py_dir = py_gen.addOutputDirectoryArg("c-abi-maps-python");
            py_gen.addFileArg(source);
            const ext_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
            ext_mod.addCSourceFile(.{ .file = py_dir.path(b, "maps_py.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror", "-DZIDL_PY_EXPORT_RUNTIME" } });
            ext_mod.addIncludePath(c_dir);
            ext_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            ext_mod.addIncludePath(.{ .cwd_relative = py_inc });
            ext_mod.linkLibrary(foreign_provider);
            linkCdr(ext_mod, foreign_cdr);
            const ext_lib = b.addLibrary(.{ .name = "_maps_py", .linkage = .dynamic, .root_module = ext_mod });
            ext_lib.linker_allow_shlib_undefined = true;
            const stage = b.addWriteFiles();
            _ = stage.addCopyFile(py_dir.path(b, "maps.py"), "maps.py");
            _ = stage.addCopyFile(ext_lib.getEmittedBin(), "_maps_py.abi3.so");
            const run = b.addSystemCommand(&.{ python, "-B" });
            run.addFileArg(b.path(dir ++ "test.py"));
            run.addDirectoryArg(stage.getDirectory());
            run.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run.expectStdOutEqual("python c_abi_maps: all checks passed\n");
            maps_step.dependOn(&run.step);
        };

        // Java's: the JNI bridge, linked with the provider and a shim that
        // hands Java the provider's handle.
        if (b.findProgram(.{ .names = &.{"javac"} })) |javac| if (b.findProgram(.{ .names = &.{"java"} })) |java| if (findJniIncludeDir(b, java)) |jni_inc| {
            const java_gen = gens.run();
            java_gen.addArgs(&.{ "-b", "java", "--generate-interfaces", "--no-typesupport", "--java-jni-library", "maps_jni", "--java-jni-cdr-allocator", "-o" });
            const java_dir = java_gen.addOutputDirectoryArg("c-abi-maps-java");
            java_gen.addFileArg(source);
            const jni_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
            const jni_flags: []const []const u8 = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            jni_mod.addCSourceFile(.{ .file = java_dir.path(b, "maps_jni.c"), .flags = jni_flags });
            jni_mod.addCSourceFile(.{ .file = b.path(dir ++ "java_shim.c"), .flags = jni_flags });
            jni_mod.addIncludePath(c_dir);
            jni_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
            jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
            jni_mod.linkLibrary(foreign_provider);
            linkCdr(jni_mod, foreign_cdr);
            const jni_lib = b.addLibrary(.{ .name = "maps_jni", .linkage = .dynamic, .root_module = jni_mod });
            const compile = javaCommand(b, &.{ javac, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile.addOutputDirectoryArg("c-abi-maps-java-classes");
            compile.addFileArg(b.path(dir ++ "MapsTest.java"));
            for ([_][]const u8{ "Maps.java", "EchoImpl.java" }) |f| compile.addFileArg(java_dir.path(b, f));
            const run = javaCommand(b, &.{ java, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addPrefixedDirectoryArg("-Djava.library.path=", jni_lib.getEmittedBinDirectory());
            run.addArg("MapsTest");
            run.expectStdOutEqual("java c_abi_maps: all checks passed\n");
            maps_step.dependOn(&run.step);
        };
    }

    // ── Interface handles inside values (test/integration/c_abi_interfaces/README.md)
    // A Zig provider's exported C API passing handles inside struct members,
    // sequences, maps and union cases, checked against the C header.
    {
        const ifaces_step = b.step("test-c-abi-interfaces", "Pass interface handles inside values through a Zig provider's C API from all six bindings, checking the Zig mirrors against the C header");
        test_step.dependOn(ifaces_step);
        const dir = "test/integration/c_abi_interfaces/";
        const source = b.path(dir ++ "ifaces.idl");
        const zig_gen = gens.run();
        zig_gen.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator", "--no-typesupport", "--no-typeobject-support", "-o" });
        const zig_dir = zig_gen.addOutputDirectoryArg("c-abi-interfaces-zig");
        zig_gen.addFileArg(source);
        const zig_module = b.createModule(.{
            .root_source_file = zig_dir.path(b, "ifaces.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const c_gen = gens.run();
        c_gen.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport", "-o" });
        const c_dir = c_gen.addOutputDirectoryArg("c-abi-interfaces-c");
        c_gen.addFileArg(source);
        const header = b.addTranslateC(.{
            .root_source_file = c_dir.path(b, "ifaces.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        header.addIncludePath(b.path("packages/zidl-cdr/include"));
        const layout_test = b.addTest(.{ .name = "zidl-c-abi-interfaces-layout", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "layout.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ifaces", .module = zig_module },
                .{ .name = "ifaces_c", .module = header.createModule() },
            },
        }) });
        linkCdr(layout_test.root_module, cdr_library);
        ifaces_step.dependOn(&b.addRunArtifact(layout_test).step);

        const Provider = struct {
            fn add(owner: *std.Build, ifaces: *std.Build.Module, bindings: *std.Build.Module, t: std.Build.ResolvedTarget, tsan: bool) *std.Build.Step.Compile {
                return owner.addLibrary(.{
                    .name = "zidl-c-abi-interfaces-provider",
                    .linkage = .static,
                    .root_module = owner.createModule(.{
                        .root_source_file = owner.path(dir ++ "provider.zig"),
                        .target = t,
                        .sanitize_thread = tsan,
                        .link_libc = true,
                        // Python and Java link it into a shared library.
                        .pic = true,
                        .imports = &.{ .{ .name = "ifaces", .module = ifaces }, .{ .name = "zidl_bindings", .module = bindings } },
                    }),
                });
            }
        };
        const provider = Provider.add(b, zig_module, runtimes.bindings, target, sanitize_thread);
        // Rust, Python and Java link the provider into code their own
        // toolchains build, without ThreadSanitizer's runtime: under
        // -Dsanitize-thread they get an uninstrumented provider and zidl-cdr.
        const foreign_cdr = allocation_cdr_library;
        const foreign_provider = if (sanitize_thread) blk: {
            const rt = @import("build/runtime.zig").add(b, b.path("."), target, .Debug, false);
            const ifaces = b.createModule(.{
                .root_source_file = zig_dir.path(b, "ifaces.zig"),
                .target = target,
                .imports = &.{ .{ .name = "zidl_cdr", .module = rt.codec }, .{ .name = "zidl_bindings", .module = rt.bindings } },
            });
            break :blk Provider.add(b, ifaces, rt.bindings, target, false);
        } else provider;
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .sanitize_thread = sanitize_thread, .link_libc = true });
        consumer.addCSourceFile(.{ .file = b.path(dir ++ "test.c"), .flags = &.{ "-std=c11", "-Wall", "-Werror" } });
        consumer.addIncludePath(c_dir);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        consumer.linkLibrary(provider);
        linkCdr(consumer, cdr_library);
        ifaces_step.dependOn(&b.addRunArtifact(b.addExecutable(.{ .name = "zidl-c-abi-interfaces-c", .root_module = consumer })).step);

        // C++'s --cpp-generate-impl classes over the same provider.
        const cpp_gen = gens.run();
        cpp_gen.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "--cpp-generate-impl", "--no-typesupport", "-o" });
        const cpp_dir = cpp_gen.addOutputDirectoryArg("c-abi-interfaces-cpp");
        cpp_gen.addFileArg(source);
        const flags: []const []const u8 = &.{ "-std=c++17", "-Wall", "-Werror" };
        const cpp_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = true });
        cpp_mod.addCSourceFile(.{ .file = b.path(dir ++ "test.cpp"), .flags = flags });
        cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "ifaces_impl.cpp"), .flags = flags });
        cpp_mod.addIncludePath(cpp_dir);
        cpp_mod.addIncludePath(c_dir);
        cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        cpp_mod.linkLibrary(provider);
        linkCdr(cpp_mod, cdr_library);
        const cpp_run = b.addRunArtifact(b.addExecutable(.{ .name = "zidl-c-abi-interfaces-cpp", .root_module = cpp_mod }));
        cpp_run.expectExitCode(0);
        ifaces_step.dependOn(&cpp_run.step);

        // Rust's C-ABI binding over the same provider.
        if (shared_zidl_cdr_rlib) |zidl_cdr_rlib| if (target.result.os.tag != .windows) if (b.findProgram(.{ .names = &.{"rustc"} })) |rustc| {
            const rs_gen = gens.run();
            rs_gen.addArgs(&.{ "-b", "rust", "--no-typesupport", "--generate-interfaces", "--rust-c-api-cdr-allocator", "-o" });
            const rs_dir = rs_gen.addOutputDirectoryArg("c-abi-interfaces-rust");
            rs_gen.addFileArg(source);
            const rlib = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=ifaces", "-Aimproper_ctypes" });
            rlib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            rlib.addFileArg(rs_dir.path(b, "ifaces.rs"));
            rlib.addArg("-o");
            const ifaces_rlib = rlib.addOutputFileArg("libifaces.rlib");
            const bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            bin.addPrefixedFileArg("--extern=ifaces=", ifaces_rlib);
            bin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            bin.addPrefixedDirectoryArg("-Ldependency=", zidl_cdr_rlib.dirname());
            bin.addPrefixedDirectoryArg("-Lnative=", foreign_provider.getEmittedBinDirectory());
            bin.addArg("-lstatic:+whole-archive=zidl-c-abi-interfaces-provider");
            // The provider frees through zidl-cdr's registered allocator.
            bin.addPrefixedDirectoryArg("-Lnative=", foreign_cdr.getEmittedBinDirectory());
            bin.addArg("-lstatic=zidl_cdr");
            bin.addArg("-lc");
            bin.step.dependOn(&foreign_provider.step);
            bin.step.dependOn(&foreign_cdr.step);
            bin.addFileArg(b.path(dir ++ "test.rs"));
            bin.addArg("-o");
            const rust_round_trip = bin.addOutputFileArg("test_rust_c_abi_interfaces");
            const run = std.Build.Step.Run.create(b, "run test_rust_c_abi_interfaces");
            run.addFileArg(rust_round_trip);
            run.expectStdOutEqual("rust c_abi_interfaces: all checks passed\n");
            ifaces_step.dependOn(&run.step);
        };

        // Python's: an abi3 extension holding the provider.
        if (target.result.os.tag != .windows) if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| if (findPythonIncludeDir(b, python)) |py_inc| {
            const py_gen = gens.run();
            py_gen.addArgs(&.{ "-b", "python", "--no-typesupport", "--generate-interfaces", "--python-c-api-cdr-allocator", "-o" });
            const py_dir = py_gen.addOutputDirectoryArg("c-abi-interfaces-python");
            py_gen.addFileArg(source);
            const ext_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
            ext_mod.addCSourceFile(.{ .file = py_dir.path(b, "ifaces_py.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror", "-DZIDL_PY_EXPORT_RUNTIME" } });
            ext_mod.addIncludePath(c_dir);
            ext_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            ext_mod.addIncludePath(.{ .cwd_relative = py_inc });
            ext_mod.linkLibrary(foreign_provider);
            linkCdr(ext_mod, foreign_cdr);
            const ext_lib = b.addLibrary(.{ .name = "_ifaces_py", .linkage = .dynamic, .root_module = ext_mod });
            ext_lib.linker_allow_shlib_undefined = true;
            const stage = b.addWriteFiles();
            _ = stage.addCopyFile(py_dir.path(b, "ifaces.py"), "ifaces.py");
            _ = stage.addCopyFile(ext_lib.getEmittedBin(), "_ifaces_py.abi3.so");
            const run = b.addSystemCommand(&.{ python, "-B" });
            run.addFileArg(b.path(dir ++ "test.py"));
            run.addDirectoryArg(stage.getDirectory());
            run.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run.expectStdOutEqual("python c_abi_interfaces: all checks passed\n");
            ifaces_step.dependOn(&run.step);
        };

        // Java's: the JNI bridge, linked with the provider and a shim that
        // hands Java the provider's handle.
        if (b.findProgram(.{ .names = &.{"javac"} })) |javac| if (b.findProgram(.{ .names = &.{"java"} })) |java| if (findJniIncludeDir(b, java)) |jni_inc| {
            const java_gen = gens.run();
            java_gen.addArgs(&.{ "-b", "java", "--generate-interfaces", "--no-typesupport", "--java-jni-library", "ifaces_jni", "--java-jni-cdr-allocator", "-o" });
            const java_dir = java_gen.addOutputDirectoryArg("c-abi-interfaces-java");
            java_gen.addFileArg(source);
            const jni_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
            const jni_flags: []const []const u8 = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            jni_mod.addCSourceFile(.{ .file = java_dir.path(b, "ifaces_jni.c"), .flags = jni_flags });
            jni_mod.addCSourceFile(.{ .file = b.path(dir ++ "java_shim.c"), .flags = jni_flags });
            jni_mod.addIncludePath(c_dir);
            jni_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
            jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
            jni_mod.linkLibrary(foreign_provider);
            linkCdr(jni_mod, foreign_cdr);
            const jni_lib = b.addLibrary(.{ .name = "ifaces_jni", .linkage = .dynamic, .root_module = jni_mod });
            const compile = javaCommand(b, &.{ javac, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile.addOutputDirectoryArg("c-abi-interfaces-java-classes");
            compile.addFileArg(b.path(dir ++ "IfacesTest.java"));
            for ([_][]const u8{ "Ifaces.java", "NodeImpl.java", "RegistryImpl.java" }) |f| compile.addFileArg(java_dir.path(b, f));
            const run = javaCommand(b, &.{ java, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addPrefixedDirectoryArg("-Djava.library.path=", jni_lib.getEmittedBinDirectory());
            run.addArg("IfacesTest");
            run.expectStdOutEqual("java c_abi_interfaces: all checks passed\n");
            ifaces_step.dependOn(&run.step);
        };
    }

    // ── Strings across the Zig C ABI (test/integration/c_abi_strings/README.md)
    // A Zig provider's exported C API, called from C and from C++'s
    // --cpp-generate-impl classes.
    {
        const strings_step = b.step("test-c-abi-strings", "Pass bounded string typedefs and out and inout strings through a Zig provider's C API, from C and C++");
        test_step.dependOn(strings_step);
        const dir = "test/integration/c_abi_strings/";
        const source = b.path(dir ++ "strings.idl");
        const zig_gen = gens.run();
        zig_gen.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator", "--no-typesupport", "--no-typeobject-support", "-o" });
        const zig_dir = zig_gen.addOutputDirectoryArg("c-abi-strings-zig");
        zig_gen.addFileArg(source);
        const zig_module = b.createModule(.{
            .root_source_file = zig_dir.path(b, "strings.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const notes_source = b.path(dir ++ "notes.idl");
        const notes_gen = gens.run();
        notes_gen.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator", "--no-typesupport", "--no-typeobject-support", "-o" });
        const notes_dir = notes_gen.addOutputDirectoryArg("c-abi-strings-notes-zig");
        notes_gen.addFileArg(notes_source);
        const notes_module = b.createModule(.{
            .root_source_file = notes_dir.path(b, "notes.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const provider = b.addLibrary(.{
            .name = "zidl-c-abi-strings-provider",
            .linkage = .static,
            .root_module = b.createModule(.{
                .root_source_file = b.path(dir ++ "provider.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .link_libc = true,
                .imports = &.{ .{ .name = "strings", .module = zig_module }, .{ .name = "notes", .module = notes_module }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
            }),
        });
        const c_gen = gens.run();
        c_gen.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport", "-o" });
        const c_dir = c_gen.addOutputDirectoryArg("c-abi-strings-c");
        c_gen.addFileArg(source);
        const c_notes_gen = gens.run();
        c_notes_gen.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport", "-o" });
        const c_notes_dir = c_notes_gen.addOutputDirectoryArg("c-abi-strings-notes-c");
        c_notes_gen.addFileArg(notes_source);
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .sanitize_thread = sanitize_thread, .link_libc = true });
        consumer.addCSourceFile(.{ .file = b.path(dir ++ "test.c"), .flags = &.{ "-std=c11", "-Wall", "-Werror" } });
        consumer.addIncludePath(c_dir);
        consumer.addIncludePath(c_notes_dir);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        consumer.linkLibrary(provider);
        linkCdr(consumer, cdr_library);
        strings_step.dependOn(&b.addRunArtifact(b.addExecutable(.{ .name = "zidl-c-abi-strings-c", .root_module = consumer })).step);

        const cpp_gen = gens.run();
        cpp_gen.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "--cpp-generate-impl", "-o" });
        const cpp_dir = cpp_gen.addOutputDirectoryArg("c-abi-strings-cpp");
        cpp_gen.addFileArg(source);
        const flags: []const []const u8 = &.{ "-std=c++17", "-Wall", "-Werror" };
        const cpp_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = true });
        cpp_mod.addCSourceFile(.{ .file = b.path(dir ++ "test.cpp"), .flags = flags });
        cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "strings_impl.cpp"), .flags = flags });
        cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "strings_cdr.cpp"), .flags = flags });
        cpp_mod.addIncludePath(cpp_dir);
        cpp_mod.addIncludePath(c_dir);
        cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        cpp_mod.linkLibrary(provider);
        linkCdr(cpp_mod, cdr_library);
        const cpp_run = b.addRunArtifact(b.addExecutable(.{ .name = "zidl-c-abi-strings-cpp", .root_module = cpp_mod }));
        cpp_run.expectExitCode(0);
        strings_step.dependOn(&cpp_run.step);
    }

    // ── Zig C-ABI mirrors (test/integration/c_abi_mirrors/README.md) ─────────
    // The generated C header's types, translated, against the Zig types that
    // cross for them; then a C program round-trips each through a Zig
    // provider's exported C API.
    {
        const mirrors_step = b.step("test-c-abi-mirrors", "Check the Zig C ABI's mirrors against the C header, and round-trip them from C, Rust, Python and Java");
        test_step.dependOn(mirrors_step);
        const dir = "test/integration/c_abi_mirrors/";
        const source = b.path(dir ++ "mirrors.idl");
        const zig_gen = gens.run();
        zig_gen.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--zig-generate-c-api-cdr-allocator", "--no-typesupport", "--no-typeobject-support", "-o" });
        const zig_dir = zig_gen.addOutputDirectoryArg("c-abi-mirrors-zig");
        zig_gen.addFileArg(source);
        const zig_module = b.createModule(.{
            .root_source_file = zig_dir.path(b, "mirrors.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
        });
        const c_gen = gens.run();
        c_gen.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport", "-o" });
        const c_dir = c_gen.addOutputDirectoryArg("c-abi-mirrors-c");
        c_gen.addFileArg(source);
        const header = b.addTranslateC(.{
            .root_source_file = c_dir.path(b, "mirrors.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        header.addIncludePath(b.path("packages/zidl-cdr/include"));
        const layout_test = b.addTest(.{ .name = "zidl-c-abi-mirrors-layout", .root_module = b.createModule(.{
            .root_source_file = b.path(dir ++ "layout.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
            .imports = &.{
                .{ .name = "mirrors", .module = zig_module },
                .{ .name = "mirrors_c", .module = header.createModule() },
            },
        }) });
        linkCdr(layout_test.root_module, cdr_library);
        mirrors_step.dependOn(&b.addRunArtifact(layout_test).step);

        const Provider = struct {
            fn add(owner: *std.Build, mirrors: *std.Build.Module, bindings: *std.Build.Module, t: std.Build.ResolvedTarget, tsan: bool) *std.Build.Step.Compile {
                return owner.addLibrary(.{
                    .name = "zidl-c-abi-mirrors-provider",
                    .linkage = .static,
                    .root_module = owner.createModule(.{
                        .root_source_file = owner.path(dir ++ "provider.zig"),
                        .target = t,
                        .sanitize_thread = tsan,
                        .link_libc = true,
                        // Python links it into an extension module.
                        .pic = true,
                        .imports = &.{ .{ .name = "mirrors", .module = mirrors }, .{ .name = "zidl_bindings", .module = bindings } },
                    }),
                });
            }
        };
        const provider = Provider.add(b, zig_module, runtimes.bindings, target, sanitize_thread);
        // Rust, Python and Java link the provider into code their own
        // toolchains build, without ThreadSanitizer's runtime: under
        // -Dsanitize-thread they get an uninstrumented provider and zidl-cdr.
        const foreign_cdr = allocation_cdr_library;
        const foreign_provider = if (sanitize_thread) blk: {
            const rt = @import("build/runtime.zig").add(b, b.path("."), target, .Debug, false);
            const mirrors = b.createModule(.{
                .root_source_file = zig_dir.path(b, "mirrors.zig"),
                .target = target,
                .imports = &.{ .{ .name = "zidl_cdr", .module = rt.codec }, .{ .name = "zidl_bindings", .module = rt.bindings } },
            });
            break :blk Provider.add(b, mirrors, rt.bindings, target, false);
        } else provider;
        const consumer = b.createModule(.{ .root_source_file = null, .target = target, .sanitize_thread = sanitize_thread, .link_libc = true });
        consumer.addCSourceFile(.{ .file = b.path(dir ++ "test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wgnu-empty-struct", "-Werror" } });
        consumer.addIncludePath(c_dir);
        consumer.addIncludePath(b.path("packages/zidl-cdr/include"));
        consumer.linkLibrary(provider);
        // The Zig side frees through the allocator test.c registers here.
        linkCdr(consumer, cdr_library);
        const round_trip = b.addExecutable(.{ .name = "zidl-c-abi-mirrors-round-trip", .root_module = consumer });
        mirrors_step.dependOn(&b.addRunArtifact(round_trip).step);

        // C++'s C-ABI binding (the --cpp-generate-impl classes) over the
        // same provider, with and without RTTI and exceptions.
        {
            const cpp_gen = gens.run();
            cpp_gen.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "--cpp-generate-impl", "-o" });
            const cpp_dir = cpp_gen.addOutputDirectoryArg("c-abi-mirrors-cpp");
            cpp_gen.addFileArg(source);
            const variants = [_]struct { name: []const u8, flags: []const []const u8 }{
                .{ .name = "zidl-c-abi-mirrors-cpp", .flags = &.{ "-std=c++17", "-Wall", "-Werror" } },
                .{ .name = "zidl-c-abi-mirrors-cpp-no-rtti-no-exceptions", .flags = &.{ "-std=c++17", "-Wall", "-Werror", "-fno-rtti", "-fno-exceptions" } },
            };
            for (variants) |variant| {
                const cpp_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .sanitize_thread = sanitize_thread, .link_libc = true, .link_libcpp = true });
                cpp_mod.addCSourceFile(.{ .file = b.path(dir ++ "test.cpp"), .flags = variant.flags });
                cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "mirrors_impl.cpp"), .flags = variant.flags });
                cpp_mod.addCSourceFile(.{ .file = cpp_dir.path(b, "mirrors_cdr.cpp"), .flags = variant.flags });
                cpp_mod.addIncludePath(cpp_dir);
                cpp_mod.addIncludePath(c_dir);
                cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
                cpp_mod.linkLibrary(provider);
                linkCdr(cpp_mod, cdr_library);
                const cpp_round_trip = b.addExecutable(.{ .name = variant.name, .root_module = cpp_mod });
                const run = b.addRunArtifact(cpp_round_trip);
                // A failed check aborts; stdout's line ending is the platform's.
                run.expectExitCode(0);
                mirrors_step.dependOn(&run.step);
            }
        }

        // Rust's C-ABI binding over the same provider.
        if (shared_zidl_cdr_rlib) |zidl_cdr_rlib| if (target.result.os.tag != .windows) if (b.findProgram(.{ .names = &.{"rustc"} })) |rustc| {
            const rs_gen = gens.run();
            rs_gen.addArgs(&.{ "-b", "rust", "--no-typesupport", "--generate-interfaces", "--rust-c-api-cdr-allocator", "-o" });
            const rs_dir = rs_gen.addOutputDirectoryArg("c-abi-mirrors-rust");
            rs_gen.addFileArg(source);
            const rlib = b.addSystemCommand(&.{ rustc, "--edition=2021", "--crate-type=rlib", "--crate-name=mirrors", "-Aimproper_ctypes" });
            rlib.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            rlib.addFileArg(rs_dir.path(b, "mirrors.rs"));
            rlib.addArg("-o");
            const mirrors_rlib = rlib.addOutputFileArg("libmirrors.rlib");
            const bin = b.addSystemCommand(&.{ rustc, "--edition=2021" });
            bin.addPrefixedFileArg("--extern=mirrors=", mirrors_rlib);
            bin.addPrefixedFileArg("--extern=zidl_cdr=", zidl_cdr_rlib);
            bin.addPrefixedDirectoryArg("-Ldependency=", zidl_cdr_rlib.dirname());
            bin.addPrefixedDirectoryArg("-Lnative=", foreign_provider.getEmittedBinDirectory());
            bin.addArg("-lstatic:+whole-archive=zidl-c-abi-mirrors-provider");
            // The provider frees through zidl-cdr's registered allocator.
            bin.addPrefixedDirectoryArg("-Lnative=", foreign_cdr.getEmittedBinDirectory());
            bin.addArg("-lstatic=zidl_cdr");
            bin.addArg("-lc");
            bin.step.dependOn(&foreign_provider.step);
            bin.step.dependOn(&foreign_cdr.step);
            bin.addFileArg(b.path(dir ++ "test.rs"));
            bin.addArg("-o");
            const rust_round_trip = bin.addOutputFileArg("test_rust_c_abi_mirrors");
            const run = std.Build.Step.Run.create(b, "run test_rust_c_abi_mirrors");
            run.addFileArg(rust_round_trip);
            run.expectStdOutEqual("rust c_abi_mirrors: all checks passed\n");
            mirrors_step.dependOn(&run.step);
        };

        // Python's: an abi3 extension holding the provider.
        if (target.result.os.tag != .windows) if (b.findProgram(.{ .names = &.{ "python3", "python" } })) |python| if (findPythonIncludeDir(b, python)) |py_inc| {
            const py_gen = gens.run();
            py_gen.addArgs(&.{ "-b", "python", "--no-typesupport", "--generate-interfaces", "--python-c-api-cdr-allocator", "-o" });
            const py_dir = py_gen.addOutputDirectoryArg("c-abi-mirrors-python");
            py_gen.addFileArg(source);
            const ext_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
            ext_mod.addCSourceFile(.{ .file = py_dir.path(b, "mirrors_py.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror", "-DZIDL_PY_EXPORT_RUNTIME" } });
            ext_mod.addIncludePath(c_dir);
            ext_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            ext_mod.addIncludePath(.{ .cwd_relative = py_inc });
            ext_mod.linkLibrary(foreign_provider);
            linkCdr(ext_mod, foreign_cdr);
            const ext_lib = b.addLibrary(.{ .name = "_mirrors_py", .linkage = .dynamic, .root_module = ext_mod });
            ext_lib.linker_allow_shlib_undefined = true;
            const stage = b.addWriteFiles();
            _ = stage.addCopyFile(py_dir.path(b, "mirrors.py"), "mirrors.py");
            _ = stage.addCopyFile(ext_lib.getEmittedBin(), "_mirrors_py.abi3.so");
            const run = b.addSystemCommand(&.{ python, "-B" });
            run.addFileArg(b.path(dir ++ "test.py"));
            run.addDirectoryArg(stage.getDirectory());
            run.addDirectoryArg(b.path("packages/zidl-cdr-python/src"));
            run.expectStdOutEqual("python c_abi_mirrors: all checks passed\n");
            mirrors_step.dependOn(&run.step);
        };

        // Java's: the JNI bridge, linked with the provider and a shim that
        // hands Java the provider's handle.
        if (b.findProgram(.{ .names = &.{"javac"} })) |javac| if (b.findProgram(.{ .names = &.{"java"} })) |java| if (findJniIncludeDir(b, java)) |jni_inc| {
            const java_gen = gens.run();
            java_gen.addArgs(&.{ "-b", "java", "--generate-interfaces", "--no-typesupport", "--java-jni-library", "mirrors_jni", "--java-jni-cdr-allocator", "-o" });
            const java_dir = java_gen.addOutputDirectoryArg("c-abi-mirrors-java");
            java_gen.addFileArg(source);
            const jni_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .Debug, .link_libc = true });
            const jni_flags: []const []const u8 = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" };
            jni_mod.addCSourceFile(.{ .file = java_dir.path(b, "mirrors_jni.c"), .flags = jni_flags });
            jni_mod.addCSourceFile(.{ .file = b.path(dir ++ "java_shim.c"), .flags = jni_flags });
            jni_mod.addIncludePath(c_dir);
            jni_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
            jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
            jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
            jni_mod.linkLibrary(foreign_provider);
            linkCdr(jni_mod, foreign_cdr);
            const jni_lib = b.addLibrary(.{ .name = "mirrors_jni", .linkage = .dynamic, .root_module = jni_mod });
            const compile = javaCommand(b, &.{ javac, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const classes = compile.addOutputDirectoryArg("c-abi-mirrors-java-classes");
            compile.addFileArg(b.path(dir ++ "MirrorsTest.java"));
            for ([_][]const u8{ "Mirrors.java", "EchoImpl.java" }) |f| compile.addFileArg(java_dir.path(b, f));
            const run = javaCommand(b, &.{ java, "-cp" }, java_cdr);
            run.addDirectoryArg(classes);
            run.addPrefixedDirectoryArg("-Djava.library.path=", jni_lib.getEmittedBinDirectory());
            run.addArg("MirrorsTest");
            run.expectExitCode(0);
            mirrors_step.dependOn(&run.step);
        };
    }

    // ── XCDR known-answer checks ──────────────────────────────────────────────
    // test/integration/xcdr_known_answer/ka.idl covers every collection kind
    // (primitive / non-primitive / nested / array-typedef elements, multi-
    // dimensional arrays) in final, appendable and mutable holders. Each
    // backend encodes the samples to the exact reference bytes in vectors.txt
    // (from an independent XTypes implementation), decodes the reference
    // bytes, and (Zig) reproduces the reference minimal TypeObject hashes.
    {
        const ka_step = b.step("test-cdr-known-answer", "Check generated codecs against independent XCDR framing/collection vectors");
        const ka_idl = b.path("test/integration/xcdr_known_answer/ka.idl");

        const gen_zig = gens.run();
        gen_zig.addArgs(&.{ "-b", "zig", "-o" });
        const zig_dir = gen_zig.addOutputDirectoryArg("xcdr-known-answer-zig");
        gen_zig.addFileArg(ka_idl);
        const zig_fixture_mod = b.createModule(.{
            .root_source_file = zig_dir.path(b, "ka.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
            },
        });
        const zig_tests = b.addTest(.{
            .name = "zidl-xcdr-known-answer",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/integration/xcdr_known_answer/test.zig"),
                .target = target,
                .sanitize_thread = sanitize_thread,
                .imports = &.{
                    .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
                    .{ .name = "fixture", .module = zig_fixture_mod },
                },
            }),
        });
        const run_zig = b.addRunArtifact(zig_tests);
        test_step.dependOn(&run_zig.step);
        ka_step.dependOn(&run_zig.step);

        const vectors = b.path("test/integration/xcdr_known_answer/vectors.txt");

        const gen_c = gens.run();
        gen_c.addArgs(&.{ "-b", "c", "-o" });
        const c_dir = gen_c.addOutputDirectoryArg("xcdr-known-answer-c");
        gen_c.addFileArg(ka_idl);
        const c_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
        });
        c_mod.addCSourceFile(.{
            .file = b.path("test/integration/xcdr_known_answer/test.c"),
            .flags = &.{ "-std=c99", "-Wall", "-Werror" },
        });
        c_mod.addCSourceFile(.{
            .file = c_dir.path(b, "ka_cdr.c"),
            .flags = &.{ "-std=c99", "-Wall", "-Werror" },
        });
        linkCdr(c_mod, cdr_library);
        c_mod.addIncludePath(c_dir);
        c_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const c_test = b.addExecutable(.{ .name = "zidl-xcdr-known-answer-c", .root_module = c_mod });
        const run_c = b.addRunArtifact(c_test);
        run_c.addFileArg(vectors);
        if (!verbose_tests) run_c.expectStdOutMatch("xcdr_known_answer C: all checks passed");
        test_step.dependOn(&run_c.step);
        ka_step.dependOn(&run_c.step);

        const gen_cpp = gens.run();
        gen_cpp.addArgs(&.{ "-b", "cpp", "-o" });
        const cpp_dir = gen_cpp.addOutputDirectoryArg("xcdr-known-answer-cpp");
        gen_cpp.addFileArg(ka_idl);
        const cpp_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .sanitize_thread = sanitize_thread,
            .link_libc = true,
            .link_libcpp = true,
        });
        cpp_mod.addCSourceFile(.{
            .file = b.path("test/integration/xcdr_known_answer/test.cpp"),
            .flags = &.{ "-std=c++17", "-Wall", "-Werror" },
        });
        cpp_mod.addCSourceFile(.{
            .file = cpp_dir.path(b, "ka_cdr.cpp"),
            .flags = &.{ "-std=c++17", "-Wall", "-Werror" },
        });
        linkCdr(cpp_mod, cdr_library);
        cpp_mod.addIncludePath(cpp_dir);
        cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const cpp_test = b.addExecutable(.{ .name = "zidl-xcdr-known-answer-cpp", .root_module = cpp_mod });
        const run_cpp = b.addRunArtifact(cpp_test);
        run_cpp.addFileArg(vectors);
        if (!verbose_tests) run_cpp.expectStdOutMatch("xcdr_known_answer C++: all checks passed");
        test_step.dependOn(&run_cpp.step);
        ka_step.dependOn(&run_cpp.step);

        // Java: only when a JDK is on PATH.
        const maybe_javac = b.findProgram(.{ .names = &.{"javac"} });
        const maybe_java = b.findProgram(.{ .names = &.{"java"} });
        if (maybe_javac != null and maybe_java != null) {
            const gen_java = gens.run();
            gen_java.addArgs(&.{ "-b", "java", "-o" });
            const java_dir = gen_java.addOutputDirectoryArg("xcdr-known-answer-java");
            gen_java.addFileArg(ka_idl);
            const compile_java = javaCommand(b, &.{ maybe_javac.?, "-Xlint:unchecked", "-Werror", "-d" }, java_cdr);
            const java_classes = compile_java.addOutputDirectoryArg("xcdr-known-answer-java-classes");
            compile_java.addFileArg(java_dir.path(b, "Ka.java"));
            compile_java.addFileArg(b.path("test/integration/xcdr_known_answer/KaTest.java"));
            const run_java = javaCommand(b, &.{ maybe_java.?, "-cp" }, java_cdr);
            run_java.addDirectoryArg(java_classes);
            run_java.addArg("KaTest");
            run_java.addFileArg(vectors);
            if (!verbose_tests) run_java.expectStdOutMatch("xcdr_known_answer Java: all checks passed");
            test_step.dependOn(&run_java.step);
            ka_step.dependOn(&run_java.step);
        }
    }

    // ── check_goldens tool ────────────────────────────────────────────────────
    // Bidirectional directory comparison; replaces `diff -rq` and works on all
    // platforms.  Always compiled for the host so it can run during the build.
    const check_goldens_exe = b.addExecutable(.{
        .name = "check_goldens",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_goldens.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });

    // ── golden output management ──────────────────────────────────────────────
    const golden_idl = "test/golden/types.idl";
    const golden_root = "test/golden";
    const check_root = "build-tmp/golden-check";

    const backends = [_][]const u8{ "zig", "c", "cpp", "java" };

    // regen-goldens: regenerate test/golden/<lang>/ and test/golden/<lang>-split/ in-place.
    // Not through `gens`: these write into the source tree, which
    // `coverage-generators` must never do (check-goldens covers the same output).
    const regen_step = b.step("regen-goldens", "Regenerate test/golden/ from types.idl");
    for (backends) |lang| {
        const out_dir = b.fmt("{s}/{s}", .{ golden_root, lang });
        const regen_run = b.addRunArtifact(exe);
        regen_run.addArgs(&.{ "-b", lang, "--generate-interfaces", "-o", out_dir, golden_idl });
        regen_step.dependOn(&regen_run.step);

        const out_dir_split = b.fmt("{s}/{s}-split", .{ golden_root, lang });
        const regen_run_split = b.addRunArtifact(exe);
        regen_run_split.addArgs(&.{ "-b", lang, "--generate-interfaces", "--split-files", "-o", out_dir_split, golden_idl });
        regen_step.dependOn(&regen_run_split.step);
    }

    // check-goldens: regenerate to build-tmp/golden-check/ and compare against
    // test/golden/ using the check_goldens tool (bidirectional: missing files
    // and extra generated files both fail).  Integrated into `zig build test`.
    const check_goldens_step = b.step("check-goldens", "Verify golden files match current zidl output");
    for (backends) |lang| {
        // Single-file mode
        const gen_dir = b.fmt("{s}/{s}", .{ check_root, lang });
        const gold_dir = b.fmt("{s}/{s}", .{ golden_root, lang });
        const gen_run = gens.run();
        gen_run.addArgs(&.{ "-b", lang, "--generate-interfaces", "-o", gen_dir, golden_idl });
        const cmp = b.addRunArtifact(check_goldens_exe);
        cmp.addArg(gold_dir);
        cmp.addArg(gen_dir);
        cmp.step.dependOn(&gen_run.step);
        check_goldens_step.dependOn(&cmp.step);

        // Split-file mode
        const gen_dir_split = b.fmt("{s}/{s}-split", .{ check_root, lang });
        const gold_dir_split = b.fmt("{s}/{s}-split", .{ golden_root, lang });
        const gen_run_split = gens.run();
        gen_run_split.addArgs(&.{ "-b", lang, "--generate-interfaces", "--split-files", "-o", gen_dir_split, golden_idl });
        const cmp_split = b.addRunArtifact(check_goldens_exe);
        cmp_split.addArg(gold_dir_split);
        cmp_split.addArg(gen_dir_split);
        cmp_split.step.dependOn(&gen_run_split.step);
        check_goldens_step.dependOn(&cmp_split.step);
    }
    test_step.dependOn(check_goldens_step);

    // ── integration-test ──────────────────────────────────────────────────────
    const integ_step = b.step("integration-test", "Compile and run C/C++/Java integration tests");

    // C integration test — uses Zig's bundled clang; no external gcc needed
    {
        const c_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
        });
        c_mod.addCSourceFiles(.{
            .files = &.{
                "test/integration/c/test.c",
                "test/golden/c/types_cdr.c",
            },
            .flags = &.{ "-std=c99", "-Wall", "-Werror" },
        });
        linkCdr(c_mod, cdr_library);
        c_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        c_mod.addIncludePath(b.path("test/golden/c"));
        const c_exe = b.addExecutable(.{ .name = "test_c", .root_module = c_mod });
        integ_step.dependOn(&b.addRunArtifact(c_exe).step);
    }

    // C++ integration test — uses Zig's bundled clang++; no external g++ needed
    {
        const cpp_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
            .link_libcpp = true,
        });
        cpp_mod.addCSourceFiles(.{
            .files = &.{
                "test/integration/cpp/test.cpp",
                "test/golden/cpp/types_cdr.cpp",
            },
            .flags = &.{ "-std=c++17", "-Wall" },
        });
        linkCdr(cpp_mod, cdr_library);
        cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        cpp_mod.addIncludePath(b.path("test/golden/cpp"));
        const cpp_exe = b.addExecutable(.{ .name = "test_cpp", .root_module = cpp_mod });
        integ_step.dependOn(&b.addRunArtifact(cpp_exe).step);
    }

    // C++ integration test — zidl_allocator_pmr.hpp (ZidlAllocator <-> std::pmr bridge)
    {
        const alloc_pmr_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
            .link_libcpp = true,
        });
        alloc_pmr_mod.addCSourceFiles(.{
            .files = &.{"test/integration/cpp/test_allocator_pmr.cpp"},
            .flags = &.{ "-std=c++17", "-Wall", "-Wextra" },
        });
        alloc_pmr_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const alloc_pmr_exe = b.addExecutable(.{ .name = "test_allocator_pmr", .root_module = alloc_pmr_mod });
        integ_step.dependOn(&b.addRunArtifact(alloc_pmr_exe).step);
    }

    // Same test again, but compiled with -fno-rtti -fno-exceptions:
    // zidl_allocator_pmr.hpp is meant for embedded/RT builds that routinely
    // disable both, and that claim needs an actual CI-checked compile, not
    // just a one-off manual check — a prior dynamic_cast in do_is_equal broke
    // this silently.
    {
        const no_rtti_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
            .link_libcpp = true,
        });
        no_rtti_mod.addCSourceFiles(.{
            .files = &.{"test/integration/cpp/test_allocator_pmr.cpp"},
            .flags = &.{ "-std=c++17", "-Wall", "-Wextra", "-fno-rtti", "-fno-exceptions" },
        });
        no_rtti_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const no_rtti_exe = b.addExecutable(.{ .name = "test_allocator_pmr_no_rtti", .root_module = no_rtti_mod });
        integ_step.dependOn(&b.addRunArtifact(no_rtti_exe).step);
    }

    // zidl_allocator_pmr.hpp's opt-in ZIDL_ALLOCATOR_PMR_STATIC_POOL_SIZE
    // mode (bare-metal / no-heap targets): CI-checks that setCppAllocator's
    // own bookkeeping never calls global operator new when this macro is
    // defined, by overriding operator new/delete to abort.
    {
        const static_pool_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
            .link_libcpp = true,
        });
        static_pool_mod.addCSourceFiles(.{
            .files = &.{"test/integration/cpp/test_allocator_pmr_static_pool.cpp"},
            .flags = &.{ "-std=c++17", "-Wall", "-Wextra" },
        });
        static_pool_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const static_pool_exe = b.addExecutable(.{ .name = "test_allocator_pmr_static_pool", .root_module = static_pool_mod });
        integ_step.dependOn(&b.addRunArtifact(static_pool_exe).step);
    }

    // C++ integration test — --cpp-pmr-containers backend flag: proves
    // generated struct fields actually route through zidl::setCppAllocator.
    // Generates its own fresh (non-golden) types.hpp from the shared
    // test/golden/types.idl with the flag on, since the checked-in cpp
    // goldens are generated without it.
    {
        const gen_pmr_cpp = gens.run();
        gen_pmr_cpp.addArgs(&.{ "-b", "cpp", "--cpp-pmr-containers", "-o" });
        const gen_pmr_cpp_dir = gen_pmr_cpp.addOutputDirectoryArg("integ-cpp-pmr-containers");
        gen_pmr_cpp.addFileArg(b.path("test/golden/types.idl"));

        const pmr_containers_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
            .link_libcpp = true,
        });
        pmr_containers_mod.addCSourceFiles(.{
            .files = &.{"test/integration/cpp/test_pmr_containers.cpp"},
            .flags = &.{ "-std=c++17", "-Wall", "-Wextra" },
        });
        pmr_containers_mod.addIncludePath(gen_pmr_cpp_dir);
        pmr_containers_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const pmr_containers_exe = b.addExecutable(.{ .name = "test_pmr_containers", .root_module = pmr_containers_mod });
        integ_step.dependOn(&b.addRunArtifact(pmr_containers_exe).step);
    }

    // Cross-file widening: an operation in plugin.idl declares an imported
    // core::TopicDescription parameter; the generated C++ and Java bindings
    // must convert imported subtypes (core::Topic, core::ContentFilteredTopic)
    // to that view. native.c tags every view and rejects an unconverted
    // handle. The C++ half runs here; the Java half below (needs a JDK).
    const xfw_dir = "test/integration/cross_file_widening";
    const gen_xfw_c = gens.run();
    gen_xfw_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
    const xfw_c_dir = gen_xfw_c.addOutputDirectoryArg("xfw-c");
    gen_xfw_c.addFileArg(b.path(xfw_dir ++ "/core.idl"));
    const gen_xfw_c_ext = gens.run();
    gen_xfw_c_ext.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
    const xfw_c_ext_dir = gen_xfw_c_ext.addOutputDirectoryArg("xfw-c-ext");
    gen_xfw_c_ext.addFileArg(b.path(xfw_dir ++ "/plugin.idl"));
    {
        const gen_cpp_base = gens.run();
        gen_cpp_base.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "--cpp-generate-impl", "-o" });
        const cpp_base_dir = gen_cpp_base.addOutputDirectoryArg("xfw-cpp-base");
        gen_cpp_base.addFileArg(b.path(xfw_dir ++ "/core.idl"));
        const gen_cpp_ext = gens.run();
        gen_cpp_ext.addArgs(&.{ "-b", "cpp", "--generate-interfaces", "--cpp-generate-impl", "-o" });
        const cpp_ext_dir = gen_cpp_ext.addOutputDirectoryArg("xfw-cpp-ext");
        gen_cpp_ext.addFileArg(b.path(xfw_dir ++ "/plugin.idl"));
        const xfw_cpp_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = .Debug,
            .link_libc = true,
            .link_libcpp = true,
        });
        const cpp_flags = &.{ "-std=c++17", "-Wall", "-Werror" };
        xfw_cpp_mod.addCSourceFile(.{ .file = b.path(xfw_dir ++ "/test.cpp"), .flags = cpp_flags });
        xfw_cpp_mod.addCSourceFile(.{ .file = cpp_base_dir.path(b, "core_impl.cpp"), .flags = cpp_flags });
        xfw_cpp_mod.addCSourceFile(.{ .file = cpp_ext_dir.path(b, "plugin_impl.cpp"), .flags = cpp_flags });
        xfw_cpp_mod.addCSourceFile(.{ .file = b.path(xfw_dir ++ "/native.c"), .flags = &.{ "-std=c99", "-Wall", "-Werror" } });
        xfw_cpp_mod.addIncludePath(b.path(xfw_dir));
        xfw_cpp_mod.addIncludePath(cpp_base_dir);
        xfw_cpp_mod.addIncludePath(cpp_ext_dir);
        xfw_cpp_mod.addIncludePath(xfw_c_dir);
        xfw_cpp_mod.addIncludePath(xfw_c_ext_dir);
        xfw_cpp_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
        const xfw_cpp = b.addExecutable(.{ .name = "zidl-cross-file-widening-cpp", .root_module = xfw_cpp_mod });
        integ_step.dependOn(&b.addRunArtifact(xfw_cpp).step);
    }

    // Java integration test — requires javac/java on PATH
    {
        const maybe_javac = b.findProgram(.{ .names = &.{"javac"} });
        const maybe_java = b.findProgram(.{ .names = &.{"java"} });
        if (maybe_javac != null and maybe_java != null) {
            const javac = maybe_javac.?;
            const java = maybe_java.?;
            const java_out = "build-tmp/integ-java";
            const compile_java = javaCommand(b, &.{
                javac,
                "-d",
                java_out,
                "test/golden/java/Types.java",
                "test/integration/java/Test.java",
            }, java_cdr);
            const run_java = javaCommand(b, &.{ java, "-cp", java_out, "Test" }, java_cdr);
            run_java.step.dependOn(&compile_java.step);
            integ_step.dependOn(&run_java.step);

            // Java *entity JNI bridge* integration test — compiles+links the
            // generated `entity_jni.c` (from `--generate-interfaces`) against
            // a hand-written native impl (test/integration/java/entity_native.c)
            // and runs a real Java program through it. This is what catches
            // JNI symbol/signature/marshaling bugs (wrong extern name, missing
            // header include, entity box/unbox, typedef resolution, …) that
            // the pure-data `Test.java` above never exercises, since it never
            // touches `*Impl.java`/the JNI bridge at all.
            const jni_include = findJniIncludeDir(b, java);
            if (jni_include) |jni_inc| {
                // Java half of the @standalone construction test: the same
                // Zig provider, linked into the JNI library. With and without
                // the retire hook: without it, the wrapper alone must keep a
                // released object from being released again.
                for ([_]struct { name: []const u8, gen_args: []const []const u8 }{
                    .{ .name = "integ-java-standalone", .gen_args = &.{ "--handle-retire-hook", "test_retire", "--handle-retire-query", "test_retire_is_retired" } },
                    .{ .name = "integ-java-standalone-no-retire-hook", .gen_args = &.{} },
                }) |variant| {
                    const dir = "test/integration/standalone/";
                    const gen_zig = gens.run();
                    gen_zig.addArgs(&.{ "-b", "zig", "--generate-interfaces", "--zig-generate-c-api", "--no-typesupport", "--no-typeobject-support", "-o" });
                    const zig_dir = gen_zig.addOutputDirectoryArg(b.fmt("{s}-zig", .{variant.name}));
                    gen_zig.addFileArg(b.path(dir ++ "standalone.idl"));
                    const standalone_mod = b.createModule(.{
                        .root_source_file = zig_dir.path(b, "standalone.zig"),
                        .target = target,
                        .imports = &.{ .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
                    });
                    const gen_c = gens.run();
                    gen_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "--no-typesupport", "-o" });
                    const c_dir = gen_c.addOutputDirectoryArg(b.fmt("{s}-c", .{variant.name}));
                    gen_c.addFileArg(b.path(dir ++ "standalone.idl"));
                    const gen_java = gens.run();
                    gen_java.addArgs(&.{ "-b", "java", "--generate-interfaces", "--no-typesupport", "--java-jni-library", "standalone_jni", "--java-jni-onload-hook", "test_on_load" });
                    gen_java.addArgs(variant.gen_args);
                    gen_java.addArg("-o");
                    const java_dir = gen_java.addOutputDirectoryArg(b.fmt("{s}-java", .{variant.name}));
                    gen_java.addFileArg(b.path(dir ++ "standalone.idl"));

                    const jni_mod = b.createModule(.{
                        .root_source_file = b.path(dir ++ "provider.zig"),
                        .target = target,
                        .optimize = .Debug,
                        .link_libc = true,
                        .imports = &.{ .{ .name = "standalone", .module = standalone_mod }, .{ .name = "zidl_bindings", .module = runtimes.bindings } },
                    });
                    jni_mod.addCSourceFile(.{ .file = java_dir.path(b, "standalone_jni.c"), .flags = &.{"-std=c99"} });
                    jni_mod.addCSourceFile(.{ .file = b.path(dir ++ "standalone_stats.c"), .flags = &.{"-std=c99"} });
                    jni_mod.addIncludePath(c_dir);
                    jni_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
                    jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
                    jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
                    const jni_lib = b.addLibrary(.{ .name = "standalone_jni", .linkage = .dynamic, .root_module = jni_mod });

                    const classes = b.fmt("build-tmp/{s}", .{variant.name});
                    const compile = javaCommand(b, &.{ javac, "-d", classes }, java_cdr);
                    compile.addArgs(&.{dir ++ "StandaloneTest.java"});
                    for (&[_][]const u8{ "Standalone.java", "ConditionImpl.java", "EngineImpl.java", "GuardImpl.java", "HolderImpl.java", "RegistryImpl.java" }) |f| {
                        compile.addFileArg(java_dir.path(b, f));
                    }
                    const run = javaCommand(b, &.{ java, "-cp", classes }, java_cdr);
                    run.addPrefixedDirectoryArg("-Djava.library.path=", jni_lib.getEmittedBinDirectory());
                    run.addArg("StandaloneTest");
                    run.step.dependOn(&compile.step);
                    run.step.dependOn(&jni_lib.step);
                    integ_step.dependOn(&run.step);
                }

                const gen_entity_c = gens.run();
                gen_entity_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
                const gen_entity_c_dir = gen_entity_c.addOutputDirectoryArg("integ-java-entity-c");
                gen_entity_c.addFileArg(b.path("test/integration/java/entity.idl"));

                const gen_entity_java = gens.run();
                gen_entity_java.addArgs(&.{
                    "-b",                     "java",
                    "--generate-interfaces",  "--java-jni-library",
                    "entity_jni",             "--handle-retire-hook",
                    "entity_retire",          "--handle-retire-query",
                    "entity_is_retired",      "--listener-failure-report",
                    "entity_listener_failed", "-o",
                });
                const gen_entity_java_dir = gen_entity_java.addOutputDirectoryArg("integ-java-entity-java");
                gen_entity_java.addFileArg(b.path("test/integration/java/entity.idl"));

                const entity_jni_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = .Debug,
                    .link_libc = true,
                });
                entity_jni_mod.addCSourceFile(.{
                    .file = gen_entity_java_dir.path(b, "entity_jni.c"),
                    .flags = &.{"-std=c99"},
                });
                entity_jni_mod.addCSourceFile(.{
                    .file = b.path("test/integration/java/entity_native.c"),
                    .flags = &.{"-std=c99"},
                });
                entity_jni_mod.addIncludePath(gen_entity_c_dir);
                entity_jni_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
                entity_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
                entity_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
                const entity_jni_lib = b.addLibrary(.{
                    .name = "entity_jni",
                    .linkage = .dynamic,
                    .root_module = entity_jni_mod,
                });

                const compile_entity_java = javaCommand(b, &.{ javac, "-d", "build-tmp/integ-java-entity" }, java_cdr);
                compile_entity_java.addArgs(&.{"test/integration/java/EntityTest.java"});
                // The generated .java files live in a fresh per-run output
                // directory (a `LazyPath`) — pass each as its own file arg so
                // Zig's build graph also picks up the dependency on the run
                // step that generates them.
                for (&[_][]const u8{ "Entity.java", "FactoryImpl.java", "WidgetImpl.java", "PartImpl.java", "GearImpl.java", "SpringImpl.java" }) |f| {
                    compile_entity_java.addFileArg(gen_entity_java_dir.path(b, f));
                }

                const run_entity_java = javaCommand(b, &.{ java, "-cp", "build-tmp/integ-java-entity" }, java_cdr);
                run_entity_java.addPrefixedDirectoryArg("-Djava.library.path=", entity_jni_lib.getEmittedBinDirectory());
                run_entity_java.addArg("EntityTest");
                run_entity_java.step.dependOn(&compile_entity_java.step);
                run_entity_java.step.dependOn(&entity_jni_lib.step);
                integ_step.dependOn(&run_entity_java.step);

                // Every string position, as standard UTF-8 on the native side.
                const gen_text_c = gens.run();
                gen_text_c.addArgs(&.{ "-b", "c", "--generate-interfaces", "-o" });
                const text_c_dir = gen_text_c.addOutputDirectoryArg("integ-java-text-c");
                gen_text_c.addFileArg(b.path("test/integration/java/text.idl"));
                const gen_text_java = gens.run();
                gen_text_java.addArgs(&.{ "-b", "java", "--generate-interfaces", "--java-jni-library", "text_jni", "-o" });
                const text_java_dir = gen_text_java.addOutputDirectoryArg("integ-java-text-java");
                gen_text_java.addFileArg(b.path("test/integration/java/text.idl"));

                const text_jni_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = .Debug,
                    .link_libc = true,
                });
                const text_flags = &.{ "-std=c99", "-Wall", "-Werror" };
                text_jni_mod.addCSourceFile(.{ .file = text_java_dir.path(b, "text_jni.c"), .flags = text_flags });
                text_jni_mod.addCSourceFile(.{ .file = text_c_dir.path(b, "text_cdr.c"), .flags = text_flags });
                text_jni_mod.addCSourceFile(.{ .file = b.path("test/integration/java/text_native.c"), .flags = text_flags });
                linkCdr(text_jni_mod, cdr_library);
                text_jni_mod.addIncludePath(text_c_dir);
                text_jni_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
                text_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
                text_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
                const text_jni_lib = b.addLibrary(.{ .name = "text_jni", .linkage = .dynamic, .root_module = text_jni_mod });

                const compile_text_java = javaCommand(b, &.{ javac, "-d", "build-tmp/integ-java-text" }, java_cdr);
                compile_text_java.addArgs(&.{"test/integration/java/TextTest.java"});
                for (&[_][]const u8{ "Text.java", "EchoImpl.java" }) |f| compile_text_java.addFileArg(text_java_dir.path(b, f));
                const run_text_java = javaCommand(b, &.{ java, "-cp", "build-tmp/integ-java-text" }, java_cdr);
                run_text_java.addPrefixedDirectoryArg("-Djava.library.path=", text_jni_lib.getEmittedBinDirectory());
                run_text_java.addArg("TextTest");
                run_text_java.step.dependOn(&compile_text_java.step);
                run_text_java.step.dependOn(&text_jni_lib.step);
                integ_step.dependOn(&run_text_java.step);

                // Java half of the cross-file widening test (see above).
                const gen_xfw_java_base = gens.run();
                gen_xfw_java_base.addArgs(&.{ "-b", "java", "--generate-interfaces", "--java-package", "xfw.core", "--java-jni-library", "xfw_jni", "-o" });
                const xfw_java_base_dir = gen_xfw_java_base.addOutputDirectoryArg("xfw-java-base");
                gen_xfw_java_base.addFileArg(b.path(xfw_dir ++ "/core.idl"));
                const gen_xfw_java_ext = gens.run();
                gen_xfw_java_ext.addArgs(&.{
                    "-b",                    "java",
                    "--generate-interfaces", "--java-package",
                    "xfw.plugin",            "--java-import-package",
                    "core=xfw.core",         "--java-jni-library",
                    "xfw_jni",               "-o",
                });
                const xfw_java_ext_dir = gen_xfw_java_ext.addOutputDirectoryArg("xfw-java-ext");
                gen_xfw_java_ext.addFileArg(b.path(xfw_dir ++ "/plugin.idl"));

                const xfw_jni_mod = b.createModule(.{
                    .root_source_file = null,
                    .target = target,
                    .optimize = .Debug,
                    .link_libc = true,
                });
                xfw_jni_mod.addCSourceFile(.{ .file = xfw_java_base_dir.path(b, "core_jni.c"), .flags = &.{"-std=c99"} });
                xfw_jni_mod.addCSourceFile(.{ .file = xfw_java_ext_dir.path(b, "plugin_jni.c"), .flags = &.{"-std=c99"} });
                xfw_jni_mod.addCSourceFile(.{ .file = b.path(xfw_dir ++ "/native.c"), .flags = &.{"-std=c99"} });
                xfw_jni_mod.addCSourceFile(.{ .file = b.path(xfw_dir ++ "/jni_bootstrap.c"), .flags = &.{"-std=c99"} });
                xfw_jni_mod.addIncludePath(b.path(xfw_dir));
                xfw_jni_mod.addIncludePath(xfw_c_dir);
                xfw_jni_mod.addIncludePath(xfw_c_ext_dir);
                xfw_jni_mod.addIncludePath(b.path("packages/zidl-cdr/include"));
                xfw_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
                xfw_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
                const xfw_jni_lib = b.addLibrary(.{ .name = "xfw_jni", .linkage = .dynamic, .root_module = xfw_jni_mod });

                const compile_xfw_java = javaCommand(b, &.{ javac, "-d", "build-tmp/integ-java-xfw" }, java_cdr);
                compile_xfw_java.addArg(xfw_dir ++ "/CrossFileTest.java");
                for (&[_][]const u8{ "Core.java", "TopicDescriptionImpl.java", "TopicImpl.java", "ContentFilteredTopicImpl.java", "FactoryImpl.java" }) |f| {
                    compile_xfw_java.addFileArg(xfw_java_base_dir.path(b, f));
                }
                for (&[_][]const u8{ "Plugin.java", "TopicImpl.java", "ReaderImpl.java" }) |f| {
                    compile_xfw_java.addFileArg(xfw_java_ext_dir.path(b, f));
                }
                const run_xfw_java = javaCommand(b, &.{ java, "-cp", "build-tmp/integ-java-xfw" }, java_cdr);
                run_xfw_java.addPrefixedDirectoryArg("-Djava.library.path=", xfw_jni_lib.getEmittedBinDirectory());
                run_xfw_java.addArg("CrossFileTest");
                run_xfw_java.step.dependOn(&compile_xfw_java.step);
                run_xfw_java.step.dependOn(&xfw_jni_lib.step);
                integ_step.dependOn(&run_xfw_java.step);
            } else {
                // A missing optional JDK header is a skip, not a configure-time
                // warning during every install/test or consuming build.
                const skipped = b.step("skip-java-jni", "Skip optional Java JNI tests: jni.h not found");
                integ_step.dependOn(skipped);
            }
        } else {
            const skipped = b.step("skip-java-integration", "Skip optional Java integration tests: javac/java not found");
            integ_step.dependOn(skipped);
        }
    }

    // ── interop-test ──────────────────────────────────────────────────────────
    // Runs the Zig CDR interop tests against committed byte vectors.
    // Expected bytes are hardcoded in zig_interop_test.zig — no Cyclone DDS needed.
    // To regenerate the byte vectors after changing types.idl or cyclone_dump.c,
    // run: make -C interop regen CYCLONE=/path/to/cyclonedds
    const interop_step = b.step("interop-test", "Run Zig CDR interop tests (no Cyclone required)");
    const interop_tests = b.addTest(.{
        .name = "zidl-interop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("interop/zig_interop_test.zig"),
            .target = target,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "zidl_cdr", .module = runtimes.codec }, .{ .name = "zidl_bindings", .module = runtimes.bindings },
            },
        }),
    });
    interop_step.dependOn(&b.addRunArtifact(interop_tests).step);

    // ── emit-tests: build all test binaries to zig-out/tests/ for kcov ───────
    const emit_tests_step = b.step("emit-tests", "Build test binaries for kcov coverage analysis");
    if (typesupport_emit) |emit| emit_tests_step.dependOn(emit);
    emit_tests_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    // kcov instrumentation crashes with the default x86 backend's debug
    // information (reproduced in lexer tests). LLVM works with stock libdw;
    // ordinary builds retain their default backend.
    if (coverage) {
        for ([_]*std.Build.Step.Compile{ exe, mod_tests, exe_tests, zig_integration_tests, interop_tests, authoring_test }) |tests| {
            tests.use_llvm = true;
        }
    }
    emit_tests_step.dependOn(&b.addInstallArtifact(mod_tests, .{ .dest_dir = .{ .override = .{ .custom = "tests" } } }).step);
    emit_tests_step.dependOn(&b.addInstallArtifact(exe_tests, .{ .dest_dir = .{ .override = .{ .custom = "tests" } } }).step);
    emit_tests_step.dependOn(&b.addInstallArtifact(zig_integration_tests, .{ .dest_dir = .{ .override = .{ .custom = "tests" } } }).step);
    emit_tests_step.dependOn(&b.addInstallArtifact(authoring_test, .{ .dest_dir = .{ .override = .{ .custom = "tests" } } }).step);
    emit_tests_step.dependOn(&b.addInstallArtifact(interop_tests, .{ .dest_dir = .{ .override = .{ .custom = "tests" } } }).step);
}

// Instrumented archives require the final executable to link the same runtime.
fn linkCdr(module: *std.Build.Module, library: *std.Build.Step.Compile) void {
    module.sanitize_thread = library.root_module.sanitize_thread;
    module.linkLibrary(library);
}
