//! Backend interface — vtable abstraction for language-specific code generators.
//!
//! ## Adding a new backend
//!
//!   1. Create `src/backend/<lang>.zig` with a `CBackend`-style struct and a
//!      `vtable: Backend.Vtable` constant.
//!   2. Export `pub const vtable = ...` from that file.
//!   3. Register it in `root.zig`'s `findByLanguageId`.
//!
//! ## Vtable lifecycle
//!
//!   ```zig
//!   const be = try CBackend.create(alloc);
//!   defer be.deinit();
//!   try be.generate(&ir_spec, opts);
//!   ```

const std = @import("std");
const ir = @import("../ir/root.zig");
const memo = @import("memo.zig");
const cdr_skip = @import("cdr_skip.zig");

// ── Profile ───────────────────────────────────────────────────────────────────

/// Code-generation profile controlling which IDL features and runtime
/// capabilities are assumed to be available.
pub const Profile = enum {
    /// Full DDS profile: all extensibility kinds, unbounded sequences,
    /// TypeObject/TypeIdentifier, heap allocation.  Default.
    full,
    /// XRCE profile for bare-metal microcontrollers (DDS-XRCE v1.0):
    /// XCDR1 encoding only, @final types only, bounded sequences only,
    /// no TypeObject, no heap allocation in generated code.
    xrce,
};

/// Optional recorder populated by backends' `writeOutputFile` with every
/// relative output path written during a `generate` call.
pub const EmittedFiles = struct {
    alloc: std.mem.Allocator,
    items: std.ArrayListUnmanaged([]const u8) = .empty,

    pub fn record(self: *EmittedFiles, rel_path: []const u8) !void {
        const dup = try self.alloc.dupe(u8, rel_path);
        for (dup) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        try self.items.append(self.alloc, dup);
    }

    pub fn deinit(self: *EmittedFiles) void {
        for (self.items.items) |p| self.alloc.free(p);
        self.items.deinit(self.alloc);
    }
};

// ── Options ───────────────────────────────────────────────────────────────────

