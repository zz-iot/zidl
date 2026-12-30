//! zidl CLI — IDL 4.2 compiler driver.
//!
//! Usage:
//!   zidl [options] <file.idl> [<file.idl>…]
//!
//! Options:
//!   -b <lang>                      Backend language: c (default), cpp, java, python, rust, zig
//!   -o <dir>                       Output directory (default: .)
//!   -I <dir>                       Add include search path (repeatable)
//!   -D <M>[=V]                     Define preprocessor macro (repeatable)
//!   -E                             Preprocess only; emit expanded IDL
//!
//!   --default-extensibility <ext>  Default extensibility when no @extensibility present
//!                                  (default: final, per IDL4 §8.3.1) (all backends)
//!   --generate-views               Emit zero-copy view and builder types for structs (C, C++, Zig)
//!   --generate-interfaces          Emit binding layer for IDL interface declarations (all backends)
//!   --no-typeobject-support        Suppress XTypes TypeObjects and TypeInformation
//!   --no-typesupport               Suppress CDR serialize/deserialize (all backends)
//!   --profile <full|xrce>          Target profile: full (default) or xrce (all backends)
//!                                    xrce: XCDR1 only, @final types, bounded sequences/strings
//!   --single-file                  Single monolithic output file — default (all backends)
//!   --split-files                  One file per type (C/C++/Java) or per module (Zig) (all backends)
//!   --type-prefix <pfx>            Prefix for all generated type names (all backends)
//!
//!   --c-export-macro <macro>       DLL export macro for function declarations (C, C++ backends) and C's TypeObject arrays
//!   --c-extern-c                   Wrap header in extern "C" {} (C backend)
//!   --c-header-guard-prefix <pfx>  Prefix for include guard macros (C, C++ backends)
//!   --c-no-free                    Suppress {Type}_free() -- prototype and body (C backend)
//!   --c-pragma-once                Use #pragma once instead of #ifndef guards (C, C++ backends)
//!   --cpp-namespace <ns>           Wrap all output in an outer namespace (C++ backend)
//!   --cpp-impl-override <Interface>=<Class>  Construct/cast against <Class> instead of the
//!                                  default impl for <Interface> (C++ backend, --cpp-generate-impl)
//!   --cpp-impl-include <header>    Extra #include for a --cpp-impl-override class (C++ backend)
//!
//!   --handle-retire-query <name>   Optional int name(void*) logical retirement query.
//!   --listener-failure-report <name>  Provider function bool name(int reason) a listener
//!                                  bridge calls when its listener throws (1) or its
//!                                  arguments cannot be built (2) (C++ --cpp-generate-impl, Java)
//!   --handle-retire-hook <name>    Provider functions <name>_observe/_unobserve reporting freed
//!                                  entity handles (C++ --cpp-generate-impl, Java)
//!
//!   --java-jni-library <name>      System.loadLibrary() name for JNI impls (Java backend)
//!   --java-jni-onload-hook <name>  Provider function the generated JNI_OnLoad calls (Java backend)
//!   --java-jni-cdr-allocator       JNI glue allocates through zidl_cdr_alloc (Java backend)
//!   --java-package <pkg>           Package prefix, e.g. com.example (Java backend)
//!   --java-import-package <Mod>=<pkg>  Java package of an imported module's own output, if not this file's own --java-package (Java backend, repeatable)
//!
//!   --zig-generate-c-api           Emit pub export fn callconv(.c) wrappers for C free-function API (Zig backend)
//!   --zig-provider-module <name>   Module whose zidl_provider implements @static and @constructor operations in Zig (Zig backend)
//!   --zig-idiomatic-enums          Generate lowercase snake_case enum tags (e.g. .durability_volatile) (Zig backend)
//!   --zig-generate-toml-config     Emit applyToml(alloc, table: anytype) !void per struct (Zig backend)
//!   --zig-generate-authoring       Emit strict presence-aware decoding (Zig backend)
//!   --zig-pl-cdr                   Generate PL_CDR functions for @mutable types (Zig backend)
//!   --cdr-fast <list>              Encodings with fast CDR instances: xcdr1-le,xcdr2-le (default both) or none (Zig backend)
//!
//!   -h, --help                     Show this help
//!   -v, --version                  Show version
//!
//! Drives the full pipeline per input file:
//!   preprocessor → lexer → parser → semantic analysis → IR → backend

const std = @import("std");
const Io = std.Io;
const zidl = @import("zidl");
const build_options = @import("build_options");

const version_string = build_options.version_string;

// ── CLI ───────────────────────────────────────────────────────────────────────