/// Options passed to every backend's `generate` call.
pub const Options = struct {
    /// Output directory path.  Backend creates files here.
    /// Empty string means current working directory.
    output_dir: []const u8 = "",
    /// Optional sink recording every relative file path written by the backend.
    emitted_files: ?*EmittedFiles = null,
    /// Optional caller-owned writer for details accompanying a generation error.
    /// The caller supplies the input path and handles presentation and flushing.
    diagnostic: ?*std.Io.Writer = null,
    /// Basename stem of the input file (e.g. `"foo"` from `"foo.idl"`).
    /// Used to derive output filenames such as `"foo.h"` or `"Foo.java"`.
    input_stem: []const u8,
    /// Suppress generated CDR serialize/deserialize functions.
    no_typesupport: bool = false,
    /// Suppress XTYPES TypeObject / TypeInformation output (all backends).
    no_typeobject_support: bool = false,
    /// Experimental middleware-neutral wire library alongside normal Zig output.
    zig_typesupport_library: bool = false,
    /// Default extensibility when no `@extensibility` annotation is present.
    default_extensibility: ir.Extensibility = .final,
    /// C, C++ backends: prefix for include-guard macros (e.g. `"DDSC_"` → `"DDSC_FOO_H"`).
    header_guard_prefix: []const u8 = "",
    /// Prefix prepended to every generated user-defined type name.
    /// For example `"DDS_"` turns `MyStruct` into `DDS_MyStruct` and the
    /// CDR functions into `DDS_MyStruct_serialize`, etc.
    /// Empty string (default) preserves existing behaviour.
    type_prefix: []const u8 = "",
    /// C, C++ backends: DLL export macro prepended to CDR function declarations
    /// (e.g. `"MYLIB_EXPORT"` → `"MYLIB_EXPORT int Foo_serialize(…);"`).
    export_macro: []const u8 = "",
    /// Java: top-level package prefix (e.g. `"com.example"`).
    java_package: []const u8 = "",
    /// Python: top-level package prefix (e.g. `"zzdds.dcps"`).
    python_package: []const u8 = "",
    /// Python: compiled `abi3` C extension module name imported by generated
    /// interface wrappers (defaults to `_<stem>_py` when empty).
    python_c_module: []const u8 = "",
    /// Python: optional C function `int <name>(PyObject *module)` called from
    /// the generated `PyInit_*` function so a provider can register additional
    /// runtime functions/types in the same extension module.
    python_init_hook: []const u8 = "",
    /// Python: allocate native values built by generated C extension glue
    /// through `zidl_cdr_alloc` instead of `malloc` (matching
    /// `--zig-generate-c-api-cdr-allocator`).
    python_c_api_cdr_allocator: bool = false,
    /// Python: map imported IDL module names to the Python package they were
    /// compiled into (`"<Module>=<package>"`, repeatable).
    python_import_packages: []const []const u8 = &.{},
    /// Rust: outer module wrapper path (optional, e.g. `"dcps"`).
    rust_module: []const u8 = "",
    /// Rust: map imported IDL module names to the Rust module path they were
    /// compiled into (`"<Module>=<rust::path>"`, repeatable).
    rust_import_modules: []const []const u8 = &.{},
    /// Rust: allocate temporary C values built by generated FFI glue through
    /// `zidl_cdr_alloc` instead of `malloc` (matching `--zig-generate-c-api-cdr-allocator`).
    rust_c_api_cdr_allocator: bool = false,
    /// Emit Zig fat-pointer vtable structs for IDL `interface` declarations.
    /// Without this flag, interfaces are emitted as comment placeholders.
    generate_interfaces: bool = false,
    /// Java: name passed to `System.loadLibrary()` in generated `*Impl` classes.
    /// Only used when `generate_interfaces` is true.
    jni_library: []const u8 = "zidl_dds_jni",
    /// Java backend: a C function `jint <name>(JavaVM *, JNIEnv *)` the
    /// generated `JNI_OnLoad` calls once the library loads, so a provider
    /// can do its own load-time work (such as `RegisterNatives`) in the one
    /// `JNI_OnLoad` a library may have. Nonzero fails the load. Empty: none.
    java_jni_onload_hook: []const u8 = "",
    /// Java backend: allocate the native values the JNI glue builds from
    /// Java arguments through `zidl_cdr_alloc` instead of `malloc`. They are
    /// released by the generated C `<Type>_free`, so this must match how
    /// those free: pass it when the C API was generated with
    /// `zig_generate_c_api_cdr_allocator` (or is the C backend's, which
    /// frees through zidl-cdr). Needs `libzidl_cdr` linked. Default off.
    java_jni_cdr_allocator: bool = false,
    /// C++ (`--cpp-generate-impl`) and Java backends: base name of the C
    /// functions `<name>_observe`/`<name>_unobserve` through which the C ABI
    /// provider reports entity handles it frees (see
    /// docs/design/handle-lifetime.md). When set, a wrapper whose handle is
    /// freed is dropped from the identity cache and marked retired: its
    /// operations no longer reach the provider. Empty: no hook.
    handle_retire_hook: []const u8 = "",
    /// Optional int query(void *handle); requires a retire hook.
    handle_retire_query: []const u8 = "",
    /// Optional `bool name(int reason)` provider function a generated
    /// listener bridge calls, on the callback's own thread before returning,
    /// when its listener throws (1) or its arguments cannot be built (2).
    /// Empty: C++ bridges catch nothing, and Java ones print and clear the
    /// exception.
    listener_failure_report: []const u8 = "",
    /// Target profile.  Backends may use this to adjust output; the CLI
    /// calls `validateXrce` before invoking backends when profile is `.xrce`.
    profile: Profile = .full,
    /// Split output into one file per named type (C/C++) or one file per
    /// top-level IDL module (Zig), or one file per top-level named type (Java).
    /// When false (default), a single monolithic output file is generated.
    split_files: bool = false,
    /// C, C++ backends: use `#pragma once` instead of `#ifndef`/`#define`/`#endif` include guards.
    pragma_once: bool = false,
    /// C backend only: wrap header content in `#ifdef __cplusplus` / `extern "C"` brackets.
    /// Lets the generated `.h` be safely included from C++ translation units without
    /// manual wrapping.
    extern_c: bool = false,
    /// C++ only: outer namespace to wrap all generated declarations in.
    /// For example `"dds"` produces `namespace dds { … }` around every type.
    /// Empty string (default) adds no extra namespace layer.
    cpp_namespace: []const u8 = "",
    /// Generate additional `serializePlCdr` / `deserializeFromPlCdr` methods
    /// for `@mutable` types (Zig backend only; C/C++ backends do not yet emit
    /// PL_CDR functions).  Enables RTPS ParameterList wire format for DDS
    /// discovery types.  Requires `no_typesupport == false`.
    pl_cdr: bool = false,
    /// Emit a zero-copy view type per struct, decoded from CDR in place:
    /// primitive sequences and arrays are views of the input, strings are
    /// zero-copy, nested structs are views, and other members decode as in
    /// the struct (zzdds docs/design/shmem-zero-copy.md, part B). Also a
    /// builder type, its write twin, whose primitive members are reserved
    /// and filled in place (zzdds docs/design/loaned-builders.md). C, C++ and Zig backends.
    generate_views: bool = false,
    /// Java backend only: which Java package an imported module's own
    /// generated output lives in, when it differs from this invocation's own
    /// `java_package` — e.g. `"DDS=".len == 0` (empty package) tells this
    /// invocation that `import "dcps.idl";`'s `DDS` module was itself
    /// compiled with no `--java-package`, even though *this* file is using
    /// one. Each entry is a raw `"<ModuleName>=<package>"` string (parsed by
    /// the Java backend); an empty string after `=` means the default
    /// (unnamed) package. A module not listed here is assumed to share this
    /// invocation's own `java_package` — the common case when both files are
    /// compiled the same way, so this flag is only needed when they aren't.
    /// zidl has no other way to learn this: an import only carries the
    /// declaring file's *stem* (see `ir.Spec.import_stems`, derived
    /// automatically), never the separate, independent compile invocation's
    /// own package, which isn't recorded anywhere the importing invocation
    /// can see.
    java_import_packages: []const []const u8 = &.{},
    /// Zig backend only, with `generate_interfaces`: the module whose
    /// `zidl_provider` declaration implements the `@static` operations and
    /// `@constructor`s of the generated interfaces (see
    /// docs/design/c-abi-provider.md). With it, each such interface gets
    /// Zig functions calling `@import(<name>).zidl_provider`'s
    /// `statics(I)` and `constructors(I)`, and checks their signatures at
    /// compile time. Empty: no Zig statics or constructors.
    zig_provider_module: []const u8 = "",
    /// Zig backend only: alongside the vtable struct output, emit
    /// `pub export fn callconv(.c)` wrappers implementing the free C functions
    /// declared by the C backend's `--generate-interfaces` output.
    ///
    /// DDS object interfaces → one wrapper per operation/attribute.
    /// Listener interfaces → noop vtable constants usable as a null listener.
    ///
    /// String parameters use `[*:0]const u8` / `std.mem.span()` conversion.
    /// Named struct `in` parameters are accepted as `*const T` (pointer hides
    /// potential non-extern struct internals) and dereferenced for the vtable call.
    zig_generate_c_api: bool = false,
    /// Zig backend only, requires `zig_generate_c_api`: route generated
    /// `_free()`/mirror-conversion allocations through `zidl_cdr_get_allocator()`
    /// (the process-wide allocator `zidl_cdr_set_allocator()` registers)
    /// instead of hardcoding `std.heap.c_allocator`. Opt-in, default off,
    /// same reasoning as `cpp_pmr_containers` below: it's a real new
    /// dependency (linking `libzidl_cdr`) for a plain-`zig_generate_c_api`
    /// consumer that wasn't there before, so it must not be forced on
    /// anyone who doesn't ask for it. A consumer that already links
    /// `libzidl_cdr` for its own reasons (e.g. zzdds, which needs it for
    /// C/C++ CDR decode regardless) should pass this alongside
    /// `zig_generate_c_api` to get allocator-correct generated frees; one
    /// that doesn't link it gets the previous (unfixed but
    /// dependency-free) behavior unless it opts in.
    zig_generate_c_api_cdr_allocator: bool = false,
    /// Zig backend only: emit enum tags as lowercase snake_case (e.g.
    /// `durability_volatile`) instead of the raw IDL name (`DURABILITY_VOLATILE`).
    /// Zig keywords that collide after lowercasing gain a trailing `_` (e.g.
    /// `volatile` → `volatile_`).  `fromString`/`toString` helpers continue to
    /// use the original IDL name as the canonical string representation so that
    /// config files and wire diagnostics remain language-agnostic.
    zig_idiomatic_enums: bool = false,
    /// Zig backend only: the little-endian encodings generated readers and
    /// writers get compile-time fast instances for (`--cdr-fast`); every
    /// other encoding uses the run-time instance.
    /// docs/design/cdr-specialized-instances.md.
    cdr_fast_xcdr1: bool = true,
    cdr_fast_xcdr2: bool = true,
    /// Zig backend only: emit `pub fn applyToml(self: *@This(), alloc: std.mem.Allocator,
    /// table: anytype) !void` for every struct, overriding fields present in `table` and
    /// re-duping absent ones from their current value (see the ownership note below).
    /// `table` is duck-typed via `anytype` — zidl has no compile-time dependency on any
    /// concrete TOML parser or value-tree type; the caller supplies any type `T` exposing:
    ///   getString/getBool/getInt/getFloat/getStringArray(key: []const u8) -> SomeError!?U
    ///   getTable(key: []const u8) -> SomeError!?T                    (same T, for recursion)
    ///   T{}                                                          (a valid empty/default T)
    /// (absent key = null, key present with the wrong type = an error — never silently
    /// treated as absent). `T{}` must be a valid, cheap, always-succeeding construction —
    /// generated code builds one whenever a nested struct's table key is itself absent, so
    /// that struct still gets its own applyToml pass against a genuinely empty table (see
    /// the ownership note below for why this matters even when there's nothing to apply).
    ///
    /// Supports: booleans, integers (bounds-checked via std.math.cast), floats, strings,
    /// enums (via the enum's existing generated `_fromString` helper), nested structs
    /// (recursively — always invoked, never conditional on the key's presence), and
    /// `sequence<string>` fields. Fixed-size arrays, unions, bitmasks, bounded strings, and
    /// sequences of anything other than `string` are not supported — the whole generated
    /// function body becomes a single `@compileError` naming the field, rather than
    /// generating a partially-correct function (an unsupported field standing alongside a
    /// supported one's ordinary statement would otherwise be "unreachable code after
    /// @compileError," a separate hard error).
    ///
    /// `struct Derived : Base` inheritance (the embedded `_base` field) is transparent to all
    /// of this: `applyToml` always delegates to `self._base.applyToml(alloc, table)` first,
    /// passing the *same* table (inheritance is IS-A — Base's fields are peers of Derived's own
    /// in one flat table, not nested under a `[base]`-style key the way a genuine HAS-A
    /// struct-typed field would be). `deinit`/`clone`/the "does this struct need lifecycle
    /// helpers at all" check all recurse into the base the same way they recurse into a nested
    /// struct field, so a `Derived` whose only heap-owning content lives in `Base` still gets
    /// correct `deinit`/`clone` generated for itself.
    ///
    /// **String field ownership.** Every plain (unbounded) string field is unconditionally
    /// duped via `alloc.dupe` on every `applyToml` call — whether or not the TOML key was
    /// present, using the field's *current* value as the fallback when absent — so that after
    /// `applyToml` returns successfully, every string field is uniformly heap-owned, never a
    /// mix of "literal default" and "allocated." The rule every generated struct follows
    /// holds here too: a string field is owned unless it is empty or still the static
    /// `@default` literal it started as, which `deinit` and `applyToml` recognize by pointer
    /// identity. So an untouched `T{}` frees nothing, and a string a caller assigns into a
    /// field must be one `deinit` may free with the same allocator.
    ///   - Each string field's dupe statement in `applyToml` is immediately followed by its own
    ///     `errdefer` (freeing and resetting that one field to `""`) — so if a *later* field's
    ///     statement fails, every string `applyToml` already duped in this same call is
    ///     released rather than leaked, and `deinit` afterward is safe. Zig fires *every*
    ///     errdefer registered so far when a function returns an error.
    ///   - A string field's dupe is itself free-before-replace: the new value is duped into a
    ///     temporary *first* (from the still-valid current value, since the TOML-key-absent
    ///     fallback `orelse self.field` reads it), and only once that dupe succeeds is the old
    ///     value freed — unless it is empty or the static default. This makes calling
    ///     `applyToml` a second time on an already-populated struct safe: the previous
    ///     allocation is freed, not leaked, matching how sequence fields already
    ///     free-before-replace keyed off their own `._release`.
    ///   - `clone` dupes every non-empty string field, so the result owns its strings and its
    ///     `deinit` frees them.
    ///   - A `typedef` that ultimately resolves (through any chain, as long as no typedef in it
    ///     has array dimensions) to a plain unbounded string is treated exactly like a direct
    ///     string field for `deinit`/`clone` purposes, not delegated to a `.deinit()`/`.clone()`
    ///     a bare `[]const u8` alias doesn't have. A typedef resolving to a `struct` or
    ///     `sequence` still delegates as before (those *do* have generated lifecycle methods).
    ///     Both cases matter one level up too: whether the *enclosing* struct gets `deinit`/
    ///     `clone` generated at all is decided by whether any field needs cleanup, and that
    ///     check recurses through the same typedef chain either way — a `typedef SomeStruct
    ///     Foo;` field where `SomeStruct` owns a string still correctly triggers lifecycle
    ///     generation for the struct containing it, exactly as a direct `SomeStruct` field would.
    zig_generate_toml_config: bool = false,
    /// Zig backend opt-in: emit strict `decodeToml`, `toml_fields` and `tomlSpec`
    /// metadata backed by zidl_bindings.authoring. Independent of legacy applyToml;
    /// no extra data fields or CDR methods are required. Results own an arena
    /// plus presence/source paths and reject unknown fields. Supports bounded
    /// strings, optional scalars, records, arrays and nested sequences. Named
    /// collections require an explicit named-field convention. Release the
    /// returned owner rather than generated field-level deinit. IDL inheritance,
    /// unions, wide strings and opaque types are rejected by this strict subset.
    /// Generated names are reserved only with this flag. Pair compiler/runtime.
    zig_generate_authoring: bool = false,
    /// C++ backend: generate concrete Impl classes and listener bridges.
    /// Outputs ${stem}_impl.hpp and ${stem}_impl.cpp alongside the abstract interface header.
    cpp_generate_impl: bool = false,
    /// C++ backend: emit std::pmr::vector<T>/std::pmr::string/std::pmr::wstring for
    /// sequence<T>/string/wstring fields (bounded or unbounded) instead of
    /// std::vector<T>/std::string/std::wstring, so struct-field allocation routes
    /// through zidl::setCppAllocator's process-wide std::pmr default resource
    /// (zidl_allocator_pmr.hpp) the same way _getOrCreate's entity-wrapper
    /// allocation already does. Off by default: this changes the concrete C++
    /// type of every sequence/string/wstring field, a source/ABI break for any
    /// consumer code that names std::vector<T>/std::string directly.
    cpp_pmr_containers: bool = false,
    /// C++ backend, `--cpp-generate-impl` only: override which concrete class
    /// `entityImplName()` returns for a given interface, at every site that
    /// would otherwise name it -- `_getOrCreate` construction/return sites
    /// *and* the `dynamic_cast<...>(...)` parameter-adaptation lambdas (both
    /// route through the same function, so one override covers both
    /// automatically). Each entry is a raw `"<InterfaceQualifiedName>=<Class>"`
    /// string, e.g. `"DDS::DataWriter=::zzdds::DataWriterImpl"` — the
    /// interface name must match `ir.Interface.qualified_name` exactly (the
    /// same `Mod::Name` form used everywhere else, e.g. entity type names in
    /// generated code); the class must already be a complete, constructible
    /// type implementing the interface (this flag does not generate or
    /// validate it — see `cpp_impl_includes` for making it visible).
    ///
    /// Exists because `--cpp-generate-impl` runs once per IDL file, with no
    /// visibility into any other file's generation: a vendor extension IDL
    /// (e.g. zzdds's `zzdds.idl`) that declares `interface DataWriter :
    /// DDS::DataWriter { ... }` gets its own, *separately generated*
    /// `zzdds::DataWriterImpl`, but the base `dcps.idl`'s own generation has
    /// no way to know that class exists — it always constructs/casts against
    /// its own mechanically-named `DDS::DataWriterImpl`. This flag is a
    /// blind, unvalidated redirect for exactly that case: it does not parse
    /// or even look at whatever IDL file the override class comes from.
    cpp_impl_overrides: []const []const u8 = &.{},
    /// C++ backend, `--cpp-generate-impl` only: extra `#include "..."` lines
    /// emitted at the top of the generated `_impl.cpp`, so a class named in
    /// `cpp_impl_overrides` is actually visible. Repeatable; each entry is a
    /// bare header name/path passed through verbatim into `#include "..."`.
    cpp_impl_includes: []const []const u8 = &.{},
    /// C backend only: suppress emitting `{Type}_free()` (both prototype and
    /// body) for structs that need it. For a standalone C consumer compiling
    /// this generation's output into its own binary, `_free` is exactly what
    /// they want — the default. It becomes a problem only when the *same*
    /// struct's C-ABI free function is already exported from elsewhere the
    /// consumer also links against (e.g. zzdds compiling its own
    /// `dcps.idl`-generated `dcps_cdr.c` directly into `libzzdds.so`, which
    /// already exports `{Type}_free` for these exact structs via the
    /// Zig-native `--zig-generate-c-api` path — compiling both in is a
    /// duplicate-symbol link error, confirmed directly, not theorized: 25 of
    /// them across `dcps.idl`+`zzdds.idl`'s QoS/status/config structs).
    /// Serialize/deserialize/skip/default/key functions are unaffected —
    /// only `--zig-generate-c-api` exports `_free`, nothing else exports the
    /// others, so there's nothing to collide with there.
    c_no_free: bool = false,

    /// Reports why `language` cannot generate member `member` of
    /// `qualified_name`, then fails with `err`.
    pub fn unsupportedMember(self: Options, language: []const u8, qualified_name: []const u8, member: []const u8, reason: []const u8, err: anyerror) anyerror!void {
        if (self.diagnostic) |writer| try writer.print("{s}: {s}.{s}: {s}.", .{ language, qualified_name, member, reason });
        return err;
    }

    /// Fails generation for a type whose default value would hold itself
    /// through an `@external` member, in a backend whose external members are
    /// never empty.
    pub fn rejectExternalDefaultCycle(self: Options, alloc: std.mem.Allocator, spec: *const ir.Spec, language: []const u8) anyerror!void {
        const hit = try ir.recursion.findExternalDefaultCycle(alloc, spec) orelse return;
        return self.unsupportedMember(language, hit.qualified_name, hit.member, "an @external member is never empty here, so this type's default value would hold itself; make the member @optional, or not the union's first case", error.UnsupportedExternalMember);
    }

    /// Fails generation at the first `@external` struct member or union case
    /// in `spec`, for an output that does not support them yet.
    pub fn rejectExternal(self: Options, spec: *const ir.Spec, language: []const u8, reason: []const u8) anyerror!void {
        return self.rejectExternalIn(spec.items, language, reason);
    }

    fn rejectExternalIn(self: Options, items: []const ir.ModuleItem, language: []const u8, reason: []const u8) anyerror!void {
        for (items) |item| switch (item) {
            .module => |m| try self.rejectExternalIn(m.items, language, reason),
            .type_decl => |td| switch (td) {
                .struct_ => |s| for (s.members) |m| if (m.annotations.is_external)
                    return self.unsupportedMember(language, s.qualified_name, m.name, reason, error.UnsupportedExternalMember),
                .union_ => |u| for (u.cases) |c| if (c.annotations.is_external)
                    return self.unsupportedMember(language, u.qualified_name, c.name, reason, error.UnsupportedExternalMember),
                else => {},
            },
            .const_ => {},
        };
    }

    pub fn checkMemberNames(
        self: Options,
        language: []const u8,
        owner: anytype,
        names: []const []const u8,
        kind: []const u8,
        collision: anyerror,
    ) !void {
        const members = switch (@TypeOf(owner.*)) {
            ir.Union => owner.cases,
            ir.Enum => owner.enumerators,
            else => owner.members,
        };
        for (members) |m| {
            for (names) |name| {
                if (!std.mem.eql(u8, m.name, name)) continue;
                if (self.diagnostic) |writer| try writer.print(
                    "{s}: {s}.{s} conflicts with generated {s} '{s}'. Rename the IDL member.",
                    .{ language, owner.qualified_name, m.name, kind, name },
                );
                return collision;
            }
        }
    }

    pub fn validateHandleRetirement(self: Options) !void {
        for (self.listener_failure_report, 0..) |c, i| {
            if (!(std.ascii.isAlphabetic(c) or c == '_' or (i > 0 and std.ascii.isDigit(c))))
                return error.InvalidListenerFailureReportName;
        }
        if (self.handle_retire_query.len == 0) return;
        if (self.handle_retire_hook.len == 0) return error.HandleRetireQueryRequiresHook;
        for (self.handle_retire_query, 0..) |c, i| {
            if (!(std.ascii.isAlphabetic(c) or c == '_' or (i > 0 and std.ascii.isDigit(c))))
                return error.InvalidHandleRetireQueryName;
        }
    }
};

/// Final and appendable topics support field selection, including keyless types.
pub fn supportsSelection(s: *const ir.Struct) bool {
    return !s.annotations.is_nested and s.annotations.extensibility != .mutable;
}

/// Dataclass attributes cannot share names with the selection helpers.
pub fn shadowsPythonSelection(name: []const u8) bool {
    return std.mem.eql(u8, name, "field_index") or std.mem.eql(u8, name, "KEY_FIELD_MASK") or
        std.mem.eql(u8, name, "deserialize_selected");
}

/// A flat, non-empty struct fits a 64-bit mask. Otherwise use the full codec.
pub fn usesFieldMask(s: *const ir.Struct) bool {
    return s.base == null and s.members.len > 0 and s.members.len <= 64;
}

/// Format an IDL integer as a portable C or C++ constant expression.
pub fn cIntegerLiteral(value: i128) std.fmt.Alt(i128, writeCIntegerLiteral) {
    return .{ .data = value };
}

fn writeCIntegerLiteral(value: i128, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value == std.math.minInt(i64)) {
        try writer.writeAll("(-9223372036854775807LL - 1)");
    } else if (value > std.math.maxInt(i64)) {
        try writer.print("{d}ULL", .{value});
    } else {
        try writer.print("{d}", .{value});
    }
}