const Opts = struct {
    backend: []const u8 = "c",
    output_dir: []const u8 = ".",
    include_paths: std.ArrayListUnmanaged([]const u8) = .empty,
    defines: std.ArrayListUnmanaged([]const u8) = .empty,
    preprocess_only: bool = false,
    no_typesupport: bool = false,
    no_typeobject_support: bool = false,
    zig_typesupport_library: bool = false,
    generate_interfaces: bool = false,
    header_guard_prefix: []const u8 = "",
    type_prefix: []const u8 = "",
    export_macro: []const u8 = "",
    profile: zidl.backend.Profile = .full,
    java_package: []const u8 = "",
    python_package: []const u8 = "",
    python_c_module: []const u8 = "",
    python_init_hook: []const u8 = "",
    python_c_api_cdr_allocator: bool = false,
    python_import_packages: std.ArrayListUnmanaged([]const u8) = .empty,
    rust_module: []const u8 = "",
    rust_c_api_cdr_allocator: bool = false,
    rust_import_modules: std.ArrayListUnmanaged([]const u8) = .empty,
    default_extensibility: zidl.ir.Extensibility = .final,
    jni_library: []const u8 = "zidl_dds_jni",
    java_jni_onload_hook: []const u8 = "",
    java_jni_cdr_allocator: bool = false,
    handle_retire_hook: []const u8 = "",
    /// Optional int query(void *handle); requires a retire hook.
    handle_retire_query: []const u8 = "",
    listener_failure_report: []const u8 = "",
    cdr_fast_xcdr1: bool = true,
    cdr_fast_xcdr2: bool = true,
    split_files: bool = false,
    pragma_once: bool = false,
    extern_c: bool = false,
    cpp_namespace: []const u8 = "",
    pl_cdr: bool = false,
    generate_views: bool = false,
    java_import_packages: std.ArrayListUnmanaged([]const u8) = .empty,
    zig_generate_c_api: bool = false,
    zig_generate_c_api_cdr_allocator: bool = false,
    zig_provider_module: []const u8 = "",
    zig_idiomatic_enums: bool = false,
    zig_generate_toml_config: bool = false,
    zig_generate_authoring: bool = false,
    cpp_generate_impl: bool = false,
    cpp_pmr_containers: bool = false,
    cpp_impl_overrides: std.ArrayListUnmanaged([]const u8) = .empty,
    cpp_impl_includes: std.ArrayListUnmanaged([]const u8) = .empty,
    c_no_free: bool = false,
    preprocess_timestamp_seconds: ?u64 = null,
    audit_lifecycle: bool = false,
    plugins: std.ArrayListUnmanaged([]const u8) = .empty,
    plugin_paths: std.ArrayListUnmanaged([]const u8) = .empty,
    plugin_opts: std.ArrayListUnmanaged([]const u8) = .empty,
    plugin_only: bool = false,
    dump_plugin_request: bool = false,
    inputs: std.ArrayListUnmanaged([]const u8) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    // Stdout writer for -E output.
    var out_buf: [4096]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const stdout = &stdout_fw.interface;

    // Stderr writer for diagnostics.
    var err_buf: [256]u8 = undefined;
    var stderr_fw: Io.File.Writer = .init(.stderr(), io, &err_buf);
    const stderr = &stderr_fw.interface;

    if (args.len < 2) {
        try printUsage(stderr);
        std.process.exit(1);
    }

    var opts = Opts{};
    var i: usize = 1;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try printUsage(stderr);
            return;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            try stdout.print("{s}\n", .{version_string});
            try stdout.flush();
            return;
        } else if (std.mem.eql(u8, arg, "-E")) {
            opts.preprocess_only = true;
        } else if (std.mem.eql(u8, arg, "--no-typesupport")) {
            opts.no_typesupport = true;
        } else if (std.mem.eql(u8, arg, "--experimental-typesupport-library")) {
            opts.zig_typesupport_library = true;
        } else if (std.mem.eql(u8, arg, "--no-typeobject-support")) {
            opts.no_typeobject_support = true;
        } else if (std.mem.eql(u8, arg, "--generate-interfaces")) {
            opts.generate_interfaces = true;
        } else if (std.mem.eql(u8, arg, "--cpp-generate-impl")) {
            opts.cpp_generate_impl = true;
        } else if (std.mem.eql(u8, arg, "--cpp-pmr-containers")) {
            opts.cpp_pmr_containers = true;
        } else if (std.mem.eql(u8, arg, "--cpp-impl-override")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --cpp-impl-override requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            try opts.cpp_impl_overrides.append(arena, args[i]);
        } else if (std.mem.eql(u8, arg, "--cpp-impl-include")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --cpp-impl-include requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            try opts.cpp_impl_includes.append(arena, args[i]);
        } else if (std.mem.eql(u8, arg, "--c-no-free")) {
            opts.c_no_free = true;
        } else if (std.mem.eql(u8, arg, "-b")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: -b requires a language argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.backend = args[i];
        } else if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: -o requires a directory argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.output_dir = args[i];
        } else if (std.mem.eql(u8, arg, "-I")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: -I requires a directory argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            try opts.include_paths.append(arena, args[i]);
        } else if (std.mem.eql(u8, arg, "-D")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: -D requires a macro argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            try opts.defines.append(arena, args[i]);
        } else if (std.mem.startsWith(u8, arg, "-I")) {
            try opts.include_paths.append(arena, arg[2..]);
        } else if (std.mem.startsWith(u8, arg, "-D")) {
            try opts.defines.append(arena, arg[2..]);
        } else if (std.mem.eql(u8, arg, "--c-header-guard-prefix")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --c-header-guard-prefix requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.header_guard_prefix = args[i];
        } else if (std.mem.eql(u8, arg, "--type-prefix")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --type-prefix requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.type_prefix = args[i];
        } else if (std.mem.eql(u8, arg, "--c-export-macro")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --c-export-macro requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.export_macro = args[i];
        } else if (std.mem.eql(u8, arg, "--profile")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --profile requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            const profile_name = args[i];
            if (std.mem.eql(u8, profile_name, "xrce")) {
                opts.profile = .xrce;
            } else if (std.mem.eql(u8, profile_name, "full")) {
                opts.profile = .full;
            } else {
                try stderr.print("error: unknown profile '{s}'; supported: full, xrce\n", .{profile_name});
                try stderr.flush();
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--handle-retire-hook")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --handle-retire-hook requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.handle_retire_hook = args[i];
        } else if (std.mem.eql(u8, arg, "--listener-failure-report")) {
            opts.listener_failure_report = try optionValue(args, &i, stderr);
        } else if (std.mem.eql(u8, arg, "--cdr-fast")) {
            const set = try parseCdrFast(try optionValue(args, &i, stderr), stderr);
            opts.cdr_fast_xcdr1 = set[0];
            opts.cdr_fast_xcdr2 = set[1];
        } else if (std.mem.eql(u8, arg, "--handle-retire-query")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --handle-retire-query requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.handle_retire_query = args[i];
        } else if (std.mem.eql(u8, arg, "--java-jni-onload-hook")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --java-jni-onload-hook requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.java_jni_onload_hook = args[i];
        } else if (std.mem.eql(u8, arg, "--java-jni-cdr-allocator")) {
            // See interface.Options.java_jni_cdr_allocator's doc comment.
            opts.java_jni_cdr_allocator = true;
        } else if (std.mem.eql(u8, arg, "--java-jni-library")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --java-jni-library requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.jni_library = args[i];
        } else if (std.mem.eql(u8, arg, "--java-package")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --java-package requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.java_package = args[i];
        } else if (std.mem.eql(u8, arg, "--java-import-package")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --java-import-package requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            try opts.java_import_packages.append(arena, args[i]);
        } else if (std.mem.eql(u8, arg, "--python-package")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --python-package requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.python_package = args[i];
        } else if (std.mem.eql(u8, arg, "--python-c-module")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --python-c-module requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.python_c_module = args[i];
        } else if (std.mem.eql(u8, arg, "--python-init-hook")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --python-init-hook requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.python_init_hook = args[i];
        } else if (std.mem.eql(u8, arg, "--python-c-api-cdr-allocator")) {
            opts.python_c_api_cdr_allocator = true;
        } else if (std.mem.eql(u8, arg, "--python-import-package")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --python-import-package requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            try opts.python_import_packages.append(arena, args[i]);
        } else if (std.mem.eql(u8, arg, "--rust-module")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --rust-module requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.rust_module = args[i];
        } else if (std.mem.eql(u8, arg, "--rust-c-api-cdr-allocator")) {
            opts.rust_c_api_cdr_allocator = true;
        } else if (std.mem.eql(u8, arg, "--rust-import-module")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --rust-import-module requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            try opts.rust_import_modules.append(arena, args[i]);
        } else if (std.mem.eql(u8, arg, "--split-files")) {
            opts.split_files = true;
        } else if (std.mem.eql(u8, arg, "--single-file")) {
            opts.split_files = false;
        } else if (std.mem.eql(u8, arg, "--plugin")) {
            try opts.plugins.append(arena, try optionValue(args, &i, stderr));
        } else if (std.mem.eql(u8, arg, "--plugin-path")) {
            try opts.plugin_paths.append(arena, try optionValue(args, &i, stderr));
        } else if (std.mem.eql(u8, arg, "--plugin-opt")) {
            try opts.plugin_opts.append(arena, try optionValue(args, &i, stderr));
        } else if (std.mem.eql(u8, arg, "--plugin-only")) {
            opts.plugin_only = true;
        } else if (std.mem.eql(u8, arg, "--dump-plugin-request")) {
            opts.dump_plugin_request = true;
        } else if (std.mem.eql(u8, arg, "--generate-views")) {
            opts.generate_views = true;
        } else if (std.mem.eql(u8, arg, "--zig-pl-cdr")) {
            opts.pl_cdr = true;
        } else if (std.mem.eql(u8, arg, "--zig-generate-c-api")) {
            opts.zig_generate_c_api = true;
        } else if (std.mem.eql(u8, arg, "--zig-provider-module")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --zig-provider-module requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.zig_provider_module = args[i];
        } else if (std.mem.eql(u8, arg, "--zig-generate-c-api-cdr-allocator")) {
            // Opt-in: see interface.Options.zig_generate_c_api_cdr_allocator's
            // doc comment. Requires --zig-generate-c-api; ignored (harmless,
            // not an error) if that flag isn't also passed, since the
            // preamble that would use this is only ever emitted when it is.
            opts.zig_generate_c_api_cdr_allocator = true;
        } else if (std.mem.eql(u8, arg, "--audit-lifecycle")) {
            // Diagnostic-only: runs the generated-class-lifecycle
            // classification sweep (see
            // zzdds/docs/design/generated-class-lifecycle-design.md, queue
            // item 4) against the built IR and prints a Markdown table
            // instead of generating any backend output. `-b` is still
            // required by argument parsing but its value is irrelevant here.
            opts.audit_lifecycle = true;
        } else if (std.mem.eql(u8, arg, "--zig-idiomatic-enums")) {
            opts.zig_idiomatic_enums = true;
        } else if (std.mem.eql(u8, arg, "--zig-generate-authoring")) {
            opts.zig_generate_authoring = true;
        } else if (std.mem.eql(u8, arg, "--zig-generate-toml-config")) {
            opts.zig_generate_toml_config = true;
        } else if (std.mem.eql(u8, arg, "--c-pragma-once")) {
            opts.pragma_once = true;
        } else if (std.mem.eql(u8, arg, "--c-extern-c")) {
            opts.extern_c = true;
        } else if (std.mem.eql(u8, arg, "--cpp-namespace")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --cpp-namespace requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            opts.cpp_namespace = args[i];
        } else if (std.mem.eql(u8, arg, "--default-extensibility")) {
            i += 1;
            if (i >= args.len) {
                try stderr.print("error: --default-extensibility requires an argument\n", .{});
                try stderr.flush();
                std.process.exit(1);
            }
            const ext_name = args[i];
            if (std.mem.eql(u8, ext_name, "final")) {
                opts.default_extensibility = .final;
            } else if (std.mem.eql(u8, ext_name, "appendable")) {
                opts.default_extensibility = .appendable;
            } else if (std.mem.eql(u8, ext_name, "mutable")) {
                opts.default_extensibility = .mutable;
            } else {
                try stderr.print(
                    "error: unknown extensibility '{s}'; supported: final, appendable, mutable\n",
                    .{ext_name},
                );
                try stderr.flush();
                std.process.exit(1);
            }
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try stderr.print("error: unknown option: {s}\n", .{arg});
            try stderr.flush();
            std.process.exit(1);
        } else {
            try opts.inputs.append(arena, arg);
        }
        i += 1;
    }

    if (opts.inputs.items.len == 0) {
        try stderr.print("error: no input files\n", .{});
        try stderr.flush();
        std.process.exit(1);
    }

    opts.preprocess_timestamp_seconds = sourceDateEpochFromEnv(init.environ_map) catch {
        try stderr.print("error: SOURCE_DATE_EPOCH must be a non-negative decimal Unix timestamp\n", .{});
        try stderr.flush();
        std.process.exit(1);
    };

    // Resolve backend.
    const backend_opt = try zidl.backend.findByLanguageId(arena, opts.backend);
    if (backend_opt == null) {
        try stderr.print("error: unknown backend '{s}'; supported: c, cpp, java, python, rust, zig\n", .{opts.backend});
        try stderr.flush();
        std.process.exit(1);
    }
    var be = backend_opt.?;
    defer be.deinit();

    // Process each input file.
    var had_error = false;
    for (opts.inputs.items) |input_path| {
        var diagnostic: Io.Writer.Allocating = .init(arena);
        defer diagnostic.deinit();
        processFile(
            arena,
            io,
            input_path,
            &opts,
            &be,
            &diagnostic.writer,
            stdout,
            stderr,
        ) catch |err| {
            const detail = diagnostic.written();
            try stderr.print("error: {s}: {s}\n", .{ input_path, if (detail.len == 0) @errorName(err) else detail });
            try stderr.flush();
            had_error = true;
        };
        if (opts.dump_plugin_request) break;
    }

    if (had_error) {
        std.process.exit(1);
    }
}

// ── Per-file pipeline ─────────────────────────────────────────────────────────

const ImportLoader = struct {
    alloc: std.mem.Allocator,
    opts: *const Opts,
    stderr: *Io.Writer,
    // A null entry is still on the active import stack.
    loaded: std.StringHashMapUnmanaged(?*const zidl.semantic.Scope) = .empty,
    stack: std.ArrayListUnmanaged([]const u8) = .empty,
    units: std.ArrayListUnmanaged(zidl.ir.ImportedUnit) = .empty,

    fn canonicalPath(self: *ImportLoader, path: []const u8) ![]const u8 {
        const io = Io.Threaded.global_single_threaded.io();
        return try Io.Dir.cwd().realPathFileAlloc(io, path, self.alloc);
    }

    fn preload(self: *ImportLoader, path: []const u8, ast_spec: *const zidl.ast.Specification, analyzer: *zidl.semantic.Analyzer) anyerror!void {
        for (ast_spec.definitions) |*adef| {
            const imp = switch (adef.kind) {
                .import_dcl => |*i| i,
                else => continue,
            };
            const import_path = switch (imp.scope) {
                .string_literal => |s| s,
                .scoped_name => continue, // error emitted by analyzer below
            };

            try analyzer.preloadScope(try self.load(path, import_path));
        }
    }

    fn load(self: *ImportLoader, path: []const u8, import_path: []const u8) anyerror!*const zidl.semantic.Scope {
        const ialloc = self.alloc;
        const opts = self.opts;
        const stderr = self.stderr;
        // Resolve the import path: alongside the input file first, then -I dirs.
        const resolved_path = blk: {
            const dir = std.fs.path.dirname(path) orelse ".";
            const by_dir = try std.fs.path.join(ialloc, &.{ dir, import_path });
            if (fileExists(by_dir)) break :blk by_dir;
            for (opts.include_paths.items) |inc| {
                const by_inc = try std.fs.path.join(ialloc, &.{ inc, import_path });
                if (fileExists(by_inc)) break :blk by_inc;
            }
            try stderr.print("error: '{s}': imported file '{s}' not found\n", .{ path, import_path });
            try stderr.flush();
            return error.ImportNotFound;
        };

        const canonical = try self.canonicalPath(resolved_path);
        const entry = try self.loaded.getOrPut(ialloc, canonical);
        if (entry.found_existing) {
            if (entry.value_ptr.*) |scope| return scope;
            try stderr.print("error: import cycle: ", .{});
            for (self.stack.items) |item| try stderr.print("{s} -> ", .{item});
            try stderr.print("{s}\n", .{resolved_path});
            try stderr.flush();
            return error.ImportCycle;
        }
        entry.value_ptr.* = null;
        try self.stack.append(ialloc, resolved_path);
        defer _ = self.stack.pop();

        // Preprocess the imported file.
        var sub_pp_diags = zidl.preprocessor.Diagnostics.init(ialloc);
        var sub_pp = zidl.preprocessor.Preprocessor.initWithOptions(
            ialloc,
            zidl.preprocessor.FileLoader.fileSystem(),
            .{ .diagnostics = &sub_pp_diags, .build_timestamp_seconds = opts.preprocess_timestamp_seconds },
        );
        for (opts.defines.items) |def_str| {
            const eq_pos = std.mem.indexOf(u8, def_str, "=");
            const def_name = if (eq_pos) |e| def_str[0..e] else def_str;
            const def_val = if (eq_pos) |e| def_str[e + 1 ..] else "1";
            try sub_pp.predefine(def_name, def_val);
        }
        for (opts.include_paths.items) |inc| try sub_pp.addIncludePath(inc);
        const sub_pp_result = try sub_pp.process(resolved_path);
        if (sub_pp.errors.items.len > 0) {
            for (sub_pp.errors.items) |e| try stderr.print("{s}\n", .{e});
            try stderr.flush();
            return error.PreprocessorError;
        }

        // Parse + analyze the imported file in the import arena.
        var sub_parser = zidl.parser.Parser.init(sub_pp_result.source, ialloc);
        const sub_ast = sub_parser.parseSpecification() catch |err| {
            for (sub_parser.diags.items) |d| try printLocated(stderr, sub_pp_result, d.span.start.offset, "error", d.message);
            try stderr.flush();
            return err;
        };
        const sub_az = try ialloc.create(zidl.semantic.Analyzer);
        sub_az.* = try zidl.semantic.Analyzer.init(ialloc);
        try self.preload(resolved_path, &sub_ast, sub_az);
        try sub_az.analyze(&sub_ast);
        if (sub_az.diagnostics.items.len > 0) {
            for (sub_az.diagnostics.items) |diag| try printSemanticDiagnostic(stderr, sub_pp_result, diag);
            for (sub_az.diagnostics.items) |diag| {
                if (diag.severity == .err) {
                    try stderr.flush();
                    return error.SemanticError;
                }
            }
            try stderr.flush();
        }
        const ast_copy = try ialloc.create(zidl.ast.Specification);
        ast_copy.* = sub_ast;
        try self.units.append(ialloc, .{
            .ast_spec = ast_copy,
            .scope = sub_az.global_scope,
            .stem = std.fs.path.stem(import_path),
        });
        self.loaded.getPtr(canonical).?.* = sub_az.global_scope;
        return sub_az.global_scope;
    }
};