/// Render a floating-point constant as a floating-point token even when
/// its shortest decimal representation has no fractional digits.
pub fn floatLiteral(value: f64) std.fmt.Alt(f64, writeFloatLiteral) {
    return .{ .data = value };
}

fn writeFloatLiteral(value: f64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}", .{value});
    if (@trunc(value) == value) try writer.writeAll(".0");
}

pub fn longFloatLiteral(value: f128) std.fmt.Alt(f128, writeLongFloatLiteral) {
    return .{ .data = value };
}

fn writeLongFloatLiteral(value: f128, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{e}", .{value});
}

pub fn checkedFloatCast(comptime T: type, value: f128) error{LongDoubleOutOfRange}!T {
    if (@abs(value) > std.math.floatMax(T)) return error.LongDoubleOutOfRange;
    return @floatCast(value);
}

pub fn itemsUseBinary128(items: []const ir.ModuleItem) bool {
    for (items) |item| switch (item) {
        .module => |m| if (itemsUseBinary128(m.items)) return true,
        .const_ => |c| if (typeRefUsesBinary128(c.type_ref)) return true,
        .type_decl => |td| if (typeUsesBinary128(td)) return true,
    };
    return false;
}

pub fn typeUsesBinary128(td: ir.TypeDecl) bool {
    switch (td) {
        .interface => |iface| {
            for (iface.consts) |c| if (typeRefUsesBinary128(c.type_ref)) return true;
            for (iface.type_decls) |nested| if (typeUsesBinary128(nested)) return true;
            for (iface.attributes) |attr| if (typeRefUsesBinary128(attr.type_ref)) return true;
            for ([_][]const ir.Operation{ iface.operations, iface.constructors, iface.statics }) |ops| {
                for (ops) |op| {
                    if (op.return_type) |ret| if (typeRefUsesBinary128(ret)) return true;
                    for (op.params) |param| if (typeRefUsesBinary128(param.type_ref)) return true;
                }
            }
        },
        .struct_ => |s| {
            if (s.base) |base| if (typeUsesBinary128(base)) return true;
            for (s.members) |m| {
                if (typeRefUsesBinary128(m.type_ref)) return true;
            }
        },
        .exception => |e| for (e.members) |m| {
            if (typeRefUsesBinary128(m.type_ref)) return true;
        },
        .union_ => |u| for (u.cases) |c| {
            if (typeRefUsesBinary128(c.type_ref)) return true;
        },
        .typedef => |t| return typeRefUsesBinary128(t.type_ref),
        else => {},
    }
    return false;
}