fn processFile(
    alloc: std.mem.Allocator,
    io: Io,
    path: []const u8,
    opts: *const Opts,
    be: *zidl.backend.Backend,
    diagnostic: *Io.Writer,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    // ── Phase 1: Preprocess ──────────────────────────────────────────────────
    var pp_diagnostics = zidl.preprocessor.Diagnostics.init(alloc);
    defer pp_diagnostics.deinit();

    var pp = zidl.preprocessor.Preprocessor.initWithOptions(
        alloc,
        zidl.preprocessor.FileLoader.fileSystem(),
        .{
            .diagnostics = &pp_diagnostics,
            .build_timestamp_seconds = opts.preprocess_timestamp_seconds,
        },
    );
    defer pp.deinit();

    // Apply -D defines.
    for (opts.defines.items) |def| {
        const eq = std.mem.indexOf(u8, def, "=");
        const name = if (eq) |e| def[0..e] else def;
        const value = if (eq) |e| def[e + 1 ..] else "1";
        try pp.predefine(name, value);
    }

    // Apply -I include paths.
    for (opts.include_paths.items) |inc| {
        try pp.addIncludePath(inc);
    }

    const pp_result = try pp.process(path);
    defer pp_result.deinit(alloc);

    for (pp_diagnostics.items.items) |diag| {
        try printPreprocessorDiagnostic(stderr, pp_result, diag);
    }

    if (pp.errors.items.len > 0) {
        for (pp.errors.items) |e| {
            try stderr.print("{s}\n", .{e});
        }
        return error.PreprocessorError;
    }

    if (opts.preprocess_only) {
        try stdout.print("{s}", .{pp_result.source});
        try stdout.flush();
        return;
    }

    // ── Phase 2: Parse ───────────────────────────────────────────────────────
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();

    var parser = zidl.parser.Parser.init(pp_result.source, ast_arena.allocator());
    const ast_spec = parser.parseSpecification() catch |err| {
        for (parser.diags.items) |d| try printLocated(stderr, pp_result, d.span.start.offset, "error", d.message);
        try stderr.flush();
        return err;
    };

    // Keep dependency ASTs and scopes alive through IR construction.
    var import_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer import_arena.deinit();
    const ialloc = import_arena.allocator();
    var imports: ImportLoader = .{ .alloc = ialloc, .opts = opts, .stderr = stderr };

    var analyzer = try zidl.semantic.Analyzer.init(alloc);
    defer analyzer.deinit();
    for (ast_spec.definitions) |def| {
        if (def.kind != .import_dcl or def.kind.import_dcl.scope != .string_literal) continue;
        try imports.loaded.put(ialloc, try imports.canonicalPath(path), null);
        try imports.stack.append(ialloc, path);
        try imports.preload(path, &ast_spec, &analyzer);
        break;
    }

    try analyzer.analyze(&ast_spec);

    if (analyzer.diagnostics.items.len > 0) {
        for (analyzer.diagnostics.items) |diag| try printSemanticDiagnostic(stderr, pp_result, diag);
        // Check for errors (not just warnings).
        for (analyzer.diagnostics.items) |diag| {
            if (diag.severity == .err) {
                return error.SemanticError;
            }
        }
    }

    // ── Phase 4: Build IR ────────────────────────────────────────────────────
    // import_arena (and sub-analyzers) remain alive here — scope pointers
    // inside preloaded symbols borrow from them until ir.build() returns.
    var import_module_names: std.ArrayListUnmanaged([]const u8) = .empty;
    var import_module_stems: std.ArrayListUnmanaged([]const u8) = .empty;
    var seen_modules: std.StringHashMapUnmanaged(void) = .empty;
    for (imports.units.items) |unit| {
        for (unit.ast_spec.definitions) |def| {
            if (def.kind != .module) continue;
            const name = def.kind.module.name;
            if ((try seen_modules.getOrPut(ialloc, name)).found_existing) continue;
            try import_module_names.append(ialloc, name);
            try import_module_stems.append(ialloc, unit.stem);
        }
    }
    // The Java and C++ backends implement an interface's inherited
    // operations, including those of a base declared in an imported file, so
    // they need that base's real member list — see
    // `buildWithImportedUnits`'s `fill_entity_bases` doc. Every other backend
    // keeps the reset.
    const fill_entity_bases = std.mem.eql(u8, opts.backend, "java") or std.mem.eql(u8, opts.backend, "cpp") or std.mem.eql(u8, opts.backend, "python") or std.mem.eql(u8, opts.backend, "rust");
    var ir_spec = try zidl.ir.buildWithImportedUnits(
        alloc,
        &ast_spec,
        analyzer.global_scope,
        import_module_names.items,
        imports.units.items,
        import_module_stems.items,
        fill_entity_bases,
    );
    defer ir_spec.deinit();

    for (ir_spec.warnings) |w| {
        try stderr.print("{s}\n", .{w});
        try stderr.flush();
    }

    // ── Phase 4a: lifecycle-classification audit (diagnostic, no codegen) ───
    if (opts.audit_lifecycle) {
        const findings = try zidl.backend.lifecycle_audit.sweep(alloc, &ir_spec);
        defer alloc.free(findings);
        try zidl.backend.lifecycle_audit.printMarkdownTable(stdout, findings);
        try stdout.flush();
        return;
    }

    // ── Phase 4b: XRCE profile validation ───────────────────────────────────
    if (opts.profile == .xrce) {
        try zidl.backend.validateXrce(&ir_spec, stderr);
    }

    // Types the generated TypeObject constants leave out.
    if (emitsTypeObjects(opts)) {
        try zidl.xtypes.warnUndescribable(alloc, ir_spec.items, stderr);
        try stderr.flush();
    }

    if (opts.zig_typesupport_library and (!std.mem.eql(u8, opts.backend, "zig") or opts.profile != .full or opts.split_files or opts.no_typesupport or opts.no_typeobject_support or opts.pl_cdr or opts.type_prefix.len != 0 or opts.zig_idiomatic_enums or opts.default_extensibility != .final))
        return error.TypesupportLibraryIncompatibleOptions;

    if (opts.cpp_generate_impl and opts.split_files and std.mem.eql(u8, opts.backend, "cpp")) {
        try stderr.print("error: --cpp-generate-impl does not support --split-files yet\n", .{});
        try stderr.flush();
        std.process.exit(1);
    }

    // ── Phase 5: Code generation ─────────────────────────────────────────────
    if (opts.output_dir.len > 0 and !std.mem.eql(u8, opts.output_dir, ".")) {
        const _io = std.Io.Threaded.global_single_threaded.io();
        try Io.Dir.cwd().createDirPath(_io, opts.output_dir);
    }
    const stem = std.fs.path.stem(path);

    const gen_opts = zidl.backend.Options{
        .output_dir = opts.output_dir,
        .input_stem = stem,
        .no_typesupport = opts.no_typesupport,
        .zig_typesupport_library = opts.zig_typesupport_library,
        .no_typeobject_support = opts.no_typeobject_support or opts.profile == .xrce,
        .generate_interfaces = opts.generate_interfaces,
        .header_guard_prefix = opts.header_guard_prefix,
        .type_prefix = opts.type_prefix,
        .export_macro = opts.export_macro,
        .profile = opts.profile,
        .java_package = opts.java_package,
        .python_package = opts.python_package,
        .python_c_module = opts.python_c_module,
        .python_init_hook = opts.python_init_hook,
        .python_c_api_cdr_allocator = opts.python_c_api_cdr_allocator,
        .python_import_packages = opts.python_import_packages.items,
        .rust_module = opts.rust_module,
        .rust_c_api_cdr_allocator = opts.rust_c_api_cdr_allocator,
        .rust_import_modules = opts.rust_import_modules.items,
        .default_extensibility = opts.default_extensibility,
        .jni_library = opts.jni_library,
        .java_jni_onload_hook = opts.java_jni_onload_hook,
        .java_jni_cdr_allocator = opts.java_jni_cdr_allocator,
        .handle_retire_hook = opts.handle_retire_hook,
        .handle_retire_query = opts.handle_retire_query,
        .listener_failure_report = opts.listener_failure_report,
        .cdr_fast_xcdr1 = opts.cdr_fast_xcdr1,
        .cdr_fast_xcdr2 = opts.cdr_fast_xcdr2,
        .split_files = opts.split_files,
        .pragma_once = opts.pragma_once,
        .extern_c = opts.extern_c,
        .cpp_namespace = opts.cpp_namespace,
        .pl_cdr = opts.pl_cdr,
        .zig_generate_c_api = opts.zig_generate_c_api,
        .zig_generate_c_api_cdr_allocator = opts.zig_generate_c_api_cdr_allocator,
        .zig_provider_module = opts.zig_provider_module,
        .zig_idiomatic_enums = opts.zig_idiomatic_enums,
        .zig_generate_toml_config = opts.zig_generate_toml_config,
        .zig_generate_authoring = opts.zig_generate_authoring,
        .generate_views = opts.generate_views,
        .java_import_packages = opts.java_import_packages.items,
        .cpp_generate_impl = opts.cpp_generate_impl,
        .cpp_pmr_containers = opts.cpp_pmr_containers,
        .cpp_impl_overrides = opts.cpp_impl_overrides.items,
        .cpp_impl_includes = opts.cpp_impl_includes.items,
        .c_no_free = opts.c_no_free,
    };
    if (opts.dump_plugin_request) {
        const hinted_core_files: []const []const u8 = if (opts.plugin_only)
            &.{}
        else
            try zidl.plugin.protocol.inferCoreFiles(alloc, opts.backend, stem, gen_opts);
        const plugin_name = if (opts.plugins.items.len > 0) opts.plugins.items[0] else "";
        const popts = try collectPluginOptions(alloc, opts.plugin_opts.items, plugin_name);
        const req_json = try zidl.plugin.protocol.serializeRequest(alloc, .{
            .zidl_version = version_string,
            .language = opts.backend,
            .input_stem = stem,
            .input_path = path,
            .options = gen_opts,
            .plugin_options = popts,
            .core_files = hinted_core_files,
            .spec = &ir_spec,
        });
        try stdout.writeAll(req_json);
        try stdout.flush();
        return;
    }

    var emitted_core: zidl.backend.EmittedFiles = .{ .alloc = alloc };
    defer emitted_core.deinit();
    var run_opts = gen_opts;
    run_opts.diagnostic = diagnostic;
    if (!opts.plugin_only and opts.plugins.items.len > 0) {
        run_opts.emitted_files = &emitted_core;
    }

    if (!opts.plugin_only) {
        try be.generate(&ir_spec, run_opts);
    }

    if (opts.plugins.items.len > 0) {
        std.mem.sort([]const u8, emitted_core.items.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        const core_files: []const []const u8 = emitted_core.items.items;
        var already_written: std.StringHashMapUnmanaged(void) = .empty;
        for (core_files) |cf| {
            try already_written.put(alloc, cf, {});
        }
        for (opts.plugins.items) |plugin_name| {
            const explicit_path = try findPluginPath(opts.plugin_paths.items, plugin_name);
            const exe_path = zidl.plugin.runner.resolveExecutable(alloc, io, .{
                .name = plugin_name,
                .explicit_path = explicit_path,
            }) catch |err| {
                try stderr.print("error: plugin '{s}': could not resolve executable ({s})\n", .{ plugin_name, @errorName(err) });
                try stderr.flush();
                return error.PluginFailed;
            };
            const popts = try collectPluginOptions(alloc, opts.plugin_opts.items, plugin_name);
            const req_json = try zidl.plugin.protocol.serializeRequest(alloc, .{
                .zidl_version = version_string,
                .language = opts.backend,
                .input_stem = stem,
                .input_path = path,
                .options = gen_opts,
                .plugin_options = popts,
                .core_files = core_files,
                .spec = &ir_spec,
            });

            var res = zidl.plugin.runner.invoke(alloc, io, exe_path, req_json) catch |err| {
                try stderr.print("error: failed to run plugin '{s}' ({s}): {s}\n", .{ plugin_name, exe_path, @errorName(err) });
                try stderr.flush();
                return error.PluginFailed;
            };
            defer res.deinit(alloc);
            if (res.stderr.len > 0) {
                try stderr.writeAll(res.stderr);
                try stderr.flush();
            }
            const exit_ok = switch (res.term) {
                .exited => |code| code == 0,
                else => false,
            };
            if (!exit_ok) {
                try stderr.print("error: plugin '{s}' ({s}) failed\n", .{ plugin_name, exe_path });
                try stderr.flush();
                return error.PluginFailed;
            }

            var parsed = try zidl.plugin.protocol.parseResponse(alloc, res.stdout);
            defer parsed.deinit();
            for (parsed.diagnostics) |d| {
                try stderr.print("{s}: plugin '{s}': {s}\n", .{ d.severity, plugin_name, d.message });
            }
            if (parsed.diagnostics.len > 0) try stderr.flush();
            if (parsed.error_message) |msg| {
                try stderr.print("error: plugin '{s}': {s}\n", .{ plugin_name, msg });
                try stderr.flush();
                return error.PluginFailed;
            }

            try zidl.plugin.runner.writeGeneratedFiles(alloc, io, opts.output_dir, parsed.files, &already_written);
        }
    }
}

fn findPluginPath(entries: []const []const u8, plugin_name: []const u8) !?[]const u8 {
    for (entries) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return error.InvalidPluginPath;
        const name = entry[0..eq];
        const path = entry[eq + 1 ..];
        if (name.len == 0 or path.len == 0) return error.InvalidPluginPath;
        if (std.mem.eql(u8, name, plugin_name)) return path;
    }
    return null;
}