pub fn typeRefUsesBinary128(tr: ir.TypeRef) bool {
    return switch (tr) {
        .base => |b| b == .long_double,
        .sequence => |s| typeRefUsesBinary128(s.element.*),
        .map => |m| typeRefUsesBinary128(m.key.*) or typeRefUsesBinary128(m.value.*),
        .named => |td| if (td == .typedef) typeRefUsesBinary128(td.typedef.type_ref) else false,
        else => false,
    };
}

/// The binary128 octets in the canonical ABI order, suitable for a C initializer.
pub fn binary128Octets(value: f128) std.fmt.Alt(f128, writeBinary128Octets) {
    return .{ .data = value };
}

fn writeBinary128Octets(value: f128, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u128, &bytes, @bitCast(value), .big);
    for (bytes, 0..) |byte, i| {
        if (i != 0) try writer.writeAll(", ");
        try writer.print("0x{X:0>2}", .{byte});
    }
}

/// Format a wide constant used as a default in a native C or C++ field.
pub fn cLongFloatDefault(alloc: std.mem.Allocator, value: f128, resolved: ir.TypeRef) ![]u8 {
    if (resolved == .base) switch (resolved.base) {
        .float => return std.fmt.allocPrint(alloc, "{f}f", .{floatLiteral(try checkedFloatCast(f32, value))}),
        .double => return std.fmt.allocPrint(alloc, "{f}", .{floatLiteral(try checkedFloatCast(f64, value))}),
        else => {},
    };
    return std.fmt.allocPrint(alloc, "{{{{{f}}}}}", .{binary128Octets(value)});
}

/// Map an imported IDL module name to the generated C/C++ include stem.
/// Most modules use their lowercase name. DDS -> dcps is the only known
/// historical filename mismatch; add an Options-provided override map here if
/// another vendor module needs a non-default stem.
pub fn includeStemForImport(alloc: std.mem.Allocator, import_name: []const u8) ![]u8 {
    if (std.mem.eql(u8, import_name, "DDS")) return alloc.dupe(u8, "dcps");
    return std.ascii.allocLowerString(alloc, import_name);
}

// ── XRCE profile validation ───────────────────────────────────────────────────

/// Validate that `spec` conforms to the XRCE profile constraints:
///   - All structs and unions must be `@final` (no @appendable or @mutable).
///   - All sequence members must be bounded (`sequence<T, N>`).
///   - No `map<K,V>` members (no standard XCDR1 encoding for maps).
///
/// Returns `error.XrceProfileViolation` on the first violation found.
/// Diagnostic messages are written to `diag` when non-null.
pub fn validateXrce(spec: *const ir.Spec, diag: ?*std.Io.Writer) !void {
    for (spec.items) |item| {
        try validateXrceItem(item, diag);
    }
}

fn validateXrceItem(item: ir.ModuleItem, diag: ?*std.Io.Writer) !void {
    switch (item) {
        .module => |m| for (m.items) |sub| try validateXrceItem(sub, diag),
        .type_decl => |td| try validateXrceTypeDecl(td, diag),
        .const_ => {},
    }
}

fn validateXrceTypeDecl(td: ir.TypeDecl, diag: ?*std.Io.Writer) !void {
    switch (td) {
        .struct_ => |s| {
            if (s.annotations.extensibility != .final) {
                if (diag) |w| try w.print(
                    "zidl: xrce: struct '{s}' is @{s}; only @final is allowed in XRCE profile\n",
                    .{ s.name, @tagName(s.annotations.extensibility) },
                );
                return error.XrceProfileViolation;
            }
            for (s.members) |m| {
                if (m.annotations.is_optional) {
                    if (diag) |w| try w.print(
                        "zidl: xrce: {s}.{s} is @optional; optional members require XCDR2 and are not supported in XRCE profile\n",
                        .{ s.name, m.name },
                    );
                    return error.XrceProfileViolation;
                }
                try validateXrceTypeRef(m.type_ref, s.name, m.name, diag);
            }
        },
        .union_ => |u| {
            if (u.annotations.extensibility != .final) {
                if (diag) |w| try w.print(
                    "zidl: xrce: union '{s}' is @{s}; only @final is allowed in XRCE profile\n",
                    .{ u.name, @tagName(u.annotations.extensibility) },
                );
                return error.XrceProfileViolation;
            }
            for (u.cases) |c| try validateXrceTypeRef(c.type_ref, u.name, c.name, diag);
        },
        else => {},
    }
}

fn validateXrceTypeRef(tr: ir.TypeRef, type_name: []const u8, member_name: []const u8, diag: ?*std.Io.Writer) !void {
    switch (tr) {
        .sequence => |s| {
            if (s.bound == null) {
                if (diag) |w| try w.print(
                    "zidl: xrce: {s}.{s} is an unbounded sequence; only bounded sequences are allowed in XRCE profile\n",
                    .{ type_name, member_name },
                );
                return error.XrceProfileViolation;
            }
            try validateXrceTypeRef(s.element.*, type_name, member_name, diag);
        },
        .string => |bound| {
            if (bound == null) {
                if (diag) |w| try w.print(
                    "zidl: xrce: {s}.{s} is an unbounded string; only bounded strings are allowed in XRCE profile\n",
                    .{ type_name, member_name },
                );
                return error.XrceProfileViolation;
            }
        },
        .wstring => {
            if (diag) |w| try w.print(
                "zidl: xrce: {s}.{s} uses wstring, which is not supported by the heap-free XRCE Zig output yet\n",
                .{ type_name, member_name },
            );
            return error.XrceProfileViolation;
        },
        .map => {
            if (diag) |w| try w.print(
                "zidl: xrce: {s}.{s} uses a map type which is not supported in XRCE profile\n",
                .{ type_name, member_name },
            );
            return error.XrceProfileViolation;
        },
        .named => |td| switch (td) {
            .typedef => |t| try validateXrceTypeRef(t.type_ref, type_name, member_name, diag),
            else => {},
        },
        else => {},
    }
}

// ── Backend vtable ────────────────────────────────────────────────────────────

/// A code-generation backend.  Stateless vtable + opaque context pointer.
///
/// The caller creates a concrete backend (e.g. `CBackend.create(alloc)`),
/// obtains a `Backend` value via `.backend()`, and drives it through
/// `generate` / `deinit`.
pub const Backend = struct {
    ctx: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// Language identifier, used to filter `@verbatim(language="…")` blocks.
        /// E.g. `"c"`, `"cpp"`, `"java"`, `"zig"`.
        language_id: []const u8,
        /// Generate output files for the given IR spec.
        generate: *const fn (ctx: *anyopaque, spec: *const ir.Spec, opts: Options) anyerror!void,
        /// Release backend-specific resources.
        deinit: *const fn (ctx: *anyopaque) void,
    };

    pub fn generate(self: Backend, spec: *const ir.Spec, opts: Options) anyerror!void {
        try opts.validateHandleRetirement();
        var cache: memo.Cache = .{};
        const previous = memo.begin(&cache);
        defer memo.end(&cache, previous);
        return self.vtable.generate(self.ctx, spec, opts);
    }

    pub fn deinit(self: Backend) void {
        self.vtable.deinit(self.ctx);
    }

    pub fn languageId(self: Backend) []const u8 {
        return self.vtable.language_id;
    }
};

// ── Name utilities ────────────────────────────────────────────────────────────

/// Convert a `"::"` -separated IDL qualified name into a `"_"` -separated C
/// identifier.
///
///   `"Foo::Bar::Baz"` → `"Foo_Bar_Baz"`
///   `"Simple"`        → `"Simple"`
///
/// Each `"::"` pair is collapsed to a single `'_'`.
/// Caller owns the returned slice (allocated with `alloc`).
pub fn cNameFromQualified(alloc: std.mem.Allocator, qname: []const u8) ![]u8 {
    // Worst case: no "::" — output length equals input length.
    var out = try alloc.alloc(u8, qname.len);
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < qname.len) {
        if (i + 1 < qname.len and qname[i] == ':' and qname[i + 1] == ':') {
            out[out_i] = '_';
            out_i += 1;
            i += 2;
        } else {
            out[out_i] = qname[i];
            out_i += 1;
            i += 1;
        }
    }
    return alloc.realloc(out, out_i);
}

/// Like `cNameFromQualified`, but prepends `prefix` to the flattened result.
///
///   `"Foo::Bar"`, prefix `"DDS_"` → `"DDS_Foo_Bar"`
///   `"Simple"`,   prefix `""`     → `"Simple"` (no extra allocation)
///
/// Caller owns the returned slice (allocated with `alloc`).
pub fn prefixedCNameFromQualified(
    alloc: std.mem.Allocator,
    qname: []const u8,
    prefix: []const u8,
) ![]u8 {
    const flat = try cNameFromQualified(alloc, qname);
    if (prefix.len == 0) return flat;
    defer alloc.free(flat);
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, flat });
}

/// True for `@callback`-annotated interfaces (listener interfaces), which get a
/// plain C callback struct instead of an entity opaque handle / vtable.
///
/// Thin re-export of the canonical `ir.isCallbackInterface`: kept as a
/// function here (rather than deleting it and updating every call site to say
/// `ir.isCallbackInterface`) since this backend module is where callers
/// naturally look for it.
pub fn isCallbackInterface(iface: *const ir.Interface) bool {
    return ir.isCallbackInterface(iface);
}

/// For an operation taking an `in` `@callback` argument, the value it returns
/// on success, from `@success_result` on its return type. Any other value
/// means it registered none of its callback arguments, so the caller still
/// owns the registrations it built for them. Null when `op` takes no callback
/// or its return type has no `@success_result`: its return value then says
/// nothing about whether it kept them.
pub fn callbackSuccessResult(op: *const ir.Operation) ?i64 {
    const ok = ir.successResult(op.return_type orelse return null) orelse return null;
    for (op.params) |p| {
        if (p.mode == .in_ and callbackInterfaceOf(p.type_ref) != null) return ok;
    }
    return null;
}

/// The `@callback` interface `op` hands back when it is a callback getter:
/// it takes no arguments and returns a `@callback` interface, or an alias of
/// one, which can only be a callback its provider holds. Its name plays no
/// part. Null for any other operation.
pub fn callbackGetterType(op: *const ir.Operation) ?*const ir.Interface {
    if (op.params.len != 0) return null;
    return callbackInterfaceOf(op.return_type orelse return null);
}

/// The `@callback` interface `type_ref` names, directly or through typedefs
/// aliasing it (an array typedef is not an alias). Null for any other type.
pub fn callbackInterfaceOf(type_ref: ir.TypeRef) ?*const ir.Interface {
    var tr = type_ref;
    while (true) {
        const td = switch (tr) {
            .named => |n| n,
            else => return null,
        };
        switch (td) {
            .typedef => |t| {
                if (t.dimensions.len != 0) return null;
                tr = t.type_ref;
            },
            .interface => |iface| return if (isCallbackInterface(iface)) iface else null,
            else => return null,
        }
    }
}

/// Thin re-export of the canonical `ir.hasSharedCAbiBox`, for the same reason
/// as `isCallbackInterface` above.
pub fn hasSharedCAbiBox(iface: *const ir.Interface) bool {
    return ir.hasSharedCAbiBox(iface);
}

/// Collect the qualified names of every (non-callback) interface that appears
/// as a `base` of some other (non-callback) interface, anywhere in `items` —
/// transitively, not just direct bases (see `collectBaseChain`).
///
/// Used by the C++ backend's `ifaceDeclaresNativeHandle` to decide whether an
/// interface gets its own `native_handle()` override or must instead delegate
/// to a base's: an interface with no bases of its own that is *also* used as
/// a base by more than one derived interface would otherwise get an
/// ambiguous, conflicting `native_handle()` declared once per derived class
/// under C++ multiple inheritance.
pub fn collectEntityBaseNames(
    alloc: std.mem.Allocator,
    items: []const ir.ModuleItem,
    result: *std.StringHashMapUnmanaged(void),
) anyerror!void {
    for (items) |item| {
        switch (item) {
            .module => |m| try collectEntityBaseNames(alloc, m.items, result),
            .type_decl => |td| switch (td) {
                .interface => |iface| {
                    if (!isCallbackInterface(iface)) {
                        try collectBaseChain(alloc, iface, result);
                    }
                },
                else => {},
            },
            else => {},
        }
    }
}