fn collectPluginOptions(
    alloc: std.mem.Allocator,
    entries: []const []const u8,
    plugin_name: []const u8,
) ![]const zidl.plugin.protocol.PluginOption {
    if (plugin_name.len == 0) return &.{};
    var out: std.ArrayListUnmanaged(zidl.plugin.protocol.PluginOption) = .empty;
    var index_by_key: std.StringHashMapUnmanaged(usize) = .empty;
    for (entries) |entry| {
        const colon = std.mem.indexOfScalar(u8, entry, ':') orelse return error.InvalidPluginOption;
        const target = entry[0..colon];
        const rest = entry[colon + 1 ..];
        if (target.len == 0 or rest.len == 0) return error.InvalidPluginOption;
        if (!std.mem.eql(u8, target, plugin_name)) continue;
        var key: []const u8 = rest;
        var val: []const u8 = "true";
        if (std.mem.indexOfScalar(u8, rest, '=')) |eq| {
            if (eq == 0) return error.InvalidPluginOption;
            key = rest[0..eq];
            val = rest[eq + 1 ..];
        }
        if (index_by_key.get(key)) |idx| {
            out.items[idx].value = val;
        } else {
            try index_by_key.put(alloc, key, out.items.len);
            try out.append(alloc, .{ .key = key, .value = val });
        }
    }
    return out.items;
}

test "findPluginPath and collectPluginOptions parse plugin flags" {
    try std.testing.expectEqualStrings(
        "/tmp/p",
        (try findPluginPath(&.{"zzdds=/tmp/p"}, "zzdds")).?,
    );
    try std.testing.expect((try findPluginPath(&.{"other=/tmp/p"}, "zzdds")) == null);
    try std.testing.expectError(error.InvalidPluginPath, findPluginPath(&.{"bad"}, "zzdds"));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const popts = try collectPluginOptions(arena.allocator(), &.{
        "zzdds:views=true",
        "zzdds:flag_only",
        "other:ignored=1",
    }, "zzdds");
    try std.testing.expectEqual(@as(usize, 2), popts.len);
    try std.testing.expectEqualStrings("views", popts[0].key);
    try std.testing.expectEqualStrings("true", popts[0].value);
    try std.testing.expectEqualStrings("flag_only", popts[1].key);
    try std.testing.expectEqualStrings("true", popts[1].value);
    try std.testing.expectError(
        error.InvalidPluginOption,
        collectPluginOptions(arena.allocator(), &.{"missing_colon"}, "zzdds"),
    );
}

/// Whether the backend emits TypeObject constants: never under the XRCE
/// profile, and outside Zig only with the type support.
fn emitsTypeObjects(opts: *const Opts) bool {
    if (opts.no_typeobject_support or opts.profile == .xrce) return false;
    return !opts.no_typesupport or std.mem.eql(u8, opts.backend, "zig");
}