/// `collectEntityBaseNames` for a flat interface list -- an `ir.Spec`'s
/// `imported_interfaces`. An imported interface that is a base only within
/// its own file (e.g. `DDS::TopicDescription`, based by `DDS::Topic`) must
/// still count as a base in an importing file's pass, or that pass treats it
/// as a leaf that owns a `native_handle()` its own header never declared.
pub fn collectEntityBaseNamesFromList(
    alloc: std.mem.Allocator,
    ifaces: []const *const ir.Interface,
    result: *std.StringHashMapUnmanaged(void),
) anyerror!void {
    for (ifaces) |iface| {
        if (!isCallbackInterface(iface)) try collectBaseChain(alloc, iface, result);
    }
}

/// Walk `iface`'s base chain transitively (base-of-base, ...), adding every
/// ancestor's qualified name to `result`. Direct-bases-only would miss an
/// ancestor declared in an *imported* file: e.g. `zzdds::DomainParticipant`
/// (in `zzdds.idl`) directly bases `DDS::DomainParticipant`, which itself
/// bases `DDS::Entity` (in `dcps.idl`) — `DDS::Entity` is just as much "used
/// as a base" as `DDS::DomainParticipant` is, and needs to be excluded from
/// `ifaceDeclaresNativeHandle`'s leaf-entity check the same way, or it would
/// look like an undeclared leaf the moment a *different* file's generation
/// pass asks the question (its own `.bases` are only visible transitively
/// now that the IR builder's cross-module fill preserves them — see
/// `resetNonCallbackInterfaces` in `ir/builder.zig`).
fn collectBaseChain(
    alloc: std.mem.Allocator,
    iface: *const ir.Interface,
    result: *std.StringHashMapUnmanaged(void),
) anyerror!void {
    for (iface.bases) |base| {
        switch (base) {
            .interface => |b| if (!isCallbackInterface(b)) {
                try result.put(alloc, b.qualified_name, {});
                try collectBaseChain(alloc, b, result);
            },
            else => {},
        }
    }
}

/// Frees every `ArrayListUnmanaged` value in a map populated by
/// `collectSharedCAbiBoxFamilies`, then the map itself. `StringHashMapUnmanaged`'s
/// own `deinit` only frees its bucket storage, not per-value allocations.
pub fn deinitFamilies(
    alloc: std.mem.Allocator,
    map: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const ir.Interface)),
) void {
    var it = map.valueIterator();
    while (it.next()) |list| list.deinit(alloc);
    map.deinit(alloc);
}

/// Walks `iface`'s *primary* base chain (`bases[0]` only, never a secondary
/// base) upward for as long as each step is itself `@shared_c_abi_box`
/// (`ir.hasSharedCAbiBox`), stopping at the last annotated ancestor — the
/// interface every member of that chain shares one physical C-ABI box with.
/// Mirrors the walk `zig.zig`'s `CAbiViews` nesting already does (`iface.bases[0]
/// == .interface and hasSharedCAbiBox(iface.bases[0].interface)`), so this
/// answers exactly "which interfaces did the Zig-side box-identity fix
/// actually unify" — the grouping any backend-level identity cache (C++'s
/// `_getOrCreate`, a future Java box cache) needs to mirror to stay
/// consistent with it.
///
/// Returns `iface` itself if `iface` isn't `@shared_c_abi_box` at all, or has
/// no annotated primary base — the trivial one-member-family case.
pub fn sharedCAbiBoxFamilyRoot(iface: *const ir.Interface) *const ir.Interface {
    if (!ir.hasSharedCAbiBox(iface)) return iface;
    var cur = iface;
    while (cur.bases.len > 0 and cur.bases[0] == .interface and ir.hasSharedCAbiBox(cur.bases[0].interface)) {
        cur = cur.bases[0].interface;
    }
    return cur;
}

/// For every non-callback interface anywhere in `items`, groups it under its
/// `sharedCAbiBoxFamilyRoot`'s qualified name. An interface that isn't
/// `@shared_c_abi_box` (or has no annotated family) ends up alone in its own
/// singleton group, keyed by its own qualified name — same shape as an
/// un-annotated interface always had, so a caller can treat "family size 1"
/// as "nothing to change here" without a separate check.
///
/// This only ever walks `bases[0]` — a secondary base (e.g. `Topic`'s `TopicDescription`)
/// deliberately does NOT pull its implementors into the primary chain's
/// family, matching the "known limitation" the box-identity design already
/// calls out: secondary-base views keep their own independently-cached box,
/// so they must also keep their own independent identity cache here.
pub fn collectSharedCAbiBoxFamilies(
    alloc: std.mem.Allocator,
    items: []const ir.ModuleItem,
    result: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const ir.Interface)),
) anyerror!void {
    for (items) |item| {
        switch (item) {
            .module => |m| try collectSharedCAbiBoxFamilies(alloc, m.items, result),
            .type_decl => |td| switch (td) {
                .interface => |iface| {
                    if (!isCallbackInterface(iface)) {
                        const root = sharedCAbiBoxFamilyRoot(iface);
                        const gop = try result.getOrPut(alloc, root.qualified_name);
                        if (!gop.found_existing) gop.value_ptr.* = .empty;
                        try gop.value_ptr.append(alloc, iface);
                    }
                },
                else => {},
            },
            else => {},
        }
    }
}

// ── TypeObject constants ──────────────────────────────────────────────────────

/// `bytes` as `0xXX` literals, 16 to a line; each line starts with `indent`
/// and ends with a comma and a newline. Caller frees.
pub fn hexByteLines(alloc: std.mem.Allocator, bytes: []const u8, indent: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < bytes.len) : (i += 16) {
        try out.appendSlice(alloc, indent);
        for (bytes[i..@min(i + 16, bytes.len)], 0..) |b, j| {
            if (j > 0) try out.append(alloc, ' ');
            try out.print(alloc, "0x{X:0>2},", .{b});
        }
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "cNameFromQualified: nested" {
    const a = try cNameFromQualified(testing.allocator, "Foo::Bar::Baz");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("Foo_Bar_Baz", a);
}

test "cNameFromQualified: simple" {
    const b = try cNameFromQualified(testing.allocator, "Simple");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("Simple", b);
}

test "cNameFromQualified: empty" {
    const c = try cNameFromQualified(testing.allocator, "");
    defer testing.allocator.free(c);
    try testing.expectEqualStrings("", c);
}

test "cNameFromQualified: single level" {
    const d = try cNameFromQualified(testing.allocator, "Foo::Bar");
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("Foo_Bar", d);
}

test "prefixedCNameFromQualified: with prefix" {
    const a = try prefixedCNameFromQualified(testing.allocator, "Foo::Bar", "DDS_");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("DDS_Foo_Bar", a);
}

test "prefixedCNameFromQualified: empty prefix matches cNameFromQualified" {
    const b = try prefixedCNameFromQualified(testing.allocator, "Foo::Bar", "");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("Foo_Bar", b);
}

test "prefixedCNameFromQualified: simple name with prefix" {
    const c = try prefixedCNameFromQualified(testing.allocator, "Simple", "NS_");
    defer testing.allocator.free(c);
    try testing.expectEqualStrings("NS_Simple", c);
}

test "hexByteLines puts 16 bytes on a line" {
    const alloc = std.testing.allocator;
    var bytes: [17]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i * 15);
    const text = try hexByteLines(alloc, &bytes, "  ");
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "  0x00, 0x0F, 0x1E, 0x2D, 0x3C, 0x4B, 0x5A, 0x69, 0x78, 0x87, 0x96, 0xA5, 0xB4, 0xC3, 0xD2, 0xE1,\n" ++
            "  0xF0,\n",
        text,
    );
}