test "TypeObject constants come with the type support outside Zig" {
    try std.testing.expect(emitsTypeObjects(&.{ .backend = "cpp" }));
    try std.testing.expect(emitsTypeObjects(&.{ .backend = "zig", .no_typesupport = true }));
    try std.testing.expect(!emitsTypeObjects(&.{ .backend = "cpp", .no_typesupport = true }));
    try std.testing.expect(!emitsTypeObjects(&.{ .backend = "zig", .no_typeobject_support = true }));
    try std.testing.expect(!emitsTypeObjects(&.{ .backend = "zig", .profile = .xrce }));
}

/// The argument after option `args[i.*]`, advancing `i.*` past it. Exits
/// with an error when there is none.
/// `--cdr-fast`'s list: `none`, or encodings from xcdr1-le and xcdr2-le.
fn parseCdrFast(value: []const u8, stderr: *Io.Writer) ![2]bool {
    var set = [2]bool{ false, false };
    if (std.mem.eql(u8, value, "none")) return set;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |item| {
        if (std.mem.eql(u8, item, "xcdr1-le")) {
            set[0] = true;
        } else if (std.mem.eql(u8, item, "xcdr2-le")) {
            set[1] = true;
        } else {
            try stderr.print("error: --cdr-fast: unknown encoding '{s}' (xcdr1-le, xcdr2-le or none)\n", .{item});
            try stderr.flush();
            return error.InvalidArgument;
        }
    }
    return set;
}

test "--cdr-fast takes a list of encodings or none" {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try std.testing.expectEqual([2]bool{ true, true }, try parseCdrFast("xcdr1-le,xcdr2-le", &w));
    try std.testing.expectEqual([2]bool{ false, true }, try parseCdrFast("xcdr2-le", &w));
    try std.testing.expectEqual([2]bool{ false, false }, try parseCdrFast("none", &w));
    try std.testing.expectError(error.InvalidArgument, parseCdrFast("xcdr2-be", &w));
}

fn optionValue(args: []const [:0]const u8, i: *usize, stderr: *Io.Writer) ![]const u8 {
    const name = args[i.*];
    i.* += 1;
    if (i.* < args.len) return args[i.*];
    try stderr.print("error: {s} requires an argument\n", .{name});
    try stderr.flush();
    std.process.exit(1);
}

test "optionValue returns the argument after an option and advances past it" {
    const args = [_][:0]const u8{ "zidl", "--listener-failure-report", "report", "-o" };
    var buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var i: usize = 1;
    try std.testing.expectEqualStrings("report", try optionValue(&args, &i, &w));
    try std.testing.expectEqual(@as(usize, 2), i);
    try std.testing.expectEqual(@as(usize, 0), w.end);
}

fn fileExists(path_str: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().access(io, path_str, .{}) catch return false;
    return true;
}

/// `message` at the file, line and column that preprocessed `offset` came from.
fn printLocated(stderr: *Io.Writer, result: zidl.preprocessor.Result, offset: u32, severity: []const u8, message: []const u8) !void {
    try result.formatOrigin(offset, stderr);
    try stderr.print(": {s}: {s}\n", .{ severity, message });
}

fn printSemanticDiagnostic(stderr: *Io.Writer, result: zidl.preprocessor.Result, diag: zidl.semantic.Diagnostic) !void {
    try printLocated(stderr, result, diag.span.start.offset, if (diag.severity == .err) "error" else "note", diag.message);
}

fn printPreprocessorDiagnostic(
    stderr: *Io.Writer,
    result: zidl.preprocessor.Result,
    diag: zidl.preprocessor.Diagnostic,
) !void {
    const filename = if (diag.file_index < result.files.len)
        result.files[diag.file_index]
    else
        "<unknown>";
    const severity = switch (diag.severity) {
        .warning => "warning",
        .err => "error",
    };
    try stderr.print("{s}:{d}:{d}: {s}: {s}\n", .{
        filename,
        diag.line,
        diag.column,
        severity,
        diag.message,
    });
    try stderr.flush();
}

const SourceDateEpochError = error{
    InvalidSourceDateEpoch,
};

fn sourceDateEpochFromEnv(environ_map: *const std.process.Environ.Map) SourceDateEpochError!?u64 {
    const value = environ_map.get("SOURCE_DATE_EPOCH") orelse return null;
    return try parseSourceDateEpoch(value);
}

fn parseSourceDateEpoch(value: []const u8) SourceDateEpochError!u64 {
    if (value.len == 0) return error.InvalidSourceDateEpoch;
    const seconds = std.fmt.parseUnsigned(u64, value, 10) catch return error.InvalidSourceDateEpoch;
    if (seconds > zidl.preprocessor.max_build_timestamp_seconds) return error.InvalidSourceDateEpoch;
    return seconds;
}

test "parse SOURCE_DATE_EPOCH" {
    const testing = std.testing;

    try testing.expectEqual(@as(u64, 0), try parseSourceDateEpoch("0"));
    try testing.expectEqual(@as(u64, 1622924906), try parseSourceDateEpoch("1622924906"));
    try testing.expectError(error.InvalidSourceDateEpoch, parseSourceDateEpoch(""));
    try testing.expectError(error.InvalidSourceDateEpoch, parseSourceDateEpoch("-1"));
    try testing.expectError(error.InvalidSourceDateEpoch, parseSourceDateEpoch("123abc"));
    try testing.expectError(error.InvalidSourceDateEpoch, parseSourceDateEpoch("253402300800"));
}

fn printUsage(w: *Io.Writer) !void {
    try w.print(
        \\Usage: zidl [options] <file.idl> [<file.idl>…]
        \\
        \\Options:
        \\  -b <lang>                      Backend language: c (default), cpp, java, python, rust, zig
        \\  -o <dir>                       Output directory (default: .)
        \\  -I <dir>                       Add include search path (repeatable)
        \\  -D <M>[=V]                     Define preprocessor macro (repeatable)
        \\  -E                             Preprocess only; emit expanded IDL
        \\
        \\  --default-extensibility <ext>  Default extensibility when no @extensibility present
        \\                                 (default: final, per IDL4 §8.3.1) (all backends)
        \\  --plugin <name>                Run subprocess plugin zidl-gen-<name> (repeatable)
        \\  --plugin-path <name>=<exe>     Explicit executable path for plugin <name> (repeatable)
        \\  --plugin-opt <name>:<k>[=<v>]  Pass key/value option to plugin <name> (repeatable)
        \\  --plugin-only                  Skip core backend output; run plugins only
        \\  --dump-plugin-request          Print plugin request JSON to stdout and exit
        \\  --generate-views               Emit zero-copy view and builder types for structs (C, C++, Zig)
        \\  --generate-interfaces          Emit binding layer for IDL interface declarations (all backends)
        \\  --experimental-typesupport-library Emit experimental Zig wire library descriptors
        \\  --no-typeobject-support        Suppress XTypes TypeObjects and TypeInformation
        \\  --no-typesupport               Suppress CDR serialize/deserialize (all backends)
        \\  --profile <full|xrce>          Target profile: full (default) or xrce (all backends)
        \\                                   xrce: XCDR1 only, @final types, bounded sequences/strings
        \\  --single-file                  Single monolithic output file — default (all backends)
        \\  --split-files                  One file per type (C/C++/Java) or per module (Zig) (all backends)
        \\  --type-prefix <pfx>            Prefix for all generated type names (all backends)
        \\
        \\  --c-export-macro <macro>       DLL export macro for function declarations (C, C++ backends) and C's TypeObject arrays
        \\  --c-extern-c                   Wrap header in extern "C" {{}} (C backend)
        \\  --c-header-guard-prefix <pfx>  Prefix for include guard macros (C, C++ backends)
        \\  --c-no-free                    Suppress {{Type}}_free() -- prototype and body (C backend).
        \\                                 For when the consumer already links a {{Type}}_free from
        \\                                 elsewhere (e.g. zzdds's own --zig-generate-c-api export) and
        \\                                 compiling this generation's copy in too would duplicate-define
        \\                                 it. Only _free is affected -- serialize/deserialize/skip/
        \\                                 default/key functions are unaffected.
        \\  --c-pragma-once                Use #pragma once instead of #ifndef guards (C, C++ backends)
        \\  --cpp-namespace <ns>           Wrap all output in an outer namespace (C++ backend)
        \\  --cpp-generate-impl            Emit concrete Impl classes and listener bridges (C++ backend)
        \\  --cpp-pmr-containers           Use std::pmr::vector/string/wstring for sequence/string/wstring
        \\                                 fields instead of std::vector/std::string/std::wstring, so they
        \\                                 route through zidl::setCppAllocator (C++ backend)
        \\  --cpp-impl-override <Interface>=<Class>  Construct/cast against <Class> instead of the
        \\                                 mechanically-named default impl for <Interface>, at every
        \\                                 _getOrCreate and parameter-adaptation site (repeatable,
        \\                                 --cpp-generate-impl only)
        \\  --cpp-impl-include <header>    Extra #include for a --cpp-impl-override class to be visible
        \\                                 (repeatable, --cpp-generate-impl only)
        \\
        \\  --listener-failure-report <name>  C function bool name(int reason) a generated listener
        \\                                 bridge calls, on the callback's thread, when its listener
        \\                                 throws (1) or its arguments cannot be built (2); the
        \\                                 bridge still returns normally (C++ --cpp-generate-impl, Java)
        \\  --handle-retire-query <name>   Optional int name(void*) query for logically retired handles.
        \\                               Requires --handle-retire-hook.
        \\  --handle-retire-hook <name>    C functions <name>_observe/_unobserve through which the
        \\                                 provider reports freed entity handles; a freed handle's
        \\                                 wrapper is dropped and fails cleanly (C++ --cpp-generate-impl,
        \\                                 Java)
        \\
        \\  --java-jni-library <name>      System.loadLibrary() name for JNI impls (Java backend)
        \\  --java-jni-onload-hook <name>  C function `jint <name>(JavaVM *, JNIEnv *)` the generated
        \\                                 JNI_OnLoad calls once the library loads; nonzero fails the
        \\                                 load (Java backend)
        \\  --java-jni-cdr-allocator        Allocate what the JNI glue hands generated C frees through
        \\                                 zidl_cdr_alloc; pass with a C API whose frees use zidl-cdr's
        \\                                 allocator, e.g. --zig-generate-c-api-cdr-allocator (Java backend)
        \\  --java-package <pkg>           Package prefix, e.g. com.example (Java backend)
        \\  --java-import-package <Mod>=<pkg>  Java package of an imported module's own output, if not this file's own --java-package (Java backend, repeatable)
        \\
        \\  --python-package <pkg>         Package prefix, e.g. zzdds.dcps (Python backend)
        \\  --python-import-package <Mod>=<pkg>  Python package of an imported module's own output (Python backend, repeatable)
        \\  --python-c-module <name>       Compiled abi3 C extension module name for --generate-interfaces (Python backend)
        \\  --python-init-hook <name>      C function `int <name>(PyObject *mod)` called from PyInit_* (Python backend)
        \\  --python-c-api-cdr-allocator   Allocate temporary C values through zidl_cdr_alloc (Python backend)
        \\  --rust-module <name>           Outer module wrapper name (Rust backend)
        \\  --rust-import-module <Mod>=<path>  Rust module path of an imported module's own output (Rust backend, repeatable)
        \\  --rust-c-api-cdr-allocator     Allocate temporary C values through zidl_cdr_alloc (Rust backend)
        \\
        \\  --zig-generate-c-api           Emit pub export fn callconv(.c) wrappers for C free-function API (Zig backend)
        \\  --zig-provider-module <name>   Module whose zidl_provider implements the @static operations and
        \\                                 @constructors of generated interfaces, giving them Zig functions
        \\                                 (Zig backend, with --generate-interfaces)
        \\  --zig-generate-toml-config     Emit applyToml(alloc, table: anytype) !void per struct (Zig backend)
        \\  --zig-generate-authoring       Emit strict presence-aware decodeToml using zidl_bindings.authoring
        \\  --zig-pl-cdr                   Generate PL_CDR functions for @mutable types (Zig backend)
        \\  --cdr-fast <list>              Encodings with fast CDR instances: xcdr1-le,xcdr2-le (default) or none (Zig backend)
        \\
        \\  -h, --help                     Show this help
        \\  -v, --version                  Show version
        \\
    , .{});
    try w.flush();
}