// ── XRCE validation tests ─────────────────────────────────────────────────────

const parser_mod = @import("../parser.zig");
const semantic_mod = @import("../semantic/root.zig");

fn buildTestIr(alloc: std.mem.Allocator, source: []const u8) !ir.Spec {
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    return ir.build(alloc, &spec, az.global_scope, &.{});
}

test "xrce validate: @final struct with bounded sequence passes" {
    var ir_spec = try buildTestIr(testing.allocator, "@final struct S { long x; sequence<long, 4> xs; };");
    defer ir_spec.deinit();
    try validateXrce(&ir_spec, null);
}

test "xrce validate: @appendable struct fails" {
    var ir_spec = try buildTestIr(testing.allocator, "@appendable struct S { long x; };");
    defer ir_spec.deinit();
    try testing.expectError(error.XrceProfileViolation, validateXrce(&ir_spec, null));
}

test "xrce validate: @mutable struct fails" {
    var ir_spec = try buildTestIr(testing.allocator, "@mutable struct S { long x; };");
    defer ir_spec.deinit();
    try testing.expectError(error.XrceProfileViolation, validateXrce(&ir_spec, null));
}

test "xrce validate: unbounded sequence fails" {
    var ir_spec = try buildTestIr(testing.allocator, "struct S { sequence<long> xs; };");
    defer ir_spec.deinit();
    try testing.expectError(error.XrceProfileViolation, validateXrce(&ir_spec, null));
}

test "xrce validate: bounded sequence passes" {
    var ir_spec = try buildTestIr(testing.allocator, "struct S { sequence<long, 8> xs; };");
    defer ir_spec.deinit();
    try validateXrce(&ir_spec, null);
}

test "xrce validate: unbounded string fails" {
    var ir_spec = try buildTestIr(testing.allocator, "struct S { string name; };");
    defer ir_spec.deinit();
    try testing.expectError(error.XrceProfileViolation, validateXrce(&ir_spec, null));
}

test "xrce validate: bounded string passes" {
    var ir_spec = try buildTestIr(testing.allocator, "struct S { string<16> name; };");
    defer ir_spec.deinit();
    try validateXrce(&ir_spec, null);
}

test "xrce validate: optional member fails" {
    var ir_spec = try buildTestIr(testing.allocator, "struct S { @optional long x; };");
    defer ir_spec.deinit();
    try testing.expectError(error.XrceProfileViolation, validateXrce(&ir_spec, null));
}

test "xrce validate: wstring fails" {
    var ir_spec = try buildTestIr(testing.allocator, "struct S { wstring<8> name; };");
    defer ir_spec.deinit();
    try testing.expectError(error.XrceProfileViolation, validateXrce(&ir_spec, null));
}

test "xrce validate: @appendable in nested module fails" {
    var ir_spec = try buildTestIr(testing.allocator, "module M { @appendable struct S { long x; }; };");
    defer ir_spec.deinit();
    try testing.expectError(error.XrceProfileViolation, validateXrce(&ir_spec, null));
}

test "retirement query requires a hook and a C function name" {
    try (Options{ .input_stem = "test" }).validateHandleRetirement();
    try (Options{ .input_stem = "test", .listener_failure_report = "report_2" }).validateHandleRetirement();
    try std.testing.expectError(error.InvalidListenerFailureReportName, (Options{ .input_stem = "test", .listener_failure_report = "2report" }).validateHandleRetirement());
    try (Options{ .input_stem = "test", .handle_retire_hook = "observe" }).validateHandleRetirement();
    try std.testing.expectError(error.HandleRetireQueryRequiresHook, (Options{ .input_stem = "test", .handle_retire_query = "query" }).validateHandleRetirement());
    try (Options{ .input_stem = "test", .handle_retire_hook = "observe", .handle_retire_query = "query_2" }).validateHandleRetirement();
    for ([_][]const u8{ "2query", "query-name", "query()", "query name" }) |name| {
        try std.testing.expectError(error.InvalidHandleRetireQueryName, (Options{ .input_stem = "test", .handle_retire_hook = "observe", .handle_retire_query = name }).validateHandleRetirement());
    }
}

/// The C condition under which union case `cas` is the selected one, for the
/// discriminator C expression `expr`: one of its labels, or, for the default
/// case, none of the others'. Enumerator labels compare as their values.
pub fn cUnionCaseCondition(alloc: std.mem.Allocator, u: *const ir.Union, cas: ir.UnionCase, expr: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const is_default = cas.labels.len == 0 or for (cas.labels) |l| {
        if (l == .default) break true;
    } else false;
    if (is_default) {
        for (u.cases) |other| {
            if (std.mem.eql(u8, other.name, cas.name)) continue;
            for (other.labels) |l| {
                if (l == .default) continue;
                if (out.items.len > 0) try out.appendSlice(alloc, " && ");
                try out.print(alloc, "({s}) != {d}", .{ expr, try unionLabelValue(u, l) });
            }
        }
        if (out.items.len == 0) try out.appendSlice(alloc, "1");
    } else for (cas.labels) |l| {
        if (out.items.len > 0) try out.appendSlice(alloc, " || ");
        try out.print(alloc, "({s}) == {d}", .{ expr, try unionLabelValue(u, l) });
    }
    return out.toOwnedSlice(alloc);
}

/// A non-default union label's integer value.
pub fn unionLabelValue(u: *const ir.Union, label: ir.UnionLabel) !i128 {
    return switch (label) {
        .integer => |v| v,
        .boolean => |b| @intFromBool(b),
        .enumerator => |name| blk: {
            const disc = cdr_skip.resolveAlias(u.discriminant);
            if (disc == .named and disc.named == .enum_) {
                for (disc.named.enum_.enumerators) |e| if (std.mem.eql(u8, e.name, name)) break :blk @intCast(e.value);
            }
            return error.UnsupportedUnionLabel;
        },
        .default => unreachable,
    };
}
