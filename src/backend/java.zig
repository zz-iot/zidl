//! Java language mapping backend (OMG formal/21-08-01 v1.0).
//!
//! Generates a single `<stem>.java` file per IDL spec containing:
//!   - Module    → nested `public static class ModuleName`
//!   - Struct    → `public static class Name implements java.io.Serializable`
//!   - Union     → `public static final class Name implements java.io.Serializable`
//!   - Enum      → `public enum Name` with value/getValue/valueOf(int)
//!   - Bitmask   → `public static final class Name` with bit-flag constants
//!   - Bitset    → `public static final class Name` with an `int`/`long` backing
//!                 field, per-bitfield get_/set_ accessors, and CDR serialize/
//!                 deserialize over the backing integer
//!   - Typedef   → transparent (no Java type emitted; resolved through)
//!   - Native    → no Java output
//!   - Exception → `public static class Name extends RuntimeException`
//!   - Interface → `public interface Name`
//!   - Const     → `public static final class NAME { public static final T value = V; }`
//!
//! ## Primitive type mapping (IDL → Java, Tables 7.2/7.3)
//!
//!   int8 / uint8 / octet                        → byte
//!   short / int16 / unsigned short / uint16     → short
//!   long / int32 / unsigned long / uint32       → int
//!   long long / int64 / unsigned long long / uint64 → long
//!   float                                       → float
//!   double                                      → double
//!   long double                                 → io.zidl.cdr.Float128
//!   char                                        → char  (8-bit CDR)
//!   wchar                                       → char  (16-bit CDR)
//!   boolean                                     → boolean
//!   string / wstring (any bound)                → String
//!   sequence<T>                                 → java.util.List<BoxedT>
//!   T[N] / T[N1][N2]                            → T[] / T[][]
//!   fixed<D,S>                                  → double
//!   map<K,V>                                    → java.util.Map<BoxedK,BoxedV>
//!
//! ## CDR serialization (when --no-typesupport is absent)
//!
//!   Generates XCDR2 LE inline serialization using java.nio.ByteBuffer.
//!   Alignment is relative to `_cdrBase` (buffer position = CDR offset 0).
//!   XCDR2 max alignment = 4 bytes (8-byte types use align-4, not align-8).
//!   @appendable structs emit a 4-byte DHEADER before members.
//!   @key members cause emission of a `serializeKey` method.
//!
//! ## Naming scheme
//!
//!   IDL Naming Scheme (§7.1.1): member names kept as-is.
//!   Getter: `get_memberName()`, setter: `set_memberName(value)`.

const std = @import("std");
const cdr_skip = @import("cdr_skip.zig");
const canonical = @import("canonical_key.zig");
const ast = @import("../ast.zig");
const ir = @import("../ir/root.zig");
const memo = @import("memo.zig");
const interface = @import("interface.zig");
const c_backend = @import("c.zig");
const xtypes = @import("../xtypes/root.zig");

/// Base64 characters per line and per string literal of a generated
/// TypeObject method (`emitTypeObjectMethods`).
const java_base64_line = 76;
const java_base64_literal = 760 * java_base64_line;

// ── Public backend struct ─────────────────────────────────────────────────────

pub const JavaBackend = struct {
    alloc: std.mem.Allocator,

    pub fn create(alloc: std.mem.Allocator) !*JavaBackend {
        const self = try alloc.create(JavaBackend);
        self.* = .{ .alloc = alloc };
        return self;
    }

    pub fn backend(self: *JavaBackend) interface.Backend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = interface.Backend.Vtable{
        .language_id = "java",
        .generate = vtableGenerate,
        .deinit = vtableDeinit,
    };

    fn vtableGenerate(
        ctx: *anyopaque,
        spec: *const ir.Spec,
        opts: interface.Options,
    ) anyerror!void {
        const self: *JavaBackend = @ptrCast(@alignCast(ctx));

        const io = std.Io.Threaded.global_single_threaded.io();

        if (opts.split_files) {
            try generateSplitFiles(self.alloc, io, spec, opts);
            return;
        }

        var content = std.ArrayList(u8).empty;
        defer content.deinit(self.alloc);
        try generateFile(self.alloc, spec, opts, &content);

        const class_name = try stemToClassName(self.alloc, opts.input_stem);
        defer self.alloc.free(class_name);
        const filename = try std.fmt.allocPrint(self.alloc, "{s}.java", .{class_name});
        defer self.alloc.free(filename);
        try writeOutputFile(self.alloc, io, opts, filename, content.items);

        // ── FooImpl.java (per interface) + <stem>_jni.c ──────────────────────
        if (opts.generate_interfaces) {
            var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
            defer ifaces.deinit(self.alloc);
            try collectInterfaces(self.alloc, spec.items, &ifaces);

            for (ifaces.items) |iface| {
                var impl_buf = std.ArrayList(u8).empty;
                defer impl_buf.deinit(self.alloc);
                try generateImplFile(self.alloc, spec, iface, class_name, opts, &impl_buf);
                const impl_filename = try std.fmt.allocPrint(self.alloc, "{s}{s}Impl.java", .{ opts.type_prefix, iface.name });
                defer self.alloc.free(impl_filename);
                try writeOutputFile(self.alloc, io, opts, impl_filename, impl_buf.items);
            }

            var jni_buf = std.ArrayList(u8).empty;
            defer jni_buf.deinit(self.alloc);
            try generateJniSource(self.alloc, spec, opts, &jni_buf);
            const jni_filename = try std.fmt.allocPrint(self.alloc, "{s}_jni.c", .{opts.input_stem});
            defer self.alloc.free(jni_filename);
            try writeOutputFile(self.alloc, io, opts, jni_filename, jni_buf.items);
        }
    }

    fn vtableDeinit(ctx: *anyopaque) void {
        const self: *JavaBackend = @ptrCast(@alignCast(ctx));
        self.alloc.destroy(self);
    }
};

// A Java field may share a method name. Only check fields declared in
// this class, including fallback masks on inherited and wide topics.
fn checkStructFields(opts: interface.Options, s: *const ir.Struct) !void {
    try opts.checkMemberNames("Java", s, &.{"serialVersionUID"}, "serialization field", error.GeneratedNameCollision);
    if (opts.no_typesupport) return;
    try opts.checkMemberNames("Java", s, &.{"HAS_KEY"}, "codec constant", error.GeneratedNameCollision);
    if (structHasKeyJava(s)) try opts.checkMemberNames("Java", s, &.{"KEY_HASH_FORCE_MD5"}, "key hash constant", error.GeneratedNameCollision);
    if (interface.supportsSelection(s)) try opts.checkMemberNames("Java", s, &.{"KEY_FIELD_MASK"}, "field mask constant", error.GeneratedNameCollision);
}

/// Java forbids reusing any enclosing type's simple name. Modules and
/// the file wrapper exist only in ordinary output. Interfaces can still
/// contain nested declarations in split output.
const JavaScope = struct {
    parent: ?*const JavaScope = null,
    name: []const u8,
    wrapper: bool = false,

    fn check(parent: ?*const JavaScope, opts: interface.Options, prefix: []const u8, name: []const u8, qualified: []const u8) !void {
        var current = parent;
        while (current) |scope| : (current = scope.parent) {
            if (!std.mem.startsWith(u8, scope.name, prefix) or !std.mem.eql(u8, scope.name[prefix.len..], name)) continue;
            if (opts.diagnostic) |writer| try writer.print(
                "Java: '{s}' conflicts with enclosing type '{s}'. {s}",
                .{ qualified, scope.name, if (scope.wrapper) "Rename the input file or use --split-files." else "Rename the nested declaration or its enclosing type." },
            );
            return error.JavaEnclosingNameCollision;
        }
    }

    fn declaration(parent: ?*const JavaScope, alloc: std.mem.Allocator, opts: interface.Options, td: ir.TypeDecl) anyerror!void {
        // Transparent aliases and native declarations emit only comments.
        if (td == .typedef or td == .native) return;
        try check(parent, opts, opts.type_prefix, ir.typeDeclName(td), ir.typeDeclQualifiedName(td));
        switch (td) {
            .struct_ => |s| try checkStructFields(opts, s),
            .union_ => |u| {
                try opts.checkMemberNames("Java", u, &.{ "serialVersionUID", "_discriminator" }, "union field", error.GeneratedNameCollision);
                // The case getter would have the same signature as the discriminator getter.
                try opts.checkMemberNames("Java", u, &.{"discriminator"}, "accessor get_discriminator() for", error.GeneratedNameCollision);
            },
            .enum_ => |e| try opts.checkMemberNames("Java", e, &.{"value"}, "enum field", error.GeneratedNameCollision),
            // Generated as its final struct, so its fields are a struct's.
            .exception => |ex| try checkStructFields(opts, ex.as_struct),
            .interface => |iface| {
                const name = try std.mem.concat(alloc, u8, &.{ opts.type_prefix, iface.name });
                defer alloc.free(name);
                const scope = JavaScope{ .parent = parent, .name = name };
                for (iface.type_decls) |nested| try declaration(&scope, alloc, opts, nested);
                for (iface.consts) |c| try check(&scope, opts, opts.type_prefix, c.name, c.qualified_name);
            },
            else => {},
        }
    }

    fn items(self: *const JavaScope, alloc: std.mem.Allocator, opts: interface.Options, list: []const ir.ModuleItem) !void {
        for (list) |item| switch (item) {
            .module => |m| {
                if (m.items.len == 0) continue;
                try check(self, opts, "", m.name, m.qualified_name);
                const scope = JavaScope{ .parent = self, .name = m.name };
                try scope.items(alloc, opts, m.items);
            },
            .type_decl => |td| try declaration(self, alloc, opts, td),
            .const_ => |c| try check(self, opts, opts.type_prefix, c.name, c.qualified_name),
        };
    }
};

fn validateJavaMapping(alloc: std.mem.Allocator, spec: *const ir.Spec, opts: interface.Options) !void {
    if (opts.generate_interfaces) try validateJavaJniValues(alloc, spec, opts);
}

/// Refuse, naming it, what the JNI bridge can't marshal: a member or case
/// of a struct or union it marshals (`JValueTypes`) whose type has no Java
/// C-ABI mapping, and a `long double` or wide string passed on its own.
fn validateJavaJniValues(alloc: std.mem.Allocator, spec: *const ir.Spec, opts: interface.Options) !void {
    var types = JValueTypes{};
    defer types.deinit(alloc);
    try types.collect(alloc, spec, .{});
    for (types.structs.items) |s| {
        for (s.members) |m| try checkJavaSlot(opts, s.qualified_name, m.name, m.type_ref, m.dimensions);
    }
    for (types.unions.items) |u| {
        const d = jResolve(u.discriminant) catch null;
        if (d == null or (primitiveInfo(d.?.kind) == null and d.?.kind != .enum_) or d.?.dims.len > 0)
            try opts.unsupportedMember("Java", u.qualified_name, "discriminator", "the C ABI does not pass this discriminator type", error.UnsupportedJavaInterfaceType);
        for (u.cases) |cas| try checkJavaSlot(opts, u.qualified_name, cas.name, cas.type_ref, cas.dimensions);
    }
    try checkJavaBareValues(alloc, opts, spec.items);
}

fn checkJavaSlot(opts: interface.Options, owner: []const u8, name: []const u8, tr: ir.TypeRef, dims: []const u64) !void {
    const r = jResolve(tr) catch |err| {
        const what = switch (err) {
            error.JavaArrayOfArrayTypedef => "an array of an array typedef",
            error.JavaValueUnsupported => jUnsupported(tr),
        };
        return javaRefuseSlot(opts, owner, name, what);
    };
    if (dims.len > 0 and r.dims.len > 0) return javaRefuseSlot(opts, owner, name, "an array of an array typedef");
    switch (r.kind) {
        .sequence => |seq| try checkJavaSlot(opts, owner, name, seq.element.*, &.{}),
        .map => |m| {
            try checkJavaSlot(opts, owner, name, m.key.*, &.{});
            try checkJavaSlot(opts, owner, name, m.value.*, &.{});
        },
        else => {},
    }
}

fn javaRefuseSlot(opts: interface.Options, owner: []const u8, name: []const u8, what: []const u8) !void {
    var buf: [128]u8 = undefined;
    const reason = std.fmt.bufPrint(&buf, "the C ABI does not pass {s} yet", .{what}) catch "the C ABI does not pass this type yet";
    try opts.unsupportedMember("Java", owner, name, reason, error.UnsupportedJavaInterfaceType);
}

/// A `long double` or wide string as a parameter, result or attribute: the
/// bridge passes those as their JNI scalars, which these aren't.
fn checkJavaBareValues(alloc: std.mem.Allocator, opts: interface.Options, items: []const ir.ModuleItem) !void {
    for (items) |item| switch (item) {
        .module => |m| try checkJavaBareValues(alloc, opts, m.items),
        .type_decl => |td| if (td == .interface) {
            const iface = td.interface;
            for (iface.attributes) |a| try checkJavaBareValue(opts, a.type_ref, iface.qualified_name, a.name);
            try checkJavaBridged(alloc, opts, iface);
            for ([_][]const ir.Operation{ iface.operations, iface.constructors, iface.statics }) |ops| for (ops) |op| {
                const owner = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ iface.qualified_name, op.name });
                defer alloc.free(owner);
                if (op.return_type) |rt| try checkJavaBareValue(opts, rt, owner, "result");
                for (op.params) |p| try checkJavaBareValue(opts, p.type_ref, owner, p.name);
            };
        },
        .const_ => {},
    };
}

/// An entity interface's operation or attribute the JNI bridge doesn't
/// marshal: refused here, rather than generated as a method that throws.
/// (A listener interface's methods are Java's to implement; the loan
/// operations are written by hand.)
fn checkJavaBridged(alloc: std.mem.Allocator, opts: interface.Options, iface: *const ir.Interface) !void {
    if (interface.isCallbackInterface(iface)) return checkJavaListener(alloc, opts, iface);
    // Constructors and statics are bridged as operations are, and refused
    // the same way before anything is written.
    for ([_][]const ir.Operation{ iface.operations, iface.constructors, iface.statics }) |ops| for (ops) |*op| {
        if (isWriteLoanBufferOp(iface.name, op.name) or Generator.isReadLoanBufferOp(iface.qualified_name, op.name)) continue;
        if (opIsJniSupported(op)) continue;
        const owner = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ iface.qualified_name, op.name });
        defer alloc.free(owner);
        for (op.params) |p| {
            if (paramIsJniSupported(p)) continue;
            const why = if (p.mode != .in_ and (classifyTypeRef(p.type_ref) == .scalar or classifyTypeRef(p.type_ref) == .string))
                "the JNI bridge does not return a value through an out or inout parameter of this type yet"
            else
                "the JNI bridge does not marshal this type here yet";
            try opts.unsupportedMember("Java", owner, p.name, why, error.UnsupportedJavaInterfaceType);
        }
        try opts.unsupportedMember("Java", owner, "result", "the JNI bridge does not marshal this type here yet", error.UnsupportedJavaInterfaceType);
    };
    for (iface.attributes) |*a| {
        if (!attrIsJniSupported(a))
            try opts.unsupportedMember("Java", iface.qualified_name, a.name, "the JNI bridge does not marshal this attribute's type yet", error.UnsupportedJavaInterfaceType);
    }
}

/// What a listener's trampoline passes from C to Java: `in` parameters
/// that are scalars, enums, bitmasks, strings, entities, structs or unions,
/// to a method returning nothing. Anything else is refused here by name.
fn checkJavaListener(alloc: std.mem.Allocator, opts: interface.Options, cb: *const ir.Interface) !void {
    for (cb.operations) |op| {
        const owner = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ cb.qualified_name, op.name });
        defer alloc.free(owner);
        if (op.return_type != null)
            try opts.unsupportedMember("Java", owner, "result", "the JNI bridge does not return a value from a listener yet", error.UnsupportedJavaInterfaceType);
        for (op.params) |p| {
            if (p.mode != .in_)
                try opts.unsupportedMember("Java", owner, p.name, "the JNI bridge passes a listener only in parameters yet", error.UnsupportedJavaInterfaceType);
            if (listenerParamRefusal(p.type_ref)) |why|
                try opts.unsupportedMember("Java", owner, p.name, why, error.UnsupportedJavaInterfaceType);
        }
    }
}

fn listenerParamRefusal(tr: ir.TypeRef) ?[]const u8 {
    const r = cdr_skip.resolveAlias(tr);
    return switch (r) {
        .base => |b| switch (b) {
            .any, .object, .value_base => "the C ABI does not pass any, Object or ValueBase yet",
            else => null,
        },
        .string, .wstring => null,
        .fixed_pt => "the JNI bridge does not pass a fixed to a listener yet",
        .sequence => "the JNI bridge does not pass a sequence to a listener yet",
        .map => "the JNI bridge does not pass a map to a listener yet",
        .named => |td| switch (td) {
            .interface => |iface| if (interface.isCallbackInterface(iface)) "the JNI bridge does not pass a listener to a listener yet" else null,
            .struct_, .union_, .enum_, .bitmask => null,
            // `resolveAlias` stops only at an array typedef.
            .typedef => "the JNI bridge does not pass an array to a listener yet",
            .bitset, .exception, .native => "the JNI bridge does not pass this type to a listener yet",
        },
    };
}

fn checkJavaBareValue(opts: interface.Options, tr: ir.TypeRef, owner: []const u8, what: []const u8) !void {
    const r = cdr_skip.resolveAlias(tr);
    if (r == .base and (r.base == .any or r.base == .object or r.base == .value_base))
        try opts.unsupportedMember("Java", owner, what, "the C ABI does not pass any, Object or ValueBase yet", error.UnsupportedJavaInterfaceType);
    if (r == .base and r.base == .long_double)
        try opts.unsupportedMember("Java", owner, what, "the C ABI does not pass a long double on its own yet; put it in a struct", error.UnsupportedLongDoubleCdrValue);
    if (r == .wstring)
        try opts.unsupportedMember("Java", owner, what, "the C ABI does not pass a wide string on its own yet; put it in a struct", error.UnsupportedJavaInterfaceType);
}

// ── Public entry point (testable) ─────────────────────────────────────────────

pub fn generateFile(
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    try validateJavaMapping(alloc, spec, opts);

    var cross_file = try CrossFileResolver.build(alloc, spec, opts);
    defer cross_file.deinit(alloc);
    var gen = Generator{ .alloc = alloc, .opts = opts, .out = out, .cross_file = cross_file };
    try gen.emitFile(spec);
}

// ── Generator (private implementation) ───────────────────────────────────────

const Generator = struct {
    /// Nesting depth of the collection whose element code is being emitted;
    /// suffixes loop locals, since Java rejects a local that shadows another.
    coll_depth: u32 = 0,
    /// The next string, sequence or map read is `@try_construct(TRIM)`.
    tc_trim: bool = false,
    /// The next enum read is a `@try_construct(USE_DEFAULT)` discriminator.
    tc_enum_default: bool = false,
    tc_count: usize = 0,
    canonical_key: bool = false,
    wire_key: bool = false,
    reader_window_id: usize = 0,
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    /// Current class nesting depth.
    /// 0 = before outer class, 1 = inside outer class, 2 = inside nested class, …
    depth: usize = 0,
    /// When true, the Generator is emitting a standalone top-level class file
    /// (split mode). Removes the `static` qualifier from type declarations and
    /// adjusts the CDR helper visibility to public.
    top_level: bool = false,
    /// See `CrossFileResolver`. Default-empty: every type reference resolves
    /// as local to the current file, today's behavior.
    cross_file: CrossFileResolver = .{},

    // ── Low-level output helpers ──────────────────────────────────────────────

    fn write(self: *Generator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *Generator, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    /// Emit `depth * 4` spaces.
    fn ind(self: *Generator) !void {
        var i: usize = 0;
        while (i < self.depth) : (i += 1) try self.write("    ");
    }

    /// Emit the CDR alignment call preceding a base-type field/discriminant
    /// read or write. For 8-byte-natural-size types (`baseCdrIsWide`), the
    /// correct alignment differs between XCDR1 (natural, 8) and XCDR2
    /// (capped, 4), so the generated Java conditionalizes on the ambient
    /// `_xcdrVersion` variable at runtime. All other types align identically
    /// under both versions -- kept as the pre-existing fixed-literal call
    /// (and omitted entirely when alignment is 1, matching prior behavior).
    /// `extra` is an additional literal prefix (block-nesting indentation
    /// text, as used throughout `emitSerializeForTypeRef`/`emitSkipForTypeRef`
    /// and friends) written before the alignment call; pass `""` for call
    /// sites that only use `self.ind()`-based indentation instead. Emits
    /// inline text only (no trailing newline); the caller appends the
    /// actual read/write expression immediately after.
    fn writeAlignCall(self: *Generator, b: ast.BaseTypeSpec, extra: []const u8) !void {
        const align_fn = if (self.canonical_key) "_cdrAlignKey" else "_cdrAlign";
        if (baseCdrIsWide(b) and !self.canonical_key) {
            try self.print("{s}_cdrAlign(_buf, _cdrBase, _xcdrVersion == 1 ? 8 : 4); ", .{extra});
            return;
        }
        const align_v = if (self.canonical_key) @min(baseCdrAlign(b), 4) else baseCdrAlign(b);
        if (align_v > 1) {
            try self.print("{s}{s}(_buf, _cdrBase, {d}); ", .{ extra, align_fn, align_v });
        } else {
            try self.print("{s}", .{extra});
        }
    }

    // ── Top-level file emission ───────────────────────────────────────────────

    fn emitFile(self: *Generator, spec: *const ir.Spec) !void {
        const class_name = try stemToClassName(self.alloc, self.opts.input_stem);
        defer self.alloc.free(class_name);
        const wrapper = JavaScope{ .name = class_name, .wrapper = true };
        try wrapper.items(self.alloc, self.opts, spec.items);
        try self.print(
            "// Generated by zidl from {s}.idl — DO NOT EDIT\n",
            .{self.opts.input_stem},
        );
        if (self.opts.java_package.len > 0) {
            try self.print("package {s};\n", .{self.opts.java_package});
        }
        // No java.util imports: generated code names them in full, so a
        // split-file IDL type may be called List or ArrayList.
        try self.write("\n");

        try self.print("public class {s} {{\n", .{class_name});
        self.depth = 1;

        if (!self.opts.no_typesupport) {
            try self.emitCdrHelpers();
        }

        try self.emitItems(spec.items);
        try self.write("}\n");
    }

    fn emitKeyAlignmentHelper(self: *Generator, comptime visibility: []const u8) !void {
        try self.ind();
        try self.write(visibility ++ " static void _cdrAlignKey(java.nio.ByteBuffer _buf, int _cdrBase, int _align) { io.zidl.cdr.Cdr.alignKey(_buf, _cdrBase, _align); }\n");
    }

    fn emitWideStringHelpers(self: *Generator, visibility: []const u8) !void {
        try self.ind();
        try self.print("{s} static void _cdrWriteWstring(java.nio.ByteBuffer b, int base, java.lang.String value) {{ io.zidl.cdr.Cdr.writeWstring(b, base, value); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static int _cdrWstringBytes(java.nio.ByteBuffer b, int base) {{ return io.zidl.cdr.Cdr.wstringBytes(b, base); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static java.lang.String _cdrReadWstring(java.nio.ByteBuffer b, int base) {{ return io.zidl.cdr.Cdr.readWstring(b, base); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static void _cdrSkipWstring(java.nio.ByteBuffer b, int base) {{ io.zidl.cdr.Cdr.skipWstring(b, base); }}\n", .{visibility});
    }

    fn emitOptionalHelpers(self: *Generator, visibility: []const u8) !void {
        const source = "VIS static int _cdrBeginOptionalWrite(java.nio.ByteBuffer b, int base, int version, int id, boolean mu, boolean present) { return io.zidl.cdr.Cdr.beginOptionalWrite(b, base, version, id, mu, present); }\nVIS static void _cdrEndOptionalWrite(java.nio.ByteBuffer b, int offset) { io.zidl.cdr.Cdr.endOptionalWrite(b, offset); }\nVIS static final class _CdrOptional {\n    public final java.nio.ByteBuffer buffer;\n    public final int base, limit, end;\n    public final boolean present;\n    _CdrOptional(java.nio.ByteBuffer b, int origin, int parentLimit, int valueEnd, boolean exists) {\n        buffer = b; base = origin; limit = parentLimit; end = valueEnd; present = exists;\n    }\n    public void close() { io.zidl.cdr.Cdr.closeOptional(buffer, limit, end); }\n}\nVIS static _CdrOptional _cdrBeginOptionalRead(java.nio.ByteBuffer b, int base, int version, int id) {\n    io.zidl.cdr.Cdr.OptionalScope scope = io.zidl.cdr.Cdr.beginOptionalRead(b, base, version, id);\n    return new _CdrOptional(scope.buffer, scope.base, scope.limit, scope.end, scope.present);\n}";
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            try self.ind();
            if (std.mem.startsWith(u8, line, "VIS")) try self.print("{s}{s}\n", .{ visibility, line[3..] }) else try self.print("{s}\n", .{line});
        }
    }

    fn openOptionalRead(self: *Generator, m: ir.StructMember, extra: []const u8) !void {
        try self.ind();
        try self.print("{s}{{ io.zidl.cdr.Cdr.OptionalScope _optScope = io.zidl.cdr.Cdr.beginOptionalRead(_buf, _cdrBase, _xcdrVersion, {d});\n", .{ extra, m.annotations.memberId(0) });
        try self.ind();
        try self.print("{s}int _parentBase = _cdrBase; _cdrBase = _optScope.base;\n", .{extra});
        try self.ind();
        try self.print("{s}try {{\n", .{extra});
    }

    fn closeOptionalRead(self: *Generator, extra: []const u8) !void {
        try self.ind();
        try self.print("{s}}} finally {{ _cdrBase = _parentBase; _optScope.close(); }} }}\n", .{extra});
    }

    fn emitStringHelpers(self: *Generator, visibility: []const u8) !void {
        try self.ind();
        try self.print("{s} static int _cdrStringEnd(java.nio.ByteBuffer _buf, int _cdrBase) {{ return io.zidl.cdr.Cdr.stringEnd(_buf, _cdrBase); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static void _cdrWriteString(java.nio.ByteBuffer _buf, int _cdrBase, java.lang.String _s) {{ io.zidl.cdr.Cdr.writeString(_buf, _cdrBase, _s); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static java.lang.String _cdrReadString(java.nio.ByteBuffer _buf, int _cdrBase) {{ return io.zidl.cdr.Cdr.readString(_buf, _cdrBase); }}\n", .{visibility});
        // `string<N>`: a reader can't construct a longer value, nor a writer
        // send one; N counts bytes without the terminating NUL.
        try self.ind();
        try self.print("{s} static java.lang.String _cdrReadString(java.nio.ByteBuffer _buf, int _cdrBase, int _bound) {{ return io.zidl.cdr.Cdr.readString(_buf, _cdrBase, _bound); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static void _cdrWriteString(java.nio.ByteBuffer _buf, int _cdrBase, java.lang.String _s, int _bound) {{ if (_s.getBytes(java.nio.charset.StandardCharsets.UTF_8).length > _bound) throw new IllegalArgumentException(\"string exceeds bound\"); io.zidl.cdr.Cdr.writeString(_buf, _cdrBase, _s); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static void _cdrSkipString(java.nio.ByteBuffer _buf, int _cdrBase) {{ io.zidl.cdr.Cdr.skipString(_buf, _cdrBase); }}\n", .{visibility});
    }

    fn emitCollectionHelpers(self: *Generator, visibility: []const u8) !void {
        try self.ind();
        try self.print("{s} static int _cdrReadCount(java.nio.ByteBuffer _buf, int _cdrBase, int _bound) {{ return io.zidl.cdr.Cdr.readCount(_buf, _cdrBase, _bound); }}\n", .{visibility});
    }

    fn emitCollectionCount(self: *Generator, name: []const u8, bound: ?u64, extra: []const u8) !void {
        try self.ind();
        try self.print("{s}int {s} = _cdrReadCount(_buf, _cdrBase, {d});\n", .{ extra, name, @min(bound orelse 0x7FFFFFFF, 0x7FFFFFFF) });
    }

    fn emitFrameHelpers(self: *Generator, visibility: []const u8) !void {
        try self.ind();
        try self.print("{s} static int _cdrReadFrameEnd(java.nio.ByteBuffer _buf, int _cdrBase) {{ return io.zidl.cdr.Cdr.readFrameEnd(_buf, _cdrBase); }}\n", .{visibility});
    }

    fn emitAppendableReadBegin(self: *Generator) !void {
        try self.ind();
        try self.write("    int _frameLimit = _buf.limit(), _frameEnd = _frameLimit;\n");
        try self.ind();
        try self.write("    if (_xcdrVersion == 2) { _frameEnd = _cdrReadFrameEnd(_buf, _cdrBase); _buf.limit(_frameEnd); }\n");
        try self.ind();
        try self.write("    try {\n");
    }

    /// Before an appendable struct's member: the writer's data may end here
    /// (the DHEADER's frame in XCDR2; in XCDR1 the parameter's or payload's),
    /// leaving this member and those after it with their defaults (XTypes 1.3
    /// §7.2.4.4.8, Table 19). The `finally` restores the limit.
    fn emitFrameEndCheck(self: *Generator) !void {
        try self.ind();
        try self.write("    if (!_buf.hasRemaining()) return _out;\n");
    }

    fn emitAppendableReadEnd(self: *Generator) !void {
        try self.ind();
        try self.write("    } finally { _buf.limit(_frameLimit); }\n");
        try self.ind();
        try self.write("    if (_xcdrVersion == 2) _buf.position(_frameEnd);\n");
    }

    fn emitBooleanHelper(self: *Generator, visibility: []const u8) !void {
        try self.ind();
        try self.print("{s} static boolean _cdrReadBoolean(java.nio.ByteBuffer _buf) {{\n", .{visibility});
        self.depth += 1;
        try self.ind();
        try self.write("int value = Byte.toUnsignedInt(_buf.get());\n");
        try self.ind();
        try self.write("if (value > 1) throw new IllegalArgumentException(\"invalid CDR boolean byte\");\n");
        try self.ind();
        try self.write("return value == 1;\n");
        self.depth -= 1;
        try self.ind();
        try self.write("}\n");
    }

    fn emitFixedHelpers(self: *Generator, visibility: []const u8) !void {
        try self.ind();
        try self.print("{s} static void _cdrWriteFixed(java.nio.ByteBuffer _buf, int _d, int _s, double _v) {{ io.zidl.cdr.Cdr.writeFixed(_buf, _d, _s, _v); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static double _cdrReadFixed(java.nio.ByteBuffer _buf, int _d, int _s) {{ return io.zidl.cdr.Cdr.readFixed(_buf, _d, _s); }}\n", .{visibility});
    }

    fn emitCdrHelpers(self: *Generator) !void {
        try self.emitOptionalHelpers("private");
        try self.emitKeyAlignmentHelper("private");
        try self.emitWideStringHelpers("private");
        try self.ind();
        // API 6: bounds and unknown enumerators throw CdrCannotConstructException.
        try self.write("static { io.zidl.cdr.Cdr.requireApi(6); }\n");
        try self.ind();
        try self.write("private static void _cdrAlign(java.nio.ByteBuffer _buf, int _cdrBase, int _align) { io.zidl.cdr.Cdr.align(_buf, _cdrBase, _align); }\n");
        try self.emitStringHelpers("private");
        try self.emitFrameHelpers("private");
        try self.emitCollectionHelpers("private");
        try self.emitFixedHelpers("private");
        try self.emitBooleanHelper("private");
        try self.emitFinalizationHelpers("private");
    }

    fn emitFinalizationHelpers(self: *Generator, visibility: []const u8) !void {
        try self.ind();
        try self.print("{s} static byte[] _cdrComputeKeyHash(java.nio.ByteBuffer _buf) {{ return io.zidl.cdr.Cdr.computeKeyHash(_buf, false); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static byte[] _cdrComputeKeyHash(java.nio.ByteBuffer _buf, boolean _forceMd5) {{ return io.zidl.cdr.Cdr.computeKeyHash(_buf, _forceMd5); }}\n", .{visibility});
        try self.ind();
        try self.print("{s} static int _cdrDetectXcdr(byte[] _payload) {{ return io.zidl.cdr.Cdr.detectXcdr(_payload); }}\n", .{visibility});
    }

    // ── Item / declaration emission ───────────────────────────────────────────

    fn emitItems(self: *Generator, items: []const ir.ModuleItem) anyerror!void {
        for (items) |item| {
            switch (item) {
                .module => |m| try self.emitModule(m),
                .type_decl => |td| try self.emitTypeDecl(td),
                .const_ => |c| try self.emitConst(c),
            }
        }
    }

    fn emitModule(self: *Generator, m: *const ir.Module) anyerror!void {
        if (m.items.len == 0) return;
        try self.ind();
        try self.print("public static class {s} {{\n", .{m.name});
        self.depth += 1;
        try self.emitItems(m.items);
        self.depth -= 1;
        try self.ind();
        try self.print("}} // {s}\n\n", .{m.name});
    }

    fn emitTypeDecl(self: *Generator, td: ir.TypeDecl) anyerror!void {
        switch (td) {
            .struct_ => |s| try self.emitStruct(s),
            .union_ => |u| try self.emitUnion(u),
            .enum_ => |e| try self.emitEnum(e),
            .typedef => |t| try self.emitTypedef(t),
            .bitmask => |bm| try self.emitBitmask(bm),
            .bitset => |bs| try self.emitBitset(bs),
            .native => |n| try self.emitNative(n),
            .exception => |ex| try self.emitException(ex),
            .interface => |iface| try self.emitInterface(iface),
        }
    }

    // ── Struct ────────────────────────────────────────────────────────────────

    fn emitStruct(self: *Generator, s: *ir.Struct) !void {
        const pfx = self.opts.type_prefix;
        const cls_kw = if (self.top_level and self.depth == 0) "public class" else "public static class";
        try self.ind();
        if (s.base) |base| {
            const java_base = try self.qualNameToJava(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(java_base);
            try self.print(
                "{s} {s}{s} extends {s} implements java.io.Serializable {{\n",
                .{ cls_kw, pfx, s.name, java_base },
            );
        } else {
            try self.print(
                "{s} {s}{s}{s} implements java.io.Serializable {{\n",
                .{ cls_kw, pfx, s.name, if (s.exception) " extends RuntimeException" else "" },
            );
        }
        self.depth += 1;
        // Mutable codecs need the version-neutral member framing of API 4.
        if (!self.opts.no_typesupport and s.annotations.extensibility == .mutable) {
            try self.ind();
            try self.write("static { io.zidl.cdr.Cdr.requireApi(4); }\n");
        } else if (interface.typeUsesBinary128(.{ .struct_ = s })) {
            try self.ind();
            try self.write("static { io.zidl.cdr.Cdr.requireApi(3); }\n");
        }

        try self.ind();
        try self.write("private static final long serialVersionUID = 1L;\n");

        // Private fields
        for (s.members) |m| {
            const java_type = try self.memberJavaType(m);
            defer self.alloc.free(java_type);
            try self.ind();
            try self.print("private {s} {s};\n", .{ java_type, m.name });
        }

        // Default constructor
        try self.write("\n");
        for (s.members) |m| {
            if (m.annotations.is_optional) continue;
            const java_type = try self.memberJavaType(m);
            defer self.alloc.free(java_type);
            if (std.mem.endsWith(u8, java_type, "[]") and std.mem.indexOfScalar(u8, java_type, '<') != null) {
                // Java requires a raw backing array for parameterized elements.
                // Confine this unavoidable conversion's suppression to the
                // constructor rather than suppressing warnings for the class.
                try self.ind();
                try self.write("@SuppressWarnings(\"unchecked\")\n");
                break;
            }
        }
        try self.ind();
        try self.print("public {s}{s}() {{\n", .{ pfx, s.name });
        for (s.members) |m| {
            const dflt = try self.memberDefault(m);
            defer self.alloc.free(dflt);
            try self.ind();
            try self.print("    this.{s} = {s};\n", .{ m.name, dflt });
            if (m.annotations.is_optional) continue;
            self.depth += 1;
            defer self.depth -= 1;
            try self.emitArrayElementDefaults(m.type_ref, m.dimensions, "this.", m.name);
        }
        try self.ind();
        try self.write("}\n");

        try self.write("\n");
        try self.ind();
        try self.print("public static {s}{s} defaultValue() {{\n", .{ pfx, s.name });
        try self.ind();
        try self.print("    return new {s}{s}();\n", .{ pfx, s.name });
        try self.ind();
        try self.write("}\n");

        // All-values constructor
        if (s.members.len > 0) {
            try self.write("\n");
            try self.ind();
            try self.print("public {s}{s}(", .{ pfx, s.name });
            for (s.members, 0..) |m, i| {
                const java_type = try self.memberJavaType(m);
                defer self.alloc.free(java_type);
                if (i > 0) try self.write(", ");
                try self.print("{s} {s}", .{ java_type, m.name });
            }
            try self.write(") {\n");
            for (s.members) |m| {
                try self.ind();
                try self.print("    this.{s} = {s};\n", .{ m.name, m.name });
            }
            try self.ind();
            try self.write("}\n");
        }

        // Getters and setters
        for (s.members) |m| {
            const java_type = try self.memberJavaType(m);
            defer self.alloc.free(java_type);
            try self.write("\n");
            try self.ind();
            try self.print(
                "public {s} get_{s}() {{ return {s}; }}\n",
                .{ java_type, m.name, m.name },
            );
            try self.ind();
            try self.print(
                "public void set_{s}({s} {s}) {{ this.{s} = {s}; }}\n",
                .{ m.name, java_type, m.name, m.name, m.name },
            );
        }

        // CDR serialization
        if (!self.opts.no_typesupport) {
            try self.emitStructSerializeFns(s);
            try self.emitCanonicalStruct(s);
        }

        self.depth -= 1;
        try self.ind();
        try self.print("}} // {s}{s}\n\n", .{ pfx, s.name });
    }

    // ── Union ─────────────────────────────────────────────────────────────────

    fn emitUnion(self: *Generator, u: *ir.Union) !void {
        const pfx = self.opts.type_prefix;
        const disc_java = try self.typeRefToJava(u.discriminant, &.{});
        defer self.alloc.free(disc_java);

        const cls_kw_u = if (self.top_level and self.depth == 0) "public final class" else "public static final class";
        try self.ind();
        try self.print(
            "{s} {s}{s} implements java.io.Serializable {{\n",
            .{ cls_kw_u, pfx, u.name },
        );
        self.depth += 1;
        if (!self.opts.no_typesupport and u.annotations.extensibility == .mutable) {
            try self.ind();
            try self.write("static { io.zidl.cdr.Cdr.requireApi(4); }\n");
        } else if (interface.typeUsesBinary128(.{ .union_ = u })) {
            try self.ind();
            try self.write("static { io.zidl.cdr.Cdr.requireApi(3); }\n");
        }
        try self.ind();
        try self.write("private static final long serialVersionUID = 1L;\n");
        try self.ind();
        try self.print("private {s} _discriminator;\n", .{disc_java});

        for (u.cases) |cas| {
            const java_type = try self.typeRefToJava(cas.type_ref, cas.dimensions);
            defer self.alloc.free(java_type);
            try self.ind();
            try self.print("private {s} {s};\n", .{ java_type, cas.name });
        }

        try self.write("\n");
        try self.ind();
        try self.write("@SuppressWarnings(\"unchecked\")\n");
        try self.ind();
        try self.print("public {s}{s}() {{\n", .{ pfx, u.name });
        self.depth += 1;
        const initial_disc = try self.defaultForTypeRef(u.discriminant);
        defer self.alloc.free(initial_disc);
        try self.ind();
        try self.print("_discriminator = {s};\n", .{initial_disc});
        for (u.cases) |cas| {
            const condition = try self.unionCaseCondition(u, cas, "_discriminator");
            defer self.alloc.free(condition);
            try self.ind();
            try self.print("if ({s}) {{\n", .{condition});
            self.depth += 1;
            try self.emitUnionPayloadDefault(cas, "this.");
            self.depth -= 1;
            try self.ind();
            try self.write("}\n");
        }
        self.depth -= 1;
        try self.ind();
        try self.write("}\n");
        try self.write("\n");
        try self.ind();
        try self.print(
            "public {s} get_discriminator() {{ return _discriminator; }}\n",
            .{disc_java},
        );

        for (u.cases) |cas| {
            const java_type = try self.typeRefToJava(cas.type_ref, cas.dimensions);
            defer self.alloc.free(java_type);
            try self.write("\n");
            try self.ind();
            try self.print(
                "public {s} get_{s}() {{ return {s}; }}\n",
                .{ java_type, cas.name, cas.name },
            );
            // Setter with discriminant assignment
            const label_str = try self.unionSetterLabel(u, cas);
            defer self.alloc.free(label_str);
            try self.ind();
            if (label_str.len > 0) {
                try self.print(
                    "public void set_{s}({s} _v) {{ _discriminator = {s}; {s} = _v; }}\n",
                    .{ cas.name, java_type, label_str, cas.name },
                );
            } else {
                try self.print(
                    "public void set_{s}({s} _v) {{ throw new IllegalStateException(\"union arm has no discriminator value\"); }}\n",
                    .{ cas.name, java_type },
                );
            }
        }

        if (!self.opts.no_typesupport) {
            try self.emitUnionSerializeFns(u);
            try self.emitCanonicalUnion(u);
        }

        self.depth -= 1;
        try self.ind();
        try self.print("}} // {s}{s}\n\n", .{ pfx, u.name });
    }

    fn emitCanonicalValue(self: *Generator, tr: ir.TypeRef, dims: []const u64, access: []const u8) anyerror!void {
        if (dims.len > 0) {
            try self.emitSerializeArray(tr, access, dims, "", 0);
        } else {
            try self.emitSerializeForTypeRef(tr, access, "");
        }
    }

    fn emitCanonicalStruct(self: *Generator, s: *const ir.Struct) anyerror!void {
        if (structHasKeyJava(s)) {
            const force = try canonical.forceMd5(self.alloc, s);
            try self.ind();
            try self.print("public static final boolean KEY_HASH_FORCE_MD5 = {s};\n", .{if (force) "true" else "false"});
        }
        try self.ind();
        try self.write("public void serializeKeyHolder(java.nio.ByteBuffer _buf, int _cdrBase) {\n");
        self.depth += 1;
        defer self.depth -= 1;
        const old = self.canonical_key;
        self.canonical_key = true;
        defer self.canonical_key = old;
        if (!try canonical.supported(self.alloc, .{ .named = .{ .struct_ = @constCast(s) } })) {
            try self.ind();
            try self.write("throw new IllegalArgumentException(\"unsupported canonical key type\");\n");
        } else {
            const fields = try canonical.fields(self.alloc, s);
            defer self.alloc.free(fields);
            for (fields) |field| {
                const access = try std.fmt.allocPrint(self.alloc, "this.get_{s}()", .{field.member.name});
                defer self.alloc.free(access);
                try self.emitCanonicalValue(field.member.type_ref, field.member.dimensions, access);
            }
        }
        self.depth -= 1;
        try self.ind();
        try self.write("}\n");
        self.depth += 1;
    }

    fn emitCanonicalUnion(self: *Generator, u: *const ir.Union) anyerror!void {
        try self.ind();
        try self.write("public void serializeKeyHolder(java.nio.ByteBuffer _buf, int _cdrBase) {\n");
        self.depth += 1;
        defer self.depth -= 1;
        const old = self.canonical_key;
        self.canonical_key = true;
        defer self.canonical_key = old;
        if (!try canonical.supported(self.alloc, .{ .named = .{ .union_ = @constCast(u) } })) {
            try self.ind();
            try self.write("throw new IllegalArgumentException(\"unsupported canonical key type\");\n");
        } else {
            try self.emitSerializeForTypeRef(u.discriminant, "this._discriminator", "");
            var first = true;
            var default_case: ?ir.UnionCase = null;
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) {
                    default_case = cas;
                    continue;
                }
                try self.ind();
                try self.print("{s} (", .{if (first) "if" else "else if"});
                first = false;
                for (cas.labels, 0..) |label, i| {
                    if (i != 0) try self.write(" || ");
                    const expr = try self.unionLabelExpr(u.discriminant, &.{label});
                    defer self.alloc.free(expr);
                    try self.print("this._discriminator == {s}", .{expr});
                }
                try self.write(") {\n");
                self.depth += 1;
                const access = try std.fmt.allocPrint(self.alloc, "this.{s}", .{cas.name});
                defer self.alloc.free(access);
                try self.emitCanonicalValue(cas.type_ref, cas.dimensions, access);
                self.depth -= 1;
                try self.ind();
                try self.write("}\n");
            }
            if (default_case) |cas| {
                try self.ind();
                try self.write(if (first) "{\n" else "else {\n");
                self.depth += 1;
                const access = try std.fmt.allocPrint(self.alloc, "this.{s}", .{cas.name});
                defer self.alloc.free(access);
                try self.emitCanonicalValue(cas.type_ref, cas.dimensions, access);
                self.depth -= 1;
                try self.ind();
                try self.write("}\n");
            }
        }
        self.depth -= 1;
        try self.ind();
        try self.write("}\n");
        self.depth += 1;
    }

    /// Initialize only the selected payload, including reference array elements.
    fn emitUnionPayloadRead(self: *Generator, cas: ir.UnionCase, access: []const u8) !void {
        const fallback = try self.defaultForMember(cas.type_ref, cas.dimensions);
        defer self.alloc.free(fallback);
        try self.emitContainedRead(cas.type_ref, cas.dimensions, "", access, "", cas.annotations.try_construct, fallback);
    }

    /// Reads union `u`'s discriminator: under `@try_construct(USE_DEFAULT)`
    /// an enumerator its enum doesn't name becomes the default one, whose
    /// arm then reads the writer's (XTypes 1.3 §7.3.1.2.1.12.5).
    fn emitDiscRead(self: *Generator, u: *const ir.Union) !void {
        self.tc_enum_default = u.discriminant_try_construct == .use_default;
        defer self.tc_enum_default = false;
        try self.emitDeserializeForTypeRef(u.discriminant, "_out._discriminator", "");
    }

    fn emitUnionPayloadDefault(self: *Generator, cas: ir.UnionCase, prefix: []const u8) !void {
        const initial = try self.defaultForMember(cas.type_ref, cas.dimensions);
        defer self.alloc.free(initial);
        try self.ind();
        try self.print("{s}{s} = {s};\n", .{ prefix, cas.name, initial });
        try self.emitArrayElementDefaults(cas.type_ref, cas.dimensions, prefix, cas.name);
    }

    /// Fills a new array's reference elements (structs, strings, enums,
    /// collections), which Java leaves null, with their defaults.
    fn emitArrayElementDefaults(self: *Generator, type_ref: ir.TypeRef, dimensions: []const u64, prefix: []const u8, name: []const u8) !void {
        var dims: std.ArrayList(u64) = .empty;
        defer dims.deinit(self.alloc);
        try dims.appendSlice(self.alloc, dimensions);
        var elem = type_ref;
        while (cdr_skip.arrayTypedefOf(elem)) |td| {
            try dims.appendSlice(self.alloc, td.dimensions);
            elem = td.type_ref;
        }
        elem = cdr_skip.resolveAlias(elem);
        if (dims.items.len == 0 or elem == .base or elem == .fixed_pt) return;
        var access: std.ArrayList(u8) = .empty;
        defer access.deinit(self.alloc);
        try access.appendSlice(self.alloc, prefix);
        try access.appendSlice(self.alloc, name);
        for (dims.items, 0..) |dim, i| {
            try self.ind();
            try self.print("for (int _init{d}=0; _init{d}<{d}; ++_init{d}) {{\n", .{ i, i, dim, i });
            self.depth += 1;
            const subscript = try std.fmt.allocPrint(self.alloc, "[_init{d}]", .{i});
            defer self.alloc.free(subscript);
            try access.appendSlice(self.alloc, subscript);
        }
        const value = try self.defaultForTypeRef(elem);
        defer self.alloc.free(value);
        try self.ind();
        try self.print("{s} = {s};\n", .{ access.items, value });
        for (dims.items) |_| {
            self.depth -= 1;
            try self.ind();
            try self.write("}\n");
        }
    }

    fn unionLabelUsed(u: *const ir.Union, candidate: ir.UnionLabel) bool {
        for (u.cases) |cas| for (cas.labels) |label| {
            if (std.meta.activeTag(label) != std.meta.activeTag(candidate)) continue;
            const matches = switch (candidate) {
                .integer => |v| label.integer == v,
                .boolean => |v| label.boolean == v,
                .enumerator => |v| std.mem.eql(u8, label.enumerator, v),
                .default => false,
            };
            if (matches) return true;
        };
        return false;
    }

    /// Explicit arms use their first label; a default-only arm needs an unused
    /// value in the discriminator's actual domain, not a sentinel or enum ordinal.
    fn unionSetterLabel(self: *Generator, u: *const ir.Union, cas: ir.UnionCase) ![]u8 {
        const explicit = try self.unionLabelExpr(u.discriminant, cas.labels);
        if (explicit.len > 0 or !isDefaultUnionCase(cas)) return explicit;
        self.alloc.free(explicit);
        const resolved = cdr_skip.resolveAlias(u.discriminant);
        if (resolved == .named and resolved.named == .enum_) {
            for (resolved.named.enum_.enumerators) |en| {
                const label: ir.UnionLabel = .{ .enumerator = en.name };
                if (!unionLabelUsed(u, label)) return self.unionLabelExpr(u.discriminant, &.{label});
            }
        } else if (resolved == .base and resolved.base == .boolean) {
            for ([_]bool{ false, true }) |v| {
                const label: ir.UnionLabel = .{ .boolean = v };
                if (!unionLabelUsed(u, label)) return self.unionLabelExpr(u.discriminant, &.{label});
            }
        } else if (resolved == .base) {
            const max: i64 = switch (resolved.base) {
                .int8 => 127,
                .octet, .uint8, .char => 255,
                .short, .int16 => 32767,
                .unsigned_short, .uint16, .wchar => 65535,
                .long, .int32 => 2147483647,
                .unsigned_long, .uint32 => 4294967295,
                else => std.math.maxInt(i64),
            };
            const signed = switch (resolved.base) {
                .int8, .short, .int16, .long, .int32, .long_long, .int64 => true,
                else => false,
            };
            var labels: usize = 0;
            for (u.cases) |c| labels += c.labels.len;
            for (0..labels + 1) |n| {
                const value: i64 = @intCast(n);
                if (value <= max and !unionLabelUsed(u, .{ .integer = value })) return self.unionLabelExpr(u.discriminant, &.{.{ .integer = value }});
                const negative = -value - 1;
                if (signed and negative >= -max - 1 and !unionLabelUsed(u, .{ .integer = negative })) return self.unionLabelExpr(u.discriminant, &.{.{ .integer = negative }});
            }
        }
        return self.alloc.dupe(u8, "");
    }

    fn unionCaseCondition(self: *Generator, u: *const ir.Union, cas: ir.UnionCase, disc: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.alloc);
        const is_default = isDefaultUnionCase(cas);
        try out.appendSlice(self.alloc, if (is_default) "!(false" else "(false");
        for (u.cases) |candidate| {
            if (isDefaultUnionCase(candidate)) continue;
            if (!is_default and !std.mem.eql(u8, candidate.name, cas.name)) continue;
            for (candidate.labels) |label| {
                const value = try self.unionLabelExpr(u.discriminant, &.{label});
                defer self.alloc.free(value);
                const term = try std.fmt.allocPrint(self.alloc, " || ({s} == {s})", .{ disc, value });
                defer self.alloc.free(term);
                try out.appendSlice(self.alloc, term);
            }
        }
        try out.appendSlice(self.alloc, ")");
        return out.toOwnedSlice(self.alloc);
    }

    fn emitUnionSerializeFns(self: *Generator, u: *const ir.Union) anyerror!void {
        const pfx = self.opts.type_prefix;
        const ext = u.annotations.extensibility;
        const appendable = ext == .appendable;
        const mutable = ext == .mutable;

        const disc_ref = cdr_skip.resolveAlias(u.discriminant);

        // ── serialize ────────────────────────────────────────────────────────
        try self.write("\n");
        try self.ind();
        try self.write("public void serialize(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {\n");
        self.depth += 1;
        try self.ind();
        try self.write("_buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");

        if (mutable) {
            // @mutable union: member 0 is the discriminator, then the selected case.
            try self.ind();
            try self.write("int _dhPos = io.zidl.cdr.Cdr.beginMutableWrite(_buf, _cdrBase, _xcdrVersion);\n");
            try self.emitMemberWriteOpen(0, true, @as(u8, lcForJavaTypeRef(disc_ref, &.{}) orelse 4), "");
            try self.emitSerializeForTypeRef(u.discriminant, "this._discriminator", "    ");
            try self.emitMemberWriteClose("");
            // Predicates support every discriminant width, including boolean
            // and 64-bit values for which Java has no switch statement.
            for (u.cases, 0..) |cas, idx| {
                const condition = try self.unionCaseCondition(u, cas, "_discriminator");
                defer self.alloc.free(condition);
                try self.ind();
                try self.print("if ({s}) {{\n", .{condition});
                const id = cas.annotations.memberId(@intCast(idx + 1));
                const lc: u8 = lcForJavaTypeRef(cas.type_ref, cas.dimensions) orelse 4;
                try self.emitMemberWriteOpen(id, false, lc, "    ");
                const access = try std.fmt.allocPrint(self.alloc, "this.{s}", .{cas.name});
                defer self.alloc.free(access);
                if (cas.dimensions.len > 0) try self.emitSerializeArray(cas.type_ref, access, cas.dimensions, "        ", 0) else try self.emitSerializeForTypeRef(cas.type_ref, access, "        ");
                try self.emitMemberWriteClose("    ");
                try self.ind();
                try self.write("}\n");
            }
            try self.ind();
            try self.write("io.zidl.cdr.Cdr.endMutableWrite(_buf, _cdrBase, _dhPos);\n");
        } else {
            if (appendable) {
                try self.ind();
                try self.write("int _dhPos = 0;\n");
                try self.ind();
                try self.write("if (_xcdrVersion == 2) { _cdrAlign(_buf, _cdrBase, 4); _dhPos = _buf.position(); _buf.putInt(0); }\n");
            }
            // Write discriminant
            try self.emitSerializeForTypeRef(u.discriminant, "this._discriminator", "");
            for (u.cases) |cas| {
                const condition = try self.unionCaseCondition(u, cas, "_discriminator");
                defer self.alloc.free(condition);
                try self.ind();
                try self.print("if ({s}) {{\n", .{condition});
                self.depth += 1;
                const access = try std.fmt.allocPrint(self.alloc, "this.{s}", .{cas.name});
                defer self.alloc.free(access);
                try self.emitCanonicalValue(cas.type_ref, cas.dimensions, access);
                self.depth -= 1;
                try self.ind();
                try self.write("}\n");
            }
            if (appendable) {
                try self.ind();
                try self.write("if (_xcdrVersion == 2) { int _dhEnd = _buf.position(); _buf.putInt(_dhPos, _dhEnd - _dhPos - 4); }\n");
            }
        }
        self.depth -= 1;
        try self.ind();
        try self.write("}\n");

        // ── deserializeFrom ──────────────────────────────────────────────────
        try self.write("\n");
        try self.ind();
        var generic_array = false;
        for (u.cases) |cas| {
            const mapped = try self.typeRefToJava(cas.type_ref, cas.dimensions);
            defer self.alloc.free(mapped);
            if (std.mem.endsWith(u8, mapped, "]") and std.mem.indexOfScalar(u8, mapped, '<') != null) {
                generic_array = true;
                break;
            }
        }
        if (generic_array) {
            try self.write("@SuppressWarnings(\"unchecked\")\n");
            try self.ind();
        }
        try self.print("public static {s}{s} deserializeFrom(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {{\n", .{ pfx, u.name });
        self.depth += 1;
        try self.ind();
        try self.write("_buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
        try self.ind();
        try self.print("{s}{s} _out = new {s}{s}();\n", .{ pfx, u.name, pfx, u.name });
        if (mutable) {
            // @mutable union: read DHEADER, then EMHEADER loop.
            // member_id=0 is the discriminant; other IDs are case values.
            try self.ind();
            try self.write("boolean _seenDisc=false, _seenValue=false;\n");
            try self.emitMutableReadOpen("");
            self.depth += 1;
            try self.ind();
            try self.write("if (_memberId == 0) {\nif (_seenDisc) throw new IllegalArgumentException(\"duplicate union discriminator\");\n");
            self.depth += 1;
            // Read discriminant
            try self.emitDiscRead(u);
            try self.ind();
            try self.write("_seenDisc=true; if (!io.zidl.cdr.Cdr.memberComplete(_buf, _xcdrVersion, _memberEnd)) throw new IllegalArgumentException(\"invalid discriminator length\");\n");
            self.depth -= 1;
            try self.ind();
            try self.write("} else {\n");
            self.depth += 1;
            try self.ind();
            try self.write("switch (_memberId) {\n");
            self.depth += 1;
            for (u.cases, 0..) |cas, idx| {
                try self.ind();
                try self.print("case {d}: {{\n", .{cas.annotations.memberId(@intCast(idx + 1))});
                const condition = try self.unionCaseCondition(u, cas, "_out._discriminator");
                defer self.alloc.free(condition);
                try self.ind();
                try self.print("if (!_seenDisc || _seenValue || !({s})) throw new IllegalArgumentException(\"invalid union member selection/order/duplicate\");\n", .{condition});
                const out_expr = try std.fmt.allocPrint(self.alloc, "_out.{s}", .{cas.name});
                defer self.alloc.free(out_expr);
                try self.emitUnionPayloadRead(cas, out_expr);
                try self.ind();
                try self.write("_seenValue=true; if (!io.zidl.cdr.Cdr.memberComplete(_buf, _xcdrVersion, _memberEnd)) throw new IllegalArgumentException(\"invalid union member length\"); break; }\n");
            }
            try self.ind();
            try self.write("default: if ((_emWord & 0x80000000)!=0) throw new IllegalArgumentException(\"unknown must-understand member\"); break;\n");
            self.depth -= 1;
            try self.ind();
            try self.write("}\n");
            self.depth -= 1;
            try self.ind();
            try self.write("}\n");
            self.depth -= 1;
            try self.emitMutableReadClose("");
            try self.ind();
            try self.write("if (!_seenDisc) throw new IllegalArgumentException(\"missing union discriminator\");\n");
            try self.ind();
            try self.write("if (!_seenValue) {\n");
            for (u.cases) |cas| {
                const condition = try self.unionCaseCondition(u, cas, "_out._discriminator");
                defer self.alloc.free(condition);
                try self.ind();
                try self.print("if ({s}) {{\n", .{condition});
                self.depth += 1;
                try self.emitUnionPayloadDefault(cas, "_out.");
                self.depth -= 1;
                try self.ind();
                try self.write("}\n");
            }
            try self.ind();
            try self.write("}\n");
        } else {
            if (appendable) try self.emitAppendableReadBegin();
            // Read discriminant
            try self.emitDiscRead(u);
            for (u.cases) |cas| {
                const condition = try self.unionCaseCondition(u, cas, "_out._discriminator");
                defer self.alloc.free(condition);
                try self.ind();
                try self.print("if ({s}) {{\n", .{condition});
                self.depth += 1;
                const access = try std.fmt.allocPrint(self.alloc, "_out.{s}", .{cas.name});
                defer self.alloc.free(access);
                try self.emitUnionPayloadRead(cas, access);
                self.depth -= 1;
                try self.ind();
                try self.write("}\n");
            }
            if (appendable) try self.emitAppendableReadEnd();
        }
        try self.ind();
        try self.write("return _out;\n");
        self.depth -= 1;
        try self.ind();
        try self.write("}\n");
        try self.emitUnionSkip(u, mutable, appendable);
    }

    /// A union's structural skip: its frame when it has one, else the
    /// discriminator and the arm it selects, without bound checks, which
    /// decoding does (and `@try_construct` contains).
    fn emitUnionSkip(self: *Generator, u: *const ir.Union, mutable: bool, appendable: bool) !void {
        try self.write("\n");
        try self.ind();
        try self.write("/** Structural traversal only; success is not sample admission. */\n");
        try self.ind();
        try self.write("public static void skip(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {\n");
        self.depth += 1;
        try self.ind();
        try self.write("_buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
        if (mutable) {
            try self.ind();
            try self.write("io.zidl.cdr.Cdr.skipMutable(_buf, _cdrBase, _xcdrVersion);\n");
        } else {
            if (appendable) {
                try self.ind();
                try self.write("if (_xcdrVersion == 2) { _buf.position(_cdrReadFrameEnd(_buf, _cdrBase)); return; }\n");
            }
            const disc_java = try self.typeRefToJava(u.discriminant, &.{});
            defer self.alloc.free(disc_java);
            const disc_default = try self.defaultForTypeRef(u.discriminant);
            defer self.alloc.free(disc_default);
            try self.ind();
            try self.print("{s} _d = {s};\n", .{ disc_java, disc_default });
            self.tc_enum_default = u.discriminant_try_construct == .use_default;
            try self.emitDeserializeForTypeRef(u.discriminant, "_d", "");
            self.tc_enum_default = false;
            for (u.cases) |cas| {
                const condition = try self.unionCaseCondition(u, cas, "_d");
                defer self.alloc.free(condition);
                try self.ind();
                try self.print("if ({s}) {{\n", .{condition});
                if (cas.dimensions.len > 0) try self.emitSkipArray(cas.type_ref, cas.dimensions, "    ", 0) else try self.emitSkipForTypeRef(cas.type_ref, "    ");
                try self.ind();
                try self.write("}\n");
            }
        }
        self.depth -= 1;
        try self.ind();
        try self.write("}\n");
    }

    /// Emit Java switch case label line(s) for a union case.
    fn emitJavaUnionCaseLabelLines(self: *Generator, disc: ir.TypeRef, cas: ir.UnionCase) anyerror!void {
        for (cas.labels) |lbl| {
            switch (lbl) {
                .default => {
                    try self.ind();
                    try self.write("default:\n");
                },
                .integer => |v| {
                    try self.ind();
                    try self.print("case {d}:\n", .{v});
                },
                .boolean => |b| {
                    // Boolean switch not supported in Java — should be handled by caller
                    try self.ind();
                    try self.print("case {d}:\n", .{@intFromBool(b)});
                },
                .enumerator => |name| {
                    // Java switch on enum uses bare member name
                    _ = disc;
                    try self.ind();
                    try self.print("case {s}:\n", .{name});
                },
            }
        }
    }

    /// Format the first non-default label of a union case as a Java expression.
    /// Returns empty string for the default case.
    fn unionLabelExpr(
        self: *Generator,
        disc: ir.TypeRef,
        labels: []const ir.UnionLabel,
    ) anyerror![]u8 {
        for (labels) |lbl| {
            switch (lbl) {
                .integer => |v| {
                    const resolved = cdr_skip.resolveAlias(disc);
                    if (resolved == .base) switch (resolved.base) {
                        .unsigned_long, .uint32 => return std.fmt.allocPrint(self.alloc, "((int){d}L)", .{v}),
                        .octet, .uint8 => return std.fmt.allocPrint(self.alloc, "((byte){d})", .{v}),
                        .unsigned_short, .uint16 => return std.fmt.allocPrint(self.alloc, "((short){d})", .{v}),
                        else => {},
                    };
                    if (v > std.math.maxInt(i64)) return std.fmt.allocPrint(self.alloc, "0x{X}L", .{@as(u64, @intCast(v))});
                    const suffix: []const u8 = if (resolved == .base and std.mem.eql(u8, baseToJavaType(resolved.base), "long")) "L" else "";
                    return std.fmt.allocPrint(self.alloc, "{d}{s}", .{ v, suffix });
                },
                .boolean => |v| return self.alloc.dupe(u8, if (v) "true" else "false"),
                .enumerator => |name| {
                    const disc_java = try self.typeRefToJava(disc, &.{});
                    defer self.alloc.free(disc_java);
                    return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ disc_java, name });
                },
                .default => {},
            }
        }
        return self.alloc.dupe(u8, "");
    }

    // ── Enum ──────────────────────────────────────────────────────────────────

    fn emitEnum(self: *Generator, e: *const ir.Enum) !void {
        const pfx = self.opts.type_prefix;
        try self.ind();
        try self.print("public enum {s}{s} {{\n", .{ pfx, e.name });
        self.depth += 1;

        for (e.enumerators, 0..) |en, i| {
            try self.ind();
            const sep: []const u8 = if (i + 1 < e.enumerators.len) "," else ";";
            try self.print("{s}({d}){s}\n", .{ en.name, en.value, sep });
        }
        // Handle empty enum
        if (e.enumerators.len == 0) {
            try self.ind();
            try self.write(";\n");
        }

        try self.write("\n");
        try self.ind();
        try self.write("private final int value;\n");
        try self.ind();
        try self.print("private {s}{s}(int value) {{ this.value = value; }}\n", .{ pfx, e.name });
        try self.write("\n");
        try self.ind();
        try self.write("public int getValue() { return value; }\n");
        try self.write("\n");
        try self.ind();
        try self.print("public static {s}{s} valueOf(int v) {{\n", .{ pfx, e.name });
        try self.ind();
        try self.print(
            "    for ({s}{s} _e : values()) {{ if (_e.value == v) return _e; }}\n",
            .{ pfx, e.name },
        );
        try self.ind();
        try self.print(
            "    throw new RuntimeException(\"Unknown {s}{s} value: \" + v);\n",
            .{ pfx, e.name },
        );
        try self.ind();
        try self.write("}\n");

        self.depth -= 1;
        try self.ind();
        try self.print("}} // {s}{s}\n\n", .{ pfx, e.name });
    }

    // ── Bitmask ───────────────────────────────────────────────────────────────

    fn emitBitmask(self: *Generator, bm: *const ir.Bitmask) !void {
        const pfx = self.opts.type_prefix;
        const storage = bitmaskJavaType(bm.annotations);
        const cls_kw_bm = if (self.top_level and self.depth == 0) "public final class" else "public static final class";
        try self.ind();
        try self.print("{s} {s}{s} {{\n", .{ cls_kw_bm, pfx, bm.name });
        self.depth += 1;
        try self.ind();
        try self.print("private {s}{s}() {{}}\n", .{ pfx, bm.name });
        // A long's bits past 31 need a long shift.
        const one = if (std.mem.eql(u8, storage, "long")) "1L" else "1";
        for (bm.bits) |bit| {
            try self.ind();
            try self.print(
                "public static final {s} {s} = ({s})({s} << {d});\n",
                .{ storage, bit.name, storage, one, bit.position },
            );
        }
        self.depth -= 1;
        try self.ind();
        try self.print("}} // {s}{s}\n\n", .{ pfx, bm.name });
    }

    // ── Bitset ────────────────────────────────────────────────────────────────

    fn emitBitset(self: *Generator, bs: *const ir.Bitset) !void {
        const pfx = self.opts.type_prefix;
        const total = bs.totalBits();
        const long_backing = total > 32;
        const backing_type: []const u8 = if (long_backing) "long" else "int";
        const cls_kw = if (self.top_level and self.depth == 0) "public final class" else "public static final class";

        try self.ind();
        try self.print("{s} {s}{s} implements java.io.Serializable {{\n", .{ cls_kw, pfx, bs.name });
        self.depth += 1;

        try self.ind();
        try self.write("private static final long serialVersionUID = 1L;\n");
        try self.ind();
        try self.print("private {s} _value = 0;\n", .{backing_type});

        // Getters and setters, a base's fields first, each name at its own
        // position from the least significant bit.
        const slots = try bs.slots(self.alloc);
        defer self.alloc.free(slots);
        for (slots) |slot| {
            const fname = slot.name orelse continue;
            const w = slot.bits;
            const mask: u64 = if (w >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(w)) - 1;
            const field_type = bitsetFieldJavaType(w);
            const pos = slot.position;
            {
                try self.write("\n");
                try self.ind();
                // getter
                if (w == 1) {
                    if (long_backing) {
                        try self.print("public boolean get_{s}() {{ return ((_value >>> {d}) & 0x{X}L) != 0L; }}\n", .{ fname, pos, mask });
                    } else {
                        try self.print("public boolean get_{s}() {{ return ((_value >>> {d}) & 0x{X}) != 0; }}\n", .{ fname, pos, mask });
                    }
                } else {
                    if (long_backing) {
                        try self.print("public {s} get_{s}() {{ return ({s})((_value >>> {d}) & 0x{X}L); }}\n", .{ field_type, fname, field_type, pos, mask });
                    } else {
                        try self.print("public {s} get_{s}() {{ return ({s})((_value >>> {d}) & 0x{X}); }}\n", .{ field_type, fname, field_type, pos, mask });
                    }
                }
                try self.ind();
                // setter
                if (w == 1) {
                    if (long_backing) {
                        try self.print("public void set_{s}(boolean val) {{ _value = (_value & ~(0x{X}L << {d})) | ((val ? 1L : 0L) << {d}); }}\n", .{ fname, mask, pos, pos });
                    } else {
                        try self.print("public void set_{s}(boolean val) {{ _value = (_value & ~(0x{X} << {d})) | ((val ? 1 : 0) << {d}); }}\n", .{ fname, mask, pos, pos });
                    }
                } else {
                    const cast = if (long_backing) "(long)" else if (std.mem.eql(u8, field_type, "int")) "(int)" else if (std.mem.eql(u8, field_type, "short")) "(int)" else "(int)";
                    if (long_backing) {
                        try self.print("public void set_{s}({s} val) {{ _value = (_value & ~(0x{X}L << {d})) | (({s}val & 0x{X}L) << {d}); }}\n", .{ fname, field_type, mask, pos, cast, mask, pos });
                    } else {
                        try self.print("public void set_{s}({s} val) {{ _value = (_value & ~(0x{X} << {d})) | (({s}val & 0x{X}) << {d}); }}\n", .{ fname, field_type, mask, pos, cast, mask, pos });
                    }
                }
            }
        }

        // CDR serialize / deserializeFrom
        if (!self.opts.no_typesupport and total > 0) {
            try self.write("\n");
            try self.ind();
            try self.write("public void serialize(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {\n");
            self.depth += 1;
            try self.ind();
            try self.write("_buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
            try self.ind();
            if (total <= 8) {
                try self.write("_buf.put((byte)(_value & 0xFF));\n");
            } else if (total <= 16) {
                try self.write("_cdrAlign(_buf, _cdrBase, 2); _buf.putShort((short)(_value & 0xFFFF));\n");
            } else if (total <= 32) {
                try self.write("_cdrAlign(_buf, _cdrBase, 4); _buf.putInt(_value);\n");
            } else {
                try self.write("_cdrAlign(_buf, _cdrBase, _xcdrVersion == 1 ? 8 : 4); _buf.putLong(_value);\n");
            }
            self.depth -= 1;
            try self.ind();
            try self.write("}\n");

            try self.write("\n");
            try self.ind();
            try self.print("public static {s}{s} deserializeFrom(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {{\n", .{ pfx, bs.name });
            self.depth += 1;
            try self.ind();
            try self.write("_buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
            try self.ind();
            try self.print("{s}{s} _out = new {s}{s}();\n", .{ pfx, bs.name, pfx, bs.name });
            try self.ind();
            if (total <= 8) {
                try self.write("_out._value = (_buf.get() & 0xFF);\n");
            } else if (total <= 16) {
                try self.write("_cdrAlign(_buf, _cdrBase, 2); _out._value = (_buf.getShort() & 0xFFFF);\n");
            } else if (total <= 32) {
                try self.write("_cdrAlign(_buf, _cdrBase, 4); _out._value = _buf.getInt();\n");
            } else {
                try self.write("_cdrAlign(_buf, _cdrBase, _xcdrVersion == 1 ? 8 : 4); _out._value = _buf.getLong();\n");
            }
            try self.ind();
            try self.write("return _out;\n");
            self.depth -= 1;
            try self.ind();
            try self.write("}\n");
        }

        self.depth -= 1;
        try self.ind();
        try self.print("}} // {s}{s}\n\n", .{ pfx, bs.name });
    }

    // ── Typedef ───────────────────────────────────────────────────────────────

    fn emitTypedef(self: *Generator, t: *const ir.Typedef) !void {
        try self.ind();
        try self.print(
            "// IDL typedef {s} — transparent in Java; use the underlying type\n\n",
            .{t.name},
        );
    }

    // ── Native ────────────────────────────────────────────────────────────────

    fn emitNative(self: *Generator, n: *const ir.Native) !void {
        try self.ind();
        try self.print(
            "// IDL native {s} — platform-specific; no Java mapping\n\n",
            .{n.name},
        );
    }

    // ── Exception ─────────────────────────────────────────────────────────────

    /// An exception is generated as its final struct, which also extends
    /// `RuntimeException` (IDL 4.2 §7.4.3.4.2): its members take
    /// `@optional`, `@external` and `@default` as a struct's do, and it gets
    /// the same codecs.
    fn emitException(self: *Generator, ex: *ir.Exception) !void {
        try self.emitStruct(ex.as_struct);
    }

    // ── Interface ─────────────────────────────────────────────────────────────

    fn emitInterface(self: *Generator, iface: *const ir.Interface) anyerror!void {
        const pfx = self.opts.type_prefix;
        try self.ind();
        try self.print("public interface {s}{s}", .{ pfx, iface.name });
        // A constructible interface's objects are owned by whoever created
        // them: close() releases one, as try-with-resources expects.
        const constructible = self.opts.generate_interfaces and iface.constructors.len > 0;
        if (iface.bases.len > 0 or constructible) {
            try self.write(" extends ");
            for (iface.bases, 0..) |base, i| {
                if (i > 0) try self.write(", ");
                const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(base));
                defer self.alloc.free(qname);
                try self.write(qname);
            }
            if (constructible) try self.print("{s}AutoCloseable", .{if (iface.bases.len > 0) ", " else ""});
        }
        try self.write(" {\n");
        self.depth += 1;
        if (constructible) try self.emitConstructorFactories(iface);
        if (self.opts.generate_interfaces) try self.emitStaticMethods(iface);

        // Nested type declarations
        for (iface.type_decls) |td| try self.emitTypeDecl(td);
        for (iface.consts) |*c| try self.emitConst(c);

        // Operations
        for (iface.operations) |op| {
            if (isWriteLoanBufferOp(iface.name, op.name)) {
                try self.ind();
                try self.emitWriteLoanBufferInterfaceOp(&op);
                continue;
            }
            if (isReadLoanBufferOp(iface.qualified_name, op.name)) {
                try self.ind();
                try self.emitReadLoanBufferInterfaceOp(&op);
                continue;
            }
            try self.ind();
            if (op.return_type) |ret| {
                const ret_java = try self.typeRefToJava(ret, &.{});
                defer self.alloc.free(ret_java);
                try self.print("{s} {s}(", .{ ret_java, op.name });
            } else {
                try self.print("void {s}(", .{op.name});
            }
            for (op.params, 0..) |p, i| {
                const pt = try self.typeRefToJava(p.type_ref, &.{});
                defer self.alloc.free(pt);
                if (i > 0) try self.write(", ");
                try self.print("{s} {s}", .{ pt, p.name });
            }
            try self.write(");\n");
        }

        // Attributes
        for (iface.attributes) |attr| {
            const at = try self.typeRefToJava(attr.type_ref, &.{});
            defer self.alloc.free(at);
            try self.ind();
            try self.print("{s} get_{s}();\n", .{ at, attr.name });
            if (!attr.readonly) {
                try self.ind();
                try self.print("void set_{s}({s} value);\n", .{ attr.name, at });
            }
        }

        self.depth -= 1;
        try self.ind();
        try self.print("}} // interface {s}{s}\n\n", .{ pfx, iface.name });
    }

    /// A constructible interface's static factories, one per `@constructor`,
    /// each returning null when creation fails, and `close()`, which
    /// releases an object its creator still owns (see
    /// docs/design/standalone-construction.md). The generated `*Impl`
    /// class implements both.
    fn emitConstructorFactories(self: *Generator, iface: *const ir.Interface) !void {
        const pfx = self.opts.type_prefix;
        for (iface.constructors) |*op| {
            try self.ind();
            try self.print("static {s}{s} {s}(", .{ pfx, iface.name, op.name });
            for (op.params, 0..) |p, i| {
                const pt = try self.typeRefToJava(p.type_ref, &.{});
                defer self.alloc.free(pt);
                if (i > 0) try self.write(", ");
                try self.print("{s} {s}", .{ pt, p.name });
            }
            try self.print(") {{ return {s}{s}Impl.{s}(", .{ pfx, iface.name, op.name });
            for (op.params, 0..) |p, i| try self.print("{s}{s}", .{ if (i > 0) ", " else "", p.name });
            try self.write("); }\n");
        }
        try self.ind();
        try self.write("@Override void close();\n");
    }

    /// Each `@static` operation as a static interface method, implemented by
    /// the generated `*Impl` class. Java does not inherit static interface
    /// methods, so a derived interface has none of these. An interface one
    /// returns is borrowed: closing it releases nothing. See
    /// docs/design/static-operations.md.
    fn emitStaticMethods(self: *Generator, iface: *const ir.Interface) !void {
        const pfx = self.opts.type_prefix;
        for (iface.statics) |*op| {
            const ret_java = if (op.return_type) |rt| try self.typeRefToJava(rt, &.{}) else try self.alloc.dupe(u8, "void");
            defer self.alloc.free(ret_java);
            try self.ind();
            try self.print("static {s} {s}(", .{ ret_java, op.name });
            for (op.params, 0..) |p, i| {
                const pt = try self.typeRefToJava(p.type_ref, &.{});
                defer self.alloc.free(pt);
                if (i > 0) try self.write(", ");
                try self.print("{s} {s}", .{ pt, p.name });
            }
            try self.print(") {{ {s}{s}{s}Impl.{s}(", .{ if (op.return_type != null) "return " else "", pfx, iface.name, op.name });
            for (op.params, 0..) |p, i| try self.print("{s}{s}", .{ if (i > 0) ", " else "", p.name });
            try self.write("); }\n");
        }
    }

    /// Interface-method declaration for one of `isWriteLoanBufferOp`'s three
    /// ops -- see that function's doc comment for why these need a
    /// hand-written `java.nio.ByteBuffer` shape instead of the generic
    /// `List<Byte>` one every other `OctetSeq` param gets. `loan_raw`'s
    /// `inout OctetSeq cdr_payload` becomes a real return value (Java has no
    /// way to grow/replace a `List` into a *fresh* direct buffer through an
    /// `inout` parameter the way it can keep mutating the same `List`
    /// object in place) -- every other param keeps its normal generated
    /// Java type via `typeRefToJava`.
    fn emitWriteLoanBufferInterfaceOp(self: *Generator, op: *const ir.Operation) !void {
        if (std.mem.eql(u8, op.name, "loan_raw")) {
            try self.write("java.nio.ByteBuffer loan_raw(int size);\n");
            return;
        }
        try self.print("int {s}(", .{op.name});
        for (op.params, 0..) |p, i| {
            if (i > 0) try self.write(", ");
            if (std.mem.eql(u8, p.name, "cdr_payload")) {
                try self.print("java.nio.ByteBuffer {s}", .{p.name});
                continue;
            }
            const pt = try self.typeRefToJava(p.type_ref, &.{});
            defer self.alloc.free(pt);
            try self.print("{s} {s}", .{ pt, p.name });
        }
        try self.write(");\n");
    }

    /// `DataReader::take_raw`/`read_raw`/`take_next_instance_raw`/
    /// `read_next_instance_raw`/`return_loan_raw` -- the read-side raw/loan
    /// ops, same underlying identity problem `isWriteLoanBufferOp` already
    /// documents and fixes for the write side, but shaped differently: a
    /// read-loan call produces *three* independent native allocations that
    /// must each survive to `return_loan_raw` by the exact pointer `take_raw`
    /// (etc.) produced -- `cdr_payloads` (the array of per-sample
    /// descriptors, looked up by pointer identity in the reader's
    /// `loan_table`), `key_hashes`, and `sample_infos` (both always-copied,
    /// but still freed via the reader's own allocator, so still needing
    /// their exact original pointer -- see `docs/design/raw-loan-api.md` and
    /// zzdds's `src/dcps/reader.zig` `vtReturnLoanRaw`). The generic
    /// `List`-based marshaling this backend uses everywhere else
    /// reconstructs a *fresh* native array from the Java list's current
    /// contents on every JNI call, which cannot preserve that identity --
    /// confirmed via zzdds's `docs/design/raw-loan-reference-app.md`: calling
    /// the generic path's `return_loan_raw` on the result would free memory
    /// through the wrong allocator (the reader's `self.alloc.free()` on a
    /// buffer this backend's own JNI glue `malloc()`'d), not just leak.
    ///
    /// Fix: `cdr_payloads`/`key_hashes`/`sample_infos` keep their existing
    /// `List`-based types for *content* (unchanged -- reading a sample's
    /// bytes was never the bug) via the same `_fill_java` calls as before.
    /// A trailing `java.nio.ByteBuffer[3] loanHandles` out-param carries the
    /// three real native pointers as opaque direct `ByteBuffer`s (same
    /// `NewDirectByteBuffer`/`GetDirectBufferAddress` mechanism
    /// `isWriteLoanBufferOp` already proved correct for the single-buffer
    /// write-loan case) -- the caller passes the *same* array back to
    /// `return_loan_raw` unchanged, which reads the three handles back out.
    /// A batch call (`max_samples > 1`) is intentionally not distinguished
    /// here: the identity that matters is the *outer* `cdr_payloads` array
    /// (one `loan_table` entry covers the whole batch, released by one
    /// `return_loan_raw` call -- see `docs/design/raw-loan-api.md`'s "Batch
    /// reads"), not each individual sample.
    ///
    /// Loan mode only: unlike the generic path, this signature doesn't
    /// support requesting copy mode (a non-empty `cdr_payloads` on entry) --
    /// consistent with `isWriteLoanBufferOp`'s own write-loan-only scope, and
    /// nothing in this project has ever used copy mode through these ops
    /// (see the coverage audit in `zzdds/docs/design/dcps-api-coverage-audit.md`).
    /// `iface_qualified_name` must be the *declaring* interface's qualified
    /// name (`"DDS::DataReader"` exactly, not just the bare `"DataReader"`
    /// leaf name) -- a bare-name check would also match an unrelated user
    /// interface that happens to be named `DataReader` in some other module,
    /// wrongly routing it through this DDS-specific loan-handle codegen
    /// (Greptile review, zidl PR #53). Every call site resolves the real
    /// declaring interface first (via `findDeclaringInterface` when the
    /// interface being generated for might be a derived one like
    /// `zzdds::DataReader : DDS::DataReader`, which inherits these ops
    /// without redeclaring them) before calling this.
    fn isReadLoanBufferOp(iface_qualified_name: []const u8, op_name: []const u8) bool {
        if (!std.mem.eql(u8, iface_qualified_name, "DDS::DataReader")) return false;
        return std.mem.eql(u8, op_name, "take_raw") or
            std.mem.eql(u8, op_name, "read_raw") or
            std.mem.eql(u8, op_name, "take_next_instance_raw") or
            std.mem.eql(u8, op_name, "read_next_instance_raw") or
            std.mem.eql(u8, op_name, "return_loan_raw") or
            std.mem.eql(u8, op_name, "return_loan_raw_failed");
    }

    fn emitReadLoanBufferInterfaceOp(self: *Generator, op: *const ir.Operation) !void {
        if (std.mem.eql(u8, op.name, "return_loan_raw")) {
            try self.write("int return_loan_raw(java.nio.ByteBuffer[] loanHandles);\n");
            return;
        }
        if (std.mem.eql(u8, op.name, "return_loan_raw_failed")) {
            try self.write("int return_loan_raw_failed(java.nio.ByteBuffer[] loanHandles, byte[] failed);\n");
            return;
        }
        try self.print("int {s}(", .{op.name});
        for (op.params) |p| {
            const pt = try self.typeRefToJava(p.type_ref, &.{});
            defer self.alloc.free(pt);
            try self.print("{s} {s}, ", .{ pt, p.name });
        }
        try self.write("java.nio.ByteBuffer[] loanHandles);\n");
    }

    // ── Const ─────────────────────────────────────────────────────────────────

    fn emitConst(self: *Generator, c: *const ir.Const) !void {
        const pfx = self.opts.type_prefix;
        const java_type = try self.typeRefToJava(c.type_ref, &.{});
        defer self.alloc.free(java_type);

        const cls_kw_c = if (self.top_level and self.depth == 0) "public final class" else "public static final class";
        try self.ind();
        try self.print("{s} {s}{s} {{\n", .{ cls_kw_c, pfx, c.name });
        self.depth += 1;
        if (interface.typeRefUsesBinary128(c.type_ref)) {
            try self.ind();
            try self.write("static { io.zidl.cdr.Cdr.requireApi(3); }\n");
        }
        try self.ind();
        try self.print("private {s}{s}() {{}}\n", .{ pfx, c.name });
        try self.ind();
        try self.print("public static final {s} value = ", .{java_type});
        try self.emitConstValue(cdr_skip.resolveAlias(c.type_ref), c.value);
        try self.write(";\n");
        self.depth -= 1;
        try self.ind();
        try self.print("}} // {s}{s}\n\n", .{ pfx, c.name });
    }

    fn emitConstValue(self: *Generator, type_ref: ir.TypeRef, val: anytype) !void {
        // Determine if this is a long type (needs 'L' suffix).
        const is_long = switch (type_ref) {
            .base => |b| switch (b) {
                .long_long, .unsigned_long_long, .int64, .uint64 => true,
                else => false,
            },
            else => false,
        };
        const is_float = switch (type_ref) {
            .base => |b| b == .float,
            else => false,
        };
        const is_double = type_ref == .base and type_ref.base == .double;
        // Java's byte and short are signed: an unsigned constant past their
        // range is written as its bit pattern, cast (an octet 0xF1 is
        // `(byte) 0xF1`).
        const narrow: ?struct { name: []const u8, bits: u5 } = switch (type_ref) {
            .base => |b| switch (b) {
                .octet, .uint8, .int8 => .{ .name = "byte", .bits = 8 },
                .short, .unsigned_short, .int16, .uint16 => .{ .name = "short", .bits = 16 },
                else => null,
            },
            else => null,
        };

        switch (val) {
            .enumerator => |name| {
                const enum_type = try self.typeRefToJava(type_ref, &.{});
                defer self.alloc.free(enum_type);
                try self.print("{s}.{s}", .{ enum_type, name });
            },
            .integer => |v| {
                if (is_float or is_double) {
                    try self.print("{d}.0{s}", .{ v, if (is_float) "f" else "" });
                } else if (is_long and v > std.math.maxInt(i64)) {
                    try self.print("0x{X}L", .{@as(u64, @intCast(v))});
                } else if (is_long) {
                    try self.print("{d}L", .{v});
                } else if (narrow) |n| {
                    const max = (@as(i128, 1) << (n.bits - 1)) - 1;
                    if (v > max) {
                        const mask = (@as(u128, 1) << n.bits) - 1;
                        try self.print("({s}) 0x{X}", .{ n.name, @as(u128, @bitCast(v)) & mask });
                    } else {
                        try self.print("{d}", .{v});
                    }
                } else if (v > std.math.maxInt(i32) or v < std.math.minInt(i32)) {
                    // Doesn't fit as a Java `int` decimal literal — e.g. an IDL
                    // `unsigned long` constant like `0xFFFFFFFF` (4294967295).
                    // A decimal literal can't express that in a signed 32-bit
                    // `int` (javac: "integer number too large"), but Java does
                    // accept hex/octal int literals covering the full 32-bit
                    // bit pattern (top bit becomes the sign bit), so re-render
                    // in hex instead of decimal.
                    const as_u32: u32 = @truncate(@as(u128, @bitCast(v)));
                    try self.print("0x{X}", .{as_u32});
                } else {
                    try self.print("{d}", .{v});
                }
            },
            .long_float => |v| try self.print("new io.zidl.cdr.Float128(0x{X:0>16}L, 0x{X:0>16}L)", javaBinary128Words(v)),
            .float => |v| try self.print("{f}{s}", .{ interface.floatLiteral(v), if (is_float) "f" else "" }),
            .boolean => |v| try self.write(if (v) "true" else "false"),
            .character => |ch| {
                if (std.ascii.isPrint(ch) and ch != '\'' and ch != '\\') {
                    try self.print("'{c}'", .{ch});
                } else {
                    try self.print("(char)0x{X:0>2}", .{ch});
                }
            },
            .string => |s| {
                try self.write("\"");
                for (s) |ch| {
                    switch (ch) {
                        '"' => try self.write("\\\""),
                        '\\' => try self.write("\\\\"),
                        '\n' => try self.write("\\n"),
                        '\r' => try self.write("\\r"),
                        '\t' => try self.write("\\t"),
                        else => try self.print("{c}", .{ch}),
                    }
                }
                try self.write("\"");
            },
            .wide_character => |wc| try self.print("(char)0x{X:0>4}", .{wc}),
            .wide_string => |cps| {
                const literal = try javaWideLiteral(self.alloc, cps);
                defer self.alloc.free(literal);
                try self.write(literal);
            },
            .fixed_pt => |fp| try self.write(fp),
        }
    }

    // ── CDR serialization emission ────────────────────────────────────────────

    fn emitMutableStructWrite(self: *Generator, s: *const ir.Struct, key_only: bool) anyerror!void {
        const wire_fields = try canonical.wireFields(self.alloc, s, key_only);
        defer self.alloc.free(wire_fields);
        const previous = self.wire_key;
        self.wire_key = key_only;
        defer self.wire_key = previous;
        // @mutable: a DHEADER and EMHEADERs in XCDR2, a parameter list in XCDR1.
        try self.ind();
        try self.write("    int _dhPos = io.zidl.cdr.Cdr.beginMutableWrite(_buf, _cdrBase, _xcdrVersion);\n");
        for (wire_fields) |field| {
            var m = field.member.*;
            const access_name = if (field.base_depth == 0) try self.alloc.dupe(u8, m.name) else try std.fmt.allocPrint(self.alloc, "get_{s}()", .{m.name});
            defer self.alloc.free(access_name);
            m.name = access_name;
            const member_id: u32 = memberIdAtJava(m, field.index);
            const lc: u8 = lcForJavaTypeRef(m.type_ref, m.dimensions) orelse 4;
            if (m.annotations.is_optional) {
                // @mutable + @optional: an absent member has no member header.
                try self.ind();
                try self.print("    if (this.{s} != null) {{\n", .{m.name});
                try self.emitMemberWriteOpen(member_id, m.annotations.wireMustUnderstand(), lc, "        ");
                const access = try std.fmt.allocPrint(self.alloc, "this.{s}", .{m.name});
                defer self.alloc.free(access);
                if (m.dimensions.len > 0) {
                    try self.emitSerializeArray(m.type_ref, access, m.dimensions, "            ", 0);
                } else {
                    try self.emitSerializeForTypeRef(m.type_ref, access, "            ");
                }
                try self.emitMemberWriteClose("        ");
                try self.ind();
                try self.write("    }\n");
            } else {
                try self.emitMemberWriteOpen(member_id, m.annotations.wireMustUnderstand(), lc, "    ");
                try self.emitMemberSerialize(m, "        ");
                try self.emitMemberWriteClose("    ");
            }
        }
        try self.ind();
        try self.write("    io.zidl.cdr.Cdr.endMutableWrite(_buf, _cdrBase, _dhPos);\n");
    }

    /// Opens one mutable member in either version; in XCDR1 its value has its
    /// own alignment origin until `emitMemberWriteClose`.
    fn emitMemberWriteOpen(self: *Generator, member_id: u32, mu: bool, lc: u8, extra: []const u8) !void {
        try self.ind();
        try self.print("{s}{{ int _listBase = _cdrBase; int _emOff = io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, {d}, {}, {d});\n", .{ extra, member_id, mu, lc });
        try self.ind();
        try self.print("{s}if (_xcdrVersion != 2) _cdrBase = _buf.position();\n", .{extra});
        try self.ind();
        try self.print("{s}try {{\n", .{extra});
    }

    fn emitMemberWriteClose(self: *Generator, extra: []const u8) !void {
        try self.ind();
        try self.print("{s}}} finally {{ _cdrBase = _listBase; }}\n", .{extra});
        try self.ind();
        try self.print("{s}io.zidl.cdr.Cdr.endMemberWrite(_buf, _emOff); }}\n", .{extra});
    }

    /// Opens a mutable list's member loop: `_memberId`, `_emWord` (bit 31
    /// must-understand) and `_memberEnd` for each member, the buffer limited to
    /// its value and, in XCDR1, `_cdrBase` its origin. Close with
    /// `emitMutableReadClose`.
    fn emitMutableReadOpen(self: *Generator, extra: []const u8) !void {
        try self.ind();
        try self.print("{s}int _frameLimit = _buf.limit(), _emEnd = io.zidl.cdr.Cdr.beginMutableRead(_buf, _cdrBase, _xcdrVersion); _buf.limit(_emEnd);\n", .{extra});
        try self.ind();
        try self.print("{s}int _listBase = _cdrBase;\n", .{extra});
        try self.ind();
        try self.print("{s}try {{ while (true) {{\n", .{extra});
        try self.ind();
        try self.print("{s}    long _emMember = io.zidl.cdr.Cdr.nextMember(_buf, _listBase, _xcdrVersion, _emEnd); if (_emMember == -1) break;\n", .{extra});
        try self.ind();
        try self.print("{s}    int _emWord = (int)(_emMember >>> 32), _memberId = _emWord & 0x0FFFFFFF;\n", .{extra});
        try self.ind();
        try self.print("{s}    int _memberEnd = (int)_emMember; _buf.limit(_memberEnd);\n", .{extra});
        try self.ind();
        try self.print("{s}    if (_xcdrVersion != 2) _cdrBase = _buf.position();\n", .{extra});
        try self.ind();
        try self.print("{s}    try {{\n", .{extra});
    }

    fn emitMutableReadClose(self: *Generator, extra: []const u8) !void {
        try self.ind();
        try self.print("{s}    }} finally {{ _buf.limit(_emEnd); _cdrBase = _listBase; }}\n", .{extra});
        try self.ind();
        try self.print("{s}    _buf.position(_memberEnd);\n", .{extra});
        try self.ind();
        try self.print("{s}}} }} finally {{ _buf.limit(_frameLimit); }}\n", .{extra});
    }

    fn emitWireMemberRead(self: *Generator, field: canonical.Field, out_var: []const u8, extra: []const u8, present: bool) anyerror!void {
        const m = field.member.*;
        if (field.base_depth != 0 and m.annotations.is_optional and !present) {
            try self.openOptionalRead(m, extra);
            try self.ind();
            try self.print("{s}if (_optScope.present) {{\n", .{extra});
            try self.emitWireMemberRead(field, out_var, extra, true);
            try self.ind();
            try self.print("{s}}} else {s}.set_{s}(null);\n", .{ extra, out_var, m.name });
            try self.closeOptionalRead(extra);
            return;
        }

        if (field.base_depth == 0) {
            if (present) try self.emitMemberDeserializePresent(m, out_var, extra) else try self.emitMemberDeserializeKey(m, out_var, extra);
            return;
        }
        const ty = try self.memberJavaType(m);
        defer self.alloc.free(ty);
        try self.ind();
        try self.print("{s}{{ {s} _memberValue = {s}.get_{s}();\n", .{ extra, ty, out_var, m.name });
        try self.emitMemberContainedRead(m, "", "_memberValue", extra);
        try self.ind();
        try self.print("{s}{s}.set_{s}(_memberValue); }}\n", .{ extra, out_var, m.name });
    }

    fn emitStructValueFns(self: *Generator, s: *const ir.Struct, projection: bool) anyerror!void {
        const mutable = s.annotations.extensibility == .mutable;
        const appendable = s.annotations.extensibility == .appendable;
        const wire_fields = try canonical.wireFields(self.alloc, s, projection);
        defer self.alloc.free(wire_fields);
        const previous = self.wire_key;
        self.wire_key = projection;
        defer self.wire_key = previous;
        // serialize
        try self.write("\n");
        try self.ind();
        try self.print("public void {s}(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {{\n", .{if (projection) "serializeKeyValue" else "serialize"});
        try self.ind();
        try self.write("    _buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");

        if (mutable) {
            try self.emitMutableStructWrite(s, projection);
        } else {
            if (appendable) {
                try self.ind();
                try self.write("    int _dhPos = 0;\n");
                try self.ind();
                try self.write("    if (_xcdrVersion == 2) { _cdrAlign(_buf, _cdrBase, 4); _dhPos = _buf.position(); _buf.putInt(0); }\n");
            }

            for (wire_fields) |field| {
                var m = field.member.*;
                const access_name = if (field.base_depth == 0) try self.alloc.dupe(u8, m.name) else try std.fmt.allocPrint(self.alloc, "get_{s}()", .{m.name});
                defer self.alloc.free(access_name);
                m.name = access_name;
                if (m.annotations.is_optional) {
                    try self.ind();
                    try self.print("    {{ int _parentBase = _cdrBase; int _optOffset = _cdrBeginOptionalWrite(_buf, _cdrBase, _xcdrVersion, {d}, {}, this.{s} != null);\n", .{ m.annotations.memberId(@intCast(field.index)), m.annotations.wireMustUnderstand(), m.name });
                    try self.ind();
                    try self.write("    if (_xcdrVersion == 1) _cdrBase = _buf.position();\n");
                    try self.ind();
                    try self.write("    try {\n");
                    try self.ind();
                    try self.print("    if (this.{s} != null) {{\n", .{m.name});
                    const access = try std.fmt.allocPrint(self.alloc, "this.{s}", .{m.name});
                    defer self.alloc.free(access);
                    if (m.dimensions.len > 0) {
                        try self.emitSerializeArray(m.type_ref, access, m.dimensions, "        ", 0);
                    } else {
                        try self.emitSerializeForTypeRef(m.type_ref, access, "        ");
                    }
                    try self.ind();
                    try self.write("    }\n");
                    try self.ind();
                    try self.write("    _cdrEndOptionalWrite(_buf, _optOffset);\n");
                    try self.ind();
                    try self.write("    } finally { _cdrBase = _parentBase; } }\n");
                    continue;
                }
                try self.emitMemberSerialize(m, "    ");
            }

            if (appendable) {
                try self.ind();
                try self.write("    if (_xcdrVersion == 2) { _buf.putInt(_dhPos, _buf.position() - _dhPos - 4); }\n");
            }
        }
        try self.ind();
        try self.write("}\n");

        // deserializeFrom
        try self.write("\n");
        try self.ind();
        try self.print("public static {s}{s} {s}(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {{\n", .{ self.opts.type_prefix, s.name, if (projection) "deserializeKeyValue" else "deserializeFrom" });
        try self.ind();
        try self.write("    _buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
        try self.ind();
        try self.print("    {s}{s} _out = new {s}{s}();\n", .{ self.opts.type_prefix, s.name, self.opts.type_prefix, s.name });

        if (mutable) {
            try self.emitMutableReadOpen("    ");
            try self.ind();
            try self.write("        switch (_memberId) {\n");
            for (wire_fields) |field| {
                const m = field.member.*;
                const idx = field.index;
                const member_id: u32 = memberIdAtJava(m, idx);
                try self.ind();
                try self.print("            case {d}:\n", .{member_id});
                try self.emitWireMemberRead(field, "_out", "                ", true);
                try self.ind();
                try self.write("                break;\n");
            }
            try self.ind();
            try self.write("            default: if ((_emWord & 0x80000000) != 0) throw new IllegalArgumentException(\"unknown must-understand member\"); break;\n");
            try self.ind();
            try self.write("        }\n");
            try self.emitMutableReadClose("    ");
        } else {
            if (appendable) try self.emitAppendableReadBegin();
            const absent_from = canonical.absentFrom(wire_fields);
            for (wire_fields, 0..) |field, k| {
                if (appendable and k >= absent_from) try self.emitFrameEndCheck();
                try self.emitWireMemberRead(field, "_out", "    ", false);
            }
            if (appendable) try self.emitAppendableReadEnd();
        }
        try self.ind();
        try self.write("    return _out;\n");
        try self.ind();
        try self.write("}\n");
    }

    /// `typeInformation()` and `typeObjects()`, static methods returning a
    /// new array each call, or null in a derived struct XTypes 1.3 cannot
    /// describe. The bytes are Base64 string literals: an array
    /// initializer costs bytecode per element, and a method's bytecode is
    /// limited to 64 KiB. Each literal stays under the 65535-byte constant
    /// limit; `String.join` keeps the compiler from folding them into one.
    fn emitTypeObjectMethods(self: *Generator, s: *const ir.Struct) !void {
        if (self.opts.no_typeobject_support) return;
        const md = (try xtypes.structMetadata(self.alloc, s)) orelse {
            // Hide the base type's methods rather than inherit its bytes.
            if (try xtypes.baseHasMetadata(self.alloc, s)) inline for (.{ "typeInformation", "typeObjects" }) |name| {
                try self.write("\n");
                try self.ind();
                try self.write("/** Null: XTypes 1.3 cannot describe this type. */\n");
                try self.ind();
                try self.write("public static byte[] " ++ name ++ "() { return null; }\n");
            };
            return;
        };
        defer md.deinit(self.alloc);
        const docs = .{
            "XTypes TypeInformation, the PID_TYPE_INFORMATION value",
            "TypeIdentifierTypeObjectPairSeq of the type and its dependencies",
        };
        const enc = std.base64.standard.Encoder;
        inline for (.{ "typeInformation", "typeObjects" }, .{ md.type_information, md.type_objects }, docs) |name, bytes, doc| {
            const text = try self.alloc.alloc(u8, enc.calcSize(bytes.len));
            defer self.alloc.free(text);
            _ = enc.encode(text, bytes);
            try self.write("\n");
            try self.ind();
            try self.write("/** " ++ doc ++ " (XCDR2 little-endian, no encapsulation); a new array each call. */\n");
            try self.ind();
            try self.write("public static byte[] " ++ name ++ "() {\n");
            try self.ind();
            try self.write("    return java.util.Base64.getDecoder().decode(java.lang.String.join(\"\",");
            var line: usize = 0;
            while (line < text.len) : (line += java_base64_line) {
                const first = line % java_base64_literal == 0;
                if (first and line > 0) try self.write(",");
                try self.write("\n");
                try self.ind();
                try self.print("        {s}\"{s}\"", .{ if (first) "" else "+ ", text[line..@min(line + java_base64_line, text.len)] });
            }
            try self.write("));\n");
            try self.ind();
            try self.write("}\n");
        }
    }

    fn emitStructSerializeFns(self: *Generator, s: *const ir.Struct) anyerror!void {
        const ext = s.annotations.extensibility;
        const appendable = ext == .appendable;
        const mutable = ext == .mutable;

        const has_key = structHasKeyJava(s);

        try self.write("\n");
        try self.ind();
        try self.print("public static final boolean HAS_KEY = {s};\n", .{if (has_key) "true" else "false"});
        try self.emitTypeObjectMethods(s);

        try self.emitStructValueFns(s, false);
        try self.emitStructValueFns(s, true);

        // skip
        try self.write("\n");
        try self.ind();
        try self.write("/** Structural traversal only; success is not sample admission. */\n");
        try self.ind();
        try self.write("public static void skip(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {\n");
        try self.ind();
        try self.write("    _buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
        if (mutable) {
            try self.ind();
            try self.write("    io.zidl.cdr.Cdr.skipMutable(_buf, _cdrBase, _xcdrVersion);\n");
        } else if (appendable) {
            // XCDR2 has a real DHEADER to trust for a length-based skip; XCDR1
            // has none, so it must fall back to the exact @final per-member
            // skip logic below (no shortcut available).
            try self.ind();
            try self.write("    if (_xcdrVersion == 2) {\n");
            try self.ind();
            try self.write("        int _end = _cdrReadFrameEnd(_buf, _cdrBase);\n");
            try self.ind();
            try self.write("        _buf.position(_end);\n");
            try self.ind();
            try self.write("    } else {\n");
            if (s.base) |base| {
                const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(base));
                defer self.alloc.free(qname);
                try self.ind();
                try self.print("        {s}.skip(_buf, _cdrBase, _xcdrVersion);\n", .{qname});
            }
            for (s.members) |m| {
                try self.emitMemberSkip(m, "        ");
            }
            try self.ind();
            try self.write("    }\n");
        } else {
            if (s.base) |base| {
                const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(base));
                defer self.alloc.free(qname);
                try self.ind();
                try self.print("    {s}.skip(_buf, _cdrBase, _xcdrVersion);\n", .{qname});
            }
            for (s.members) |m| {
                try self.emitMemberSkip(m, "    ");
            }
        }
        try self.ind();
        try self.write("}\n");

        // serializeKey / deserializeKey / computeKeyHash (only if has_key)
        if (has_key) {
            const previous_wire_key = self.wire_key;
            self.wire_key = true;
            defer self.wire_key = previous_wire_key;

            try self.write("\n");
            try self.ind();
            try self.write("public void serializeKey(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {\n");
            try self.ind();
            try self.write("    serializeKeyValue(_buf, _cdrBase, _xcdrVersion);\n");
            try self.ind();
            try self.write("}\n\n");
            try self.ind();
            try self.print("public static {s}{s} deserializeKey(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {{\n", .{ self.opts.type_prefix, s.name });
            try self.ind();
            try self.write("    return deserializeKeyValue(_buf, _cdrBase, _xcdrVersion);\n");
            try self.ind();
            try self.write("}\n");

            try self.write("\n");
            try self.ind();
            try self.write("public byte[] computeKeyHash() {\n");
            try self.ind();
            try self.write("    int _cap = 256;\n");
            try self.ind();
            try self.write("    while (true) {\n");
            try self.ind();
            try self.write("        java.nio.ByteBuffer _buf = java.nio.ByteBuffer.allocate(_cap).order(java.nio.ByteOrder.BIG_ENDIAN);\n");
            try self.ind();
            try self.write("        try {\n");
            try self.ind();
            try self.write("            serializeKeyHolder(_buf, 0);\n");
            try self.ind();
            try self.write("            return _cdrComputeKeyHash(_buf, KEY_HASH_FORCE_MD5);\n");
            try self.ind();
            try self.write("        } catch (java.nio.BufferOverflowException _e) {\n");
            try self.ind();
            try self.write("            if (_cap > Integer.MAX_VALUE / 2) throw new IllegalArgumentException(\"canonical key exceeds Java buffer capacity\", _e);\n");
            try self.ind();
            try self.write("            _cap *= 2;\n");
            try self.ind();
            try self.write("        }\n");
            try self.ind();
            try self.write("    }\n");
            try self.ind();
            try self.write("}\n");

            // Reader-side key hash from a raw wire payload (4-byte encap
            // header + serialized sample, XCDR1 or XCDR2 -- detected from the
            // header itself via _cdrDetectXcdr, not assumed) — mirrors the C
            // backend's `_compute_key_hash_from_cdr`.
            try self.write("\n");
            try self.ind();
            try self.print("public static byte[] computeKeyHashFromCdr(byte[] _payload) {{\n", .{});
            try self.ind();
            try self.write("    java.nio.ByteBuffer _buf = java.nio.ByteBuffer.wrap(_payload).order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
            try self.ind();
            try self.write("    io.zidl.cdr.Cdr.requireApi(5);\n");
            try self.ind();
            try self.write("    int _xcdrVersion = _cdrDetectXcdr(_payload);\n");
            try self.ind();
            try self.write("    _buf.limit(io.zidl.cdr.Cdr.payloadEnd(_payload));\n");
            try self.ind();
            try self.write("    _buf.position(4);\n");
            try self.ind();
            try self.print("    {s}{s} _obj = deserializeFrom(_buf, 4, _xcdrVersion);\n", .{ self.opts.type_prefix, s.name });
            try self.ind();
            try self.write("    return _obj.computeKeyHash();\n");
            try self.ind();
            try self.write("}\n");

            // Narrower sibling of computeKeyHashFromCdr above, for a genuine
            // key-only wire payload (RTPS DISPOSE/UNREGISTER: nothing but the
            // @key members, back to back). Uses deserializeKey, which is
            // correct for that shape regardless of where @key sits in the
            // struct -- do not feed this a full sample; use the unsuffixed
            // computeKeyHashFromCdr for that.
            try self.write("\n");
            try self.ind();
            try self.print("public static byte[] computeKeyHashFromCdrKeyOnly(byte[] _payload) {{\n", .{});
            try self.ind();
            try self.write("    java.nio.ByteBuffer _buf = java.nio.ByteBuffer.wrap(_payload).order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
            try self.ind();
            try self.write("    io.zidl.cdr.Cdr.requireApi(5);\n");
            try self.ind();
            try self.write("    int _xcdrVersion = _cdrDetectXcdr(_payload);\n");
            try self.ind();
            try self.write("    _buf.limit(io.zidl.cdr.Cdr.payloadEnd(_payload));\n");
            try self.ind();
            try self.write("    _buf.position(4);\n");
            try self.ind();
            try self.print("    {s}{s} _obj = deserializeKey(_buf, 4, _xcdrVersion);\n", .{ self.opts.type_prefix, s.name });
            try self.ind();
            try self.write("    return _obj.computeKeyHash();\n");
            try self.ind();
            try self.write("}\n");

            self.wire_key = previous_wire_key;
            if (interface.supportsSelection(s)) {
                try self.emitKeyFieldMaskJava(s);
            }
            try self.emitKeySupportJava(s);
            if (interface.supportsSelection(s)) {
                try self.emitSelectiveFnsJava(s, appendable);
            }
        } else if (interface.supportsSelection(s)) {
            try self.emitKeyFieldMaskJava(s);
            try self.emitSelectiveFnsJava(s, appendable);
        }
    }

    fn emitKeyFieldMaskJava(self: *Generator, s: *const ir.Struct) !void {
        const fallback = !interface.usesFieldMask(s);
        try self.write("\n");
        try self.ind();
        try self.write("public static final long KEY_FIELD_MASK = ");
        if (fallback) {
            try self.write("0L");
        } else {
            var first = true;
            for (s.members, 0..) |m, idx| {
                if (!m.annotations.is_key) continue;
                if (!first) try self.write(" | ");
                try self.print("(1L << {d})", .{idx});
                first = false;
            }
            if (first) try self.write("0L");
        }
        try self.write(";\n");
    }

    fn emitKeySupportJava(self: *Generator, s: *const ir.Struct) !void {
        const jn = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.opts.type_prefix, s.name });
        defer self.alloc.free(jn);

        try self.write("\n");
        try self.ind();
        try self.print("public void copyKeyFieldsFrom({s} _src) {{\n", .{jn});
        try self.emitCopyKeyFields(s);
        try self.ind();
        try self.write("}\n");

        const x2: []const u8 = switch (s.annotations.extensibility) {
            .final => "0x07",
            .appendable => "0x09",
            .mutable => "0x0b",
        };
        try self.write("\n");
        try self.ind();
        try self.write("public static byte[] projectKeyFromCdr(byte[] _sample) {\n");
        try self.ind();
        try self.write("    try {\n");
        try self.ind();
        try self.write("        io.zidl.cdr.Cdr.requireApi(5);\n");
        try self.ind();
        try self.write("        int _xcdrVersion = io.zidl.cdr.Cdr.detectXcdr(_sample);\n");
        try self.ind();
        try self.write("        java.nio.ByteBuffer _in = java.nio.ByteBuffer.wrap(_sample).order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
        try self.ind();
        try self.write("        _in.limit(io.zidl.cdr.Cdr.payloadEnd(_sample));\n");
        try self.ind();
        try self.write("        _in.position(4);\n");
        try self.ind();
        if (interface.supportsSelection(s)) {
            try self.print("        {s} _key = deserializeSelected(_in, 4, _xcdrVersion, KEY_FIELD_MASK);\n", .{jn});
        } else {
            try self.print("        {s} _key = deserializeFrom(_in, 4, _xcdrVersion);\n", .{jn});
        }
        try self.ind();
        try self.write("        for (int _cap = 64; ; _cap *= 2) {\n");
        try self.ind();
        try self.write("            java.nio.ByteBuffer _out = java.nio.ByteBuffer.allocate(_cap).order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
        try self.ind();
        try self.write("            try {\n");
        try self.ind();
        // XCDR1 serializes a mutable top-level type as PL_CDR (XTypes 1.3 Table 35).
        const x1: []const u8 = if (s.annotations.extensibility == .mutable) "0x03" else "0x01";
        try self.print("                _out.put((byte)0x00); _out.put((byte)(_xcdrVersion == 1 ? {s} : {s})); _out.put((byte)0x00); _out.put((byte)0x00);\n", .{ x1, x2 });
        try self.ind();
        try self.write("                _key.serializeKey(_out, 4, _xcdrVersion);\n");
        try self.ind();
        try self.write("                byte[] _bytes = new byte[_out.position()];\n");
        try self.ind();
        try self.write("                _out.rewind(); _out.get(_bytes);\n");
        try self.ind();
        try self.write("                return _bytes;\n");
        try self.ind();
        try self.write("            } catch (java.nio.BufferOverflowException _e) {\n");
        try self.ind();
        try self.write("                // Larger: try again.\n");
        try self.ind();
        try self.write("            }\n");
        try self.ind();
        try self.write("        }\n");
        try self.ind();
        try self.write("    } catch (RuntimeException _e) {\n");
        try self.ind();
        try self.write("        return null;\n");
        try self.ind();
        try self.write("    }\n");
        try self.ind();
        try self.write("}\n");
    }

    /// Like Zig and C, decode only selected fields. Java needs no
    /// `deinitSelected` (GC). `deserializeSelected` decodes the members whose
    /// bit is set in `_want` and *skips* the rest. Fallback to
    /// `deserializeFrom` for a struct with a base type or > 64 members
    /// (`@mutable` and `@nested` never reach here).
    fn emitSelectiveFnsJava(self: *Generator, s: *const ir.Struct, appendable: bool) !void {
        const jn = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.opts.type_prefix, s.name });
        defer self.alloc.free(jn);
        const fallback = !interface.usesFieldMask(s);

        // fieldIndex
        try self.ind();
        try self.write("public static int fieldIndex(java.lang.String _name) {\n");
        if (!fallback) {
            try self.ind();
            try self.write("    switch (_name) {\n");
            for (s.members, 0..) |m, idx| {
                try self.ind();
                try self.print("        case \"{s}\": return {d};\n", .{ m.name, idx });
            }
            try self.ind();
            try self.write("        default: return -1;\n");
            try self.ind();
            try self.write("    }\n");
        } else {
            try self.ind();
            try self.write("    return -1;\n");
        }
        try self.ind();
        try self.write("}\n");

        // deserializeSelected
        try self.write("\n");
        try self.ind();
        try self.print("public static {s} deserializeSelected(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion, long _want) {{\n", .{jn});
        try self.ind();
        try self.write("    _buf.order(java.nio.ByteOrder.LITTLE_ENDIAN);\n");
        if (fallback) {
            try self.ind();
            try self.write("    return deserializeFrom(_buf, _cdrBase, _xcdrVersion);\n");
        } else {
            try self.ind();
            try self.print("    {s} _out = new {s}();\n", .{ jn, jn });
            if (appendable) try self.emitAppendableReadBegin();
            const absent_from = canonical.absentFromMembers(s.members);
            for (s.members, 0..) |m, idx| {
                if (appendable and idx >= absent_from) try self.emitFrameEndCheck();
                try self.ind();
                try self.print("    if ((_want & (1L << {d})) != 0) {{\n", .{idx});
                try self.emitMemberDeserializeKey(m, "_out", "        ");
                try self.ind();
                try self.write("    } else {\n");
                try self.emitMemberSkip(m, "        ");
                try self.ind();
                try self.write("    }\n");
            }
            if (appendable) try self.emitAppendableReadEnd();
            try self.ind();
            try self.write("    return _out;\n");
        }
        try self.ind();
        try self.write("}\n");
    }

    /// The setter calls of `copyKeyFieldsFrom` for `s`'s key members and its
    /// base types', through the public accessors every struct has.
    fn emitCopyKeyFields(self: *Generator, s: *const ir.Struct) !void {
        if (s.base) |base| switch (base) {
            .struct_ => |b| try self.emitCopyKeyFields(b),
            else => {},
        };
        for (s.members) |m| {
            if (!m.annotations.is_key) continue;
            try self.ind();
            try self.print("    set_{s}(_src.get_{s}());\n", .{ m.name, m.name });
        }
    }

    /// Emit CDR write statement(s) for one struct member.
    fn emitMemberSerialize(
        self: *Generator,
        m: ir.StructMember,
        extra: []const u8,
    ) anyerror!void {
        const access = try std.fmt.allocPrint(self.alloc, "this.{s}", .{m.name});
        defer self.alloc.free(access);
        if (m.dimensions.len > 0) {
            try self.emitSerializeArray(m.type_ref, access, m.dimensions, extra, 0);
        } else {
            try self.emitSerializeForTypeRef(m.type_ref, access, extra);
        }
    }

    /// Emit CDR read statement(s) for one struct member into `out_var`.
    fn emitMemberDeserialize(
        self: *Generator,
        m: ir.StructMember,
        out_var: []const u8,
        extra: []const u8,
    ) anyerror!void {
        try self.emitMemberContainedRead(m, out_var, m.name, extra);
    }

    /// Reads member `m` into `{prefix}.{name}` (or `name` alone when
    /// `prefix` is empty) as its `@try_construct` has it.
    fn emitMemberContainedRead(self: *Generator, m: ir.StructMember, prefix: []const u8, name: []const u8, extra: []const u8) anyerror!void {
        const dot_prefix = if (prefix.len == 0) try self.alloc.dupe(u8, "") else try std.fmt.allocPrint(self.alloc, "{s}.", .{prefix});
        defer self.alloc.free(dot_prefix);
        const fallback = try self.memberDefault(m);
        defer self.alloc.free(fallback);
        try self.emitContainedRead(m.type_ref, m.dimensions, dot_prefix, name, extra, m.annotations.try_construct, fallback);
    }

    /// Reads a value into `{prefix}{name}` as its `@try_construct` `kind` has
    /// it. TRIM cuts a string, sequence or map to its bound. USE_DEFAULT
    /// catches `io.zidl.cdr.CdrCannotConstructException`, rewinds, sets the
    /// value to `fallback` and skips its data. Other failures, and
    /// DISCARD's, fail the read.
    fn emitContainedRead(self: *Generator, tr: ir.TypeRef, dims: []const u64, prefix: []const u8, name: []const u8, extra: []const u8, kind: ir.TryConstruct, fallback: []const u8) anyerror!void {
        const out_expr = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ prefix, name });
        defer self.alloc.free(out_expr);
        if (kind != .use_default) {
            self.tc_trim = kind == .trim;
            defer self.tc_trim = false;
            if (dims.len > 0) return self.emitDeserializeArray(tr, out_expr, dims, extra, 0);
            return self.emitDeserializeForTypeRef(tr, out_expr, extra);
        }
        const id = self.tc_count;
        self.tc_count += 1;
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(inner);
        try self.ind();
        try self.print("{s}{{ int _tcPos{d} = _buf.position(), _tcLimit{d} = _buf.limit(), _tcBase{d} = _cdrBase;\n", .{ extra, id, id, id });
        try self.ind();
        try self.print("{s}try {{\n", .{extra});
        if (dims.len > 0) try self.emitDeserializeArray(tr, out_expr, dims, inner, 0) else try self.emitDeserializeForTypeRef(tr, out_expr, inner);
        try self.ind();
        try self.print("{s}}} catch (io.zidl.cdr.CdrCannotConstructException _tcE{d}) {{\n", .{ extra, id });
        try self.ind();
        try self.print("{s}_buf.limit(_tcLimit{d}); _buf.position(_tcPos{d}); _cdrBase = _tcBase{d};\n", .{ inner, id, id, id });
        try self.ind();
        try self.print("{s}{s} = {s};\n", .{ inner, out_expr, fallback });
        if (!std.mem.eql(u8, fallback, "null")) {
            const saved = self.depth;
            self.depth += 1;
            try self.emitArrayElementDefaults(tr, dims, prefix, name);
            self.depth = saved;
        }
        if (dims.len > 0) try self.emitSkipArray(tr, dims, inner, 0) else try self.emitSkipForTypeRef(tr, inner);
        try self.ind();
        try self.print("{s}}} }}\n", .{extra});
    }

    fn emitMemberDeserializeKey(
        self: *Generator,
        m: ir.StructMember,
        out_var: []const u8,
        extra: []const u8,
    ) anyerror!void {
        if (m.annotations.is_optional) {
            try self.openOptionalRead(m, extra);
            try self.ind();
            try self.print("{s}  if (_optScope.present) {{\n", .{extra});
            const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
            defer self.alloc.free(inner);
            try self.emitMemberContainedRead(m, out_var, m.name, inner);
            try self.ind();
            try self.print("{s}  }} else {{ {s}.{s} = null; }}\n", .{ extra, out_var, m.name });
            try self.closeOptionalRead(extra);
            return;
        }
        try self.emitMemberContainedRead(m, out_var, m.name, extra);
    }

    fn emitMemberDeserializePresent(
        self: *Generator,
        m: ir.StructMember,
        out_var: []const u8,
        extra: []const u8,
    ) anyerror!void {
        try self.emitMemberContainedRead(m, out_var, m.name, extra);
    }

    fn emitMemberSkip(self: *Generator, m: ir.StructMember, extra: []const u8) anyerror!void {
        if (m.annotations.is_optional) {
            try self.openOptionalRead(m, extra);
            try self.ind();
            try self.print("{s}  if (_xcdrVersion == 2 && _optScope.present) {{\n", .{extra});
            const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
            defer self.alloc.free(inner);
            if (m.dimensions.len > 0) {
                try self.emitSkipArray(m.type_ref, m.dimensions, inner, 0);
            } else {
                try self.emitSkipForTypeRef(m.type_ref, inner);
            }
            try self.ind();
            try self.print("{s}  }}\n", .{extra});
            try self.closeOptionalRead(extra);
            return;
        }
        if (m.dimensions.len > 0) {
            try self.emitSkipArray(m.type_ref, m.dimensions, extra, 0);
        } else {
            try self.emitSkipForTypeRef(m.type_ref, extra);
        }
    }

    /// Collection-local name for the current nesting depth (see cdr_skip.collName).
    fn collName(self: *Generator, base: []const u8) ![]u8 {
        return cdr_skip.collName(self.alloc, base, self.coll_depth);
    }

    /// Reserve a collection DHEADER when XCDR2 needs one: emits
    /// `int _cdh = -1; if (_xcdrVersion == 2) { ...; _cdh = pos; putInt(0); }`
    /// and returns the local's name (caller frees via closeCollectionDheader).
    fn openCollectionDheader(self: *Generator, needed: bool, extra: []const u8) !?[]u8 {
        if (!needed) return null;
        const name = try self.collName("_cdh");
        try self.ind();
        if (self.canonical_key) {
            try self.print("{s}{{ _cdrAlignKey(_buf, _cdrBase, 4); int {s} = _buf.position(); _buf.putInt(0);\n", .{ extra, name });
        } else {
            try self.print("{s}{{ int {s} = -1; if (_xcdrVersion == 2) {{ _cdrAlign(_buf, _cdrBase, 4); {s} = _buf.position(); _buf.putInt(0); }}\n", .{ extra, name, name });
        }
        return name;
    }

    fn closeCollectionDheader(self: *Generator, name: ?[]u8, extra: []const u8) !void {
        const n = name orelse return;
        defer self.alloc.free(n);
        try self.ind();
        try self.print("{s}if ({s} >= 0) _buf.putInt({s}, _buf.position() - {s} - 4); }}\n", .{ extra, n, n, n });
    }

    fn openCollectionReadWindow(self: *Generator, needed: bool, extra: []const u8) !?usize {
        if (!needed) return null;
        const id = self.reader_window_id;
        self.reader_window_id += 1;
        try self.ind();
        try self.print("{s}{{ int _collectionLimit_{d} = _buf.limit(), _collectionEnd_{d} = -1;\n", .{ extra, id, id });
        try self.ind();
        try self.print("{s}if (_xcdrVersion == 2) {{ _collectionEnd_{d} = _cdrReadFrameEnd(_buf, _cdrBase); _buf.limit(_collectionEnd_{d}); }}\n", .{ extra, id, id });
        try self.ind();
        try self.print("{s}try {{\n", .{extra});
        return id;
    }

    fn closeCollectionReadWindow(self: *Generator, window: ?usize, extra: []const u8) !void {
        const id = window orelse return;
        try self.ind();
        try self.print("{s}}} finally {{ _buf.limit(_collectionLimit_{d}); }}\n", .{ extra, id });
        try self.ind();
        try self.print("{s}if (_collectionEnd_{d} >= 0) _buf.position(_collectionEnd_{d}); }}\n", .{ extra, id, id });
    }

    fn emitSkipArray(
        self: *Generator,
        elem_tr: ir.TypeRef,
        dims: []const u64,
        extra: []const u8,
        depth: usize,
    ) anyerror!void {
        const window = if (depth == 0) try self.openCollectionReadWindow(!cdr_skip.isPrimitiveElement(cdr_skip.arrayInnermost(elem_tr)), extra) else null;
        try self.emitSkipArrayDims(elem_tr, dims, extra, depth);
        try self.closeCollectionReadWindow(window, extra);
    }

    fn emitSkipArrayDims(
        self: *Generator,
        elem_tr: ir.TypeRef,
        dims: []const u64,
        extra: []const u8,
        depth: usize,
    ) anyerror!void {
        if (dims.len == 0) {
            if (cdr_skip.arrayTypedefOf(elem_tr)) |t| return self.emitSkipArrayDims(t.type_ref, t.dimensions, extra, depth);
            self.coll_depth += 1;
            defer self.coll_depth -= 1;
            return self.emitSkipForTypeRef(elem_tr, extra);
        }
        if (dims.len == 1 and dims[0] > 0 and cdr_skip.copyBulkBase(elem_tr) == .long_double) {
            try self.ind();
            try self.writeAlignCall(.long_double, extra);
            try self.print("io.zidl.cdr.Cdr.skipF128Array(_buf, {d});\n", .{dims[0]});
            return;
        }
        const idx = try cdr_skip.arrayVar(self.alloc, "_sk", self.coll_depth, depth);
        defer self.alloc.free(idx);
        try self.ind();
        try self.print(
            "{s}for (int {s} = 0; {s} < {d}; {s}++) {{\n",
            .{ extra, idx, idx, dims[0], idx },
        );
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(inner);
        try self.emitSkipArrayDims(elem_tr, dims[1..], inner, depth + 1);
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    fn emitSkipForTypeRef(self: *Generator, tr: ir.TypeRef, extra: []const u8) anyerror!void {
        switch (tr) {
            .base => |b| {
                try self.ind();
                try self.writeAlignCall(b, extra);
                switch (b) {
                    .boolean => try self.write("_cdrReadBoolean(_buf);\n"),
                    .char, .octet, .int8, .uint8 => try self.write("_buf.get();\n"),
                    .short, .int16, .unsigned_short, .uint16, .wchar => try self.write("_buf.getShort();\n"),
                    .long, .int32, .unsigned_long, .uint32, .float => try self.write("_buf.getInt();\n"),
                    .long_long, .int64, .unsigned_long_long, .uint64, .double => try self.write("_buf.getLong();\n"),
                    .long_double => try self.write("io.zidl.cdr.Cdr.skipF128(_buf);\n"),
                    .any, .object, .value_base => try self.write("throw new IllegalArgumentException(\"unsupported CDR skip type\");\n"),
                }
            },
            .wstring => {
                try self.ind();
                try self.print("{s}_cdrSkipWstring(_buf, _cdrBase);\n", .{extra});
            },
            .string => {
                try self.ind();
                try self.print("{s}_cdrSkipString(_buf, _cdrBase);\n", .{extra});
            },
            .sequence => |seq| {
                const n = try self.collName("_n");
                defer self.alloc.free(n);
                const i = try self.collName("_i");
                defer self.alloc.free(i);
                const window = try self.openCollectionReadWindow(!cdr_skip.isPrimitiveElement(seq.element.*), extra);
                try self.ind();
                try self.print("{s}{{\n", .{extra});
                // Skipping is structural: it doesn't check bounds, which decoding
                // does (and `@try_construct` contains).
                try self.emitCollectionCount(n, null, extra);
                if (cdr_skip.copyBulkBase(seq.element.*) == .long_double) {
                    try self.ind();
                    try self.print("{s}  if ({s} > 0) {{ ", .{ extra, n });
                    try self.writeAlignCall(.long_double, "");
                    try self.print("io.zidl.cdr.Cdr.skipF128Array(_buf, {s}); }}\n", .{n});
                } else {
                    try self.ind();
                    try self.print("{s}  for (int {s} = 0; {s} < {s}; {s}++) {{\n", .{ extra, i, i, n, i });
                    const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                    defer self.alloc.free(inner);
                    self.coll_depth += 1;
                    try self.emitSkipForTypeRef(seq.element.*, inner);
                    self.coll_depth -= 1;
                    try self.ind();
                    try self.print("{s}  }}\n", .{extra});
                }
                try self.ind();
                try self.print("{s}}}\n", .{extra});
                try self.closeCollectionReadWindow(window, extra);
            },
            .map => |m| {
                const n = try self.collName("_n");
                defer self.alloc.free(n);
                const i = try self.collName("_i");
                defer self.alloc.free(i);
                const window = try self.openCollectionReadWindow(!(cdr_skip.isPrimitiveElement(m.key.*) and cdr_skip.isPrimitiveElement(m.value.*)), extra);
                try self.ind();
                try self.print("{s}{{\n", .{extra});
                try self.emitCollectionCount(n, null, extra);
                try self.ind();
                try self.print("{s}  for (int {s} = 0; {s} < {s}; {s}++) {{\n", .{ extra, i, i, n, i });
                const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                defer self.alloc.free(inner);
                self.coll_depth += 1;
                try self.emitSkipForTypeRef(m.key.*, inner);
                try self.emitSkipForTypeRef(m.value.*, inner);
                self.coll_depth -= 1;
                try self.ind();
                try self.print("{s}  }}\n", .{extra});
                try self.ind();
                try self.print("{s}}}\n", .{extra});
                try self.closeCollectionReadWindow(window, extra);
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    try self.ind();
                    try self.writeAlignCall(enumWireBase(e.annotations), extra);
                    try self.print("{s}\n", .{enumSkipStmt(e.annotations)});
                },
                .bitmask => |bm| {
                    try self.ind();
                    try self.writeAlignCall(enumWireBase(bm.annotations), extra);
                    try self.print("{s}\n", .{enumSkipStmt(bm.annotations)});
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitSkipArray(t.type_ref, t.dimensions, extra, 0);
                    } else {
                        try self.emitSkipForTypeRef(t.type_ref, extra);
                    }
                },
                .struct_, .union_ => {
                    const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(qname);
                    try self.ind();
                    try self.print("{s}{s}.skip(_buf, _cdrBase, _xcdrVersion);\n", .{ extra, qname });
                },
                .bitset => {
                    const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(qname);
                    try self.ind();
                    try self.print("{s}{s}.deserializeFrom(_buf, _cdrBase, _xcdrVersion);\n", .{ extra, qname });
                },
                else => {
                    try self.ind();
                    try self.print("{s}throw new IllegalArgumentException(\"unsupported CDR skip type\");\n", .{extra});
                },
            },
            .fixed_pt => |fp| {
                try self.ind();
                try self.print("{s}_cdrReadFixed(_buf, {d}, {d});\n", .{ extra, fp.digits, fp.scale });
            },
        }
    }

    fn emitSerializeForTypeRef(
        self: *Generator,
        tr: ir.TypeRef,
        access: []const u8,
        extra: []const u8,
    ) anyerror!void {
        if (!self.canonical_key and self.wire_key and tr == .named and tr.named == .struct_) {
            try self.ind();
            try self.print("{s}{s}.serializeKeyValue(_buf, _cdrBase, _xcdrVersion);\n", .{ extra, access });
            return;
        }
        if (self.canonical_key) switch (tr) {
            .named => |td| switch (td) {
                .struct_, .union_ => {
                    try self.ind();
                    try self.print("{s}{s}.serializeKeyHolder(_buf, _cdrBase);\n", .{ extra, access });
                    return;
                },
                else => {},
            },
            else => {},
        };
        switch (tr) {
            .base => |b| {
                try self.ind();
                try self.writeAlignCall(b, extra);
                switch (b) {
                    .boolean => try self.print("_buf.put((byte)({s} ? 1 : 0));\n", .{access}),
                    .char => try self.print("_buf.put((byte)(char){s});\n", .{access}),
                    .wchar => try self.print("_buf.putShort((short)(char){s});\n", .{access}),
                    .octet, .int8, .uint8 => try self.print("_buf.put({s});\n", .{access}),
                    .short, .int16, .unsigned_short, .uint16 => try self.print("_buf.putShort({s});\n", .{access}),
                    .long, .int32, .unsigned_long, .uint32 => try self.print("_buf.putInt({s});\n", .{access}),
                    .long_long, .int64, .unsigned_long_long, .uint64 => try self.print("_buf.putLong({s});\n", .{access}),
                    .float => try self.print("_buf.putFloat({s});\n", .{access}),
                    .double => try self.print("_buf.putDouble({s});\n", .{access}),
                    .long_double => try self.print("io.zidl.cdr.Cdr.writeF128(_buf, {s});\n", .{access}),
                    .any, .object, .value_base => try self.print("// TODO: any/object {s}\n", .{access}),
                }
            },
            .string, .wstring => |bound| {
                if (self.canonical_key) {
                    try self.ind();
                    try self.print("{s}{{ java.lang.String _keyString = {s};\n", .{ extra, access });
                    try self.ind();
                    if (tr == .wstring) {
                        if (javaStringBound(bound)) |n| try self.print("{s}  if (_keyString.length() > {d}) throw new IllegalArgumentException(\"wide key exceeds bound\");\n", .{ extra, n });
                        try self.print("{s}  if (_keyString.length() > Integer.MAX_VALUE / 2) throw new IllegalArgumentException(\"wide key length overflow\");\n", .{extra});
                        try self.ind();
                        try self.print("{s}  _cdrAlignKey(_buf, _cdrBase, 4); _buf.putInt(_keyString.length() * 2);\n", .{extra});
                        try self.ind();
                        try self.print("{s}  for (int _ki = 0; _ki < _keyString.length(); _ki++) _buf.putChar(_keyString.charAt(_ki));\n", .{extra});
                    } else {
                        try self.print("{s}  byte[] _keyBytes = _keyString.getBytes(java.nio.charset.StandardCharsets.UTF_8);\n", .{extra});
                        try self.ind();
                        if (javaStringBound(bound)) |n| try self.print("{s}  if (_keyBytes.length > {d}) throw new IllegalArgumentException(\"string key exceeds bound\");\n", .{ extra, n });
                        try self.print("{s}  if (_keyBytes.length == Integer.MAX_VALUE) throw new IllegalArgumentException(\"string key length overflow\");\n", .{extra});
                        try self.ind();
                        try self.print("{s}  _cdrAlignKey(_buf, _cdrBase, 4); _buf.putInt(_keyBytes.length + 1); _buf.put(_keyBytes); _buf.put((byte)0);\n", .{extra});
                    }
                    try self.ind();
                    try self.print("{s}}}\n", .{extra});
                    return;
                }
                if (tr == .wstring) {
                    if (javaStringBound(bound)) |n| {
                        try self.ind();
                        try self.print("{s}if ({s}.length() > {d}) throw new IllegalArgumentException(\"wide string exceeds bound\");\n", .{ extra, access, n });
                    }
                    try self.ind();
                    try self.print("{s}_cdrWriteWstring(_buf, _cdrBase, {s});\n", .{ extra, access });
                    return;
                }
                try self.ind();
                if (javaStringBound(bound)) |n| {
                    try self.print("{s}_cdrWriteString(_buf, _cdrBase, {s}, {d});\n", .{ extra, access, n });
                } else try self.print(
                    "{s}_cdrWriteString(_buf, _cdrBase, {s});\n",
                    .{ extra, access },
                );
            },
            .sequence => |seq| {
                if (self.canonical_key) if (seq.bound) |n| {
                    try self.ind();
                    try self.print("{s}if ({s}.size() > {d}) throw new IllegalArgumentException(\"sequence key exceeds bound\");\n", .{ extra, access, n });
                };
                if (self.canonical_key) {
                    if (canonical.fixedCollectionElementWidth(seq.element.*)) |width| {
                        try self.ind();
                        try self.print("{s}if ({s}.size() > (0xffffffffL - 4) / {d}) throw new IllegalArgumentException(\"collection key size overflow\");\n", .{ extra, access, width });
                        try self.ind();
                        try self.writeAlignCall(.unsigned_long, extra);
                        try self.print("_buf.putInt((int)(4L + {s}.size() * {d}L));\n", .{ access, width });
                    }
                }
                // XCDR2 prefixes a collection of non-primitive elements with a DHEADER.
                const cdh = try self.openCollectionDheader(!cdr_skip.isPrimitiveElement(seq.element.*) and (!self.canonical_key or canonical.fixedCollectionElementWidth(seq.element.*) == null), extra);
                const e = try self.collName("_e");
                defer self.alloc.free(e);
                try self.ind();
                try self.print(
                    "{s}{s}(_buf, _cdrBase, 4); _buf.putInt({s}.size());\n",
                    .{ extra, if (self.canonical_key) "_cdrAlignKey" else "_cdrAlign", access },
                );
                if (cdr_skip.copyBulkBase(seq.element.*) == .long_double) {
                    try self.ind();
                    try self.print("{s}if (!{s}.isEmpty()) {{ ", .{ extra, access });
                    try self.writeAlignCall(.long_double, "");
                    try self.print("io.zidl.cdr.Cdr.writeF128List(_buf, {s}); }}\n", .{access});
                } else {
                    const elem_java = try self.typeRefToJavaElem(seq.element.*);
                    defer self.alloc.free(elem_java);
                    try self.ind();
                    try self.print(
                        "{s}for ({s} {s} : {s}) {{\n",
                        .{ extra, elem_java, e, access },
                    );
                    const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                    defer self.alloc.free(inner);
                    self.coll_depth += 1;
                    try self.emitSerializeForTypeRef(seq.element.*, e, inner);
                    self.coll_depth -= 1;
                    try self.ind();
                    try self.print("{s}}}\n", .{extra});
                }
                try self.closeCollectionDheader(cdh, extra);
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    try self.ind();
                    try self.writeAlignCall(enumWireBase(e.annotations), extra);
                    try self.print("{s}{s}.getValue()));\n", .{ enumPutPrefix(e.annotations), access });
                },
                .bitmask => |bm| {
                    try self.ind();
                    try self.writeAlignCall(enumWireBase(bm.annotations), extra);
                    try self.print("{s}{s}));\n", .{ enumPutPrefix(bm.annotations), access });
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitSerializeArray(t.type_ref, access, t.dimensions, extra, 0);
                    } else {
                        try self.emitSerializeForTypeRef(t.type_ref, access, extra);
                    }
                },
                .union_ => {
                    try self.ind();
                    try self.print("{s}{s}.serialize(_buf, _cdrBase, _xcdrVersion);\n", .{ extra, access });
                },
                .bitset => {
                    try self.ind();
                    try self.print("{s}{s}.serialize(_buf, _cdrBase, _xcdrVersion);\n", .{ extra, access });
                },
                else => {
                    // struct, exception, native, interface — call .serialize()
                    try self.ind();
                    try self.print("{s}{s}.serialize(_buf, _cdrBase, _xcdrVersion);\n", .{ extra, access });
                },
            },
            .fixed_pt => |fp| {
                try self.ind();
                try self.print("{s}_cdrWriteFixed(_buf, {d}, {d}, {s});\n", .{ extra, fp.digits, fp.scale, access });
            },
            .map => |m| {
                if (m.bound) |n| {
                    try self.ind();
                    try self.print("{s}if ({s}.size() > {d}) throw new IllegalArgumentException(\"map bound exceeded\");\n", .{ extra, access, n });
                }
                const key_elem = try self.typeRefToJavaElem(m.key.*);
                defer self.alloc.free(key_elem);
                const val_elem = try self.typeRefToJavaElem(m.value.*);
                defer self.alloc.free(val_elem);
                const cdh = try self.openCollectionDheader(!(cdr_skip.isPrimitiveElement(m.key.*) and cdr_skip.isPrimitiveElement(m.value.*)), extra);
                const me = try self.collName("_me");
                defer self.alloc.free(me);
                const mk = try std.fmt.allocPrint(self.alloc, "{s}.getKey()", .{me});
                defer self.alloc.free(mk);
                const mv = try std.fmt.allocPrint(self.alloc, "{s}.getValue()", .{me});
                defer self.alloc.free(mv);
                try self.ind();
                try self.print("{s}_cdrAlign(_buf, _cdrBase, 4); _buf.putInt({s}.size());\n", .{ extra, access });
                try self.ind();
                try self.print("{s}for (java.util.Map.Entry<{s},{s}> {s} : {s}.entrySet()) {{\n", .{ extra, key_elem, val_elem, me, access });
                const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                defer self.alloc.free(inner);
                self.coll_depth += 1;
                try self.emitSerializeForTypeRef(m.key.*, mk, inner);
                try self.emitSerializeForTypeRef(m.value.*, mv, inner);
                self.coll_depth -= 1;
                try self.ind();
                try self.print("{s}}}\n", .{extra});
                try self.closeCollectionDheader(cdh, extra);
            },
        }
    }

    fn emitDeserializeForTypeRef(
        self: *Generator,
        tr: ir.TypeRef,
        out_expr: []const u8,
        extra: []const u8,
    ) anyerror!void {
        // `@try_construct(TRIM)` applies to this value, not to its elements.
        const trim = self.tc_trim;
        self.tc_trim = false;
        const enum_default = self.tc_enum_default;
        self.tc_enum_default = false;
        if (self.wire_key and tr == .named and tr.named == .struct_) {
            const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(tr.named));
            defer self.alloc.free(qname);
            try self.ind();
            try self.print("{s}{s} = {s}.deserializeKeyValue(_buf, _cdrBase, _xcdrVersion);\n", .{ extra, out_expr, qname });
            return;
        }
        switch (tr) {
            .base => |b| {
                const read_expr = baseCdrReadExpr(b);
                try self.ind();
                try self.writeAlignCall(b, extra);
                try self.print("{s} = {s};\n", .{ out_expr, read_expr });
            },
            .wstring => |bound| {
                try self.ind();
                try self.print("{s}{{ java.lang.String _wide = _cdrReadWstring(_buf, _cdrBase);\n", .{extra});
                if (javaStringBound(bound)) |n| {
                    try self.ind();
                    if (trim) {
                        try self.print("{s}  _wide = io.zidl.cdr.Cdr.trimUtf16(_wide, {d});\n", .{ extra, n });
                    } else try self.print("{s}  if (_wide.length() > {d}) throw new io.zidl.cdr.CdrCannotConstructException(\"wide string exceeds bound\");\n", .{ extra, n });
                }
                try self.ind();
                try self.print("{s}  {s} = _wide; }}\n", .{ extra, out_expr });
            },
            .string => |bound| {
                try self.ind();
                if (javaStringBound(bound)) |n| {
                    if (trim) {
                        try self.print("{s}{s} = io.zidl.cdr.Cdr.readStringTrimmed(_buf, _cdrBase, {d});\n", .{ extra, out_expr, n });
                    } else try self.print("{s}{s} = _cdrReadString(_buf, _cdrBase, {d});\n", .{ extra, out_expr, n });
                } else try self.print(
                    "{s}{s} = _cdrReadString(_buf, _cdrBase);\n",
                    .{ extra, out_expr },
                );
            },
            .sequence => |seq| {
                // Unique counter variable based on out_expr
                const safe_name = try safeName(self.alloc, out_expr);
                defer self.alloc.free(safe_name);
                const n_var = try std.fmt.allocPrint(self.alloc, "_n_{s}", .{safe_name});
                defer self.alloc.free(n_var);
                const i_var = try std.fmt.allocPrint(self.alloc, "_i_{s}", .{safe_name});
                defer self.alloc.free(i_var);

                const collection_window = try self.openCollectionReadWindow(!cdr_skip.isPrimitiveElement(seq.element.*), extra);
                // TRIM keeps the first `bound` elements, then skips the rest.
                const keep_bound: ?u64 = if (trim) seq.bound else null;
                try self.emitCollectionCount(n_var, if (keep_bound != null) null else seq.bound, extra);
                const wire_var = try std.fmt.allocPrint(self.alloc, "_w_{s}", .{safe_name});
                defer self.alloc.free(wire_var);
                if (keep_bound) |kb| {
                    try self.ind();
                    try self.print("{s}int {s} = {s}; {s} = Math.min({s}, {d});\n", .{ extra, wire_var, n_var, n_var, n_var, @min(kb, 0x7FFFFFFF) });
                }

                if (cdr_skip.copyBulkBase(seq.element.*) == .long_double) {
                    try self.ind();
                    try self.print("{s}if ({s} > 0) {{ ", .{ extra, n_var });
                    try self.writeAlignCall(.long_double, "");
                    try self.print("{s} = io.zidl.cdr.Cdr.readF128List(_buf, {s}); }} else {{ {s} = new java.util.ArrayList<>(); }}\n", .{ out_expr, n_var, out_expr });
                    if (keep_bound != null) {
                        try self.ind();
                        try self.print("{s}if ({s} > {s}) io.zidl.cdr.Cdr.skipF128Array(_buf, {s} - {s});\n", .{ extra, wire_var, n_var, wire_var, n_var });
                    }
                } else {
                    // Determine the element type for the new ArrayList
                    const list_elem = try self.typeRefToJavaElem(seq.element.*);
                    defer self.alloc.free(list_elem);
                    try self.ind();
                    try self.print(
                        "{s}{s} = new java.util.ArrayList<>();\n",
                        .{ extra, out_expr },
                    );
                    try self.ind();
                    try self.print(
                        "{s}for (int {s} = 0; {s} < {s}; {s}++) {{\n",
                        .{ extra, i_var, i_var, n_var, i_var },
                    );
                    const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                    defer self.alloc.free(inner);
                    self.coll_depth += 1;
                    if (seq.element_try_construct == .discard) {
                        try self.emitSequenceElemDeserialize(seq.element.*, out_expr, inner);
                    } else try self.emitContainedElement(seq.element.*, out_expr, inner, seq.element_try_construct);
                    self.coll_depth -= 1;
                    try self.ind();
                    try self.print("{s}}}\n", .{extra});
                    if (keep_bound != null) {
                        try self.ind();
                        try self.print("{s}for (int {s} = {s}; {s} < {s}; {s}++) {{\n", .{ extra, i_var, n_var, i_var, wire_var, i_var });
                        self.coll_depth += 1;
                        try self.emitSkipForTypeRef(seq.element.*, inner);
                        self.coll_depth -= 1;
                        try self.ind();
                        try self.print("{s}}}\n", .{extra});
                    }
                }
                try self.closeCollectionReadWindow(collection_window, extra);
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const e_java = try self.qualNameToJava(e.qualified_name);
                    defer self.alloc.free(e_java);
                    try self.ind();
                    try self.writeAlignCall(enumWireBase(e.annotations), extra);
                    if (enum_default) {
                        const dflt = try self.defaultForTypeRef(tr);
                        defer self.alloc.free(dflt);
                        try self.print("{s} = io.zidl.cdr.Cdr.knownEnumeratorOr({s}::valueOf, {s}, {s});\n", .{ out_expr, e_java, enumIntExpr(e.annotations), dflt });
                    } else try self.print("{s} = io.zidl.cdr.Cdr.knownEnumerator({s}::valueOf, {s});\n", .{ out_expr, e_java, enumIntExpr(e.annotations) });
                },
                .bitmask => |bm| {
                    try self.ind();
                    try self.writeAlignCall(enumWireBase(bm.annotations), extra);
                    // Only the bits the reader's bitmask names (XTypes 1.3 Table 18).
                    try self.print("{s} = ({s}) ({s} & 0x{x}L);\n", .{ out_expr, bitmaskJavaType(bm.annotations), enumGetExpr(bm.annotations), cdr_skip.bitmaskMask(bm) });
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitDeserializeArray(t.type_ref, out_expr, t.dimensions, extra, 0);
                    } else {
                        self.tc_trim = trim;
                        self.tc_enum_default = enum_default;
                        try self.emitDeserializeForTypeRef(t.type_ref, out_expr, extra);
                    }
                },
                .union_ => {
                    const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(qname);
                    try self.ind();
                    try self.print(
                        "{s}{s} = {s}.deserializeFrom(_buf, _cdrBase, _xcdrVersion);\n",
                        .{ extra, out_expr, qname },
                    );
                },
                .bitset => |bs| {
                    const qname = try self.qualNameToJava(bs.qualified_name);
                    defer self.alloc.free(qname);
                    try self.ind();
                    try self.print("{s}{s} = {s}.deserializeFrom(_buf, _cdrBase, _xcdrVersion);\n", .{ extra, out_expr, qname });
                },
                else => {
                    // struct, exception, native, interface
                    const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(qname);
                    try self.ind();
                    try self.print(
                        "{s}{s} = {s}.deserializeFrom(_buf, _cdrBase, _xcdrVersion);\n",
                        .{ extra, out_expr, qname },
                    );
                },
            },
            .fixed_pt => |fp| {
                try self.ind();
                try self.print("{s}{s} = _cdrReadFixed(_buf, {d}, {d});\n", .{ extra, out_expr, fp.digits, fp.scale });
            },
            .map => |m| {
                const safe_name = try safeName(self.alloc, out_expr);
                defer self.alloc.free(safe_name);
                const n_var = try std.fmt.allocPrint(self.alloc, "_mn_{s}", .{safe_name});
                defer self.alloc.free(n_var);
                const i_var = try std.fmt.allocPrint(self.alloc, "_mi_{s}", .{safe_name});
                defer self.alloc.free(i_var);
                const k_var = try std.fmt.allocPrint(self.alloc, "_mk_{s}", .{safe_name});
                defer self.alloc.free(k_var);
                const v_var = try std.fmt.allocPrint(self.alloc, "_mv_{s}", .{safe_name});
                defer self.alloc.free(v_var);
                const key_elem = try self.typeRefToJavaElem(m.key.*);
                defer self.alloc.free(key_elem);
                const val_elem = try self.typeRefToJavaElem(m.value.*);
                defer self.alloc.free(val_elem);
                const window = try self.openCollectionReadWindow(!(cdr_skip.isPrimitiveElement(m.key.*) and cdr_skip.isPrimitiveElement(m.value.*)), extra);
                // TRIM keeps the first `bound` entries, then skips the rest.
                const map_trim = trim and m.bound != null;
                try self.emitCollectionCount(n_var, if (map_trim) null else m.bound, extra);
                const wire_var = try std.fmt.allocPrint(self.alloc, "_mw_{s}", .{safe_name});
                defer self.alloc.free(wire_var);
                if (map_trim) {
                    try self.ind();
                    try self.print("{s}int {s} = {s}; {s} = Math.min({s}, {d});\n", .{ extra, wire_var, n_var, n_var, n_var, @min(m.bound.?, 0x7FFFFFFF) });
                }
                try self.ind();
                try self.print("{s}{s} = new java.util.LinkedHashMap<>();\n", .{ extra, out_expr });
                try self.ind();
                try self.print("{s}for (int {s} = 0; {s} < {s}; {s}++) {{\n", .{ extra, i_var, i_var, n_var, i_var });
                const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
                defer self.alloc.free(inner);
                try self.ind();
                try self.print("{s}{s} {s};\n", .{ inner, key_elem, k_var });
                try self.emitDeserializeForTypeRef(m.key.*, k_var, inner);
                // A key it can't construct fails the map whatever its own
                // @try_construct (XTypes 1.3 Table 18); a value's contains.
                try self.ind();
                try self.print("{s}{s} {s};\n", .{ inner, val_elem, v_var });
                if (m.value_try_construct == .discard) {
                    try self.emitDeserializeForTypeRef(m.value.*, v_var, inner);
                } else {
                    const fallback = try self.defaultForTypeRef(m.value.*);
                    defer self.alloc.free(fallback);
                    try self.emitContainedRead(m.value.*, &.{}, "", v_var, inner, m.value_try_construct, fallback);
                }
                try self.ind();
                try self.print("{s}if ({s}.containsKey({s})) throw new IllegalArgumentException(\"duplicate map key\");\n", .{ inner, out_expr, k_var });
                try self.ind();
                try self.print("{s}{s}.put({s}, {s});\n", .{ inner, out_expr, k_var, v_var });
                try self.ind();
                try self.print("{s}}}\n", .{extra});
                if (map_trim) {
                    try self.ind();
                    try self.print("{s}for (int {s} = {s}; {s} < {s}; {s}++) {{\n", .{ extra, i_var, n_var, i_var, wire_var, i_var });
                    self.coll_depth += 1;
                    try self.emitSkipForTypeRef(m.key.*, inner);
                    try self.emitSkipForTypeRef(m.value.*, inner);
                    self.coll_depth -= 1;
                    try self.ind();
                    try self.print("{s}}}\n", .{extra});
                }
                try self.closeCollectionReadWindow(window, extra);
            },
        }
    }

    fn emitSequenceElemDeserialize(
        self: *Generator,
        elem_tr: ir.TypeRef,
        seq_expr: []const u8,
        extra: []const u8,
    ) anyerror!void {
        if (self.wire_key and elem_tr == .named and elem_tr.named == .struct_) {
            const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(elem_tr.named));
            defer self.alloc.free(qname);
            try self.ind();
            try self.print("{s}{s}.add({s}.deserializeKeyValue(_buf, _cdrBase, _xcdrVersion));\n", .{ extra, seq_expr, qname });
            return;
        }
        switch (elem_tr) {
            .base => |b| {
                const read_expr = baseCdrReadExpr(b);
                try self.ind();
                try self.writeAlignCall(b, extra);
                try self.print("{s}.add({s});\n", .{ seq_expr, read_expr });
            },
            .wstring => {
                try self.emitSequenceElemDeserializeViaTemp(elem_tr, seq_expr, extra);
            },
            .string => |bound| {
                try self.ind();
                if (javaStringBound(bound)) |n| {
                    try self.print("{s}{s}.add(_cdrReadString(_buf, _cdrBase, {d}));\n", .{ extra, seq_expr, n });
                } else try self.print(
                    "{s}{s}.add(_cdrReadString(_buf, _cdrBase));\n",
                    .{ extra, seq_expr },
                );
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const e_java = try self.qualNameToJava(e.qualified_name);
                    defer self.alloc.free(e_java);
                    try self.ind();
                    try self.writeAlignCall(enumWireBase(e.annotations), extra);
                    try self.print("{s}.add(io.zidl.cdr.Cdr.knownEnumerator({s}::valueOf, {s}));\n", .{ seq_expr, e_java, enumIntExpr(e.annotations) });
                },
                .bitmask => |bm| {
                    try self.ind();
                    try self.writeAlignCall(enumWireBase(bm.annotations), extra);
                    try self.print("{s}.add(({s}) ({s} & 0x{x}L));\n", .{ seq_expr, bitmaskJavaType(bm.annotations), enumGetExpr(bm.annotations), cdr_skip.bitmaskMask(bm) });
                },
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        try self.emitSequenceElemDeserializeViaTemp(elem_tr, seq_expr, extra);
                    } else {
                        // Follow typedef chain for element
                        try self.emitSequenceElemDeserialize(t.type_ref, seq_expr, extra);
                    }
                },
                else => {
                    const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(qname);
                    try self.ind();
                    try self.print(
                        "{s}{s}.add({s}.deserializeFrom(_buf, _cdrBase, _xcdrVersion));\n",
                        .{ extra, seq_expr, qname },
                    );
                },
            },
            else => try self.emitSequenceElemDeserializeViaTemp(elem_tr, seq_expr, extra),
        }
    }

    /// A sequence element under its `@try_construct`: decoded into a
    /// temporary (its type's default when USE_DEFAULT contains a failure),
    /// then added.
    fn emitContainedElement(self: *Generator, elem_tr: ir.TypeRef, seq_expr: []const u8, extra: []const u8, kind: ir.TryConstruct) anyerror!void {
        const ev = try self.collName("_ev");
        defer self.alloc.free(ev);
        const elem_java = try self.typeRefToJavaElem(elem_tr);
        defer self.alloc.free(elem_java);
        const dflt = try self.defaultForTypeRef(elem_tr);
        defer self.alloc.free(dflt);
        try self.ind();
        try self.print("{s}{s} {s} = {s};\n", .{ extra, elem_java, ev, dflt });
        try self.emitContainedRead(elem_tr, &.{}, "", ev, extra, kind, dflt);
        try self.ind();
        try self.print("{s}{s}.add({s});\n", .{ extra, seq_expr, ev });
    }

    /// Decode a sequence element of any kind (nested sequence, array typedef,
    /// map, fixed) into a temporary, then add it.
    fn emitSequenceElemDeserializeViaTemp(self: *Generator, elem_tr: ir.TypeRef, seq_expr: []const u8, extra: []const u8) anyerror!void {
        const ev = try self.collName("_ev");
        defer self.alloc.free(ev);
        const elem_java = try self.typeRefToJavaElem(elem_tr);
        defer self.alloc.free(elem_java);
        const dflt = try self.defaultForTypeRef(elem_tr);
        defer self.alloc.free(dflt);
        try self.ind();
        try self.print("{s}{s} {s} = {s};\n", .{ extra, elem_java, ev, dflt });
        try self.emitDeserializeForTypeRef(elem_tr, ev, extra);
        try self.ind();
        try self.print("{s}{s}.add({s});\n", .{ extra, seq_expr, ev });
    }

    /// Serialize an IDL array (member dimensions or array typedef). XCDR
    /// flattens array typedefs used as elements into one array, so a single
    /// DHEADER covers it when the innermost element type is non-primitive.
    fn emitSerializeArray(
        self: *Generator,
        elem_tr: ir.TypeRef,
        access: []const u8,
        dims: []const u64,
        extra: []const u8,
        depth: usize,
    ) anyerror!void {
        if (self.canonical_key and depth == 0) {
            if (try canonical.fixedArrayDelimiterSize(elem_tr, dims)) |size| {
                try self.ind();
                try self.writeAlignCall(.unsigned_long, extra);
                try self.print("_buf.putInt((int){d}L);\n", .{size});
            }
        }
        const cdh = try self.openCollectionDheader(depth == 0 and !cdr_skip.isPrimitiveElement(cdr_skip.arrayInnermost(elem_tr)) and (!self.canonical_key or try canonical.fixedArrayDelimiterSize(elem_tr, dims) == null), extra);
        try self.emitSerializeArrayDims(elem_tr, access, dims, extra, depth);
        try self.closeCollectionDheader(cdh, extra);
    }

    fn emitSerializeArrayDims(
        self: *Generator,
        elem_tr: ir.TypeRef,
        access: []const u8,
        dims: []const u64,
        extra: []const u8,
        depth: usize,
    ) anyerror!void {
        if (dims.len == 0) {
            if (cdr_skip.arrayTypedefOf(elem_tr)) |t| return self.emitSerializeArrayDims(t.type_ref, access, t.dimensions, extra, depth);
            self.coll_depth += 1;
            defer self.coll_depth -= 1;
            try self.emitSerializeForTypeRef(elem_tr, access, extra);
            return;
        }
        if (dims.len == 1 and dims[0] > 0 and cdr_skip.copyBulkBase(elem_tr) == .long_double) {
            try self.ind();
            try self.writeAlignCall(.long_double, extra);
            try self.print("io.zidl.cdr.Cdr.writeF128Array(_buf, {s}, {d});\n", .{ access, dims[0] });
            return;
        }
        const idx = try cdr_skip.arrayVar(self.alloc, "_d", self.coll_depth, depth);
        defer self.alloc.free(idx);
        try self.ind();
        try self.print(
            "{s}for (int {s} = 0; {s} < {d}; {s}++) {{\n",
            .{ extra, idx, idx, dims[0], idx },
        );
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(inner);
        const elem_access = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ access, idx });
        defer self.alloc.free(elem_access);
        try self.emitSerializeArrayDims(elem_tr, elem_access, dims[1..], inner, depth + 1);
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    /// Deserialize an IDL array (see `emitSerializeArray`).
    fn emitDeserializeArray(
        self: *Generator,
        elem_tr: ir.TypeRef,
        base_access: []const u8,
        dims: []const u64,
        extra: []const u8,
        depth: usize,
    ) anyerror!void {
        const collection_window = if (depth == 0) try self.openCollectionReadWindow(!cdr_skip.isPrimitiveElement(cdr_skip.arrayInnermost(elem_tr)), extra) else null;
        if (depth == 0 and !(dims.len == 1 and dims[0] > 0 and cdr_skip.copyBulkBase(elem_tr) == .long_double)) {
            const array = try self.makeJavaNewArray(elem_tr, dims);
            defer self.alloc.free(array);
            const full_ty = try self.typeRefToJava(elem_tr, dims);
            defer self.alloc.free(full_ty);
            const check_null = std.mem.startsWith(u8, base_access, "_out.") or std.mem.eql(u8, base_access, "_memberValue");
            try self.ind();
            try self.write(extra);
            if (check_null) try self.print("if ({s} == null) ", .{base_access});
            if (std.mem.indexOfScalar(u8, full_ty, '<') != null) {
                try self.print("{{ @SuppressWarnings(\"unchecked\") {s} _arr = {s}; {s} = _arr; }}\n", .{ full_ty, array, base_access });
            } else {
                try self.print("{s} = {s};\n", .{ base_access, array });
            }
        }
        try self.emitDeserializeArrayDims(elem_tr, base_access, dims, extra, depth);
        try self.closeCollectionReadWindow(collection_window, extra);
    }

    fn emitDeserializeArrayDims(
        self: *Generator,
        elem_tr: ir.TypeRef,
        base_access: []const u8,
        dims: []const u64,
        extra: []const u8,
        depth: usize,
    ) anyerror!void {
        if (dims.len == 0) {
            if (cdr_skip.arrayTypedefOf(elem_tr)) |t| return self.emitDeserializeArrayDims(t.type_ref, base_access, t.dimensions, extra, depth);
            self.coll_depth += 1;
            defer self.coll_depth -= 1;
            try self.emitDeserializeForTypeRef(elem_tr, base_access, extra);
            return;
        }
        if (dims.len == 1 and dims[0] > 0 and cdr_skip.copyBulkBase(elem_tr) == .long_double) {
            try self.ind();
            try self.writeAlignCall(.long_double, extra);
            try self.print("{s} = io.zidl.cdr.Cdr.readF128Array(_buf, {d});\n", .{ base_access, dims[0] });
            return;
        }
        const idx = try cdr_skip.arrayVar(self.alloc, "_d", self.coll_depth, depth);
        defer self.alloc.free(idx);
        try self.ind();
        try self.print(
            "{s}for (int {s} = 0; {s} < {d}; {s}++) {{\n",
            .{ extra, idx, idx, dims[0], idx },
        );
        const inner = try std.fmt.allocPrint(self.alloc, "{s}    ", .{extra});
        defer self.alloc.free(inner);
        const elem_access = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ base_access, idx });
        defer self.alloc.free(elem_access);
        try self.emitDeserializeArrayDims(elem_tr, elem_access, dims[1..], inner, depth + 1);
        try self.ind();
        try self.print("{s}}}\n", .{extra});
    }

    // ── Type-ref → Java type string ───────────────────────────────────────────

    /// Convert a TypeRef + array dimensions to a complete Java type string.
    /// Follows typedef chains, combining dimensions.
    /// Caller owns the returned slice.
    fn typeRefToJava(self: *Generator, tr: ir.TypeRef, dims: []const u64) anyerror![]u8 {
        // Typedef: follow chain, combining dimensions
        if (tr == .named) {
            if (tr.named == .typedef) {
                const t = tr.named.typedef;
                const all = try std.mem.concat(self.alloc, u64, &.{ t.dimensions, dims });
                defer self.alloc.free(all);
                return self.typeRefToJava(t.type_ref, all);
            }
        }

        const base = try self.typeRefToJavaBase(tr);
        defer self.alloc.free(base);
        if (dims.len == 0) return self.alloc.dupe(u8, base);
        return makeJavaArrayType(self.alloc, base, dims);
    }

    /// Convert a TypeRef (without extra dims) to a Java base type string.
    fn typeRefToJavaBase(self: *Generator, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, baseToJavaType(b)),
            .named => |td| switch (td) {
                .typedef => |t| blk: {
                    const all = try std.mem.concat(self.alloc, u64, &.{t.dimensions});
                    defer self.alloc.free(all);
                    break :blk self.typeRefToJava(t.type_ref, all);
                },
                .bitmask => |bm| self.alloc.dupe(u8, bitmaskJavaType(bm.annotations)),
                else => self.qualNameToJava(ir.typeDeclQualifiedName(td)),
            },
            .sequence => |seq| blk: {
                const elem = try self.typeRefToJavaElem(seq.element.*);
                defer self.alloc.free(elem);
                break :blk std.fmt.allocPrint(self.alloc, "java.util.List<{s}>", .{elem});
            },
            .string, .wstring => self.alloc.dupe(u8, "java.lang.String"),
            .fixed_pt => self.alloc.dupe(u8, "double"),
            .map => |m| blk: {
                const key_s = try self.typeRefToJavaElem(m.key.*);
                defer self.alloc.free(key_s);
                const val_s = try self.typeRefToJavaElem(m.value.*);
                defer self.alloc.free(val_s);
                break :blk std.fmt.allocPrint(
                    self.alloc,
                    "java.util.Map<{s},{s}>",
                    .{ key_s, val_s },
                );
            },
        };
    }

    /// Return the Java element type for generic containers (uses boxed types for primitives).
    fn typeRefToJavaElem(self: *Generator, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, baseToJavaBoxedType(b)),
            .string, .wstring => self.alloc.dupe(u8, "java.lang.String"),
            .named => |td| switch (td) {
                .typedef => |t| if (t.dimensions.len > 0) self.typeRefToJava(t.type_ref, t.dimensions) else self.typeRefToJavaElem(t.type_ref),
                .bitmask => |bm| self.alloc.dupe(u8, if (std.mem.eql(u8, bitmaskJavaType(bm.annotations), "long")) "Long" else "Integer"),
                else => self.qualNameToJava(ir.typeDeclQualifiedName(td)),
            },
            else => self.typeRefToJavaBase(tr),
        };
    }

    /// Return the Java default value for a member given type + dimensions.
    fn defaultForMember(self: *Generator, tr: ir.TypeRef, dims: []const u64) anyerror![]u8 {
        if (dims.len > 0) {
            return self.makeJavaNewArray(tr, dims);
        }
        return self.defaultForTypeRef(tr);
    }

    /// Return the Java type for a struct member, using boxed types for @optional scalars.
    fn memberJavaType(self: *Generator, m: ir.StructMember) ![]u8 {
        if (m.annotations.is_optional and m.dimensions.len == 0) {
            return self.typeRefToJavaElem(m.type_ref);
        }
        return self.typeRefToJava(m.type_ref, m.dimensions);
    }

    /// Return the Java default expression for a struct member.
    /// Priority: @optional → null; @default → annotated value; otherwise type zero.
    fn memberDefault(self: *Generator, m: ir.StructMember) ![]u8 {
        if (m.annotations.is_optional) return self.alloc.dupe(u8, "null");
        if (m.annotations.default_value) |dv| {
            // A default naming a constant is its value (resolved when building
            // the IR): a Java constant is a holder class, not the value.
            const resolved = if (dv == .scoped_name) m.annotations.default_constant orelse dv else dv;
            return self.formatDefaultValueJava(resolved, m.type_ref);
        }
        return self.defaultForMember(m.type_ref, m.dimensions);
    }

    /// Format an `AnnotationParamValue` as a Java literal expression.
    fn formatDefaultValueJava(self: *Generator, dv: ir.AnnotationParamValue, type_ref: ir.TypeRef) ![]u8 {
        return switch (dv) {
            .integer => |v| javaIntegerDefault(self.alloc, v, type_ref),
            .long_float => |v| blk: {
                const resolved = cdr_skip.resolveAlias(type_ref);
                if (resolved == .base and resolved.base == .long_double)
                    break :blk std.fmt.allocPrint(self.alloc, "new io.zidl.cdr.Float128(0x{X:0>16}L, 0x{X:0>16}L)", javaBinary128Words(v));
                if (resolved == .base and resolved.base == .float) {
                    const single = try interface.checkedFloatCast(f32, v);
                    break :blk std.fmt.allocPrint(self.alloc, "{f}f", .{interface.floatLiteral(single)});
                }
                break :blk std.fmt.allocPrint(self.alloc, "{f}", .{interface.floatLiteral(try interface.checkedFloatCast(f64, v))});
            },
            .float => |v| blk: {
                const resolved = cdr_skip.resolveAlias(type_ref);
                const suffix = if (resolved == .base and resolved.base == .float) "f" else "";
                break :blk std.fmt.allocPrint(self.alloc, "{f}{s}", .{ interface.floatLiteral(v), suffix });
            },
            .boolean => |v| self.alloc.dupe(u8, if (v) "true" else "false"),
            .character => |v| if (std.ascii.isPrint(v) and v != '\'' and v != '\\')
                std.fmt.allocPrint(self.alloc, "'{c}'", .{v})
            else if (v == '\'')
                self.alloc.dupe(u8, "'\\''")
            else if (v == '\\')
                self.alloc.dupe(u8, "'\\\\'")
            else
                std.fmt.allocPrint(self.alloc, "'\\u{X:0>4}'", .{v}),
            .string => |s| blk: {
                const esc = try escapeStringLiteral(self.alloc, s);
                defer self.alloc.free(esc);
                break :blk std.fmt.allocPrint(self.alloc, "\"{s}\"", .{esc});
            },
            .scoped_name => |n| self.formatScopedNameDefaultJava(n, type_ref),
            .wide_character => |v| std.fmt.allocPrint(self.alloc, "(char)0x{X:0>4}", .{v}),
            .wide_string => |cps| javaWideLiteral(self.alloc, cps),
            else => self.alloc.dupe(u8, "null"),
        };
    }

    fn formatScopedNameDefaultJava(self: *Generator, name: []const u8, type_ref: ir.TypeRef) ![]u8 {
        return switch (type_ref) {
            .named => |td| switch (td) {
                .enum_ => {
                    const java_type = try self.typeRefToJavaBase(type_ref);
                    defer self.alloc.free(java_type);
                    return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ java_type, name });
                },
                .bitmask => |bm| {
                    const java_type = try self.qualNameToJava(bm.qualified_name);
                    defer self.alloc.free(java_type);
                    return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ java_type, name });
                },
                .typedef => |t| if (t.dimensions.len == 0)
                    self.formatScopedNameDefaultJava(name, t.type_ref)
                else
                    self.alloc.dupe(u8, name),
                else => self.alloc.dupe(u8, name),
            },
            else => self.alloc.dupe(u8, name),
        };
    }

    fn defaultForTypeRef(self: *Generator, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, switch (b) {
                .boolean => "false",
                .float => "0.0f",
                .double => "0.0",
                .long_double => "io.zidl.cdr.Float128.ZERO",
                .char, .wchar => "'\\0'",
                .any, .object, .value_base => "null",
                else => "0",
            }),
            .string, .wstring => self.alloc.dupe(u8, "\"\""),
            .sequence => self.alloc.dupe(u8, "new java.util.ArrayList<>()"),
            .named => |td| switch (td) {
                .typedef => |t| blk: {
                    if (t.dimensions.len > 0) break :blk try self.makeJavaNewArray(t.type_ref, t.dimensions);
                    break :blk try self.defaultForTypeRef(t.type_ref);
                },
                .enum_ => |e| blk: {
                    const def = e.defaultEnumerator() orelse break :blk self.alloc.dupe(u8, "null");
                    const name = try self.qualNameToJava(e.qualified_name);
                    defer self.alloc.free(name);
                    // The default enumerator (XTypes 1.3 Table 9), by position.
                    const index = (@intFromPtr(def) - @intFromPtr(e.enumerators.ptr)) / @sizeOf(ir.Enumerator);
                    break :blk std.fmt.allocPrint(self.alloc, "{s}.values()[{d}]", .{ name, index });
                },
                .bitmask => self.alloc.dupe(u8, "0"),
                .native, .interface => self.alloc.dupe(u8, "null"),
                .bitset => blk: {
                    const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(qname);
                    break :blk std.fmt.allocPrint(self.alloc, "new {s}()", .{qname});
                },
                else => blk: {
                    const qname = try self.qualNameToJava(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(qname);
                    break :blk std.fmt.allocPrint(self.alloc, "new {s}()", .{qname});
                },
            },
            .fixed_pt => self.alloc.dupe(u8, "0.0"),
            .map => self.alloc.dupe(u8, "new java.util.LinkedHashMap<>()"),
        };
    }

    /// Build a `new T[N1][N2]...` allocation expression.
    fn makeJavaNewArray(self: *Generator, tr: ir.TypeRef, dims: []const u64) anyerror![]u8 {
        // An array of array typedefs is one multi-dimensional Java array:
        // `Triple a[2]` with `typedef long Triple[3]` is `new int[2][3]`.
        var all = std.ArrayList(u64).empty;
        defer all.deinit(self.alloc);
        try all.appendSlice(self.alloc, dims);
        var elem = tr;
        while (cdr_skip.arrayTypedefOf(elem)) |t| {
            try all.appendSlice(self.alloc, t.dimensions);
            elem = t.type_ref;
        }
        const base = try self.typeRefToJavaBase(elem);
        defer self.alloc.free(base);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.alloc);
        const resolved = cdr_skip.resolveAlias(elem);
        const wide = resolved == .base and resolved.base == .long_double;
        if (wide) try buf.appendSlice(self.alloc, "io.zidl.cdr.Cdr.zeroF128Array(");
        try buf.appendSlice(self.alloc, "new ");
        // Java can't create generic arrays: use the raw type (an unchecked
        // conversion when assigned to e.g. `List<Integer>[]`).
        const raw = if (std.mem.indexOfScalar(u8, base, '<')) |lt| base[0..lt] else base;
        try buf.appendSlice(self.alloc, raw);
        for (all.items) |d| {
            const s = try std.fmt.allocPrint(self.alloc, "[{d}]", .{d});
            defer self.alloc.free(s);
            try buf.appendSlice(self.alloc, s);
        }
        if (wide) try buf.append(self.alloc, ')');
        return buf.toOwnedSlice(self.alloc);
    }

    /// Convert `Foo::Bar::Baz` → `Foo.Bar.Baz`.
    /// Convert `Foo::Bar::Baz` → `Foo.Bar.Baz` (or `<Prefix>Baz` if
    /// `opts.type_prefix` is set). If `qname`'s top-level module is a
    /// cross-file import (see `CrossFileResolver`), qualifies the result
    /// under the *declaring* file's stem class and Java package instead of
    /// this file's own — reuses the same conversion by prepending the
    /// resolved stem class as an extra leading module segment before
    /// delegating to `qualNameToJavaLocal`.
    fn qualNameToJava(self: *Generator, qname: []const u8) ![]u8 {
        if (self.cross_file.lookup(qname)) |entry| {
            const prefixed_qname = try std.fmt.allocPrint(self.alloc, "{s}::{s}", .{ entry.stem_class, qname });
            defer self.alloc.free(prefixed_qname);
            const local = try self.qualNameToJavaLocal(prefixed_qname);
            // Same package as this file's own output (the common case, and
            // always true when neither file uses --java-package at all) —
            // no qualification needed, same as any other same-package Java
            // reference. Only a genuinely different package needs the
            // explicit prefix.
            if (entry.package.len == 0 or std.mem.eql(u8, entry.package, self.opts.java_package)) return local;
            defer self.alloc.free(local);
            return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ entry.package, local });
        }
        if (self.top_level) return splitFileJavaClassName(self.alloc, qname, self.opts.type_prefix);
        return self.qualNameToJavaLocal(qname);
    }

    fn qualNameToJavaLocal(self: *Generator, qname: []const u8) ![]u8 {
        const pfx = self.opts.type_prefix;
        if (pfx.len == 0) {
            // Fast path: no prefix — original behaviour.
            var out = try self.alloc.alloc(u8, qname.len);
            var out_i: usize = 0;
            var i: usize = 0;
            while (i < qname.len) {
                if (i + 1 < qname.len and qname[i] == ':' and qname[i + 1] == ':') {
                    out[out_i] = '.';
                    out_i += 1;
                    i += 2;
                } else {
                    out[out_i] = qname[i];
                    out_i += 1;
                    i += 1;
                }
            }
            return self.alloc.realloc(out, out_i);
        }
        // With prefix: apply it to the last segment (the type name).
        // E.g. "Foo::Bar::Baz" with prefix "DDS_" → "Foo.Bar.DDS_Baz"
        const last_sep = std.mem.lastIndexOf(u8, qname, "::");
        if (last_sep == null) {
            return std.fmt.allocPrint(self.alloc, "{s}{s}", .{ pfx, qname });
        }
        const sep = last_sep.?;
        const module_part = qname[0..sep];
        const type_name = qname[sep + 2 ..];
        var mod_buf = try self.alloc.alloc(u8, module_part.len);
        defer self.alloc.free(mod_buf);
        var wi: usize = 0;
        var ri: usize = 0;
        while (ri < module_part.len) {
            if (ri + 1 < module_part.len and module_part[ri] == ':' and module_part[ri + 1] == ':') {
                mod_buf[wi] = '.';
                wi += 1;
                ri += 2;
            } else {
                mod_buf[wi] = module_part[ri];
                wi += 1;
                ri += 1;
            }
        }
        return std.fmt.allocPrint(self.alloc, "{s}.{s}{s}", .{ mod_buf[0..wi], pfx, type_name });
    }
};

// ── Static helpers ────────────────────────────────────────────────────────────

/// Determine the EMHEADER LC value (0–3) for a fixed-size scalar type in Java.
/// Returns null if the type requires LC=4 (NEXTINT) — variable-length or complex.
fn escapeStringLiteral(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(alloc, "\\\\"),
            '"' => try buf.appendSlice(alloc, "\\\""),
            '\n' => try buf.appendSlice(alloc, "\\n"),
            '\r' => try buf.appendSlice(alloc, "\\r"),
            '\t' => try buf.appendSlice(alloc, "\\t"),
            0 => try buf.appendSlice(alloc, "\\u0000"),
            else => if (c >= 0x20 and c <= 0x7e) {
                try buf.append(alloc, c);
            } else {
                var tmp: [6]u8 = undefined;
                const hex = std.fmt.bufPrint(&tmp, "\\u{X:0>4}", .{c}) catch unreachable;
                try buf.appendSlice(alloc, hex);
            },
        }
    }
    return buf.toOwnedSlice(alloc);
}

fn lcForJavaTypeRef(type_ref: ir.TypeRef, dimensions: []const u64) ?u2 {
    if (dimensions.len > 0) return null;
    return switch (type_ref) {
        .base => |b| switch (b) {
            .boolean, .octet, .char, .int8, .uint8 => 0,
            .short, .int16, .unsigned_short, .uint16, .wchar => 1,
            .long, .int32, .unsigned_long, .uint32, .float => 2,
            .long_long, .int64, .unsigned_long_long, .uint64, .double => 3,
            else => null, // long_double, any, etc.
        },
        .named => |td| switch (td) {
            .enum_ => |e| switch (enumWireBytes(e.annotations)) {
                1 => 0,
                2 => 1,
                4 => 2,
                else => 3,
            },
            else => null,
        },
        else => null, // string, wstring, sequence, etc.
    };
}

/// Resolved XTypes ID; index supports manually constructed IR.
fn memberIdAtJava(m: ir.StructMember, idx: usize) u32 {
    return m.annotations.memberId(@intCast(idx));
}

fn typeDeclHasKeyJava(td: ir.TypeDecl) bool {
    return switch (td) {
        .struct_ => |s| structHasKeyJava(s),
        else => false,
    };
}

fn structHasKeyJava(s: *const ir.Struct) bool {
    return memo.of(structHasKeyJavaUncached, s);
}

fn structHasKeyJavaUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        if (typeDeclHasKeyJava(base)) return true;
    }
    for (s.members) |m| {
        if (m.annotations.is_key) return true;
    }
    return false;
}

fn isDefaultUnionCase(cas: ir.UnionCase) bool {
    if (cas.labels.len == 0) return true;
    for (cas.labels) |lbl| {
        if (lbl == .default) return true;
    }
    return false;
}

fn stemToClassName(alloc: std.mem.Allocator, stem: []const u8) ![]u8 {
    if (stem.len == 0) return alloc.dupe(u8, "Generated");
    var out = try alloc.dupe(u8, stem);
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// Resolves where an *imported* module's own generated Java output lives —
/// which stem-derived outer class (e.g. `"Dcps"` for `import "dcps.idl";`,
/// from `ir.Spec.import_stems`) and which Java package (this file's own
/// `opts.java_package` unless overridden per-module via
/// `--java-import-package`, see `interface.Options.java_import_packages`) —
/// so a cross-file type reference (e.g. `DDS::DataWriter` in a file that
/// imports dcps.idl) resolves to `Dcps.DDS.DataWriter`, not this file's own
/// stem class. Built once per generation pass via `build`; every Java
/// generator struct carries one (default-empty, so any caller that doesn't
/// populate it — most unit tests, anything with no imports — gets today's
/// behavior: every reference treated as local to the current file).
const CrossFileResolver = struct {
    const Entry = struct {
        module: []const u8,
        stem_class: []const u8,
        package: []const u8,
    };
    entries: []const Entry = &.{},

    fn build(alloc: std.mem.Allocator, spec: *const ir.Spec, opts: interface.Options) !CrossFileResolver {
        var entries: std.ArrayListUnmanaged(Entry) = .empty;
        for (spec.imports, 0..) |module, i| {
            const stem = if (i < spec.import_stems.len) spec.import_stems[i] else module;
            const stem_class = try stemToClassName(alloc, stem);
            var package = opts.java_package;
            for (opts.java_import_packages) |mapping| {
                const eq = std.mem.indexOf(u8, mapping, "=") orelse continue;
                if (std.mem.eql(u8, mapping[0..eq], module)) {
                    package = mapping[eq + 1 ..];
                    break;
                }
            }
            try entries.append(alloc, .{ .module = module, .stem_class = stem_class, .package = package });
        }
        return .{ .entries = try entries.toOwnedSlice(alloc) };
    }

    fn deinit(self: *CrossFileResolver, alloc: std.mem.Allocator) void {
        for (self.entries) |e| alloc.free(e.stem_class);
        alloc.free(self.entries);
        self.entries = &.{};
    }

    /// `qualified_name` is e.g. `"DDS::DataWriter"`. Returns the entry
    /// matching its top-level module, or `null` if it's not a cross-file
    /// reference (declared in the current file — resolve it the usual way).
    fn lookup(self: CrossFileResolver, qualified_name: []const u8) ?Entry {
        const top = if (std.mem.indexOf(u8, qualified_name, "::")) |i| qualified_name[0..i] else qualified_name;
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.module, top)) return e;
        }
        return null;
    }
};

fn javaBinary128Words(value: f128) struct { u64, u64 } {
    const bits: u128 = @bitCast(value);
    return .{ @truncate(bits >> 64), @truncate(bits) };
}

fn baseToJavaType(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .float => "float",
        .double => "double",
        .long_double => "io.zidl.cdr.Float128",
        .short, .int16, .unsigned_short, .uint16 => "short",
        .long, .int32, .unsigned_long, .uint32 => "int",
        .long_long, .int64, .unsigned_long_long, .uint64 => "long",
        .char => "char",
        .wchar => "char",
        .boolean => "boolean",
        .octet, .int8, .uint8 => "byte",
        .any, .object, .value_base => "Object",
    };
}

/// Boxed type for use in generic parameters (List<E>, Map<K,V>).
fn baseToJavaBoxedType(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .float => "Float",
        .double => "Double",
        .long_double => "io.zidl.cdr.Float128",
        .short, .int16, .unsigned_short, .uint16 => "Short",
        .long, .int32, .unsigned_long, .uint32 => "Integer",
        .long_long, .int64, .unsigned_long_long, .uint64 => "Long",
        .char, .wchar => "Character",
        .boolean => "Boolean",
        .octet, .int8, .uint8 => "Byte",
        .any, .object, .value_base => "Object",
    };
}

/// CDR alignment for a base type in XCDR2 (max alignment = 4).
fn baseCdrAlign(b: ast.BaseTypeSpec) u8 {
    return switch (b) {
        .boolean, .char, .octet, .int8, .uint8 => 1,
        .short, .int16, .unsigned_short, .uint16, .wchar => 2,
        // XCDR2: long long / double capped at 4
        .long, .int32, .unsigned_long, .uint32, .long_long, .int64, .unsigned_long_long, .uint64, .float, .double, .long_double, .any, .object, .value_base => 4,
    };
}

/// True for 8-byte-natural-size base types, where XCDR1 (natural alignment,
/// 8) and XCDR2 (capped alignment, 4) actually differ. All other types
/// align identically under both versions, so `baseCdrAlign`'s fixed value
/// is correct for them regardless of `_xcdrVersion`.
fn baseCdrIsWide(b: ast.BaseTypeSpec) bool {
    return switch (b) {
        .long_long, .int64, .unsigned_long_long, .uint64, .double, .long_double => true,
        else => false,
    };
}

/// Return the CDR read expression for a base type.
fn baseCdrReadExpr(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "_cdrReadBoolean(_buf)",
        .char => "(char)(_buf.get() & 0xFF)",
        .wchar => "(char)_buf.getShort()",
        .octet, .int8, .uint8 => "_buf.get()",
        .short, .int16, .unsigned_short, .uint16 => "_buf.getShort()",
        .long, .int32, .unsigned_long, .uint32 => "_buf.getInt()",
        .long_long, .int64, .unsigned_long_long, .uint64 => "_buf.getLong()",
        .float => "_buf.getFloat()",
        .double => "_buf.getDouble()",
        .long_double => "io.zidl.cdr.Cdr.readF128(_buf)",
        .any, .object, .value_base => "null",
    };
}

fn bitsetFieldJavaType(width: u8) []const u8 {
    if (width == 1) return "boolean";
    if (width <= 8) return "byte";
    if (width <= 16) return "short";
    if (width <= 32) return "int";
    return "long";
}

/// Return the Java integer type for a bitmask based on @bit_bound.
/// Wire width in bytes of an enum or bitmask: 1, 2, 4 or 8 by `@bit_bound`
/// (default 32), as XTypes (and zidl's C/Zig backends) encode it.
fn enumWireBytes(ann: ir.EnumAnnotations) u8 {
    const b = ann.bit_bound orelse 32;
    return if (b <= 8) 1 else if (b <= 16) 2 else if (b <= 32) 4 else 8;
}

/// Base type of that width, for alignment (`writeAlignCall`).
fn enumWireBase(ann: ir.EnumAnnotations) ast.BaseTypeSpec {
    return switch (enumWireBytes(ann)) {
        1 => .octet,
        2 => .unsigned_short,
        4 => .unsigned_long,
        else => .unsigned_long_long,
    };
}

/// `_buf.put…(` prefix writing a Java int/long at the enum/bitmask width
/// (close with `))`).
fn enumPutPrefix(ann: ir.EnumAnnotations) []const u8 {
    return switch (enumWireBytes(ann)) {
        1 => "_buf.put((byte)(int)(",
        2 => "_buf.putShort((short)(int)(",
        4 => "_buf.putInt((int)(",
        else => "_buf.putLong((long)(",
    };
}

/// Statement consuming an enum/bitmask value of that width (skip).
fn enumSkipStmt(ann: ir.EnumAnnotations) []const u8 {
    return switch (enumWireBytes(ann)) {
        1 => "_buf.get();",
        2 => "_buf.getShort();",
        4 => "_buf.getInt();",
        else => "_buf.getLong();",
    };
}

/// Expression reading an enum/bitmask value of that width as an unsigned
/// Java int (or long for 64-bit bitmasks).
fn enumGetExpr(ann: ir.EnumAnnotations) []const u8 {
    return switch (enumWireBytes(ann)) {
        1 => "(_buf.get() & 0xFF)",
        2 => "(_buf.getShort() & 0xFFFF)",
        4 => "_buf.getInt()",
        else => "_buf.getLong()",
    };
}

/// A received enum value as the `int` its `valueOf` takes. An 8-byte value
/// outside `int`'s range names no enumerator, so it is clamped to one that
/// doesn't rather than cut to its low bits, which might.
fn enumIntExpr(ann: ir.EnumAnnotations) []const u8 {
    return switch (enumWireBytes(ann)) {
        1 => "(int) (_buf.get() & 0xFF)",
        2 => "(int) (_buf.getShort() & 0xFFFF)",
        4 => "(int) _buf.getInt()",
        else => "(int) Math.max(-1L, Math.min(_buf.getLong(), (long) Integer.MAX_VALUE))",
    };
}

/// A string bound a Java check needs: none past `int`'s range, which no Java
/// string reaches.
fn javaStringBound(bound: ?u64) ?u64 {
    const n = bound orelse return null;
    return if (n >= std.math.maxInt(i32)) null else n;
}

fn bitmaskJavaType(ann: ir.EnumAnnotations) []const u8 {
    if (ann.bit_bound) |n| {
        if (n > 32) return "long";
    }
    return "int";
}

/// Build a Java array type: `base[][]` for dims = [N1, N2].
fn makeJavaArrayType(alloc: std.mem.Allocator, base: []const u8, dims: []const u64) ![]u8 {
    if (dims.len == 0) return alloc.dupe(u8, base);
    const brackets = dims.len * 2; // "[]" per dimension
    var out = try alloc.alloc(u8, base.len + brackets);
    @memcpy(out[0..base.len], base);
    for (0..dims.len) |i| {
        out[base.len + i * 2] = '[';
        out[base.len + i * 2 + 1] = ']';
    }
    return out;
}

/// Convert an lvalue expression like "_out.items" into a safe identifier
/// for variable names by replacing `.` and `[` etc. with `_`.
fn safeName(alloc: std.mem.Allocator, expr: []const u8) ![]u8 {
    const out = try alloc.dupe(u8, expr);
    for (out) |*ch| {
        if (ch.* == '.' or ch.* == '[' or ch.* == ']') ch.* = '_';
    }
    return out;
}

// ── Interface impl generation ─────────────────────────────────────────────────

/// Collect all `*const ir.Interface` pointers from the spec recursively.
fn collectInterfaces(
    alloc: std.mem.Allocator,
    items: []const ir.ModuleItem,
    out: *std.ArrayListUnmanaged(*const ir.Interface),
) !void {
    for (items) |item| {
        switch (item) {
            .module => |m| try collectInterfaces(alloc, m.items, out),
            .type_decl => |td| {
                if (td == .interface) try out.append(alloc, td.interface);
            },
            .const_ => {},
        }
    }
}

/// True when `iface`'s base-interface closure (direct or transitive)
/// includes `target` — i.e. a value of `iface` can always be widened to
/// `target`. Used to find every entity interface a Java caller might pass
/// where `target`'s box is expected (see `emitUnboxAsDispatcher`).
/// Finds which interface in `iface`'s own hierarchy (itself, or a base,
/// searched depth-first: `iface` first, then each base in declaration
/// order) directly declares an operation named `op_name` — as opposed to
/// `collectMembers`'s flattened `ops` list, which has every inherited op
/// but no way to tell which interface originally declared any given one.
/// Needed because the real C ABI only re-exports an inherited op under a
/// *same-file* derived interface's own name (e.g. `DDS_Topic_enable` exists
/// even though `enable` is declared on `Entity`) — a *cross-file* derived
/// interface's own generated header does not (confirmed empirically: a
/// `zzdds::DomainParticipant : DDS::DomainParticipant` only gets its own new
/// ops plus a `zzdds_DomainParticipant_as_DDS_DomainParticipant` conversion
/// function, never `zzdds_DomainParticipant_enable`) — so a cross-file
/// inherited op must be called as `{declaring_c_name}_{op}` on a `self`
/// pointer converted to the declaring interface's own type first, not
/// `{iface_c_name}_{op}` on the raw handle. See `emitJniBridgeOp`.
fn findDeclaringInterface(iface: *const ir.Interface, op_name: []const u8) ?*const ir.Interface {
    for (iface.operations) |o| {
        if (std.mem.eql(u8, o.name, op_name)) return iface;
    }
    for (iface.bases) |base| {
        if (base != .interface) continue;
        if (findDeclaringInterface(base.interface, op_name)) |found| return found;
    }
    return null;
}

fn interfaceHasBaseTransitively(iface: *const ir.Interface, target: *const ir.Interface) bool {
    for (iface.bases) |base| {
        if (base != .interface) continue;
        if (std.mem.eql(u8, base.interface.qualified_name, target.qualified_name)) return true;
        if (interfaceHasBaseTransitively(base.interface, target)) return true;
    }
    return false;
}

/// Finds the chain of interfaces to convert `iface` through to reach
/// `target` (e.g. `QueryCondition` → `Condition` needs `[ReadCondition,
/// Condition]`, since dcps.h's `<Derived>_as_<Base>` conversion functions
/// only exist for *direct* inheritance edges — `QueryCondition_as_Condition`
/// doesn't exist, only `QueryCondition_as_ReadCondition` +
/// `ReadCondition_as_Condition` do). Appends to `path` (order: first hop to
/// last) and returns true if `target` is reachable at all.
fn findConversionPath(
    alloc: std.mem.Allocator,
    iface: *const ir.Interface,
    target: *const ir.Interface,
    path: *std.ArrayListUnmanaged(*const ir.Interface),
) !bool {
    for (iface.bases) |base| {
        if (base != .interface) continue;
        if (std.mem.eql(u8, base.interface.qualified_name, target.qualified_name)) {
            try path.append(alloc, base.interface);
            return true;
        }
        const start_len = path.items.len;
        if (try findConversionPath(alloc, base.interface, target, path)) {
            try path.insert(alloc, start_len, base.interface);
            return true;
        }
    }
    return false;
}

/// Every OTHER interface in `all_entity_ifaces` that has `target` as a
/// transitive base — i.e. every known concrete type a handle declared as
/// `target`'s own interface could *really* be at runtime. Shared by every
/// caller that needs to decide whether boxing `target` requires resolving
/// the real runtime type first (`mostDerivedBoxFnName`) or can just box it
/// as `target` directly (empty result: `target` has no more-derived known
/// sibling, so there's nothing to disambiguate).
fn collectDerivedSiblings(
    alloc: std.mem.Allocator,
    all_entity_ifaces: []const *const ir.Interface,
    target: *const ir.Interface,
) !std.ArrayListUnmanaged(*const ir.Interface) {
    var derived = std.ArrayListUnmanaged(*const ir.Interface).empty;
    for (all_entity_ifaces) |candidate| {
        if (candidate == target) continue;
        if (interfaceHasBaseTransitively(candidate, target)) try derived.append(alloc, candidate);
    }
    return derived;
}

/// The box function name any call site returning/attributing a bare
/// `target`-typed entity value should use: `zidl_java_box_<target_c>`
/// directly if `target` has no known derived sibling in `all_entity_ifaces`
/// (nothing to disambiguate — e.g. `DataReader`), or `<target_c>_box_as_
/// most_derived` if it does (`Condition`, `Entity`, ... — a handle declared
/// as this interface's own type could really be a more-derived one, and
/// boxing it as the bare declared type instead loses that: the cached
/// wrapper for a handle is whichever concrete type's box helper populated
/// it *first*, and every OTHER family member's box helper — including this
/// one, on a cache hit — just returns that same object as-is, so a caller
/// expecting to cast the result to a specific derived type gets a
/// `ClassCastException` the moment the first-ever box of that handle
/// happened to go through the bare interface type instead of the real one).
/// `target_c` must be `target`'s own flat C name (not a sequence typedef's,
/// for a sequence-element caller) — the dispatcher is one per *element
/// type*, reusable by every call site that needs it, not one per use site.
/// Does not emit anything; callers needing the dispatcher *defined* (not
/// just named) use `emitMostDerivedDispatcherIfNeeded`, which computes the
/// identical `derived` set to decide whether to emit one at all.
///
/// `target` must itself be a member of `all_entity_ifaces` (i.e. locally
/// declared in the file being generated) for a dispatcher name to be
/// returned at all — falls back to the plain `zidl_java_box_<target_c>` name
/// otherwise, even if `target` genuinely has derived siblings. Reachable
/// cross-file: `all_entity_ifaces` only ever lists the *current* file's own
/// entities (`JniBridgeGenerator.emitSource`'s forward-declare loop, which
/// this must stay consistent with — see `emitMostDerivedDispatcherIfNeeded`),
/// so a cross-file `target` — e.g. zzdds.idl's extension ops/attrs returning
/// a bare `DDS::DomainParticipant`/`DDS::Topic`/`DDS::TopicDescription`,
/// declared in dcps.idl — would otherwise compute "has derived siblings"
/// using zzdds.idl's own local subclasses (`zzdds::DomainParticipant`, ...)
/// while the dispatcher itself never gets defined in *either* file: not in
/// dcps.idl (which has no idea about zzdds.idl's additional derived
/// siblings, so may see zero locally and skip emitting one), and not in
/// zzdds.idl (whose forward-declare loop only emits dispatchers for its OWN
/// locally-declared entities, never an imported `target`) — an undeclared-
/// function compile error, caught by actually rebuilding zzdds's Java
/// binding, not by `zig build test`'s own single-file golden/unit tests.
/// Same known limitation as `familyOf`'s cross-file guard for the shared
/// box-identity cache (`local_entity_names`): falls back to the safe,
/// pre-existing per-view behavior rather than crossing a file boundary.
fn mostDerivedBoxFnName(
    alloc: std.mem.Allocator,
    all_entity_ifaces: []const *const ir.Interface,
    target_c: []const u8,
    target: *const ir.Interface,
) ![]u8 {
    var is_local = false;
    for (all_entity_ifaces) |candidate| {
        if (candidate == target) {
            is_local = true;
            break;
        }
    }
    if (is_local) {
        var derived = try collectDerivedSiblings(alloc, all_entity_ifaces, target);
        defer derived.deinit(alloc);
        if (derived.items.len > 0) {
            return std.fmt.allocPrint(alloc, "{s}_box_as_most_derived", .{target_c});
        }
    }
    return std.fmt.allocPrint(alloc, "zidl_java_box_{s}", .{target_c});
}

/// Emits `<target_c>_box_as_most_derived(JNIEnv *env, void *handle)`: tries
/// each entry in `derived`, MOST-DERIVED FIRST (a genuine `QueryCondition`
/// handle also satisfies the checked conversion to the shallower
/// `ReadCondition` — it IS one — so checking depth-first is required to box
/// it as `QueryConditionImpl`, not the merely-compatible `ReadConditionImpl`),
/// falling back to `zidl_java_box_<target_c>` if none match. Each entry's
/// "downward hop" chain (`target` → … → that entry) is derived by reversing
/// `findConversionPath`'s own upward-hop output — dcps.h's checked
/// *narrowing* conversions, like the widening ones, only exist for *direct*
/// inheritance edges, so a two-level descendant needs two chained calls
/// (e.g. `Condition_as_ReadCondition` then `ReadCondition_as_QueryCondition`),
/// each checked for NULL before proceeding to the next.
///
/// Free function (not bound to either generator struct): needed identically
/// by `SeqParamMarshalGenerator` (sequence element fill-back) and
/// `JniBridgeGenerator` (a bare entity op-return or attribute getter — see
/// `mostDerivedBoxFnName`'s own doc comment for why a single-value box call
/// site needs this exactly as much as a sequence one does, not just for
/// symmetry).
fn emitBoxAsMostDerived(
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    target_c: []const u8,
    target: *const ir.Interface,
    derived: []const *const ir.Interface,
) !void {
    const W = struct {
        alloc: std.mem.Allocator,
        out: *std.ArrayList(u8),
        fn write(self: @This(), s: []const u8) !void {
            try self.out.appendSlice(self.alloc, s);
        }
        fn print(self: @This(), comptime fmt: []const u8, args: anytype) !void {
            const s = try std.fmt.allocPrint(self.alloc, fmt, args);
            defer self.alloc.free(s);
            try self.out.appendSlice(self.alloc, s);
        }
    };
    const w = W{ .alloc = alloc, .out = out };

    const Entry = struct { hops: std.ArrayListUnmanaged(*const ir.Interface) };
    var entries = std.ArrayListUnmanaged(Entry).empty;
    defer {
        for (entries.items) |*e| e.hops.deinit(alloc);
        entries.deinit(alloc);
    }
    for (derived) |d| {
        var up_path = std.ArrayListUnmanaged(*const ir.Interface).empty;
        defer up_path.deinit(alloc);
        _ = try findConversionPath(alloc, d, target, &up_path);
        var down_hops = std.ArrayListUnmanaged(*const ir.Interface).empty;
        var i: usize = up_path.items.len;
        while (i > 1) {
            i -= 1;
            try down_hops.append(alloc, up_path.items[i - 1]);
        }
        try down_hops.append(alloc, d);
        try entries.append(alloc, .{ .hops = down_hops });
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return a.hops.items.len > b.hops.items.len;
        }
    }.lessThan);

    try w.print("static jobject {s}_box_as_most_derived(JNIEnv *env, void *handle) {{\n", .{target_c});
    try w.write("    if (handle == NULL) return NULL;\n");
    if (opts.handle_retire_query.len > 0)
        try w.print("    if ({s}(handle)) return NULL;\n", .{opts.handle_retire_query});
    for (entries.items) |e| {
        var indent = std.ArrayListUnmanaged(u8).empty;
        defer indent.deinit(alloc);
        try indent.appendSlice(alloc, "    ");
        try w.print("{s}{{\n", .{indent.items});
        try indent.appendSlice(alloc, "    ");

        var prev_c = try alloc.dupe(u8, target_c);
        defer alloc.free(prev_c);

        for (e.hops.items, 0..) |hop, i| {
            const hop_c = try interface.prefixedCNameFromQualified(alloc, hop.qualified_name, opts.type_prefix);
            defer alloc.free(hop_c);
            if (i == 0) {
                try w.print("{s}void *_v{d} = {s}_as_{s}(handle);\n", .{ indent.items, i, prev_c, hop_c });
            } else {
                try w.print("{s}void *_v{d} = {s}_as_{s}(_v{d});\n", .{ indent.items, i, prev_c, hop_c, i - 1 });
            }
            alloc.free(prev_c);
            prev_c = try alloc.dupe(u8, hop_c);

            if (i == e.hops.items.len - 1) {
                try w.print("{s}if (_v{d} != NULL) return zidl_java_box_{s}(env, _v{d});\n", .{ indent.items, i, hop_c, i });
            } else {
                try w.print("{s}if (_v{d} != NULL) {{\n", .{ indent.items, i });
                try indent.appendSlice(alloc, "    ");
            }
        }
        var closes: usize = e.hops.items.len - 1;
        while (closes > 0) {
            indent.items.len -= 4;
            try w.print("{s}}}\n", .{indent.items});
            closes -= 1;
        }
        indent.items.len -= 4;
        try w.print("{s}}}\n", .{indent.items});
    }
    try w.print("    return zidl_java_box_{s}(env, handle);\n", .{target_c});
    try w.write("}\n\n");
}

/// Free-function core of `JniBridgeGenerator.entityUnboxFnName` — shared with
/// `SeqParamMarshalGenerator.emitSeqEntity`, which needs the exact same
/// decision for a sequence *element* type, not just a bare single-entity
/// param. Takes the already-resolved `target` interface directly (not a
/// `TypeRef`) so both callers can supply one however they already have it in
/// hand. Returns the `zidl_java_unbox_as_<target_c>` dispatcher exactly when
/// `JniBridgeGenerator.emitSource` emits one for `target` (it is in
/// `widening_targets` and has a derived candidate); otherwise the plain
/// `zidl_java_unbox`.
fn entityUnboxFnNameFor(
    alloc: std.mem.Allocator,
    opts: interface.Options,
    widening_targets: []const *const ir.Interface,
    widening_candidates: []const *const ir.Interface,
    target: *const ir.Interface,
) ![]u8 {
    if (needsUnboxDispatcher(widening_targets, widening_candidates, target)) {
        const target_c = try interface.prefixedCNameFromQualified(alloc, target.qualified_name, opts.type_prefix);
        defer alloc.free(target_c);
        return std.fmt.allocPrint(alloc, "zidl_java_unbox_as_{s}", .{target_c});
    }
    return alloc.dupe(u8, "zidl_java_unbox");
}

/// Whether `target` gets a `zidl_java_unbox_as_<target_c>` dispatcher: it is
/// one of `widening_targets` and some candidate derives from it.
fn needsUnboxDispatcher(
    widening_targets: []const *const ir.Interface,
    widening_candidates: []const *const ir.Interface,
    target: *const ir.Interface,
) bool {
    for (widening_targets) |t| {
        if (std.mem.eql(u8, t.qualified_name, target.qualified_name)) break;
    } else return false;
    for (widening_candidates) |candidate| {
        if (std.mem.eql(u8, candidate.qualified_name, target.qualified_name)) continue;
        if (interfaceHasBaseTransitively(candidate, target)) return true;
    }
    return false;
}

/// Generate a `<IfaceName>Impl.java` file for one IDL interface.
///
/// Exposed for unit testing.  The vtable calls this per interface when
/// `opts.generate_interfaces` is true.
pub fn generateImplFile(
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    iface: *const ir.Interface,
    stem_class: []const u8,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    var cross_file = try CrossFileResolver.build(alloc, spec, opts);
    defer cross_file.deinit(alloc);
    var gen = ImplFileGenerator{
        .alloc = alloc,
        .iface = iface,
        .stem_class = stem_class,
        .opts = opts,
        .out = out,
        .cross_file = cross_file,
    };
    try gen.emit();
}

/// Generate the JNI bridge source file `<stem>_jni.c` into `out`.
///
/// Exposed for unit testing.
pub fn generateJniSource(
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    try opts.validateHandleRetirement();
    try validateJavaJniValues(alloc, spec, opts);
    var gen = JniBridgeGenerator{ .alloc = alloc, .opts = opts, .out = out };
    defer interface.deinitFamilies(alloc, &gen.families);
    defer gen.local_entity_names.deinit(alloc);
    defer alloc.free(gen.widening_candidates);
    defer alloc.free(gen.widening_targets);
    try gen.emitSource(spec);
}

// ── ImplFileGenerator ─────────────────────────────────────────────────────────

/// Generates `FooImpl.java` for a single IDL `interface Foo`.
///
/// The class implements the Java interface, loads the native library via
/// `System.loadLibrary()`, and forwards each method to a JNI `private native`
/// method.
const ImplFileGenerator = struct {
    alloc: std.mem.Allocator,
    iface: *const ir.Interface,
    stem_class: []const u8,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    /// See `CrossFileResolver`. Default-empty: every type reference resolves
    /// as local to the current file, today's behavior.
    cross_file: CrossFileResolver = .{},

    fn write(self: *ImplFileGenerator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    /// Whether ptr_ can be zeroed under this wrapper: by the JNI bridge's
    /// retire observer (`--handle-retire-hook`), or by the wrapper's own
    /// destroy or release when its interface has constructors.
    fn guardsRetired(self: *const ImplFileGenerator) bool {
        return self.opts.handle_retire_hook.len > 0 or self.iface.constructors.len > 0;
    }

    /// When `guardsRetired`, the statement a forwarding method runs first:
    /// once this wrapper's handle is freed (ptr_ zeroed), the method returns
    /// without reaching it. The value is `@retired_result`'s for the return
    /// type, a primitive's zero, or null; out parameters are left as they
    /// are. Empty otherwise.
    fn retiredGuard(self: *ImplFileGenerator, ret: ?ir.TypeRef) ![]u8 {
        if (!self.guardsRetired()) return self.alloc.dupe(u8, "");
        const rt = ret orelse return self.alloc.dupe(u8, "if (ptr_ == 0) return; ");
        const jt = try self.typeRefToJava(rt);
        defer self.alloc.free(jt);
        if (ir.retiredResult(rt)) |v| {
            const suffix: []const u8 = if (std.mem.eql(u8, jt, "long")) "L" else "";
            return std.fmt.allocPrint(self.alloc, "if (ptr_ == 0) return ({s}) {d}{s}; ", .{ jt, v, suffix });
        }
        const zero: []const u8 = if (std.mem.eql(u8, jt, "boolean"))
            "false"
        else if (std.mem.eql(u8, jt, "int") or std.mem.eql(u8, jt, "long") or std.mem.eql(u8, jt, "short") or
            std.mem.eql(u8, jt, "byte") or std.mem.eql(u8, jt, "float") or std.mem.eql(u8, jt, "double") or
            std.mem.eql(u8, jt, "char"))
            "0"
        else
            "null";
        if (std.mem.eql(u8, zero, "0")) return std.fmt.allocPrint(self.alloc, "if (ptr_ == 0) return ({s}) 0; ", .{jt});
        return std.fmt.allocPrint(self.alloc, "if (ptr_ == 0) return {s}; ", .{zero});
    }

    fn print(self: *ImplFileGenerator, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    fn emit(self: *ImplFileGenerator) !void {
        const iface = self.iface;

        // Collect flattened ops + attrs.
        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
        defer attrs.deinit(self.alloc);
        try self.collectMembers(iface, &ops, &attrs);

        // Build the Java qualified interface name (e.g. `Calc.Foo` or `Calc.M.Foo`).
        const java_iface_path = try self.javaIfacePath(iface);
        defer self.alloc.free(java_iface_path);

        try self.print("// Generated by zidl from {s}.idl — DO NOT EDIT\n\n", .{self.opts.input_stem});

        if (self.opts.java_package.len > 0) {
            try self.print("package {s};\n\n", .{self.opts.java_package});
        }

        const pfx = self.opts.type_prefix;
        try self.print("public class {s}{s}Impl implements {s} {{\n", .{ pfx, iface.name, java_iface_path });
        try self.print("    static {{ System.loadLibrary(\"{s}\"); }}\n\n", .{self.opts.jni_library});
        // ptr_ is zeroed once the handle is freed: by the JNI bridge's retire
        // observer, or by this wrapper's own destroy or release (retiredGuard).
        const constructible = iface.constructors.len > 0;
        if (self.guardsRetired()) {
            try self.write("    private volatile long ptr_;\n\n");
        } else {
            try self.write("    private final long ptr_;\n\n");
        }
        if (constructible) {
            // Set on the wrapper a constructor returned: only that one
            // releases the object on close().
            try self.write("    private volatile boolean owned_;\n\n");
        }
        try self.print("    public {s}{s}Impl(long ptr) {{ this.ptr_ = ptr; }}\n\n", .{ pfx, iface.name });
        if (constructible) try self.emitConstruction();
        try self.emitStatics();

        // @Override forwarding methods.
        for (ops.items) |op| {
            if (constructible and (ir.isDestructorOp(&op) or ir.isFinalizerOp(&op))) {
                try self.emitReleaseForwardingOp(&op);
                continue;
            }
            try self.emitForwardingOp(&op);
        }
        for (attrs.items) |attr| try self.emitForwardingAttr(&attr);

        // private native declarations (supported ops/attrs only — see
        // `opIsJniSupported`/`attrIsJniSupported`). Callback (listener)
        // interfaces are Java-implemented/native-invoked in the other
        // direction — none of their ops get a "Java calls native" bridge;
        // see `emitForwardingOp`/`emitForwardingAttr`.
        const is_callback = interface.isCallbackInterface(iface);
        try self.write("\n");
        for (ops.items) |op| {
            if (!is_callback and opIsJniSupported(&op)) try self.emitNativeDecl(&op);
        }
        for (attrs.items) |attr| {
            if (!is_callback and attrIsJniSupported(&attr)) try self.emitNativeAttrDecl(&attr);
        }
        for (iface.statics) |*op| {
            const ret_java = if (op.return_type) |rt| try self.typeRefToJava(rt) else try self.alloc.dupe(u8, "void");
            defer self.alloc.free(ret_java);
            try self.print("    private static native {s} n_{s}(", .{ ret_java, op.name });
            for (op.params, 0..) |p, i| {
                const pt = try self.typeRefToJava(p.type_ref);
                defer self.alloc.free(pt);
                try self.print("{s}{s} {s}", .{ if (i > 0) ", " else "", pt, p.name });
            }
            try self.write(");\n");
        }
        for (iface.constructors) |*op| {
            try self.print("    private static native {s}{s}Impl n_{s}(", .{ pfx, iface.name, op.name });
            for (op.params, 0..) |p, i| {
                const pt = try self.typeRefToJava(p.type_ref);
                defer self.alloc.free(pt);
                try self.print("{s}{s} {s}", .{ if (i > 0) ", " else "", pt, p.name });
            }
            try self.write(");\n");
        }

        try self.write("}\n");
    }

    /// For a `@standalone` interface: each constructor's static factory,
    /// which marks the wrapper it returns as the object's owner, and
    /// `close()`, which runs the fallback release on an object its owner
    /// still holds. The JNI bridge boxes the new handle through the identity
    /// cache, so the creator's wrapper is the one later boxing returns.
    fn emitConstruction(self: *ImplFileGenerator) !void {
        const iface = self.iface;
        const pfx = self.opts.type_prefix;
        for (iface.constructors) |*op| {
            try self.print("    public static {s}{s}Impl {s}(", .{ pfx, iface.name, op.name });
            for (op.params, 0..) |p, i| {
                const pt = try self.typeRefToJava(p.type_ref);
                defer self.alloc.free(pt);
                try self.print("{s}{s} {s}", .{ if (i > 0) ", " else "", pt, p.name });
            }
            try self.print(") {{\n        {s}{s}Impl _o = n_{s}(", .{ pfx, iface.name, op.name });
            for (op.params, 0..) |p, i| try self.print("{s}{s}", .{ if (i > 0) ", " else "", p.name });
            try self.write(");\n        if (_o != null) _o.owned_ = true;\n        return _o;\n    }\n\n");
        }
        const fallback = ir.fallbackReleaseOp(iface).?;
        try self.print(
            "    @Override\n    public void close() {{\n        if (owned_ && ptr_ != 0) {s}();\n    }}\n\n",
            .{fallback.name},
        );
    }

    /// Each `@static` operation's static method, which the interface's own
    /// static method calls. A returned interface is boxed like any other
    /// operation's result, and never owned.
    fn emitStatics(self: *ImplFileGenerator) !void {
        for (self.iface.statics) |*op| {
            const ret_java = if (op.return_type) |rt| try self.typeRefToJava(rt) else try self.alloc.dupe(u8, "void");
            defer self.alloc.free(ret_java);
            try self.print("    public static {s} {s}(", .{ ret_java, op.name });
            for (op.params, 0..) |p, i| {
                const pt = try self.typeRefToJava(p.type_ref);
                defer self.alloc.free(pt);
                try self.print("{s}{s} {s}", .{ if (i > 0) ", " else "", pt, p.name });
            }
            try self.print(") {{\n        {s}n_{s}(", .{ if (op.return_type != null) "return " else "", op.name });
            for (op.params, 0..) |p, i| try self.print("{s}{s}", .{ if (i > 0) ", " else "", p.name });
            try self.write(");\n    }\n\n");
        }
    }

    /// The `@destructor` or `@finalizer` of a `@standalone` interface: once
    /// it has released the object, the wrapper forgets the handle, so
    /// neither a later call nor `close()` reaches the provider for it.
    fn emitReleaseForwardingOp(self: *ImplFileGenerator, op: *const ir.Operation) !void {
        const rt = op.return_type orelse {
            try self.print(
                "    @Override\n    public void {[op]s}() {{\n" ++
                    "        long _p = ptr_;\n" ++
                    "        if (_p == 0) return;\n" ++
                    "        n_{[op]s}(_p);\n" ++
                    "        ptr_ = 0;\n" ++
                    "    }}\n",
                .{ .op = op.name },
            );
            return;
        };
        const jt = try self.typeRefToJava(rt);
        defer self.alloc.free(jt);
        const retired: i64 = ir.retiredResult(rt) orelse 0;
        try self.print(
            "    @Override\n    public {[t]s} {[op]s}() {{\n" ++
                "        long _p = ptr_;\n" ++
                "        if (_p == 0) return ({[t]s}) {[ret]d};\n" ++
                "        {[t]s} _rc = n_{[op]s}(_p);\n" ++
                "        if (_rc == {[ok]d}) ptr_ = 0;\n" ++
                "        return _rc;\n" ++
                "    }}\n",
            .{ .t = jt, .op = op.name, .ret = retired, .ok = ir.successResult(rt).? },
        );
    }

    /// Message for the rare operation/attribute the Java binding still can't
    /// marshal end-to-end: a `value_struct` returned *by value*, a `.callback`
    /// return other than `get_listener()`, an anonymous inline `sequence<T>`
    /// param (no typedef to hang marshaling off), or a `sequence<enum>` param.
    /// None occur in dcps.idl/zzdds.idl today; such an op compiles and links
    /// but throws at call time rather than silently doing the wrong thing.
    /// (QoS/status struct params and listener JNI upcalls are implemented.)
    const unsupported_msg = "parameter or return shape not marshaled by the Java binding";

    /// See `isWriteLoanBufferOp`'s doc comment -- these three DataWriter ops
    /// get a hand-written concrete override + native decl using
    /// `java.nio.ByteBuffer` for `cdr_payload`, not the generic per-param
    /// `typeRefToJava`-driven emission the rest of `emitForwardingOp`/
    /// `emitNativeDecl` use. `loan_raw`'s `cdr_payload` param is dropped
    /// entirely (it becomes the return value, not an input) -- see
    /// `emitWriteLoanBufferInterfaceOp`'s doc comment for why.
    fn writeLoanBufferParamNames(self: *ImplFileGenerator, op: *const ir.Operation, leading_ptr: bool) !void {
        const is_loan = std.mem.eql(u8, op.name, "loan_raw");
        var first = true;
        if (leading_ptr) {
            try self.write("ptr_");
            first = false;
        }
        for (op.params) |p| {
            if (is_loan and std.mem.eql(u8, p.name, "cdr_payload")) continue;
            if (!first) try self.write(", ");
            first = false;
            try self.print("{s}", .{p.name});
        }
    }

    fn writeLoanBufferParamDecls(self: *ImplFileGenerator, op: *const ir.Operation, leading_ptr_type: ?[]const u8) !void {
        const is_loan = std.mem.eql(u8, op.name, "loan_raw");
        var first = true;
        if (leading_ptr_type) |lt| {
            try self.print("{s} ptr", .{lt});
            first = false;
        }
        for (op.params) |p| {
            if (is_loan and std.mem.eql(u8, p.name, "cdr_payload")) continue;
            if (!first) try self.write(", ");
            first = false;
            if (std.mem.eql(u8, p.name, "cdr_payload")) {
                try self.print("java.nio.ByteBuffer {s}", .{p.name});
                continue;
            }
            const pt = try self.typeRefToJava(p.type_ref);
            defer self.alloc.free(pt);
            try self.print("{s} {s}", .{ pt, p.name });
        }
    }

    fn emitWriteLoanBufferForwardingOp(self: *ImplFileGenerator, op: *const ir.Operation) !void {
        const ret_java = if (std.mem.eql(u8, op.name, "loan_raw")) "java.nio.ByteBuffer" else "int";
        try self.write("    @Override\n");
        try self.print("    public {s} {s}(", .{ ret_java, op.name });
        try self.writeLoanBufferParamDecls(op, null);
        try self.write(") {\n");
        if (self.guardsRetired()) {
            if (std.mem.eql(u8, ret_java, "int")) {
                const guard = try self.retiredGuard(op.return_type);
                defer self.alloc.free(guard);
                try self.print("        {s}\n", .{std.mem.trimEnd(u8, guard, " ")});
            } else {
                try self.write("        if (ptr_ == 0) return null;\n");
            }
        }
        try self.print("        return n_{s}(", .{op.name});
        try self.writeLoanBufferParamNames(op, true);
        try self.write(");\n    }\n");
    }

    fn emitWriteLoanBufferNativeDecl(self: *ImplFileGenerator, op: *const ir.Operation) !void {
        const ret_java = if (std.mem.eql(u8, op.name, "loan_raw")) "java.nio.ByteBuffer" else "int";
        try self.print("    private native {s} n_{s}(", .{ ret_java, op.name });
        try self.writeLoanBufferParamDecls(op, "long");
        try self.write(");\n");
    }

    /// See `isReadLoanBufferOp`'s doc comment. `return_loan_raw` drops the
    /// generic `List`-based params entirely (nothing left to read content
    /// from -- it only ever releases); the other four keep their existing
    /// params and gain a trailing `loanHandles` array.
    fn emitReadLoanBufferForwardingOp(self: *ImplFileGenerator, op: *const ir.Operation) !void {
        const guard_raw = try self.retiredGuard(op.return_type);
        defer self.alloc.free(guard_raw);
        const guard = std.mem.trimEnd(u8, guard_raw, " ");
        const nl: []const u8 = if (guard.len > 0) "\n        " else "";
        try self.write("    @Override\n");
        if (std.mem.eql(u8, op.name, "return_loan_raw")) {
            try self.print(
                "    public int {s}(java.nio.ByteBuffer[] loanHandles) {{\n        {s}{s}return n_{s}(ptr_, loanHandles);\n    }}\n",
                .{ op.name, guard, nl, op.name },
            );
            return;
        }
        if (std.mem.eql(u8, op.name, "return_loan_raw_failed")) {
            try self.print(
                "    public int {s}(java.nio.ByteBuffer[] loanHandles, byte[] failed) {{\n        {s}{s}return n_{s}(ptr_, loanHandles, failed);\n    }}\n",
                .{ op.name, guard, nl, op.name },
            );
            return;
        }
        try self.print("    public int {s}(", .{op.name});
        for (op.params) |p| {
            const pt = try self.typeRefToJava(p.type_ref);
            defer self.alloc.free(pt);
            try self.print("{s} {s}, ", .{ pt, p.name });
        }
        try self.print("java.nio.ByteBuffer[] loanHandles) {{\n        {s}{s}return n_{s}(ptr_", .{ guard, nl, op.name });
        for (op.params) |p| try self.print(", {s}", .{p.name});
        try self.write(", loanHandles);\n    }\n");
    }

    fn emitReadLoanBufferNativeDecl(self: *ImplFileGenerator, op: *const ir.Operation) !void {
        if (std.mem.eql(u8, op.name, "return_loan_raw")) {
            try self.print("    private native int n_{s}(long ptr, java.nio.ByteBuffer[] loanHandles);\n", .{op.name});
            return;
        }
        if (std.mem.eql(u8, op.name, "return_loan_raw_failed")) {
            try self.print("    private native int n_{s}(long ptr, java.nio.ByteBuffer[] loanHandles, byte[] failed);\n", .{op.name});
            return;
        }
        try self.print("    private native int n_{s}(long ptr, ", .{op.name});
        for (op.params) |p| {
            const pt = try self.typeRefToJava(p.type_ref);
            defer self.alloc.free(pt);
            try self.print("{s} {s}, ", .{ pt, p.name });
        }
        try self.write("java.nio.ByteBuffer[] loanHandles);\n");
    }

    fn emitForwardingOp(self: *ImplFileGenerator, op: *const ir.Operation) !void {
        if (isWriteLoanBufferOp(self.iface.name, op.name)) return self.emitWriteLoanBufferForwardingOp(op);
        // self.iface may be a derived interface (e.g. zzdds::DataWriter :
        // DDS::DataWriter) that inherits this op without redeclaring it --
        // findDeclaringInterface resolves the real declaring interface so
        // isReadLoanBufferOp can check its qualified name, not this
        // (possibly unrelated) derived interface's bare leaf name (Greptile
        // review, zidl PR #53).
        const decl_iface = findDeclaringInterface(self.iface, op.name);
        if (decl_iface != null and Generator.isReadLoanBufferOp(decl_iface.?.qualified_name, op.name)) return self.emitReadLoanBufferForwardingOp(op);
        const ret_java = if (op.return_type) |rt|
            try self.typeRefToJava(rt)
        else
            try self.alloc.dupe(u8, "void");
        defer self.alloc.free(ret_java);

        try self.write("    @Override\n");
        try self.print("    public {s} {s}(", .{ ret_java, op.name });
        for (op.params, 0..) |p, i| {
            const pt = try self.typeRefToJava(p.type_ref);
            defer self.alloc.free(pt);
            if (i > 0) try self.write(", ");
            try self.print("{s} {s}", .{ pt, p.name });
        }
        try self.write(") {\n");

        // Callback (listener) interfaces are Java-implemented/native-invoked
        // the other way around — none of their ops get a native forwarding
        // call. (Listener JNI upcall trampolines: see zidl/CHANGELOG.md v0.3.5.)
        if (interface.isCallbackInterface(self.iface) or !opIsJniSupported(op)) {
            try self.print("        throw new UnsupportedOperationException(\"{s}: {s}\");\n    }}\n", .{ op.name, unsupported_msg });
            return;
        }

        const guard = try self.retiredGuard(op.return_type);
        defer self.alloc.free(guard);
        if (guard.len > 0) try self.print("        {s}\n", .{std.mem.trimEnd(u8, guard, " ")});
        if (op.return_type != null) {
            try self.print("        return n_{s}(ptr_", .{op.name});
        } else {
            try self.print("        n_{s}(ptr_", .{op.name});
        }
        for (op.params) |p| try self.print(", {s}", .{p.name});
        try self.write(");\n    }\n");
    }

    fn emitForwardingAttr(self: *ImplFileGenerator, attr: *const ir.Attribute) !void {
        const at = try self.typeRefToJava(attr.type_ref);
        defer self.alloc.free(at);

        if (interface.isCallbackInterface(self.iface) or !attrIsJniSupported(attr)) {
            try self.write("    @Override\n");
            try self.print("    public {s} get_{s}() {{ throw new UnsupportedOperationException(\"{s}: {s}\"); }}\n", .{
                at, attr.name, attr.name, unsupported_msg,
            });
            if (!attr.readonly) {
                try self.write("    @Override\n");
                try self.print(
                    "    public void set_{s}({s} value) {{ throw new UnsupportedOperationException(\"{s}: {s}\"); }}\n",
                    .{ attr.name, at, attr.name, unsupported_msg },
                );
            }
            return;
        }

        const get_guard = try self.retiredGuard(attr.type_ref);
        defer self.alloc.free(get_guard);
        try self.write("    @Override\n");
        try self.print("    public {s} get_{s}() {{ {s}return n_get_{s}(ptr_); }}\n", .{
            at, attr.name, get_guard, attr.name,
        });
        if (!attr.readonly) {
            const set_guard = try self.retiredGuard(null);
            defer self.alloc.free(set_guard);
            try self.write("    @Override\n");
            try self.print(
                "    public void set_{s}({s} value) {{ {s}n_set_{s}(ptr_, value); }}\n",
                .{ attr.name, at, set_guard, attr.name },
            );
        }
    }

    fn emitNativeDecl(self: *ImplFileGenerator, op: *const ir.Operation) !void {
        if (isWriteLoanBufferOp(self.iface.name, op.name)) return self.emitWriteLoanBufferNativeDecl(op);
        // See emitForwardingOp's matching comment.
        const decl_iface = findDeclaringInterface(self.iface, op.name);
        if (decl_iface != null and Generator.isReadLoanBufferOp(decl_iface.?.qualified_name, op.name)) return self.emitReadLoanBufferNativeDecl(op);
        const ret_java = if (op.return_type) |rt|
            try self.typeRefToJava(rt)
        else
            try self.alloc.dupe(u8, "void");
        defer self.alloc.free(ret_java);

        try self.print("    private native {s} n_{s}(long ptr", .{ ret_java, op.name });
        for (op.params) |p| {
            const pt = try self.typeRefToJava(p.type_ref);
            defer self.alloc.free(pt);
            try self.print(", {s} {s}", .{ pt, p.name });
        }
        try self.write(");\n");
    }

    fn emitNativeAttrDecl(self: *ImplFileGenerator, attr: *const ir.Attribute) !void {
        const at = try self.typeRefToJava(attr.type_ref);
        defer self.alloc.free(at);
        try self.print("    private native {s} n_get_{s}(long ptr);\n", .{ at, attr.name });
        if (!attr.readonly) {
            try self.print("    private native void n_set_{s}(long ptr, {s} value);\n", .{
                attr.name, at,
            });
        }
    }

    /// Build `<stem_class>.<JavaQualified.Name>` for a name declared in the
    /// current file — or, if `qualified_name`'s top-level module is a
    /// cross-file import (see `CrossFileResolver`), qualify it under the
    /// *declaring* file's stem class instead (e.g. `DDS::Foo` → `Dcps.DDS.Foo`
    /// when the current file `import`s dcps.idl, not a bare `DDS.Foo` — there
    /// is no top-level `DDS` package/class). The declaring file's Java
    /// package is prepended too, but only when it actually differs from this
    /// file's own — same-package Java references need no qualification, and
    /// forcing one on every cross-file reference would be merely verbose in
    /// the common case where both files share a package (or neither uses
    /// one).
    fn qualifiedJavaPath(self: *ImplFileGenerator, qualified_name: []const u8) ![]u8 {
        const raw = try qualNameToJavaStatic(self.alloc, qualified_name);
        defer self.alloc.free(raw);
        const prefixed = try prefixJavaLastSegment(self.alloc, raw, self.opts.type_prefix);
        defer self.alloc.free(prefixed);
        if (self.cross_file.lookup(qualified_name)) |entry| {
            if (entry.package.len == 0 or std.mem.eql(u8, entry.package, self.opts.java_package)) {
                return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ entry.stem_class, prefixed });
            }
            return std.fmt.allocPrint(self.alloc, "{s}.{s}.{s}", .{ entry.package, entry.stem_class, prefixed });
        }
        if (self.opts.split_files) {
            return splitFileJavaClassName(self.alloc, qualified_name, self.opts.type_prefix);
        }
        return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ self.stem_class, prefixed });
    }

    /// Build `<stem_class>.<JavaQualified.Interface>` (e.g. `Calc.Foo` or `Calc.DDS_Foo`).
    fn javaIfacePath(self: *ImplFileGenerator, iface: *const ir.Interface) ![]u8 {
        return self.qualifiedJavaPath(iface.qualified_name);
    }

    fn typeRefToJava(self: *ImplFileGenerator, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, baseToJavaType(b)),
            .named => |td| switch (td) {
                // Typedefs are transparent in Java (no type is emitted for them —
                // see the Java data backend's `Generator.typeRefToJava`); resolve
                // through to whatever the chain ultimately names.
                .typedef => |t| self.typeRefToJava(t.type_ref),
                .bitmask => |bm| self.alloc.dupe(u8, bitmaskJavaType(bm.annotations)),
                else => self.qualifiedJavaPath(ir.typeDeclQualifiedName(td)),
            },
            .string, .wstring => self.alloc.dupe(u8, "java.lang.String"),
            .sequence => |seq| blk: {
                const elem = try self.typeRefToJavaBoxed(seq.element.*);
                defer self.alloc.free(elem);
                break :blk std.fmt.allocPrint(self.alloc, "java.util.List<{s}>", .{elem});
            },
            .fixed_pt => self.alloc.dupe(u8, "double"),
            .map => |m| blk: {
                const k = try self.typeRefToJavaBoxed(m.key.*);
                defer self.alloc.free(k);
                const v = try self.typeRefToJavaBoxed(m.value.*);
                defer self.alloc.free(v);
                break :blk std.fmt.allocPrint(self.alloc, "java.util.Map<{s},{s}>", .{ k, v });
            },
        };
    }

    fn typeRefToJavaBoxed(self: *ImplFileGenerator, tr: ir.TypeRef) anyerror![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, baseToJavaBoxedType(b)),
            // Typedefs are transparent (see `typeRefToJava`) — resolve through
            // so a `sequence<SomeScalarTypedef>` boxes to e.g. `Integer`, not
            // the unboxed `int` that plain `typeRefToJava` would give here.
            .named => |td| switch (td) {
                .typedef => |t| self.typeRefToJavaBoxed(t.type_ref),
                .bitmask => |bm| self.alloc.dupe(u8, if (std.mem.eql(u8, bitmaskJavaType(bm.annotations), "long")) "Long" else "Integer"),
                else => self.typeRefToJava(tr),
            },
            else => self.typeRefToJava(tr),
        };
    }

    fn collectMembers(
        self: *ImplFileGenerator,
        iface: *const ir.Interface,
        ops: *std.ArrayListUnmanaged(ir.Operation),
        attrs: *std.ArrayListUnmanaged(ir.Attribute),
    ) anyerror!void {
        for (iface.bases) |base| {
            if (base == .interface) try self.collectMembers(base.interface, ops, attrs);
        }
        try ops.appendSlice(self.alloc, iface.operations);
        try attrs.appendSlice(self.alloc, iface.attributes);
    }
};

// ── JNI type classification ───────────────────────────────────────────────────

/// How a value crosses the JNI↔native boundary. Drives both the C ABI
/// signature shape (pointer vs. by-value) and the marshaling body emitted for
/// each parameter/return/attribute.
const JniCategory = enum {
    /// IDL base type or an enum/bitmask (or a typedef chain resolving to
    /// one) — a plain scalar on both sides of the boundary.
    scalar,
    /// `string`/`wstring` — `jstring` on the Java side, `const char *` on the C side.
    string,
    /// A non-`@callback` IDL `interface` — an opaque entity handle. Crosses as
    /// a single pointer value (never double-boxed), boxed/unboxed via each
    /// `*Impl` class's `long ptr_` field.
    entity,
    /// A `@callback` IDL `interface` (listener) — a plain C struct of
    /// function pointers. `set_listener` / `get_listener` are supported
    /// round-trips (native→Java upcall trampolines plus a `get_listener()`
    /// unbox path); any *other* `.callback` param/return shape is unsupported.
    callback,
    /// An IDL struct/union/bitset (QoS policies, status structs, `Duration_t`,
    /// sequences, …). As a *param* it is marshaled field-by-field into/out of
    /// the matching C struct (`StructMarshalGenerator`); returned *by value*
    /// it is unsupported (no dcps.idl op needs that path).
    value_struct,
};

fn classifyTypeDecl(td: ir.TypeDecl) JniCategory {
    return switch (td) {
        .interface => |iface| if (interface.isCallbackInterface(iface)) .callback else .entity,
        .enum_, .bitmask => .scalar,
        .typedef => |t| classifyTypeRef(t.type_ref),
        .struct_, .union_, .bitset, .exception, .native => .value_struct,
    };
}

fn classifyTypeRef(tr: ir.TypeRef) JniCategory {
    return switch (tr) {
        .base, .fixed_pt => .scalar,
        .string, .wstring => .string,
        .named => |td| classifyTypeDecl(td),
        .sequence, .map => .value_struct,
    };
}

/// True when every param and the return type of `op` are in JNI categories
/// this backend can currently marshal end-to-end (`scalar`/`string`/`entity`).
/// Operations touching a `callback`/`value_struct`-categorized type are
/// generated as a Java stub that throws `UnsupportedOperationException`
/// instead of a native call, until QoS/status/listener marshaling lands.
/// `value_struct`-typed *params* are supported (marshaled field-by-field via
/// `StructMarshalGenerator`); a `value_struct` *return type* is not — no
/// operation in dcps.idl returns a struct by value (QoS/status structs
/// always come back through an `out`/`inout` param), so that path has no
/// marshaling built for it yet. `callback` (listener) types are Phase 3.
/// True when `tr` (already known to be `JniCategory.value_struct`) is one
/// `StructMarshalGenerator`/`SeqParamMarshalGenerator` actually generates
/// `_from_java`/`_fill_java` for:
///   - `MemberShape.nested_struct` — an honest `struct`, handled field-by-
///     field via `StructMarshalGenerator` (a `get_x()`/`set_x()` accessor
///     pair on the containing Java object).
///   - `MemberShape.seq_scalar`/`.seq_string` — a *bare* `sequence<T>` used
///     directly as a param type (`StringSeq`, `InstanceHandleSeq`, …),
///     handled by `SeqParamMarshalGenerator`: the incoming `jobject` *is*
///     the `java.util.List` already (no getter), and results are written
///     back by mutating that same list in place (`clear()` + `add()`), not
///     by calling a setter on some containing object — there is none. Only
///     when `tr` is itself `.named` (a typedef, e.g. `StringSeq`): the
///     generated marshaling functions need a name to hang off of, and a
///     genuinely anonymous inline `sequence<T>` param (no typedef) has none
///     — see `SeqParamMarshalGenerator.collect`.
///   - `MemberShape.seq_struct` whose element is `.entity` (`ConditionSeq`,
///     `DataReaderSeq`, …), a plain struct (`SampleInfoSeq`, …), or itself a
///     sequence (`sequence<octet_seq>`, …) — see `seqStructElemKind` and
///     `SeqParamMarshalGenerator.emitSeqEntity`/`emitSeqPlainStruct`/
///     `emitSeqNested`. Entity elements box/unbox via the same machinery
///     single-entity params already use (`entityUnboxFnName`/
///     `emitUnboxAsDispatcher` for unbox; a box-as-most-derived cascade
///     through the target's known concrete descendants, mirroring
///     `emitUnboxAsDispatcher` but inverted, for box — see `emitSeqEntity`'s
///     own doc comment). A plain-struct element reuses that struct's own
///     `_from_java`/`_fill_java` (`StructMarshalGenerator` emits these
///     unconditionally for every struct in the spec, regardless of whether
///     it's ever used as a bare param). A `.seq_struct` whose element is an
///     enum stays unsupported: no operation in dcps.idl/zzdds.idl needs one
///     as a bare param today, and it would need real enum-sequence
///     marshaling this generator doesn't have.
/// Ops with an unsupported param stay in the "not yet supported" stub bucket.
fn paramIsSupportedValueStruct(tr: ir.TypeRef) bool {
    if (valueConverted(tr)) return true;
    return switch (resolveMemberShape(tr)) {
        .nested_struct => true,
        .seq_scalar, .seq_string => switch (tr) {
            .named => true,
            else => false,
        },
        .seq_struct => switch (tr) {
            .named => seqStructElemKind(tr) != .unsupported,
            else => false,
        },
        else => false,
    };
}

/// `DDS::DataWriter`'s `loan_raw`/`publish_loan_raw`/`return_loan_raw` --
/// unlike every other `inout OctetSeq` param in this project's IDL (which
/// maps generically to `List<Byte>`, a fresh copy on every JNI call
/// boundary), these three ops need the *same* buffer identity to survive
/// from `loan_raw()`'s return through to `publish_loan_raw()`/
/// `return_loan_raw()`'s call -- the underlying zzdds core frees/publishes
/// whatever native pointer it's handed, with no way to recover a lost one.
/// A `List<Byte>` copy loses that identity every time (confirmed via a real
/// generated-and-inspected JNI bridge: `n_loan_raw` copies the loaned
/// buffer into a fresh Java `List`, then discards the native pointer with
/// no leak-tracking reference kept -- a real, if never-yet-exercised, native
/// buffer + outstanding-loan-count leak). These three ops get a fully
/// hand-written emission at every layer (interface, impl, JNI bridge)
/// instead, using `java.nio.ByteBuffer` (backed by `NewDirectByteBuffer`,
/// whose `GetDirectBufferAddress` reliably returns the exact same native
/// address back for the same Java object) to preserve that identity, and
/// to let generated typed-wrapper code serialize straight into the loaned
/// buffer instead of through an extra copy.
fn isWriteLoanBufferOp(iface_name: []const u8, op_name: []const u8) bool {
    if (!std.mem.eql(u8, iface_name, "DataWriter")) return false;
    return std.mem.eql(u8, op_name, "loan_raw") or
        std.mem.eql(u8, op_name, "publish_loan_raw") or
        std.mem.eql(u8, op_name, "return_loan_raw");
}

fn opIsJniSupported(op: *const ir.Operation) bool {
    if (op.return_type) |rt| {
        switch (classifyTypeRef(rt)) {
            // A callback getter (`interface.callbackGetterType`: no
            // arguments, whatever its name) is a real, supported round-trip
            // (see `emitJniBridgeOp`'s `ret_is_callback` branch) — every
            // OTHER `.callback`-returning shape stays unsupported (none occur
            // in dcps.idl/zzdds.idl today, but the general case still needs
            // real marshaling this generator doesn't have).
            .callback => if (interface.callbackGetterType(op) == null) return false,
            // A struct or union comes back by value; anything else (a bare
            // sequence) has no result marshaling yet.
            .value_struct => if (!valueConverted(rt)) return false,
            else => {},
        }
    }
    for (op.params) |p| if (!paramIsJniSupported(p)) return false;
    return true;
}

fn paramIsJniSupported(p: ir.Parameter) bool {
    switch (classifyTypeRef(p.type_ref)) {
        // `set_listener`-style `in` params are supported (registers a
        // real JNI upcall trampoline — see `emitListenerTrampolines`);
        // an `out`/`inout` callback param doesn't occur in dcps.idl and
        // has no marshaling built for it.
        .callback => if (p.mode != .in_) return false,
        .value_struct => if (!paramIsSupportedValueStruct(p.type_ref)) return false,
        // Java passes these by value: there is nothing to write a result into.
        .scalar, .string => if (p.mode != .in_) return false,
        .entity => {},
    }
    return true;
}

fn attrIsJniSupported(attr: *const ir.Attribute) bool {
    return switch (classifyTypeRef(attr.type_ref)) {
        .callback, .value_struct => false,
        else => true,
    };
}

// ── JniBridgeGenerator ────────────────────────────────────────────────────────

/// Generates `<stem>_jni.c` with JNI bridge functions for all IDL interfaces.
///
/// Each IDL operation `op` in interface `Foo` produces a JNI function that:
///   1. Unboxes `jlong ptr` and any entity-typed params to native handles
///   2. Casts scalar JNI params to their C types
///   3. Calls `{c_name}_{op}(ptr, ...)` — the real zzdds/zidl C ABI symbol
///   4. Boxes an entity-typed result into the matching `*Impl` object, or
///      casts a scalar result to its JNI type
///
/// Operations/attributes that touch a QoS/status struct or listener type
/// (see `opIsJniSupported`/`attrIsJniSupported`) are skipped here — the
/// corresponding `*Impl.java` method is generated as a Java-side stub instead
/// (`ImplFileGenerator`), so no JNI function is needed for them yet.
const JniBridgeGenerator = struct {
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    /// Set once at the top of `emitSource`; needed for `dataTypeBinaryClassName`
    /// when a listener trampoline boxes an entity/status arg (see Phase 3:
    /// listener JNI upcall support).
    stem_class: []const u8 = "",
    /// Every entity (non-callback) interface in the spec, set once at the
    /// top of `emitSource`. Needed to find, for any entity interface X, every
    /// *other* interface whose (transitive) bases include X — see
    /// `emitUnboxAsDispatcher`.
    all_entity_ifaces: []const *const ir.Interface = &.{},
    /// Entity interfaces a Java argument declared as some base interface may
    /// really be: this file's own, then (after them, so more-derived local
    /// classes are tried first) every imported file's. Set in `emitSource`.
    widening_candidates: []const *const ir.Interface = &.{},
    /// Interfaces that get a `zidl_java_unbox_as_<C>` dispatcher (when some
    /// candidate derives from them): this file's entities, their bases, and
    /// every imported entity interface. Set in `emitSource`; shared by the
    /// dispatcher emission and `entityUnboxFnNameFor`, so a referenced
    /// dispatcher is always defined.
    widening_targets: []const *const ir.Interface = &.{},
    /// See `CrossFileResolver`. Set once at the top of `emitSource`.
    /// Default-empty: every type reference resolves as local to the current
    /// file, today's behavior.
    cross_file: CrossFileResolver = .{},
    /// Groups every LOCAL non-callback interface under its
    /// `interface.sharedCAbiBoxFamilyRoot`'s qualified name — see that
    /// function's doc comment (shared with the C++ backend's identical
    /// grouping).
    families: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const ir.Interface)) = .{},
    /// Qualified names of every non-callback interface actually DECLARED in
    /// this file's own spec (set once at the top of `emitSource`, alongside
    /// `all_entity_ifaces`). `familyOf` requires a family's root to be a
    /// member of this set before treating the family as shared — NOT simply
    /// "does `families` have >1 entries for this root," which undercounts
    /// nothing but can OVERcount: e.g. zzdds.idl's `DomainParticipant`/
    /// `Topic`/`DataWriter`/`DataReader` all walk up into dcps.idl's
    /// `Entity` (a root this file never declares), and among themselves
    /// alone already number >1 -- so `families["DDS::Entity"].len` is >1 in
    /// BOTH dcps.idl's own generation pass (7 local members) AND zzdds.idl's
    /// (4 different local members), independently. Emitting the shared cache
    /// infra in both would give two non-`static` definitions of the same
    /// symbol names, colliding at link time the moment both `.c` files land
    /// in the same shared library (confirmed via a real `ld.lld: duplicate
    /// symbol` failure before this check existed). Requiring the root itself
    /// to be locally declared means only the file that actually owns the
    /// root ever defines its shared infra; a family whose root is foreign
    /// (like zzdds.idl's case here) falls back to size 1 for every local
    /// member — each keeps its own independent, unshared identity, exactly
    /// today's pre-existing behavior. Not a full fix for that case (mirrors
    /// zzdds_cpp.hpp's own hand-written glue needing separate treatment for
    /// the analogous C++ cross-file cases — see zzdds's docs/roadmap.md);
    /// closing it for real would need extern-linkage plumbing across the two
    /// separately-generated translation units, not attempted here.
    local_entity_names: std.StringHashMapUnmanaged(void) = .{},

    /// The `Family` a given interface belongs to: its shared-box root and how
    /// many members are in that root's LOCAL group. `size <= 1` means "no
    /// sharing needed here": `iface` has an identity cache of its own (see
    /// `cacheRootOf`).
    const Family = struct {
        root: *const ir.Interface,
        size: usize,
    };

    fn familyOf(self: *JniBridgeGenerator, iface: *const ir.Interface) Family {
        const root = interface.sharedCAbiBoxFamilyRoot(iface);
        const size = if (self.local_entity_names.contains(root.qualified_name))
            (if (self.families.get(root.qualified_name)) |members| members.items.len else 1)
        else
            1;
        return .{ .root = root, .size = size };
    }

    fn write(self: *JniBridgeGenerator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *JniBridgeGenerator, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    fn emitSource(self: *JniBridgeGenerator, spec: *const ir.Spec) !void {
        self.cross_file = try CrossFileResolver.build(self.alloc, spec, self.opts);
        defer self.cross_file.deinit(self.alloc);
        try self.print(
            "/* Generated by zidl from {s}.idl — DO NOT EDIT */\n\n",
            .{self.opts.input_stem},
        );
        try self.write("#include <jni.h>\n");
        try self.write("#include <stdint.h>\n");
        try self.write("#include <stddef.h>\n");
        try self.write("#include <stdbool.h>\n");
        try self.write("#include <string.h>\n");
        try self.write("#include <stdlib.h>\n");
        // Backs the shared-family box-identity cache's mutex — see
        // emitSharedFamilyCache. Included unconditionally (like the others
        // above) rather than gated on whether this file actually has a
        // multi-member family: cheap, header-only until something actually
        // declares a pthread_mutex_t.
        try self.write("#include <pthread.h>\n");
        // Pulls in the real zzdds/zidl C ABI (opaque entity typedefs, QoS/status
        // structs, listener structs) generated by `zidl -b c --generate-interfaces`
        // against the same .idl — required to be generated/available alongside.
        try self.print("#include \"{s}.h\"\n\n", .{self.opts.input_stem});

        try self.write(
            "/* Listener JNI upcall support: a global ref to the registered Java\n" ++
                " * listener object, reachable from any native thread the callback\n" ++
                " * fires on (not just JVM-created ones) via a process-wide JavaVM*\n" ++
                " * cached in JNI_OnLoad. One context per Java listener object,\n" ++
                " * however many registrations it has (see\n" ++
                " * zidl_java_listener_ctx_acquire), so the context pointer each\n" ++
                " * registration passes as `listener_data` names the object. */\n" ++
                "typedef struct zidl_java_listener_ctx {\n" ++
                "    jobject ref;\n" ++
                "    jint hash;\n" ++
                "    unsigned refs;\n" ++
                "    struct zidl_java_listener_ctx *next;\n" ++
                "} zidl_java_listener_ctx;\n\n",
        );

        // A shared JNI bridge runtime (entity unboxing, JavaVM*/JNIEnv*
        // access, listener-ctx release, JNI_OnLoad) is only valid ONCE per
        // linked shared library — a second `JNI_OnLoad` (or a second
        // `static JavaVM *` that never gets set) in a cross-file-importing
        // module's own `_jni.c` would either collide at link time or leave
        // that file's copy permanently NULL. So only the base module (the
        // one other `_jni.c` files import, never imports anything itself)
        // defines these with external linkage; an importing module instead
        // `extern`-declares them, relying on the base module's `_jni.c`
        // being compiled into the same shared library — the same
        // same-link-unit assumption the cross-file box helper/struct
        // marshaling/trampoline declarations below already rely on.
        const owns_common_runtime = spec.imports.len == 0;
        if (owns_common_runtime) {
            // What `_from_java` builds is released by the generated C
            // `<Type>_free`, so it comes from the allocator that frees it:
            // zidl-cdr's process-wide one if the C API frees through it.
            if (self.opts.java_jni_cdr_allocator) {
                try self.write(
                    "/* Allocates what a generated `<Type>_free` releases: through\n" ++
                        " * zidl-cdr's process-wide allocator, which those frees use. */\n" ++
                        "void *zidl_cdr_alloc(size_t n);\n" ++
                        "void *zidl_java_alloc(size_t n) { return zidl_cdr_alloc(n); }\n\n",
                );
            } else {
                try self.write(
                    "/* Allocates what a generated `<Type>_free` releases. */\n" ++
                        "void *zidl_java_alloc(size_t n) { return malloc(n); }\n\n",
                );
            }
            try self.write(
                "/* Unboxes a generated entity `*Impl` object's native handle via its\n" ++
                    " * `private final long ptr_` field. NULL-safe. */\n" ++
                    "void *zidl_java_unbox(JNIEnv *env, jobject obj) {\n" ++
                    "    if (obj == NULL) return NULL;\n" ++
                    "    jclass cls = (*env)->GetObjectClass(env, obj);\n" ++
                    "    jfieldID fid = (*env)->GetFieldID(env, cls, \"ptr_\", \"J\");\n" ++
                    "    return (void *)(intptr_t)(*env)->GetLongField(env, obj, fid);\n" ++
                    "}\n\n" ++
                    "/* Strings cross this bridge as standard UTF-8, what the C API takes and\n" ++
                    " * returns. JNI's own UTF functions use modified UTF-8, which differs for\n" ++
                    " * characters above U+FFFF. */\n" ++
                    "static void zidl_java_throw_oom(JNIEnv *env) {\n" ++
                    "    jclass cls = (*env)->FindClass(env, \"java/lang/OutOfMemoryError\");\n" ++
                    "    if (cls != NULL) (*env)->ThrowNew(env, cls, \"string conversion\");\n" ++
                    "}\n" ++
                    "\n" ++
                    "/* `s` as a NUL-terminated string from `alloc`; NULL if `s` is NULL, or with\n" ++
                    " * an exception pending. An unpaired surrogate becomes '?', as in\n" ++
                    " * String.getBytes. U+0000, which would end the C string, becomes C0 80,\n" ++
                    " * which zidl_java_from_utf8 reads back. */\n" ++
                    "char *zidl_java_to_utf8(JNIEnv *env, jstring s, void *(*alloc)(size_t)) {\n" ++
                    "    if (s == NULL) return NULL;\n" ++
                    "    jsize len = (*env)->GetStringLength(env, s);\n" ++
                    "    const jchar *u = (*env)->GetStringChars(env, s, NULL);\n" ++
                    "    if (u == NULL) return NULL;\n" ++
                    "    char *out = NULL;\n" ++
                    "    size_t n = 0;\n" ++
                    "    for (int pass = 0; pass < 2; pass++) {\n" ++
                    "        if (pass == 1) {\n" ++
                    "            out = (char *)alloc(n + 1);\n" ++
                    "            if (out == NULL) break;\n" ++
                    "            n = 0;\n" ++
                    "        }\n" ++
                    "        for (jsize i = 0; i < len; i++) {\n" ++
                    "            uint32_t c = u[i];\n" ++
                    "            if (c >= 0xD800 && c <= 0xDFFF) {\n" ++
                    "                if (c <= 0xDBFF && i + 1 < len && u[i + 1] >= 0xDC00 && u[i + 1] <= 0xDFFF)\n" ++
                    "                    c = 0x10000 + ((c - 0xD800) << 10) + (uint32_t)(u[++i] - 0xDC00);\n" ++
                    "                else\n" ++
                    "                    c = '?';\n" ++
                    "            }\n" ++
                    "            size_t k = c != 0 && c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0x10000 ? 3 : 4;\n" ++
                    "            if (out != NULL) {\n" ++
                    "                static const unsigned char lead[5] = { 0, 0, 0xC0, 0xE0, 0xF0 };\n" ++
                    "                for (size_t j = k - 1; j > 0; j--) {\n" ++
                    "                    out[n + j] = (char)(0x80 | (c & 0x3F));\n" ++
                    "                    c >>= 6;\n" ++
                    "                }\n" ++
                    "                out[n] = (char)(lead[k] | c);\n" ++
                    "            }\n" ++
                    "            n += k;\n" ++
                    "        }\n" ++
                    "    }\n" ++
                    "    (*env)->ReleaseStringChars(env, s, u);\n" ++
                    "    if (out == NULL) zidl_java_throw_oom(env);\n" ++
                    "    else out[n] = '\\0';\n" ++
                    "    return out;\n" ++
                    "}\n" ++
                    "\n" ++
                    "/* A Java string from NUL-terminated UTF-8; NULL if `s` is NULL, or with an\n" ++
                    " * exception pending. Invalid bytes become U+FFFD. */\n" ++
                    "jstring zidl_java_from_utf8(JNIEnv *env, const char *s) {\n" ++
                    "    if (s == NULL) return NULL;\n" ++
                    "    size_t len = strlen(s);\n" ++
                    "    jchar small[128];\n" ++
                    "    jchar *u = small;\n" ++
                    "    if (len > sizeof(small) / sizeof(small[0])) {\n" ++
                    "        u = len <= INT32_MAX ? (jchar *)malloc(len * sizeof(*u)) : NULL;\n" ++
                    "        if (u == NULL) {\n" ++
                    "            zidl_java_throw_oom(env);\n" ++
                    "            return NULL;\n" ++
                    "        }\n" ++
                    "    }\n" ++
                    "    /* Never more units than bytes. The terminator is no continuation byte,\n" ++
                    "     * so a truncated sequence stops there. */\n" ++
                    "    const unsigned char *p = (const unsigned char *)s;\n" ++
                    "    jsize n = 0;\n" ++
                    "    u[0] = 0; /* or gcc warns that an empty string leaves `u` unset */\n" ++
                    "    while (*p != 0) {\n" ++
                    "        uint32_t c = *p++;\n" ++
                    "        if (c < 0x80) {\n" ++
                    "            u[n++] = (jchar)c;\n" ++
                    "            continue;\n" ++
                    "        }\n" ++
                    "        if (c == 0xC0 && *p == 0x80) {\n" ++
                    "            p++;\n" ++
                    "            u[n++] = 0;\n" ++
                    "            continue;\n" ++
                    "        }\n" ++
                    "        int more = c >= 0xC2 && c <= 0xDF ? 1 : (c & 0xF0) == 0xE0 ? 2 : c >= 0xF0 && c <= 0xF4 ? 3 : 0;\n" ++
                    "        /* The second byte's range excludes overlong forms, surrogates and\n" ++
                    "         * values above U+10FFFF. */\n" ++
                    "        unsigned lo = c == 0xE0 ? 0xA0 : c == 0xF0 ? 0x90 : 0x80;\n" ++
                    "        unsigned hi = c == 0xED ? 0x9F : c == 0xF4 ? 0x8F : 0xBF;\n" ++
                    "        bool ok = more > 0;\n" ++
                    "        c &= 0x3Fu >> more;\n" ++
                    "        for (; ok && more > 0; more--) {\n" ++
                    "            if (*p < lo || *p > hi) {\n" ++
                    "                ok = false;\n" ++
                    "            } else {\n" ++
                    "                c = (c << 6) | (*p++ & 0x3Fu);\n" ++
                    "                lo = 0x80;\n" ++
                    "                hi = 0xBF;\n" ++
                    "            }\n" ++
                    "        }\n" ++
                    "        if (!ok) {\n" ++
                    "            u[n++] = 0xFFFD;\n" ++
                    "        } else if (c < 0x10000) {\n" ++
                    "            u[n++] = (jchar)c;\n" ++
                    "        } else {\n" ++
                    "            u[n++] = (jchar)(0xD7C0 + (c >> 10));\n" ++
                    "            u[n++] = (jchar)(0xDC00 + (c & 0x3FF));\n" ++
                    "        }\n" ++
                    "    }\n" ++
                    "    jstring r = (*env)->NewString(env, u, n);\n" ++
                    "    if (u != small) free(u);\n" ++
                    "    return r;\n" ++
                    "}\n" ++
                    "\n" ++
                    "/* Registry of listener contexts, one per Java listener object:\n" ++
                    " * bucketed by System.identityHashCode, matched with IsSameObject.\n" ++
                    " * Consulted only when a listener is registered or released, never\n" ++
                    " * per callback. */\n" ++
                    "#define ZIDL_JAVA_LISTENER_BUCKETS 64\n" ++
                    "static pthread_mutex_t zidl_java_listener_mtx = PTHREAD_MUTEX_INITIALIZER;\n" ++
                    "static zidl_java_listener_ctx *zidl_java_listener_buckets[ZIDL_JAVA_LISTENER_BUCKETS];\n" ++
                    "static jclass zidl_java_system_cls = NULL;\n" ++
                    "static jmethodID zidl_java_identity_hash = NULL;\n\n" ++
                    "/* The context for `obj`, with one more reference: an existing one when\n" ++
                    " * `obj` is already registered anywhere, so each of its registrations\n" ++
                    " * passes the same `listener_data`. NULL without memory. */\n" ++
                    "zidl_java_listener_ctx *zidl_java_listener_ctx_acquire(JNIEnv *env, jobject obj) {\n" ++
                    "    pthread_mutex_lock(&zidl_java_listener_mtx);\n" ++
                    "    jclass cls = zidl_java_system_cls;\n" ++
                    "    jmethodID mid = zidl_java_identity_hash;\n" ++
                    "    pthread_mutex_unlock(&zidl_java_listener_mtx);\n" ++
                    "    if (mid == NULL) {\n" ++
                    "        /* Looked up without the lock held: FindClass may run Java code. */\n" ++
                    "        jclass local = (*env)->FindClass(env, \"java/lang/System\");\n" ++
                    "        mid = (*env)->GetStaticMethodID(env, local, \"identityHashCode\", \"(Ljava/lang/Object;)I\");\n" ++
                    "        pthread_mutex_lock(&zidl_java_listener_mtx);\n" ++
                    "        if (zidl_java_system_cls == NULL) {\n" ++
                    "            zidl_java_system_cls = (jclass)(*env)->NewGlobalRef(env, local);\n" ++
                    "            zidl_java_identity_hash = mid;\n" ++
                    "        }\n" ++
                    "        cls = zidl_java_system_cls;\n" ++
                    "        pthread_mutex_unlock(&zidl_java_listener_mtx);\n" ++
                    "        (*env)->DeleteLocalRef(env, local);\n" ++
                    "    }\n" ++
                    "    jint hash = (*env)->CallStaticIntMethod(env, cls, mid, obj);\n" ++
                    "    zidl_java_listener_ctx **bucket = &zidl_java_listener_buckets[(unsigned)hash % ZIDL_JAVA_LISTENER_BUCKETS];\n" ++
                    "    pthread_mutex_lock(&zidl_java_listener_mtx);\n" ++
                    "    for (zidl_java_listener_ctx *n = *bucket; n != NULL; n = n->next) {\n" ++
                    "        if (n->hash == hash && (*env)->IsSameObject(env, n->ref, obj)) {\n" ++
                    "            n->refs++;\n" ++
                    "            pthread_mutex_unlock(&zidl_java_listener_mtx);\n" ++
                    "            return n;\n" ++
                    "        }\n" ++
                    "    }\n" ++
                    "    zidl_java_listener_ctx *ctx = malloc(sizeof(zidl_java_listener_ctx));\n" ++
                    "    if (ctx != NULL) {\n" ++
                    "        ctx->ref = (*env)->NewGlobalRef(env, obj);\n" ++
                    "        ctx->hash = hash;\n" ++
                    "        ctx->refs = 1;\n" ++
                    "        ctx->next = *bucket;\n" ++
                    "        *bucket = ctx;\n" ++
                    "    }\n" ++
                    "    pthread_mutex_unlock(&zidl_java_listener_mtx);\n" ++
                    "    return ctx;\n" ++
                    "}\n\n" ++
                    "/* Drops one reference to a listener context installed as a C\n" ++
                    " * listener struct's `listener_data`; the last frees the global ref to\n" ++
                    " * the Java listener object and the context. NULL-safe: harmless for an\n" ++
                    " * entity/slot that never had a listener installed. Called by\n" ++
                    " * `zidl_java_release_listener_data` below (the hook zzdds's own core\n" ++
                    " * calls generically, once per registration) and directly by\n" ++
                    " * `emitJniBridgeOp` for a failed `@success_result` call, which\n" ++
                    " * registered nothing. */\n" ++
                    "void zidl_java_release_listener_ctx(JNIEnv *env, void *listener_data) {\n" ++
                    "    if (listener_data == NULL) return;\n" ++
                    "    zidl_java_listener_ctx *ctx = (zidl_java_listener_ctx *)listener_data;\n" ++
                    "    pthread_mutex_lock(&zidl_java_listener_mtx);\n" ++
                    "    if (--ctx->refs != 0) {\n" ++
                    "        pthread_mutex_unlock(&zidl_java_listener_mtx);\n" ++
                    "        return;\n" ++
                    "    }\n" ++
                    "    zidl_java_listener_ctx **pp = &zidl_java_listener_buckets[(unsigned)ctx->hash % ZIDL_JAVA_LISTENER_BUCKETS];\n" ++
                    "    while (*pp != ctx) pp = &(*pp)->next;\n" ++
                    "    *pp = ctx->next;\n" ++
                    "    pthread_mutex_unlock(&zidl_java_listener_mtx);\n" ++
                    "    (*env)->DeleteGlobalRef(env, ctx->ref);\n" ++
                    "    free(ctx);\n" ++
                    "}\n" ++
                    "static JavaVM *zidl_java_vm = NULL;\n",
            );
            try self.emitJniOnLoad();
            try self.write(
                "JNIEnv *zidl_java_get_env(void) {\n" ++
                    "    JNIEnv *env = NULL;\n" ++
                    "    if (zidl_java_vm == NULL) return NULL;\n" ++
                    "    if ((*zidl_java_vm)->GetEnv(zidl_java_vm, (void **)&env, JNI_VERSION_1_6) == JNI_EDETACHED) {\n" ++
                    "        (*zidl_java_vm)->AttachCurrentThreadAsDaemon(zidl_java_vm, (void **)&env, NULL);\n" ++
                    "    }\n" ++
                    "    return env;\n" ++
                    "}\n" ++
                    "/* Generic `release_listener_data` hook (see the field's own doc\n" ++
                    " * comment on the generated listener struct): zzdds's core calls this\n" ++
                    " * directly, with no JNIEnv of its own to hand us, exactly once — the\n" ++
                    " * moment a listener is replaced/cleared via `set_listener`, or when\n" ++
                    " * its owning entity is destroyed, whether individually or as part of\n" ++
                    " * `delete_contained_entities()`'s per-child teardown (that already\n" ++
                    " * funnels through each child's own destructor, which calls this same\n" ++
                    " * hook) — so this is the *only* place a Java listener's native\n" ++
                    " * context is released for any of those cases; nothing else in this\n" ++
                    " * generator's own output does anymore. */\n" ++
                    "void zidl_java_release_listener_data(void *listener_data) {\n" ++
                    "    JNIEnv *env = zidl_java_get_env();\n" ++
                    "    if (env == NULL) return;\n" ++
                    "    zidl_java_release_listener_ctx(env, listener_data);\n" ++
                    "}\n" ++
                    "/* Generic `retain_listener_data` hook: the core calls it before a\n" ++
                    " * get_listener hands the context back, so the context outlives a\n" ++
                    " * concurrent replacement until the caller releases it. */\n" ++
                    "void zidl_java_retain_listener_data(void *listener_data) {\n" ++
                    "    if (listener_data == NULL) return;\n" ++
                    "    pthread_mutex_lock(&zidl_java_listener_mtx);\n" ++
                    "    ((zidl_java_listener_ctx *)listener_data)->refs++;\n" ++
                    "    pthread_mutex_unlock(&zidl_java_listener_mtx);\n" ++
                    "}\n\n",
            );
        } else {
            try self.write(
                "/* Cross-file: the base module's own generated `_jni.c` (linked into\n" ++
                    " * the same shared library) already defines these — see the\n" ++
                    " * definitions this mirrors, above. */\n" ++
                    "extern void *zidl_java_unbox(JNIEnv *env, jobject obj);\n" ++
                    "extern void *zidl_java_alloc(size_t n);\n" ++
                    "extern char *zidl_java_to_utf8(JNIEnv *env, jstring s, void *(*alloc)(size_t));\n" ++
                    "extern jstring zidl_java_from_utf8(JNIEnv *env, const char *s);\n" ++
                    "extern zidl_java_listener_ctx *zidl_java_listener_ctx_acquire(JNIEnv *env, jobject obj);\n" ++
                    "extern void zidl_java_release_listener_ctx(JNIEnv *env, void *listener_data);\n" ++
                    "extern JNIEnv *zidl_java_get_env(void);\n" ++
                    "extern void zidl_java_release_listener_data(void *listener_data);\n" ++
                    "extern void zidl_java_retain_listener_data(void *listener_data);\n\n",
            );
        }

        // Forward-declare every entity's box helper up front, so a call site
        // anywhere in the file can box a handle before that entity's own
        // bridge section (which defines the helper) is reached — IDL
        // declaration order doesn't guarantee defs precede uses. Non-static
        // (external linkage): a *different* file's JNI bridge that imports
        // this one and references one of these types needs to call it too —
        // see the cross-file `extern` declarations below.
        var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
        defer ifaces.deinit(self.alloc);
        try collectInterfaces(self.alloc, spec.items, &ifaces);
        var entity_ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
        defer entity_ifaces.deinit(self.alloc);
        for (ifaces.items) |iface| {
            if (interface.isCallbackInterface(iface)) continue;
            try entity_ifaces.append(self.alloc, iface);
            try self.local_entity_names.put(self.alloc, iface.qualified_name, {});
            const c_name = try interface.prefixedCNameFromQualified(self.alloc, iface.qualified_name, self.opts.type_prefix);
            defer self.alloc.free(c_name);
            try self.print("jobject zidl_java_box_{s}(JNIEnv *env, void *handle);\n", .{c_name});
        }
        self.all_entity_ifaces = entity_ifaces.items;
        try self.write("\n");

        // Forward-declare every entity interface's "most derived" box
        // dispatcher up front too, same reasoning as the plain box helpers
        // just above: `SeqParamMarshalGenerator.emitSeqEntity` (which runs
        // before this file's own per-interface pass below) references one
        // by name for any bare `sequence<Entity>` element type that needs
        // it, before `emitMostDerivedDispatcherIfNeeded` (called per
        // interface, alongside `emitBoxHelper`) actually defines it. `static`
        // (unlike the box helpers): the dispatcher exists purely to resolve
        // *this file's own* runtime-type ambiguity before boxing, so unlike
        // `zidl_java_box_<C>` a different, importing file never needs to
        // call it directly -- it always goes through that file's own copy
        // of the same logic for its own locally-known derived siblings.
        for (entity_ifaces.items) |iface| {
            var derived = try collectDerivedSiblings(self.alloc, self.all_entity_ifaces, iface);
            defer derived.deinit(self.alloc);
            if (derived.items.len == 0) continue;
            const c_name = try interface.prefixedCNameFromQualified(self.alloc, iface.qualified_name, self.opts.type_prefix);
            defer self.alloc.free(c_name);
            try self.print("static jobject {s}_box_as_most_derived(JNIEnv *env, void *handle);\n", .{c_name});
        }
        try self.write("\n");

        try interface.collectSharedCAbiBoxFamilies(self.alloc, spec.items, &self.families);
        // Shared box-identity cache infra for every LOCAL family with more
        // than one member (see `familyOf`'s doc comment) — struct, mutex,
        // and lookup/insert functions, all self-contained and independent of
        // per-interface emission order, so emitted once up front rather than
        // tied to whichever interface happens to be the family's root.
        // Every local entity interface gets one: a family member shares its
        // root's, any other interface has its own (`cacheRootOf`).
        try self.emitCachePrelude();
        {
            var emitted_roots = std.StringHashMapUnmanaged(void).empty;
            defer emitted_roots.deinit(self.alloc);
            var roots = std.ArrayListUnmanaged(*const ir.Interface).empty;
            defer roots.deinit(self.alloc);
            for (entity_ifaces.items) |iface| {
                const root = self.cacheRootOf(iface);
                if (emitted_roots.contains(root.qualified_name)) continue;
                try emitted_roots.put(self.alloc, root.qualified_name, {});
                try self.emitSharedFamilyCache(root);
                try roots.append(self.alloc, root);
            }
            try self.emitRetireObserver(roots.items);
        }

        // Cross-file references (e.g. `create_participant_ex` taking/returning
        // `DDS::DomainParticipant`/`DDS::DomainParticipantQos`/
        // `DDS::DomainParticipantListener` from a file that imports dcps.idl):
        // dcps.idl's own JNI bridge (a *separate* translation unit, linked
        // into the same shared library) already defines the box helper /
        // struct marshaling / listener trampoline functions these need — as
        // plain (non-`static`) external symbols, per the forward-declares
        // above and their equivalents in `StructMarshalGenerator.emitSource`/
        // `emitTrampoline`. This file only needs `extern`-style forward
        // declarations for the specific ones it actually references, not a
        // duplicate definition (which would either diverge from or,
        // depending on staticness, conflict at link time with the original).
        var cross_refs = CrossFileReferences{};
        defer cross_refs.deinit(self.alloc);
        // Scans every local interface, not just entity ones: a *listener*
        // interface's own (possibly inherited) callback ops need the same
        // box-helper/struct-marshaling/trampoline extern declarations for
        // their cross-file param types (e.g. `DataWriterListenerEx`'s
        // inherited `on_offered_deadline_missed(in DataWriter the_writer,
        // ...)` needs `zidl_java_box_DDS_DataWriter`).
        try self.collectCrossFileReferences(ifaces.items, &cross_refs);
        if (cross_refs.entities.items.len > 0 or cross_refs.structs.items.len > 0 or cross_refs.seqs.items.len > 0 or cross_refs.listeners.items.len > 0) {
            for (cross_refs.entities.items) |iface| {
                const c_name = try interface.prefixedCNameFromQualified(self.alloc, iface.qualified_name, self.opts.type_prefix);
                defer self.alloc.free(c_name);
                try self.print("extern jobject zidl_java_box_{s}(JNIEnv *env, void *handle);\n", .{c_name});
            }
            for (cross_refs.structs.items) |td| {
                const c_name = try interface.prefixedCNameFromQualified(self.alloc, ir.typeDeclQualifiedName(td), self.opts.type_prefix);
                defer self.alloc.free(c_name);
                try self.print(
                    "extern void {[c]s}_from_java(JNIEnv *env, jobject obj, {[c]s} *out);\n" ++
                        "extern void {[c]s}_fill_java(JNIEnv *env, const {[c]s} *in, jobject obj);\n" ++
                        "extern jobject {[c]s}_new_java(JNIEnv *env, const {[c]s} *in);\n",
                    .{ .c = c_name },
                );
            }
            for (cross_refs.seqs.items) |td| {
                const c_name = try interface.prefixedCNameFromQualified(self.alloc, ir.typeDeclQualifiedName(td), self.opts.type_prefix);
                defer self.alloc.free(c_name);
                try self.print(
                    "extern void {[c]s}_from_java(JNIEnv *env, jobject list, {[c]s} *out);\n" ++
                        "extern void {[c]s}_fill_java(JNIEnv *env, const {[c]s} *in, jobject list);\n",
                    .{ .c = c_name },
                );
            }
            for (cross_refs.listeners.items) |iface| {
                try self.emitTrampolineExternDecls(iface);
            }
            try self.write("\n");
        }

        // Entity-widening unbox dispatchers (`zidl_java_unbox_as_<TargetC>`)
        // — needed whenever a Java caller may pass a *more derived* concrete
        // entity where a base interface param is declared (e.g. a `Topic`
        // object where `TopicDescription` is declared, as in
        // `create_datareader`; or, cross-file, a `zzdds::Topic` object where
        // `DDS::Topic` is declared, as in the real ABI's `delete_topic`).
        // The C ABI boxes each interface *view* of an entity separately (see
        // zzdds/docs/language-bindings.md's "uniform heap-boxing"; confirmed
        // empirically — passing a raw `DDS_Topic` box where
        // `DDS_TopicDescription` is expected reads garbage and crashes), so
        // this can't just reinterpret the pointer; it must call the matching
        // `<Derived>_as_<Target>` conversion the real C ABI provides.
        //
        // `target` ranges over every LOCAL entity plus every (possibly
        // cross-file) base any local entity has — not just `entity_ifaces`
        // itself — since a cross-file base's own generated output has no
        // idea this file's derived types exist at all, so it can't provide
        // this dispatcher for us the way it does for `zidl_java_box_<C>`
        // (see the cross-file `extern` declarations above): this file must
        // define its own, kept `static` (unlike those) precisely because a
        // *different* file deriving from the same cross-file base would
        // need a different dispatcher body (checking against *its own*
        // derived types) — a non-`static`, identically-named symbol would
        // collide with that file's own definition at link time.
        //
        // Candidates also include the imported files' entity interfaces: a
        // parameter declared as an imported base (`DDS::TopicDescription`)
        // must accept that base's imported subtypes (`DDS::Topic`,
        // `DDS::ContentFilteredTopic`) as well as this file's, even when this
        // file never names them. Imported targets with such subtypes get a
        // dispatcher too; one this file's ops don't use is harmless (marked
        // unused for compilers that warn).
        var widening_candidates = std.ArrayListUnmanaged(*const ir.Interface).empty;
        try widening_candidates.appendSlice(self.alloc, entity_ifaces.items);
        for (spec.imported_interfaces) |imported| {
            if (interface.isCallbackInterface(imported)) continue;
            if (self.local_entity_names.contains(imported.qualified_name)) continue;
            try widening_candidates.append(self.alloc, imported);
        }
        var widening_targets = std.ArrayListUnmanaged(*const ir.Interface).empty;
        try widening_targets.appendSlice(self.alloc, entity_ifaces.items);
        for (entity_ifaces.items) |candidate| try self.collectBasesTransitively(candidate, &widening_targets);
        for (spec.imported_interfaces) |imported| {
            if (interface.isCallbackInterface(imported)) continue;
            for (widening_targets.items) |existing| {
                if (std.mem.eql(u8, existing.qualified_name, imported.qualified_name)) break;
            } else try widening_targets.append(self.alloc, imported);
        }
        self.widening_candidates = try widening_candidates.toOwnedSlice(self.alloc);
        self.widening_targets = try widening_targets.toOwnedSlice(self.alloc);

        try self.write(
            "#ifndef ZIDL_JAVA_MAYBE_UNUSED\n" ++
                "#if defined(__GNUC__) || defined(__clang__)\n" ++
                "#define ZIDL_JAVA_MAYBE_UNUSED __attribute__((unused))\n" ++
                "#else\n" ++
                "#define ZIDL_JAVA_MAYBE_UNUSED\n" ++
                "#endif\n" ++
                "#endif\n",
        );
        for (self.widening_targets) |target| {
            if (!needsUnboxDispatcher(self.widening_targets, self.widening_candidates, target)) continue;
            const target_c = try interface.prefixedCNameFromQualified(self.alloc, target.qualified_name, self.opts.type_prefix);
            defer self.alloc.free(target_c);
            try self.print("static ZIDL_JAVA_MAYBE_UNUSED void *zidl_java_unbox_as_{s}(JNIEnv *env, jobject obj);\n", .{target_c});
        }
        try self.write("\n");
        for (self.widening_targets) |target| {
            var derived = std.ArrayListUnmanaged(*const ir.Interface).empty;
            defer derived.deinit(self.alloc);
            for (self.widening_candidates) |candidate| {
                if (std.mem.eql(u8, candidate.qualified_name, target.qualified_name)) continue;
                if (interfaceHasBaseTransitively(candidate, target)) try derived.append(self.alloc, candidate);
            }
            if (derived.items.len == 0) continue;
            try self.emitUnboxAsDispatcher(target, derived.items);
        }

        // QoS/status struct marshaling (`<c_name>_from_java`/`_fill_java`) —
        // emitted before the per-interface bridges below, which call into it
        // for `value_struct`-categorized params/attrs (see `opIsJniSupported`).
        const stem_class = try stemToClassName(self.alloc, self.opts.input_stem);
        defer self.alloc.free(stem_class);
        self.stem_class = stem_class;
        var struct_gen = StructMarshalGenerator{ .alloc = self.alloc, .opts = self.opts, .out = self.out, .stem_class = stem_class, .cross_file = self.cross_file, .all_entity_ifaces = self.all_entity_ifaces, .widening_targets = self.widening_targets, .widening_candidates = self.widening_candidates };
        try struct_gen.emitSource(spec);

        // Bare `sequence<T>` operation-parameter marshaling (`StringSeq`,
        // `InstanceHandleSeq`, …) — see `SeqParamMarshalGenerator`. Emitted
        // after `struct_gen` for no particular reason other than mirroring
        // its own "before the per-interface bridges" placement, which call
        // into both for `value_struct`-categorized params (see
        // `opIsJniSupported`/`paramIsSupportedValueStruct`).
        var seq_gen = SeqParamMarshalGenerator{ .alloc = self.alloc, .opts = self.opts, .out = self.out, .cross_file = self.cross_file, .all_entity_ifaces = self.all_entity_ifaces, .widening_targets = self.widening_targets, .widening_candidates = self.widening_candidates, .stem_class = stem_class };
        try seq_gen.emitSource(spec);

        try self.emitItems(spec.items);
    }

    /// `JNI_OnLoad`: records the VM, then calls `--java-jni-onload-hook`'s
    /// function, if any, failing the load when it returns nonzero.
    fn emitJniOnLoad(self: *JniBridgeGenerator) !void {
        const hook = self.opts.java_jni_onload_hook;
        if (hook.len > 0) try self.print("jint {s}(JavaVM *vm, JNIEnv *env);\n", .{hook});
        try self.write(
            "JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved) {\n" ++
                "    (void)reserved;\n" ++
                "    zidl_java_vm = vm;\n",
        );
        if (hook.len > 0) try self.print(
            "    JNIEnv *env = NULL;\n" ++
                "    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;\n" ++
                "    if ({s}(vm, env) != 0) return JNI_ERR;\n",
            .{hook},
        );
        try self.write("    return JNI_VERSION_1_6;\n}\n");
    }

    fn emitItems(self: *JniBridgeGenerator, items: []const ir.ModuleItem) anyerror!void {
        for (items) |item| {
            switch (item) {
                .module => |m| try self.emitItems(m.items),
                .type_decl => |td| {
                    if (td == .interface) try self.emitIfaceBridge(td.interface);
                },
                .const_ => {},
            }
        }
    }

    fn emitIfaceBridge(self: *JniBridgeGenerator, iface: *const ir.Interface) !void {
        const c_name = try interface.prefixedCNameFromQualified(self.alloc, iface.qualified_name, self.opts.type_prefix);
        defer self.alloc.free(c_name);

        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
        defer attrs.deinit(self.alloc);
        try self.collectMembers(iface, &ops, &attrs);

        try self.print("/* ── interface {s} ── */\n\n", .{c_name});

        const is_callback = interface.isCallbackInterface(iface);
        if (!is_callback) {
            try self.emitBoxHelper(iface, c_name);
            try self.emitMostDerivedDispatcherIfNeeded(iface, c_name);
        } else {
            try self.emitListenerTrampolines(iface);
        }

        // Supported ops/attrs (see `opIsJniSupported`/`attrIsJniSupported`)
        // call straight into the real zzdds/zidl C ABI declared by the
        // `#include "<stem>.h"` at the top of this file — no redundant
        // `extern` re-declaration here: those routinely disagreed with the
        // header's actual types (e.g. `bool` vs. a hand-picked `uint8_t`)
        // and triggered a hard "conflicting types" error once the header
        // was included.
        //
        // No `_deinit` hook: entity lifetime in DDS is managed entirely
        // through the normal `delete_*` graph (a parent entity deletes its
        // children), never through a per-wrapper-object destructor — and
        // `*Impl.java` never calls one (no finalizer/close() references it).
        // An earlier version of this generator emitted one anyway (declared
        // + called from a JNI bridge function that itself was never wired
        // up to anything on the Java side); besides being dead code, since
        // most C ABIs — including zzdds's — have no matching `<CName>_deinit`
        // symbol at all, linking it eagerly (e.g. a JVM's `dlopen(...,
        // RTLD_NOW)` during `System.loadLibrary`) fails outright with an
        // unresolved symbol, before any generated code even runs.
        try self.write("\n");

        // Build JNI class path prefix (e.g. "com_example_FooImpl" or "FooImpl").
        const jni_class_prefix = try self.jniClassPrefix(iface.name);
        defer self.alloc.free(jni_class_prefix);

        try self.print("/* JNI bridge for {s}{s}Impl */\n", .{ self.opts.type_prefix, iface.name });

        // Callback (listener) interfaces get no "Java calls native" bridge
        // for their own ops/attrs at all — those are the callback methods
        // *native code* invokes on a Java-supplied listener, the opposite
        // direction (see zidl/CHANGELOG.md v0.3.5).
        if (!is_callback) {
            for (ops.items) |op| {
                if (!opIsJniSupported(&op)) continue;
                try self.emitJniBridgeOp(iface, c_name, jni_class_prefix, &op);
            }
            for (attrs.items) |attr| {
                if (!attrIsJniSupported(&attr)) continue;
                try self.emitJniBridgeAttr(c_name, jni_class_prefix, &attr);
            }
            for (iface.constructors) |*op| {
                if (!opIsJniSupported(op)) return error.UnsupportedConstructorParam;
                try self.emitJniBridgeOpOrCtor(iface, c_name, jni_class_prefix, op, .ctor);
            }
            for (iface.statics) |*op| {
                if (!opIsJniSupported(op)) return error.UnsupportedStaticParam;
                try self.emitJniBridgeOpOrCtor(iface, c_name, jni_class_prefix, op, .static);
            }
        }
    }

    /// After a constructible interface's `@destructor` (when it succeeded) or
    /// `@finalizer`: drops the released handle from its identity cache, so
    /// an object later created at the same address gets a wrapper of its
    /// own, retire hook or not.
    fn emitReleaseEviction(self: *JniBridgeGenerator, iface: *const ir.Interface, op: *const ir.Operation) !void {
        if (iface.constructors.len == 0) return;
        const root_c = try interface.prefixedCNameFromQualified(self.alloc, self.cacheRootOf(iface).qualified_name, self.opts.type_prefix);
        defer self.alloc.free(root_c);
        if (ir.isFinalizerOp(op)) {
            try self.print("    _zidl_family_{s}_evict(env, (void *)(intptr_t)ptr);\n", .{root_c});
        } else if (ir.isDestructorOp(op)) {
            if (op.return_type) |rt| {
                try self.print("    if (_ret == {d}) _zidl_family_{s}_evict(env, (void *)(intptr_t)ptr);\n", .{ ir.successResult(rt).?, root_c });
            } else {
                try self.print("    _zidl_family_{s}_evict(env, (void *)(intptr_t)ptr);\n", .{root_c});
            }
        }
    }

    /// Name of the unbox function to call for an entity-typed value of type
    /// `tr`: the plain `zidl_java_unbox` if no other entity interface in the
    /// spec widens to it, or the generated `zidl_java_unbox_as_<c_name>`
    /// dispatcher if some do (see `emitUnboxAsDispatcher`). Always returns
    /// an owned, allocator-freed string for uniform call-site handling.
    fn entityUnboxFnName(self: *JniBridgeGenerator, tr: ir.TypeRef) ![]u8 {
        return entityUnboxFnNameFor(self.alloc, self.opts, self.widening_targets, self.widening_candidates, resolveToNamedDecl(tr).interface);
    }

    /// Emits `zidl_java_unbox_as_<target_c>`: unboxes `obj`'s raw handle,
    /// then — if `obj`'s runtime class is one of `derived`'s concrete `*Impl`
    /// classes rather than `target` itself — converts it via the matching
    /// `<Derived>_as_<Target>` C ABI function. Falls back to the raw handle
    /// unconverted if `obj` is some other/unknown runtime type.
    /// Appends every base of `iface` (recursively, including cross-file
    /// ones), deduped against what's already in `out`. Used to widen the
    /// entity-widening dispatcher's target set beyond `entity_ifaces` itself
    /// — see the `emitSource` call site.
    fn collectBasesTransitively(self: *JniBridgeGenerator, iface: *const ir.Interface, out: *std.ArrayListUnmanaged(*const ir.Interface)) !void {
        for (iface.bases) |base| {
            if (base != .interface) continue;
            var already = false;
            for (out.items) |existing| {
                if (existing == base.interface) {
                    already = true;
                    break;
                }
            }
            if (!already) try out.append(self.alloc, base.interface);
            try self.collectBasesTransitively(base.interface, out);
        }
    }

    fn emitUnboxAsDispatcher(self: *JniBridgeGenerator, target: *const ir.Interface, derived: []const *const ir.Interface) !void {
        const target_c = try interface.prefixedCNameFromQualified(self.alloc, target.qualified_name, self.opts.type_prefix);
        defer self.alloc.free(target_c);
        try self.print(
            "static void *zidl_java_unbox_as_{s}(JNIEnv *env, jobject obj) {{\n" ++
                "    if (obj == NULL) return NULL;\n" ++
                "    void *raw = zidl_java_unbox(env, obj);\n",
            .{target_c},
        );
        for (derived, 0..) |d, i| {
            const dbin = try self.implBinaryClassName(d);
            defer self.alloc.free(dbin);

            // dcps.h's `<X>_as_<Y>` conversions only exist for *direct*
            // inheritance edges (e.g. `QueryCondition_as_Condition` doesn't
            // exist, only `QueryCondition_as_ReadCondition` +
            // `ReadCondition_as_Condition` do) — chain through whatever path
            // `findConversionPath` finds from `d` to `target`.
            var path = std.ArrayListUnmanaged(*const ir.Interface).empty;
            defer path.deinit(self.alloc);
            _ = try findConversionPath(self.alloc, d, target, &path);

            try self.print(
                "    {{ static jclass _k{[i]d} = NULL;\n" ++
                    "       if (_k{[i]d} == NULL) {{ jclass _l = (*env)->FindClass(env, \"{[dbin]s}\"); _k{[i]d} = (jclass)(*env)->NewGlobalRef(env, _l); (*env)->DeleteLocalRef(env, _l); }}\n" ++
                    "       if ((*env)->IsInstanceOf(env, obj, _k{[i]d})) {{\n" ++
                    "           void *_v{[i]d} = raw;\n",
                .{ .i = i, .dbin = dbin },
            );
            var from = d;
            for (path.items) |to| {
                const from_c = try interface.prefixedCNameFromQualified(self.alloc, from.qualified_name, self.opts.type_prefix);
                defer self.alloc.free(from_c);
                const to_c = try interface.prefixedCNameFromQualified(self.alloc, to.qualified_name, self.opts.type_prefix);
                defer self.alloc.free(to_c);
                try self.print(
                    "           _v{[i]d} = (void *){[fc]s}_as_{[tc]s}(_v{[i]d});\n",
                    .{ .i = i, .fc = from_c, .tc = to_c },
                );
                from = to;
            }
            try self.print("           return _v{[i]d};\n       }} }}\n", .{ .i = i });
        }
        try self.write("    return raw;\n");
        try self.write("}\n\n");
    }

    /// Emits the box-identity cache for `root` (`cacheRootOf`): `{handle,
    /// jweak}` nodes in buckets hashed on the handle (every live entity of
    /// the family is in it, and a listener callback boxes on every call)
    /// protected by one mutex, plus a lock-already-held lookup function
    /// every family member's box helper (see `emitBoxHelper`) consults
    /// before constructing a new object, and the `_evict` the retire
    /// observer calls (`emitRetireObserver`).
    /// Keyed directly on the raw `void *` handle with no per-view conversion
    /// needed — unlike the C++ backend, this file's `zidl_java_box_<c>`
    /// functions already take a bare `void *`, and `@shared_c_abi_box`
    /// guarantees that value is numerically identical across every view of
    /// the same object (see `interface.sharedCAbiBoxFamilyRoot`'s doc
    /// comment).
    ///
    /// `_lookup_locked` only ever removes a node for lock-holding-caller's
    /// own use, never inserts — insertion is a separate, deliberately
    /// distinct step (see `emitBoxHelper`'s double-checked-locking comment
    /// for why: a Java constructor can run arbitrary code, including
    /// re-entering this file's own native methods, so nothing holds the
    /// mutex across the `NewObject` call that constructs the object being
    /// inserted).
    /// The interface whose identity cache `iface`'s box helper uses: its
    /// family root when it shares one (`familyOf`), else itself.
    fn cacheRootOf(self: *JniBridgeGenerator, iface: *const ir.Interface) *const ir.Interface {
        const fam = self.familyOf(iface);
        return if (fam.size > 1) fam.root else iface;
    }

    /// Definitions every identity cache in this file uses, emitted once
    /// before them: the bucket hash, `zidl_java_mark_retired`, and the
    /// once-only registration of this file's retire observer
    /// (`ZIDL_JAVA_OBSERVE_RETIRE`, a no-op without `--handle-retire-hook`).
    fn emitCachePrelude(self: *JniBridgeGenerator) !void {
        try self.write(
            "/* Box-identity caches: one per entity interface, or one shared by a\n" ++
                " * `@shared_c_abi_box` family, hashed on the handle. */\n" ++
                "#define ZIDL_JAVA_CACHE_BUCKETS 64\n" ++
                "#define ZIDL_JAVA_CACHE_BUCKET(h) ((unsigned)(((uintptr_t)(h) >> 4) % ZIDL_JAVA_CACHE_BUCKETS))\n" ++
                "#ifndef ZIDL_JAVA_MAYBE_UNUSED\n" ++
                "#if defined(__GNUC__) || defined(__clang__)\n" ++
                "#define ZIDL_JAVA_MAYBE_UNUSED __attribute__((unused))\n" ++
                "#else\n" ++
                "#define ZIDL_JAVA_MAYBE_UNUSED\n" ++
                "#endif\n" ++
                "#endif\n" ++
                "\n" ++
                "/* Zeroes a wrapper's ptr_, after which its methods return without\n" ++
                " * reaching the provider (see the generated *Impl classes). */\n" ++
                "static ZIDL_JAVA_MAYBE_UNUSED void zidl_java_mark_retired(JNIEnv *env, jobject obj) {\n" ++
                "    jclass cls = (*env)->GetObjectClass(env, obj);\n" ++
                "    jfieldID fid = (*env)->GetFieldID(env, cls, \"ptr_\", \"J\");\n" ++
                "    if (fid == NULL) (*env)->ExceptionClear(env);\n" ++
                "    else (*env)->SetLongField(env, obj, fid, 0);\n" ++
                "    (*env)->DeleteLocalRef(env, cls);\n" ++
                "}\n\n",
        );
        if (self.opts.handle_retire_query.len > 0)
            try self.print("extern int {s}(void *handle);\n#define ZIDL_JAVA_HANDLE_RETIRED(h) {s}(h)\n", .{ self.opts.handle_retire_query, self.opts.handle_retire_query });
        // A listener bridge's failure: `reason` 1 when the listener threw, 2
        // when its arguments could not be built. Clears the pending
        // exception, which must not reach the provider, and reports it, or
        // without a report function prints it.
        const report = self.opts.listener_failure_report;
        if (report.len > 0) {
            try self.print(
                "extern _Bool {[r]s}(int reason);\n" ++
                    "static ZIDL_JAVA_MAYBE_UNUSED void zidl_java_callback_failed(JNIEnv *env, int reason) {{\n" ++
                    "    if (!(*env)->ExceptionCheck(env)) return;\n" ++
                    "    (*env)->ExceptionClear(env);\n" ++
                    "    (void){[r]s}(reason);\n" ++
                    "}}\n",
                .{ .r = report },
            );
        } else {
            try self.write(
                "static ZIDL_JAVA_MAYBE_UNUSED void zidl_java_callback_failed(JNIEnv *env, int reason) {\n" ++
                    "    (void)reason;\n" ++
                    "    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionDescribe(env); (*env)->ExceptionClear(env); }\n" ++
                    "}\n",
            );
        }
        const hook = self.opts.handle_retire_hook;
        if (hook.len == 0) {
            try self.write("#define ZIDL_JAVA_OBSERVE_RETIRE() ((void)0)\n\n");
            return;
        }
        try self.print(
            "/* Handle-retire hook (docs/design/handle-lifetime.md in zidl): the\n" ++
                " * provider reports each entity handle it frees, before the address can\n" ++
                " * name another object. The first use of any cache in this file\n" ++
                " * registers the observer, defined after the caches. Without it,\n" ++
                " * wrappers of freed handles would keep calling into them, so a failed\n" ++
                " * registration stops the program rather than hand any out. */\n" ++
                "#include <stdio.h>\n" ++
                "extern int {[h]s}_observe(void (*fn)(void *ctx, void *handle), void *ctx);\n" ++
                "static void _zidl_java_on_handle_retired(void *ctx, void *handle);\n" ++
                "static pthread_once_t _zidl_java_retire_once = PTHREAD_ONCE_INIT;\n" ++
                "static ZIDL_JAVA_MAYBE_UNUSED void _zidl_java_retire_register(void) {{\n" ++
                "    if ({[h]s}_observe(_zidl_java_on_handle_retired, NULL) != 0) {{\n" ++
                "        fputs(\"zidl: {[h]s}_observe failed\\n\", stderr);\n" ++
                "        abort();\n" ++
                "    }}\n" ++
                "}}\n" ++
                "#define ZIDL_JAVA_OBSERVE_RETIRE() pthread_once(&_zidl_java_retire_once, _zidl_java_retire_register)\n\n",
            .{ .h = hook },
        );
    }

    /// With `--handle-retire-hook`: the observer, evicting a retired handle
    /// from every cache in this file. It runs on whatever thread the provider
    /// frees the handle on, attaching it to the JVM if needed, and takes only
    /// the caches' own locks. Never unregistered: a JNI library stays loaded.
    fn emitRetireObserver(self: *JniBridgeGenerator, roots: []const *const ir.Interface) !void {
        if (self.opts.handle_retire_hook.len == 0) return;
        try self.write(
            "static void _zidl_java_on_handle_retired(void *ctx, void *handle) {\n" ++
                "    (void)ctx;\n" ++
                "    JNIEnv *env = zidl_java_get_env();\n" ++
                "    if (env == NULL) return;\n",
        );
        for (roots) |root| {
            const root_c = try interface.prefixedCNameFromQualified(self.alloc, root.qualified_name, self.opts.type_prefix);
            defer self.alloc.free(root_c);
            try self.print("    _zidl_family_{s}_evict(env, handle);\n", .{root_c});
        }
        try self.write("}\n\n");
    }

    fn emitSharedFamilyCache(self: *JniBridgeGenerator, root: *const ir.Interface) !void {
        const root_c = try interface.prefixedCNameFromQualified(self.alloc, root.qualified_name, self.opts.type_prefix);
        defer self.alloc.free(root_c);
        const query = if (self.opts.handle_retire_query.len > 0)
            try std.fmt.allocPrint(self.alloc, "    if (ZIDL_JAVA_HANDLE_RETIRED(handle)) {{\n" ++
                "        pthread_mutex_unlock(&_zidl_family_{[r]s}_mtx);\n" ++
                "        zidl_java_mark_retired(env, obj);\n" ++
                "        (*env)->DeleteLocalRef(env, cls);\n" ++
                "        return;\n" ++
                "    }}\n", .{ .r = root_c })
        else
            try self.alloc.dupe(u8, "");
        defer self.alloc.free(query);
        try self.print(
            "/* Box-identity cache for {[q]s} and every interface sharing its box. */\n" ++
                "typedef struct _zidl_family_{[r]s}_node {{\n" ++
                "    void *handle;\n" ++
                "    jweak ref;\n" ++
                "    struct _zidl_family_{[r]s}_node *next;\n" ++
                "}} _zidl_family_{[r]s}_node;\n" ++
                "static pthread_mutex_t _zidl_family_{[r]s}_mtx = PTHREAD_MUTEX_INITIALIZER;\n" ++
                "static _zidl_family_{[r]s}_node *_zidl_family_{[r]s}_buckets[ZIDL_JAVA_CACHE_BUCKETS];\n" ++
                "\n" ++
                "/* Caller must hold _zidl_family_{[r]s}_mtx. Returns a NEW LOCAL ref to\n" ++
                " * the live object cached for `handle` that is an instance of `want`, or\n" ++
                " * NULL. A handle can have several live objects: one boxed as a base\n" ++
                " * interface and later one as a derived one, or, without a handle-retire\n" ++
                " * hook, a destroyed entity's whose address now names an object of\n" ++
                " * another type. All stay cached, so the hook can retire every one.\n" ++
                " * Reclaims every node in the bucket whose object Java has collected. */\n" ++
                "static jobject _zidl_family_{[r]s}_lookup_locked(JNIEnv *env, void *handle, jclass want) {{\n" ++
                "    _zidl_family_{[r]s}_node **pp = &_zidl_family_{[r]s}_buckets[ZIDL_JAVA_CACHE_BUCKET(handle)];\n" ++
                "    while (*pp != NULL) {{\n" ++
                "        _zidl_family_{[r]s}_node *n = *pp;\n" ++
                "        jobject local = (*env)->NewLocalRef(env, n->ref);\n" ++
                "        if (local == NULL) {{\n" ++
                "            *pp = n->next;\n" ++
                "            (*env)->DeleteWeakGlobalRef(env, n->ref);\n" ++
                "            free(n);\n" ++
                "            continue;\n" ++
                "        }}\n" ++
                "        if (n->handle == handle && (*env)->IsInstanceOf(env, local, want)) return local;\n" ++
                "        (*env)->DeleteLocalRef(env, local);\n" ++
                "        pp = &n->next;\n" ++
                "    }}\n" ++
                "    return NULL;\n" ++
                "}}\n" ++
                "\n" ++
                "/* Caller must hold _zidl_family_{[r]s}_mtx and must already have\n" ++
                " * re-checked _lookup_locked found nothing since `obj` was\n" ++
                " * constructed (double-checked locking). */\n" ++
                "static void _zidl_family_{[r]s}_insert_locked(JNIEnv *env, void *handle, jobject obj) {{\n" ++
                "    _zidl_family_{[r]s}_node *n = (_zidl_family_{[r]s}_node *)malloc(sizeof(_zidl_family_{[r]s}_node));\n" ++
                "    if (n == NULL) return; /* best-effort: OOM just means no caching for this handle */\n" ++
                "    _zidl_family_{[r]s}_node **head = &_zidl_family_{[r]s}_buckets[ZIDL_JAVA_CACHE_BUCKET(handle)];\n" ++
                "    n->handle = handle;\n" ++
                "    n->ref = (*env)->NewWeakGlobalRef(env, obj);\n" ++
                "    n->next = *head;\n" ++
                "    *head = n;\n" ++
                "}}\n" ++
                "\n" ++
                "/* Drops every node for `handle` and marks each live object retired\n" ++
                " * (ptr_ = 0), for the handle-retire observer: the provider freed the\n" ++
                " * handle, so no wrapper of it may reach it again. */\n" ++
                "static ZIDL_JAVA_MAYBE_UNUSED void _zidl_family_{[r]s}_evict(JNIEnv *env, void *handle) {{\n" ++
                "    _zidl_family_{[r]s}_node *gone = NULL;\n" ++
                "    _zidl_family_{[r]s}_node **pp = &_zidl_family_{[r]s}_buckets[ZIDL_JAVA_CACHE_BUCKET(handle)];\n" ++
                "    pthread_mutex_lock(&_zidl_family_{[r]s}_mtx);\n" ++
                "    while (*pp != NULL) {{\n" ++
                "        _zidl_family_{[r]s}_node *n = *pp;\n" ++
                "        if (n->handle == handle) {{\n" ++
                "            *pp = n->next;\n" ++
                "            n->next = gone;\n" ++
                "            gone = n;\n" ++
                "            continue;\n" ++
                "        }}\n" ++
                "        pp = &n->next;\n" ++
                "    }}\n" ++
                "    pthread_mutex_unlock(&_zidl_family_{[r]s}_mtx);\n" ++
                "    while (gone != NULL) {{\n" ++
                "        _zidl_family_{[r]s}_node *n = gone;\n" ++
                "        gone = n->next;\n" ++
                "        jobject obj = (*env)->NewLocalRef(env, n->ref);\n" ++
                "        (*env)->DeleteWeakGlobalRef(env, n->ref);\n" ++
                "        free(n);\n" ++
                "        if (obj != NULL) {{\n" ++
                "            zidl_java_mark_retired(env, obj);\n" ++
                "            (*env)->DeleteLocalRef(env, obj);\n" ++
                "        }}\n" ++
                "    }}\n" ++
                "}}\n" ++
                "\n" ++
                "/* Registers `obj` as the cached identity for `handle`, for hand-written\n" ++
                " * glue that constructs a Java wrapper directly instead of going through\n" ++
                " * zidl_java_box_<c_name> -- e.g. an app-instantiated type with no\n" ++
                " * factory operation, so nothing in generated code ever calls box for it\n" ++
                " * (GuardCondition is a real example: see zzdds's docs/roadmap.md). If a\n" ++
                " * still-live registration of `obj`'s class for the same handle already\n" ++
                " * exists, `obj` is simply not registered (one of another class is\n" ++
                " * kept beside it) -- the caller's own `obj`\n" ++
                " * reference remains perfectly valid to use either way; this only\n" ++
                " * affects what FUTURE zidl_java_box_* / lookup calls for this handle\n" ++
                " * see, and a type with no factory operation to race against never\n" ++
                " * hits that case in practice. Non-static and forward-declared nowhere\n" ++
                " * in this file on purpose: the only expected callers are hand-written,\n" ++
                " * in a different translation unit within the same linked library,\n" ++
                " * which must declare it `extern` themselves. */\n" ++
                "void _zidl_family_{[r]s}_register_external(JNIEnv *env, void *handle, jobject obj) {{\n" ++
                "    if (handle == NULL || obj == NULL) return;\n" ++
                "    ZIDL_JAVA_OBSERVE_RETIRE();\n" ++
                "    jclass cls = (*env)->GetObjectClass(env, obj);\n" ++
                "    pthread_mutex_lock(&_zidl_family_{[r]s}_mtx);\n" ++
                "{[query]s}" ++
                "    jobject existing = _zidl_family_{[r]s}_lookup_locked(env, handle, cls);\n" ++
                "    if (existing == NULL) _zidl_family_{[r]s}_insert_locked(env, handle, obj);\n" ++
                "    pthread_mutex_unlock(&_zidl_family_{[r]s}_mtx);\n" ++
                "    if (existing != NULL) (*env)->DeleteLocalRef(env, existing);\n" ++
                "    (*env)->DeleteLocalRef(env, cls);\n" ++
                "}}\n\n",
            .{ .q = root.qualified_name, .r = root_c, .query = query },
        );
    }

    /// Emits the `zidl_java_box_<c_name>` helper that constructs a new
    /// `<c_name>Impl` Java object wrapping a native entity handle, caching
    /// the resolved `jclass`/`jmethodID` in function-local statics (benign
    /// race: `FindClass`/`GetMethodID` are idempotent, so a redundant lookup
    /// from a concurrent first call is harmless).
    ///
    /// For an interface belonging to a multi-member family (`familyOf`), a
    /// found identity is returned as-is (not re-typed) if it implements this
    /// interface's Java interface, which a cached derived object does — no
    /// analog of the C++ backend's `dynamic_pointer_cast` recovery is needed
    /// here. A cached object that does not implement it is another live
    /// wrapper of the handle (boxed as a base interface), or one of a
    /// destroyed entity whose address was reused for another type (without
    /// the retire hook nothing evicts it). JNI does not type-check a native
    /// method's returned `jobject`, so handing it out would surface only at the
    /// caller's first interface call, as `IncompatibleClassChangeError`. The
    /// lookup skips it, and a fresh object is cached beside it.
    fn emitBoxHelper(self: *JniBridgeGenerator, iface: *const ir.Interface, c_name: []const u8) !void {
        const bin_class = try self.implBinaryClassName(iface);
        defer self.alloc.free(bin_class);
        const root_c = try interface.prefixedCNameFromQualified(self.alloc, self.cacheRootOf(iface).qualified_name, self.opts.type_prefix);
        defer self.alloc.free(root_c);
        // The Java interface, not the `*Impl` class: Impl classes do not
        // extend each other, so boxing as the root must still accept a cached
        // object of a derived Impl.
        const iface_bin = try dataTypeBinaryClassName(self.alloc, self.opts, self.stem_class, self.cross_file, iface.qualified_name);
        defer self.alloc.free(iface_bin);
        const query_lookup = if (self.opts.handle_retire_query.len > 0)
            try std.fmt.allocPrint(self.alloc, "    if (ZIDL_JAVA_HANDLE_RETIRED(handle)) {{\n" ++
                "        pthread_mutex_unlock(&_zidl_family_{[r]s}_mtx);\n" ++
                "        return NULL;\n" ++
                "    }}\n", .{ .r = root_c })
        else
            try self.alloc.dupe(u8, "");
        defer self.alloc.free(query_lookup);
        const query_insert = if (self.opts.handle_retire_query.len > 0)
            try std.fmt.allocPrint(self.alloc, "    if (ZIDL_JAVA_HANDLE_RETIRED(handle)) {{\n" ++
                "        pthread_mutex_unlock(&_zidl_family_{[r]s}_mtx);\n" ++
                "        zidl_java_mark_retired(env, obj);\n" ++
                "        (*env)->DeleteLocalRef(env, obj);\n" ++
                "        return NULL;\n" ++
                "    }}\n", .{ .r = root_c })
        else
            try self.alloc.dupe(u8, "");
        defer self.alloc.free(query_insert);
        try self.print(
            "jobject zidl_java_box_{[c]s}(JNIEnv *env, void *handle) {{\n" ++
                "    static jclass cls = NULL;\n" ++
                "    static jclass want = NULL;\n" ++
                "    static jmethodID ctor = NULL;\n" ++
                "    if (handle == NULL) return NULL;\n" ++
                "    ZIDL_JAVA_OBSERVE_RETIRE();\n" ++
                "    if (want == NULL) {{\n" ++
                "        jclass local = (*env)->FindClass(env, \"{[iface]s}\");\n" ++
                "        if (local == NULL) return NULL;\n" ++
                "        want = (jclass)(*env)->NewGlobalRef(env, local);\n" ++
                "        (*env)->DeleteLocalRef(env, local);\n" ++
                "    }}\n" ++
                "    pthread_mutex_lock(&_zidl_family_{[r]s}_mtx);\n" ++
                "{[query_lookup]s}" ++
                "    jobject cached = _zidl_family_{[r]s}_lookup_locked(env, handle, want);\n" ++
                "    pthread_mutex_unlock(&_zidl_family_{[r]s}_mtx);\n" ++
                "    if (cached != NULL) return cached;\n" ++
                "    if (cls == NULL) {{\n" ++
                "        jclass local = (*env)->FindClass(env, \"{[bin]s}\");\n" ++
                "        if (local == NULL) return NULL;\n" ++
                "        cls = (jclass)(*env)->NewGlobalRef(env, local);\n" ++
                "        (*env)->DeleteLocalRef(env, local);\n" ++
                "        ctor = (*env)->GetMethodID(env, cls, \"<init>\", \"(J)V\");\n" ++
                "    }}\n" ++
                "    jobject obj = (*env)->NewObject(env, cls, ctor, (jlong)(intptr_t)handle);\n" ++
                "    if (obj == NULL) return NULL;\n" ++
                "    pthread_mutex_lock(&_zidl_family_{[r]s}_mtx);\n" ++
                "{[query_insert]s}" ++
                "    {{\n" ++
                "        jobject winner = _zidl_family_{[r]s}_lookup_locked(env, handle, want);\n" ++
                "        if (winner != NULL) {{\n" ++
                "            pthread_mutex_unlock(&_zidl_family_{[r]s}_mtx);\n" ++
                "            (*env)->DeleteLocalRef(env, obj);\n" ++
                "            return winner;\n" ++
                "        }}\n" ++
                "    }}\n" ++
                "    _zidl_family_{[r]s}_insert_locked(env, handle, obj);\n" ++
                "    pthread_mutex_unlock(&_zidl_family_{[r]s}_mtx);\n" ++
                "    return obj;\n" ++
                "}}\n\n",
            .{ .c = c_name, .iface = iface_bin, .r = root_c, .bin = bin_class, .query_lookup = query_lookup, .query_insert = query_insert },
        );
    }

    /// Emits `<c_name>_box_as_most_derived` iff `iface` has any known
    /// derived sibling in `self.all_entity_ifaces` — unconditionally, once
    /// per entity interface (mirrors `emitBoxHelper`'s own unconditional
    /// per-entity emission), *not* only when a sequence-of-`iface` happens
    /// to exist. Without this, only `WaitSet::wait()`-style sequence returns
    /// got most-derived resolution; a bare single-value return or attribute
    /// of the same interface type (`StatusCondition::get_entity()`, which
    /// returns a plain `Entity`) boxed via `zidl_java_box_<C>` directly
    /// instead — a real bug, not just an inconsistency: the shared
    /// box-identity cache (`emitBoxHelper`, above) returns whatever object
    /// *first* got cached for a handle, verbatim, from every family
    /// member's own box helper — so if the generic root's box helper ever
    /// ran first for a handle that's really a more-derived type, a later
    /// caller expecting (and casting to) that specific type gets a
    /// `ClassCastException`, since Java has no way to "recover" a
    /// more-derived object from an already-constructed, unrelated generic
    /// one the way `dynamic_pointer_cast` can in C++. Resolving the real
    /// type *before* ever touching the box helper (exactly like the
    /// sequence path already did) means the family's shared cache only ever
    /// gets populated with the correctly-specific object in the first
    /// place, for every path that can reach a given handle, not just this
    /// one — see `mostDerivedBoxFnName`'s own doc comment for the full
    /// reasoning, and its (identical) `derived` computation for why this is
    /// unconditional rather than only-when-actually-needed: cheap to check,
    /// and the alternative (some call site skips the cascade because a
    /// pre-scan missed it) is exactly the bug this closes.
    fn emitMostDerivedDispatcherIfNeeded(self: *JniBridgeGenerator, iface: *const ir.Interface, c_name: []const u8) !void {
        var derived = try collectDerivedSiblings(self.alloc, self.all_entity_ifaces, iface);
        defer derived.deinit(self.alloc);
        if (derived.items.len == 0) return;
        try emitBoxAsMostDerived(self.alloc, self.opts, self.out, c_name, iface, derived.items);
    }

    /// Distinct cross-file types referenced (as a param, return, or attr
    /// type — anywhere `emitJniBridgeOp`/`emitListenerParamPrep` would need
    /// their marshaling machinery) across every local entity interface's
    /// flattened ops/attrs. See `collectCrossFileReferences`.
    const CrossFileReferences = struct {
        entities: std.ArrayListUnmanaged(*const ir.Interface) = .empty,
        structs: std.ArrayListUnmanaged(ir.TypeDecl) = .empty,
        /// Bare named-sequence-typedef params (`StringSeq`, …) — handled by
        /// `SeqParamMarshalGenerator`, kept separate from `structs` since
        /// they're keyed/emitted differently (see `collectCrossFileReferences`).
        seqs: std.ArrayListUnmanaged(ir.TypeDecl) = .empty,
        listeners: std.ArrayListUnmanaged(*const ir.Interface) = .empty,

        fn deinit(self: *CrossFileReferences, alloc: std.mem.Allocator) void {
            self.entities.deinit(alloc);
            self.structs.deinit(alloc);
            self.seqs.deinit(alloc);
            self.listeners.deinit(alloc);
        }
    };

    /// Walks every op/attr (including inherited, via `collectMembers`) of
    /// every interface in `local_entity_ifaces` — both param and
    /// return/attr types — bucketing each distinct cross-file (not itself in
    /// `local_entity_ifaces`) entity/struct/listener reference found. See the
    /// `emitSource` call site for why these need `extern` forward
    /// declarations: dcps.idl's own (now non-`static`) box helper / struct
    /// marshaling / listener trampoline definitions are a *separate*
    /// translation unit this file doesn't otherwise see a declaration for.
    fn collectCrossFileReferences(
        self: *JniBridgeGenerator,
        local_entity_ifaces: []const *const ir.Interface,
        out: *CrossFileReferences,
    ) !void {
        const isLocalIface = struct {
            fn call(ifaces: []const *const ir.Interface, target: *const ir.Interface) bool {
                for (ifaces) |i| if (i == target) return true;
                return false;
            }
        }.call;
        for (local_entity_ifaces) |iface| {
            var ops = std.ArrayListUnmanaged(ir.Operation).empty;
            defer ops.deinit(self.alloc);
            var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
            defer attrs.deinit(self.alloc);
            try self.collectMembers(iface, &ops, &attrs);

            var candidates = std.ArrayListUnmanaged(ir.TypeRef).empty;
            defer candidates.deinit(self.alloc);
            for (ops.items) |op| {
                if (op.return_type) |rt| try candidates.append(self.alloc, rt);
                for (op.params) |p| try candidates.append(self.alloc, p.type_ref);
            }
            for (attrs.items) |attr| try candidates.append(self.alloc, attr.type_ref);

            for (candidates.items) |tr| {
                switch (classifyTypeRef(tr)) {
                    .entity => {
                        const target = resolveToNamedDecl(tr).interface;
                        if (isLocalIface(local_entity_ifaces, target)) continue;
                        if (isLocalIface(out.entities.items, target)) continue;
                        try out.entities.append(self.alloc, target);
                    },
                    .callback => {
                        const target = resolveToNamedDecl(tr).interface;
                        if (isLocalIface(local_entity_ifaces, target)) continue; // never true (callbacks aren't entities), kept for symmetry
                        if (self.cross_file.lookup(target.qualified_name) == null) continue;
                        if (isLocalIface(out.listeners.items, target)) continue;
                        try out.listeners.append(self.alloc, target);
                    },
                    .value_struct => switch (resolveMemberShape(tr)) {
                        .seq_scalar, .seq_string, .seq_struct => {
                            // A bare named-sequence-typedef param
                            // (`StringSeq`, `InstanceHandleSeq`, …, and —
                            // since `SeqParamMarshalGenerator` was extended
                            // to support sequence-of-plain-struct and
                            // sequence-of-sequence elements too —
                            // `seq_struct`-shaped ones like `OctetSeqSeq`/
                            // `SampleInfoSeq`) — handled by
                            // `SeqParamMarshalGenerator`, keyed by the
                            // typedef's OWN qualified name (not resolved
                            // further into the anonymous `.sequence` it
                            // aliases, which has no name of its own — unlike
                            // the struct case below, there's no chain to
                            // walk through here). An anonymous inline
                            // `sequence<T>` param (no typedef) never gets
                            // real marshaling generated for it either way
                            // (see `paramIsSupportedValueStruct`), so skip it.
                            const td = switch (tr) {
                                .named => |t| t,
                                else => continue,
                            };
                            if (self.cross_file.lookup(ir.typeDeclQualifiedName(td)) == null) continue;
                            var already = false;
                            for (out.seqs.items) |existing| {
                                if (std.mem.eql(u8, ir.typeDeclQualifiedName(existing), ir.typeDeclQualifiedName(td))) {
                                    already = true;
                                    break;
                                }
                            }
                            if (!already) try out.seqs.append(self.alloc, td);
                        },
                        else => {
                            // An honest struct/enum/etc — or an anonymous
                            // sequence/fixed_pt/map that never gets real JNI
                            // marshaling generated for it anyway (see
                            // `paramIsSupportedValueStruct`/`opIsJniSupported`),
                            // so skip via the non-panicking resolver.
                            const td = tryResolveToNamedDecl(tr) orelse continue;
                            if (self.cross_file.lookup(ir.typeDeclQualifiedName(td)) == null) continue;
                            var already = false;
                            for (out.structs.items) |existing| {
                                if (std.mem.eql(u8, ir.typeDeclQualifiedName(existing), ir.typeDeclQualifiedName(td))) {
                                    already = true;
                                    break;
                                }
                            }
                            if (!already) try out.structs.append(self.alloc, td);
                        },
                    },
                    else => {},
                }
            }
        }
    }

    /// `extern`-declares every `zidl_java_cb_<ListenerC>_<op>` trampoline
    /// function `iface` (a cross-file `@callback` interface) has — matching
    /// `emitTrampoline`'s real signature exactly, since `emitListenerParamPrep`
    /// assigns these directly into a C listener struct's function-pointer
    /// fields (a mismatched signature would be undefined behavior, not just
    /// a link error).
    fn emitTrampolineExternDecls(self: *JniBridgeGenerator, iface: *const ir.Interface) !void {
        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
        defer attrs.deinit(self.alloc);
        try self.collectMembers(iface, &ops, &attrs);
        const listener_c = try interface.prefixedCNameFromQualified(self.alloc, iface.qualified_name, self.opts.type_prefix);
        defer self.alloc.free(listener_c);
        for (ops.items) |op| {
            try self.print("extern void zidl_java_cb_{[lc]s}_{[op]s}(", .{ .lc = listener_c, .op = op.name });
            for (op.params) |p| {
                const pc = try self.paramTypeC(p);
                defer self.alloc.free(pc);
                try self.print("{s} {s}, ", .{ pc, p.name });
            }
            try self.write("void *listener_data);\n");
        }
    }

    /// JNI binary class name (slash-separated) for the concrete `*Impl` class
    /// implementing IDL `interface iface`, e.g. `"com/example/DDS_TopicImpl"`.
    /// If `iface` is a cross-file import (see `CrossFileResolver`), uses the
    /// *declaring* file's Java package instead of this file's own — e.g. a
    /// `DDS::DomainParticipant` referenced from a file that imports dcps.idl
    /// resolves against dcps.idl's own package, not the current file's.
    /// (Entity `*Impl` classes are always flat/unqualified by stem class —
    /// unlike data types and interface *types*, they were never nested under
    /// one, so no `CrossFileResolver.Entry.stem_class` is needed here.)
    fn implBinaryClassName(self: *JniBridgeGenerator, iface: *const ir.Interface) ![]u8 {
        const entry = self.cross_file.lookup(iface.qualified_name);
        const package = if (entry) |e| e.package else self.opts.java_package;
        if (package.len == 0) {
            return std.fmt.allocPrint(self.alloc, "{s}{s}Impl", .{ self.opts.type_prefix, iface.name });
        }
        const pkg_path = try self.alloc.dupe(u8, package);
        defer self.alloc.free(pkg_path);
        for (pkg_path) |*ch| if (ch.* == '.') {
            ch.* = '/';
        };
        return std.fmt.allocPrint(self.alloc, "{s}/{s}{s}Impl", .{ pkg_path, self.opts.type_prefix, iface.name });
    }

    /// Emits one `zidl_java_cb_<ListenerCName>_<op>` native trampoline per
    /// callback method of a `@callback` (listener) interface. Each matches
    /// the real C ABI listener struct's function-pointer field exactly:
    /// `(EntityHandle, [const StatusStruct *,] void *listener_data)` — see
    /// `dcps.h`'s `DDS_FooListener` structs. Fired from arbitrary native
    /// threads (RTPS internals, not just JVM-created ones), so each
    /// trampoline resolves its own `JNIEnv*` via `zidl_java_get_env`.
    fn emitListenerTrampolines(self: *JniBridgeGenerator, iface: *const ir.Interface) !void {
        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
        defer attrs.deinit(self.alloc);
        try self.collectMembers(iface, &ops, &attrs);

        const listener_c = try interface.prefixedCNameFromQualified(self.alloc, iface.qualified_name, self.opts.type_prefix);
        defer self.alloc.free(listener_c);

        for (ops.items) |op| try self.emitTrampoline(listener_c, &op);
    }

    /// Generic over arbitrary callback param shapes — most dcps.idl listener
    /// ops are `(in EntityIface e[, in StatusStruct status])`, but a
    /// zzdds-extension listener is free to declare whatever it wants (e.g.
    /// zzdds.idl's `on_reliable_reader_ready(in InstanceHandle_t, in
    /// boolean)` — two scalars, no entity at all).
    fn emitTrampoline(self: *JniBridgeGenerator, listener_c: []const u8, op: *const ir.Operation) !void {
        try self.print("void zidl_java_cb_{[lc]s}_{[op]s}(", .{ .lc = listener_c, .op = op.name });
        for (op.params, 0..) |p, i| {
            if (i > 0) try self.write(", ");
            const pc = try self.paramTypeC(p);
            defer self.alloc.free(pc);
            try self.print("{s} p{d}", .{ pc, i });
        }
        if (op.params.len > 0) try self.write(", ");
        try self.write("void *listener_data) {\n");
        try self.write("    zidl_java_listener_ctx *ctx = (zidl_java_listener_ctx *)listener_data;\n");
        try self.write("    JNIEnv *env = zidl_java_get_env();\n");
        const report = self.opts.listener_failure_report;
        if (report.len > 0)
            try self.print("    if (env == NULL) {{ (void){s}(2); return; }}\n", .{report})
        else
            try self.write("    if (env == NULL) return;\n");

        // A native thread can call a listener any number of times without
        // returning to Java: each call frees its own local references.
        try self.print("    if ((*env)->PushLocalFrame(env, {d}) < 0) {{ zidl_java_callback_failed(env, 2); return; }}\n", .{16 + op.params.len * 3});

        var descriptor = std.ArrayList(u8).empty;
        defer descriptor.deinit(self.alloc);
        try descriptor.appendSlice(self.alloc, "(");

        for (op.params, 0..) |p, i| {
            switch (classifyTypeRef(p.type_ref)) {
                .entity => {
                    const ec = try self.typeRefToC(p.type_ref);
                    defer self.alloc.free(ec);
                    const ebin = try dataTypeBinaryClassName(self.alloc, self.opts, self.stem_class, self.cross_file, ir.typeDeclQualifiedName(resolveToNamedDecl(p.type_ref)));
                    defer self.alloc.free(ebin);
                    try self.print("    jobject _a{d} = zidl_java_box_{s}(env, p{d});\n", .{ i, ec, i });
                    if (self.opts.handle_retire_query.len > 0)
                        try self.print("    if (p{d} != NULL && _a{d} == NULL) {{ zidl_java_callback_failed(env, 2); (*env)->PopLocalFrame(env, NULL); return; }}\n", .{ i, i });
                    const _d0 = try std.fmt.allocPrint(self.alloc, "L{s};", .{ebin});
                    defer self.alloc.free(_d0);
                    try descriptor.appendSlice(self.alloc, _d0);
                },
                .value_struct => {
                    const sc = try self.typeRefToC(p.type_ref);
                    defer self.alloc.free(sc);
                    const sbin = try dataTypeBinaryClassName(self.alloc, self.opts, self.stem_class, self.cross_file, ir.typeDeclQualifiedName(resolveToNamedDecl(p.type_ref)));
                    defer self.alloc.free(sbin);
                    // Each step only after the last succeeded: none may run
                    // with an exception pending (checked below).
                    try self.print(
                        "    jclass _c{[i]d} = (*env)->FindClass(env, \"{[sbin]s}\");\n" ++
                            "    jmethodID _ctor{[i]d} = _c{[i]d} != NULL ? (*env)->GetMethodID(env, _c{[i]d}, \"<init>\", \"()V\") : NULL;\n" ++
                            "    jobject _a{[i]d} = _ctor{[i]d} != NULL ? (*env)->NewObject(env, _c{[i]d}, _ctor{[i]d}) : NULL;\n" ++
                            "    if (_a{[i]d} != NULL) {[sc]s}_fill_java(env, p{[i]d}, _a{[i]d});\n",
                        .{ .i = i, .sbin = sbin, .sc = sc },
                    );
                    const _d1 = try std.fmt.allocPrint(self.alloc, "L{s};", .{sbin});
                    defer self.alloc.free(_d1);
                    try descriptor.appendSlice(self.alloc, _d1);
                },
                .string => {
                    try self.print("    jobject _a{d} = zidl_java_from_utf8(env, p{d});\n", .{ i, i });
                    try descriptor.appendSlice(self.alloc, "Ljava/lang/String;");
                },
                .scalar => if (isBareEnum(p.type_ref)) {
                    // A Java enum object, from the C value by `valueOf(int)`.
                    const ebin = try dataTypeBinaryClassName(self.alloc, self.opts, self.stem_class, self.cross_file, ir.typeDeclQualifiedName(resolveToNamedDecl(p.type_ref)));
                    defer self.alloc.free(ebin);
                    try self.print(
                        "    jclass _c{[i]d} = (*env)->FindClass(env, \"{[bin]s}\");\n" ++
                            "    jmethodID _vo{[i]d} = _c{[i]d} != NULL ? (*env)->GetStaticMethodID(env, _c{[i]d}, \"valueOf\", \"(I)L{[bin]s};\") : NULL;\n" ++
                            "    jobject _a{[i]d} = _vo{[i]d} != NULL ? (*env)->CallStaticObjectMethod(env, _c{[i]d}, _vo{[i]d}, (jint)p{[i]d}) : NULL;\n",
                        .{ .i = i, .bin = ebin },
                    );
                    const d = try std.fmt.allocPrint(self.alloc, "L{s};", .{ebin});
                    defer self.alloc.free(d);
                    try descriptor.appendSlice(self.alloc, d);
                } else if (cdr_skip.resolveAlias(p.type_ref) == .named) {
                    // A bitmask: its `int` or `long` storage.
                    const jt = jniType(p.type_ref);
                    try self.print("    {s} _a{d} = ({s})p{d};\n", .{ jt, i, jt, i });
                    try descriptor.append(self.alloc, if (std.mem.eql(u8, jt, "jlong")) 'J' else 'I');
                } else {
                    const b = resolveScalarBase(p.type_ref);
                    try self.print("    {s} _a{d} = ({s})p{d};\n", .{ jniTypeForBase(b), i, jniTypeForBase(b), i });
                    try descriptor.append(self.alloc, jniTypeDescriptorChar(b));
                },
                .callback => return error.UnsupportedNestedListenerParam,
            }
            // A failed step leaves an exception pending, under which no
            // further JNI call may run: the listener is not called.
            if (classifyTypeRef(p.type_ref) != .scalar or isBareEnum(p.type_ref))
                try self.print("    if ((*env)->ExceptionCheck(env)) {{ zidl_java_callback_failed(env, 2); (*env)->PopLocalFrame(env, NULL); return; }}\n", .{});
        }
        try descriptor.appendSlice(self.alloc, ")V");

        try self.write("    jclass cls = (*env)->GetObjectClass(env, ctx->ref);\n");
        try self.print("    jmethodID mid = (*env)->GetMethodID(env, cls, \"{s}\", \"{s}\");\n", .{ op.name, descriptor.items });
        // The method lookup failed: the listener is not called.
        try self.print("    if (mid == NULL) {{ zidl_java_callback_failed(env, 2); (*env)->PopLocalFrame(env, NULL); return; }}\n", .{});
        try self.write("    (*env)->CallVoidMethod(env, ctx->ref, mid");
        for (op.params, 0..) |_, i| try self.print(", _a{d}", .{i});
        try self.write(");\n");
        try self.write("    zidl_java_callback_failed(env, 1);\n");
        try self.write("    (*env)->PopLocalFrame(env, NULL);\n");
        try self.write("}\n\n");
    }

    /// Emits the `set_listener`-style registration prep for a `.callback`
    /// param `p`: builds a (possibly NULL, if the Java caller passed null to
    /// clear the listener) native listener struct on the stack, wiring every
    /// callback slot to its `zidl_java_cb_<ListenerCName>_<op>` trampoline,
    /// `listener_data` to the Java listener object's one
    /// `zidl_java_listener_ctx` (holding a global ref to it, shared by all
    /// of its registrations and reference-counted per registration — so
    /// `listener_data` is also the object's identity to the middleware),
    /// and `release_listener_data` to
    /// `zidl_java_release_listener_data` — the generic hook zzdds's core
    /// calls exactly once, on its own, the moment this listener is replaced/
    /// cleared or its owning entity is destroyed (see that function's own
    /// doc comment). Releasing whatever listener *this* replaces is
    /// therefore not this function's (or any of this generator's) job
    /// anymore; the only remaining leak this generator itself guards
    /// against is a failed `@success_result` call, which registered nothing
    /// (a `create_*` provider releases a listener it does not install) — see
    /// `emitJniBridgeOp`.
    fn emitListenerParamPrep(self: *JniBridgeGenerator, p: *const ir.Parameter) !void {
        const iface = resolveToNamedDecl(p.type_ref).interface;
        const pc = try self.typeRefToC(p.type_ref);
        defer self.alloc.free(pc);

        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
        defer attrs.deinit(self.alloc);
        try self.collectMembers(iface, &ops, &attrs);

        try self.print(
            "    {[pc]s} _c_{[name]s}; const {[pc]s} *_p_{[name]s} = NULL;\n" ++
                "    if ({[name]s} != NULL) {{\n" ++
                "        memset(&_c_{[name]s}, 0, sizeof(_c_{[name]s}));\n" ++
                "        _c_{[name]s}.listener_data = zidl_java_listener_ctx_acquire(env, {[name]s});\n" ++
                "        _c_{[name]s}.release_listener_data = zidl_java_release_listener_data;\n" ++
                "        _c_{[name]s}.retain_listener_data = zidl_java_retain_listener_data;\n",
            .{ .pc = pc, .name = p.name },
        );
        for (ops.items) |op| {
            try self.print(
                "        _c_{[name]s}.{[op]s} = zidl_java_cb_{[pc]s}_{[op]s};\n",
                .{ .name = p.name, .op = op.name, .pc = pc },
            );
        }
        try self.print(
            "        _p_{[name]s} = &_c_{[name]s};\n" ++
                "    }}\n",
            .{ .name = p.name },
        );
    }

    const CallTarget = struct {
        c_name: []const u8,
        c_name_owned: ?[]u8,
        self_expr: []const u8,
        self_expr_owned: ?[]u8,

        fn deinit(self: CallTarget, alloc: std.mem.Allocator) void {
            if (self.c_name_owned) |n| alloc.free(n);
            if (self.self_expr_owned) |n| alloc.free(n);
        }
    };

    /// Resolves the C symbol name and `self` expression to call `op_name`
    /// on `iface`'s handle (available in the generated JNI function as the
    /// raw `(void *)(intptr_t)ptr`) — same-file case (the common one):
    /// `default_c_name` on the raw handle, unchanged. Cross-file inherited
    /// case: the *declaring* interface's own C name, on `self` converted to
    /// that type first via whatever chain of `<X>_as_<Y>` conversions
    /// `findConversionPath` finds. See `findDeclaringInterface`'s doc for
    /// why same-file inheritance doesn't need this (the real C ABI already
    /// re-exports the op under `iface`'s own name) but cross-file
    /// inheritance does — used both for the op actually being bridged
    /// (`emitJniBridgeOp`) and for a `set_listener`-shaped op's own
    /// `get_listener` call (`emitListenerParamPrep`'s callers), since that
    /// can *also* be inherited cross-file independently of whichever op is
    /// currently being generated.
    fn resolveCallTarget(self: *JniBridgeGenerator, iface: *const ir.Interface, default_c_name: []const u8, op_name: []const u8) !CallTarget {
        const not_needed = CallTarget{
            .c_name = default_c_name,
            .c_name_owned = null,
            .self_expr = "(void *)(intptr_t)ptr",
            .self_expr_owned = null,
        };
        const decl_iface = findDeclaringInterface(iface, op_name) orelse return not_needed;
        if (decl_iface == iface or self.cross_file.lookup(decl_iface.qualified_name) == null) return not_needed;

        const decl_c_name = try interface.prefixedCNameFromQualified(self.alloc, decl_iface.qualified_name, self.opts.type_prefix);
        errdefer self.alloc.free(decl_c_name);

        var path = std.ArrayListUnmanaged(*const ir.Interface).empty;
        defer path.deinit(self.alloc);
        _ = try findConversionPath(self.alloc, iface, decl_iface, &path);

        var expr = std.ArrayListUnmanaged(u8).empty;
        defer expr.deinit(self.alloc);
        try expr.appendSlice(self.alloc, "(void *)(intptr_t)ptr");
        var from = iface;
        for (path.items) |to| {
            const from_c = try interface.prefixedCNameFromQualified(self.alloc, from.qualified_name, self.opts.type_prefix);
            defer self.alloc.free(from_c);
            const to_c = try interface.prefixedCNameFromQualified(self.alloc, to.qualified_name, self.opts.type_prefix);
            defer self.alloc.free(to_c);
            const wrapped = try std.fmt.allocPrint(self.alloc, "{s}_as_{s}({s})", .{ from_c, to_c, expr.items });
            expr.clearRetainingCapacity();
            try expr.appendSlice(self.alloc, wrapped);
            self.alloc.free(wrapped);
            from = to;
        }
        const self_expr_owned = try expr.toOwnedSlice(self.alloc);
        return .{
            .c_name = decl_c_name,
            .c_name_owned = decl_c_name,
            .self_expr = self_expr_owned,
            .self_expr_owned = self_expr_owned,
        };
    }

    /// See `isWriteLoanBufferOp`'s doc comment. `loan_raw`/`publish_loan_raw`/
    /// `return_loan_raw` are always declared directly on `DDS::DataWriter`
    /// itself (never inherited from a cross-file base), so the plain
    /// `(void *)(intptr_t)ptr` self-expression `resolveCallTarget` would
    /// also return for this case is used directly, without the general
    /// machinery.
    ///
    /// `loan_raw`: wraps the loaned native buffer in a `NewDirectByteBuffer`
    /// instead of copying it into a `List<Byte>` -- returns NULL on failure
    /// (mirrors this codebase's existing "sentinel return, not an
    /// exception" convention for a native op that can fail, e.g.
    /// `registerInstanceRaw` returning 0/HANDLE_NIL).
    ///
    /// `publish_loan_raw`/`return_loan_raw`: recover the *same* native
    /// buffer via `GetDirectBufferAddress` on the Java `ByteBuffer` object
    /// the caller passed back in -- reliable exactly because that call
    /// returns the identical address `NewDirectByteBuffer` was given,
    /// provided (as here) the caller passes the same object rather than a
    /// `.slice()`/`.duplicate()` of it. The populated length comes from the
    /// buffer's `position()` (relative `put()` calls, the normal way to
    /// fill a `ByteBuffer`, advance it) -- not its capacity, so a caller
    /// that loans more than it ends up writing doesn't publish trailing
    /// garbage.
    fn emitWriteLoanBufferJniOp(
        self: *JniBridgeGenerator,
        iface: *const ir.Interface,
        c_name: []const u8,
        jni_class_prefix: []const u8,
        op: *const ir.Operation,
    ) !void {
        const native_name = try std.fmt.allocPrint(self.alloc, "n_{s}", .{op.name});
        defer self.alloc.free(native_name);
        const jni_fn = try self.buildJniFnName(jni_class_prefix, native_name);
        defer self.alloc.free(jni_fn);

        // These three ops are declared directly on DDS::DataWriter, but
        // this function also runs when generating a *derived* interface's
        // own JNI bridge (e.g. zzdds::DataWriter : DDS::DataWriter) that
        // inherits them cross-file -- resolveCallTarget gives the real
        // declaring interface's C symbol + the right `self` conversion
        // expression in that case, exactly like the generic emitJniBridgeOp
        // path above uses for every other inherited op. A hardcoded
        // `{c_name}_loan_raw`-style call (this function's first draft) is
        // wrong whenever `iface` isn't DDS::DataWriter itself -- confirmed
        // by a real `-Djava-binding=true` build failure (undeclared
        // `zzdds_DataWriter_loan_raw`) when this generates for
        // zzdds::DataWriter.
        const call_target = try self.resolveCallTarget(iface, c_name, op.name);
        defer call_target.deinit(self.alloc);
        const cc = call_target.c_name;
        const se = call_target.self_expr;

        if (std.mem.eql(u8, op.name, "loan_raw")) {
            try self.print(
                "JNIEXPORT jobject JNICALL {[fname]s}(\n" ++
                    "    JNIEnv *env, jobject self, jlong ptr, jint size)\n" ++
                    "{{\n" ++
                    "    (void)self;\n" ++
                    "    DDS_OctetSeq _c_cdr_payload; memset(&_c_cdr_payload, 0, sizeof(_c_cdr_payload));\n" ++
                    "    jint _ret = (jint){[c]s}_loan_raw({[se]s}, (int32_t)size, &_c_cdr_payload);\n" ++
                    "    if (_ret != DDS_RETCODE_OK || _c_cdr_payload._buffer == NULL) return NULL;\n" ++
                    "    return (*env)->NewDirectByteBuffer(env, _c_cdr_payload._buffer, (jlong)_c_cdr_payload._maximum);\n" ++
                    "}}\n\n",
                .{ .fname = jni_fn, .c = cc, .se = se },
            );
            return;
        }
        if (std.mem.eql(u8, op.name, "return_loan_raw")) {
            try self.print(
                "JNIEXPORT jint JNICALL {[fname]s}(\n" ++
                    "    JNIEnv *env, jobject self, jlong ptr, jobject cdr_payload)\n" ++
                    "{{\n" ++
                    "    (void)self;\n" ++
                    "    if (cdr_payload == NULL) return DDS_RETCODE_BAD_PARAMETER;\n" ++
                    "    void *_buf = (*env)->GetDirectBufferAddress(env, cdr_payload);\n" ++
                    "    jlong _cap = (*env)->GetDirectBufferCapacity(env, cdr_payload);\n" ++
                    "    if (_buf == NULL || _cap < 0) return DDS_RETCODE_BAD_PARAMETER;\n" ++
                    "    DDS_OctetSeq _c_cdr_payload = {{ (uint32_t)_cap, (uint32_t)_cap, (uint8_t *)_buf, false }};\n" ++
                    "    return (jint){[c]s}_return_loan_raw({[se]s}, &_c_cdr_payload);\n" ++
                    "}}\n\n",
                .{ .fname = jni_fn, .c = cc, .se = se },
            );
            return;
        }
        // publish_loan_raw(inout OctetSeq cdr_payload, in OctetSeq key_hash,
        // in InstanceHandle_t handle, in WriteKind kind,
        // in Time_t source_timestamp): a null timestamp is now.
        try self.print(
            "JNIEXPORT jint JNICALL {[fname]s}(\n" ++
                "    JNIEnv *env, jobject self, jlong ptr, jobject cdr_payload, jobject key_hash, jint handle, jobject kind, jobject source_timestamp)\n" ++
                "{{\n" ++
                "    (void)self;\n" ++
                "    if (cdr_payload == NULL) return DDS_RETCODE_BAD_PARAMETER;\n" ++
                "    void *_buf = (*env)->GetDirectBufferAddress(env, cdr_payload);\n" ++
                "    jlong _cap = (*env)->GetDirectBufferCapacity(env, cdr_payload);\n" ++
                "    if (_buf == NULL || _cap < 0) return DDS_RETCODE_BAD_PARAMETER;\n" ++
                "    jclass _bbcls = (*env)->GetObjectClass(env, cdr_payload);\n" ++
                "    jmethodID _posm = (*env)->GetMethodID(env, _bbcls, \"position\", \"()I\");\n" ++
                "    jint _pos = (*env)->CallIntMethod(env, cdr_payload, _posm);\n" ++
                "    DDS_OctetSeq _c_cdr_payload = {{ (uint32_t)_cap, (uint32_t)_pos, (uint8_t *)_buf, false }};\n" ++
                "    DDS_OctetSeq _c_key_hash; const DDS_OctetSeq *_p_key_hash = NULL;\n" ++
                "    if (key_hash != NULL) {{ memset(&_c_key_hash, 0, sizeof(_c_key_hash)); DDS_OctetSeq_from_java(env, key_hash, &_c_key_hash); _p_key_hash = &_c_key_hash; }}\n" ++
                "    jclass _ecls_kind = (*env)->GetObjectClass(env, kind);\n" ++
                "    jmethodID _gv_kind = (*env)->GetMethodID(env, _ecls_kind, \"getValue\", \"()I\");\n" ++
                "    jint _n_kind = (*env)->CallIntMethod(env, kind, _gv_kind);\n" ++
                "    DDS_Time_t _c_source_timestamp = {{ DDS_TIME_INVALID_SEC, DDS_TIME_INVALID_NSEC }};\n" ++
                "    if (source_timestamp != NULL) DDS_Time_t_from_java(env, source_timestamp, &_c_source_timestamp);\n" ++
                "    jint _ret = (jint){[c]s}_publish_loan_raw({[se]s}, &_c_cdr_payload, _p_key_hash, (DDS_InstanceHandle_t)handle, (DDS_WriteKind)_n_kind, &_c_source_timestamp);\n" ++
                "    if (_p_key_hash) DDS_OctetSeq_free(&_c_key_hash);\n" ++
                "    return _ret;\n" ++
                "}}\n\n",
            .{ .fname = jni_fn, .c = cc, .se = se },
        );
    }

    /// See `isReadLoanBufferOp`'s doc comment. `take_raw`/`read_raw`/
    /// `take_next_instance_raw`/`read_next_instance_raw` run the real C ABI
    /// call and fill the content `List`s exactly as the generic path would
    /// (unchanged, correct), but then -- instead of eagerly freeing the
    /// three native structs (which the generic path did, and which is only
    /// harmless by accident: a loan-mode result has `_release = false`,
    /// see `src/dcps/reader.zig`'s `vtTakeRaw` -- deferred here on purpose,
    /// not skipped by omission) -- wraps each of the three in a direct
    /// `ByteBuffer` (stable native address, recoverable later via
    /// `GetDirectBufferAddress`, same trick `emitWriteLoanBufferJniOp` uses)
    /// and hands them back via the `loanHandles` out-array.
    /// `return_loan_raw` reverses this: reads the three handles back out of
    /// `loanHandles`, reconstructs the exact original `DDS_OctetSeqSeq`/
    /// `DDS_OctetSeq`/`DDS_SampleInfoSeq` (same pointer, same `_maximum` --
    /// recovered from `GetDirectBufferCapacity`, which was set to exactly
    /// `_maximum * sizeof(element)` at creation time, so the division below
    /// is exact), and calls the real C ABI `return_loan_raw` with them
    /// directly -- no Java round-trip for the structs themselves, so no
    /// identity to lose.
    fn emitReadLoanBufferJniOp(
        self: *JniBridgeGenerator,
        iface: *const ir.Interface,
        c_name: []const u8,
        jni_class_prefix: []const u8,
        op: *const ir.Operation,
    ) !void {
        const native_name = try std.fmt.allocPrint(self.alloc, "n_{s}", .{op.name});
        defer self.alloc.free(native_name);
        const jni_fn = try self.buildJniFnName(jni_class_prefix, native_name);
        defer self.alloc.free(jni_fn);
        const call_target = try self.resolveCallTarget(iface, c_name, op.name);
        defer call_target.deinit(self.alloc);
        const cc = call_target.c_name;
        const se = call_target.self_expr;

        const is_failed = std.mem.eql(u8, op.name, "return_loan_raw_failed");
        if (is_failed or std.mem.eql(u8, op.name, "return_loan_raw")) {
            const call = if (is_failed) try std.fmt.allocPrint(
                self.alloc,
                "    DDS_OctetSeq _c_failed; memset(&_c_failed, 0, sizeof(_c_failed));\n" ++
                    "    jbyte *_fb = NULL;\n" ++
                    "    if (failed != NULL) {{\n" ++
                    "        _fb = (*env)->GetByteArrayElements(env, failed, NULL);\n" ++
                    // Out of memory for the flags, the failures go unnamed, as
                    // in C: the loan still goes back, every sample as decoded.
                    "        if (_fb == NULL) return (jint){[c]s}_return_loan_raw({[se]s}, &_c_cdr_payloads, &_c_key_hashes, &_c_sample_infos);\n" ++
                    "        _c_failed._buffer = (uint8_t *)_fb;\n" ++
                    "        _c_failed._length = _c_failed._maximum = (uint32_t)(*env)->GetArrayLength(env, failed);\n" ++
                    "    }}\n" ++
                    "    jint _rc = (jint){[c]s}_return_loan_raw_failed({[se]s}, &_c_cdr_payloads, &_c_key_hashes, &_c_sample_infos, &_c_failed);\n" ++
                    "    if (_fb != NULL) (*env)->ReleaseByteArrayElements(env, failed, _fb, JNI_ABORT);\n" ++
                    "    return _rc;\n",
                .{ .c = cc, .se = se },
            ) else try std.fmt.allocPrint(
                self.alloc,
                "    return (jint){[c]s}_return_loan_raw({[se]s}, &_c_cdr_payloads, &_c_key_hashes, &_c_sample_infos);\n",
                .{ .c = cc, .se = se },
            );
            defer self.alloc.free(call);
            try self.print(
                "JNIEXPORT jint JNICALL {[fname]s}(\n" ++
                    "    JNIEnv *env, jobject self, jlong ptr, jobjectArray loanHandles{[fparam]s})\n" ++
                    "{{\n" ++
                    "    (void)self;\n" ++
                    "    DDS_OctetSeqSeq _c_cdr_payloads; memset(&_c_cdr_payloads, 0, sizeof(_c_cdr_payloads));\n" ++
                    "    DDS_OctetSeq _c_key_hashes; memset(&_c_key_hashes, 0, sizeof(_c_key_hashes));\n" ++
                    "    DDS_SampleInfoSeq _c_sample_infos; memset(&_c_sample_infos, 0, sizeof(_c_sample_infos));\n" ++
                    "    if (loanHandles != NULL) {{\n" ++
                    "        jobject _ph = (*env)->GetObjectArrayElement(env, loanHandles, 0);\n" ++
                    "        jobject _hh = (*env)->GetObjectArrayElement(env, loanHandles, 1);\n" ++
                    "        jobject _ih = (*env)->GetObjectArrayElement(env, loanHandles, 2);\n" ++
                    "        if (_ph != NULL) {{\n" ++
                    "            void *_pb = (*env)->GetDirectBufferAddress(env, _ph);\n" ++
                    "            jlong _pc = (*env)->GetDirectBufferCapacity(env, _ph);\n" ++
                    "            if (_pb != NULL && _pc >= 0) {{ _c_cdr_payloads._buffer = (DDS_OctetSeq *)_pb; _c_cdr_payloads._maximum = (uint32_t)(_pc / sizeof(DDS_OctetSeq)); _c_cdr_payloads._length = _c_cdr_payloads._maximum; }}\n" ++
                    "        }}\n" ++
                    "        if (_hh != NULL) {{\n" ++
                    "            void *_hb = (*env)->GetDirectBufferAddress(env, _hh);\n" ++
                    "            jlong _hc = (*env)->GetDirectBufferCapacity(env, _hh);\n" ++
                    "            if (_hb != NULL && _hc >= 0) {{ _c_key_hashes._buffer = (uint8_t *)_hb; _c_key_hashes._maximum = (uint32_t)_hc; _c_key_hashes._length = (uint32_t)_hc; }}\n" ++
                    "        }}\n" ++
                    "        if (_ih != NULL) {{\n" ++
                    "            void *_ib = (*env)->GetDirectBufferAddress(env, _ih);\n" ++
                    "            jlong _ic = (*env)->GetDirectBufferCapacity(env, _ih);\n" ++
                    "            if (_ib != NULL && _ic >= 0) {{ _c_sample_infos._buffer = (DDS_SampleInfo *)_ib; _c_sample_infos._maximum = (uint32_t)(_ic / sizeof(DDS_SampleInfo)); _c_sample_infos._length = _c_sample_infos._maximum; }}\n" ++
                    "        }}\n" ++
                    "    }}\n" ++
                    "{[call]s}" ++
                    "}}\n\n",
                .{
                    .fname = jni_fn,
                    .fparam = if (is_failed) ", jbyteArray failed" else "",
                    .call = call,
                },
            );
            return;
        }

        // take_raw/read_raw/take_next_instance_raw/read_next_instance_raw --
        // identical shape aside from the 4th param's name (instance_handle
        // vs. previous_handle) and which underlying C op they call; iterate
        // op.params generically rather than hardcoding both spellings.
        try self.print("JNIEXPORT jint JNICALL {s}(\n    JNIEnv *env, jobject self, jlong ptr", .{jni_fn});
        for (op.params) |p| {
            if (std.mem.eql(u8, p.name, "instance_handle") or std.mem.eql(u8, p.name, "previous_handle") or
                std.mem.eql(u8, p.name, "sample_states") or std.mem.eql(u8, p.name, "view_states") or
                std.mem.eql(u8, p.name, "instance_states") or std.mem.eql(u8, p.name, "max_samples"))
            {
                try self.print(", jint {s}", .{p.name});
            } else {
                try self.print(", jobject {s}", .{p.name});
            }
        }
        try self.write(", jobjectArray loanHandles)\n{\n    (void)self;\n");
        try self.write(
            "    DDS_OctetSeqSeq _c_cdr_payloads; memset(&_c_cdr_payloads, 0, sizeof(_c_cdr_payloads));\n" ++
                "    DDS_OctetSeq _c_key_hashes; memset(&_c_key_hashes, 0, sizeof(_c_key_hashes));\n" ++
                "    DDS_SampleInfoSeq _c_sample_infos; memset(&_c_sample_infos, 0, sizeof(_c_sample_infos));\n",
        );
        for (op.params) |p| {
            if (!std.mem.eql(u8, p.name, "a_condition")) continue;
            // Not hardcoded to `zidl_java_unbox_as_DDS_ReadCondition`: that
            // dispatcher is `static` (internal linkage, see the "entity
            // widening" comment above `emitSource`'s `widening_targets` scan)
            // and only emitted into a given generated file when *that file's*
            // own entity graph has something deriving from `DDS::ReadCondition`
            // -- true for `dcps_jni.c` (QueryCondition), not necessarily for
            // a derived interface's own file (e.g. zzdds's own extension
            // module) that merely inherits this op without adding its own
            // ReadCondition-deriving types. A hardcoded name compiled in
            // `dcps_jni.c` but failed with "undeclared function" in the
            // other, confirming this the hard way. `entityUnboxFnName`
            // resolves the correct (possibly plain, non-static
            // `zidl_java_unbox`) name for whichever file is actually being
            // generated.
            const unbox_fn = try self.entityUnboxFnName(p.type_ref);
            defer self.alloc.free(unbox_fn);
            try self.print("    void *_n_a_condition = {s}(env, a_condition);\n", .{unbox_fn});
        }
        try self.print("    jint _ret = (jint){s}_{s}({s}, &_c_cdr_payloads, &_c_key_hashes, &_c_sample_infos", .{ cc, op.name, se });
        for (op.params) |p| {
            if (std.mem.eql(u8, p.name, "cdr_payloads") or std.mem.eql(u8, p.name, "key_hashes") or std.mem.eql(u8, p.name, "sample_infos")) continue;
            if (std.mem.eql(u8, p.name, "a_condition")) {
                try self.write(", _n_a_condition");
            } else if (std.mem.eql(u8, p.name, "sample_states")) {
                try self.write(", (DDS_SampleStateMask)sample_states");
            } else if (std.mem.eql(u8, p.name, "view_states")) {
                try self.write(", (DDS_ViewStateMask)view_states");
            } else if (std.mem.eql(u8, p.name, "instance_states")) {
                try self.write(", (DDS_InstanceStateMask)instance_states");
            } else if (std.mem.eql(u8, p.name, "max_samples")) {
                try self.write(", (int32_t)max_samples");
            } else {
                // instance_handle / previous_handle
                try self.print(", (DDS_InstanceHandle_t){s}", .{p.name});
            }
        }
        try self.write(");\n");
        try self.write(
            "    DDS_OctetSeqSeq_fill_java(env, &_c_cdr_payloads, cdr_payloads);\n" ++
                "    DDS_OctetSeq_fill_java(env, &_c_key_hashes, key_hashes);\n" ++
                "    DDS_SampleInfoSeq_fill_java(env, &_c_sample_infos, sample_infos);\n" ++
                "    if (loanHandles != NULL) {\n" ++
                "        jobject _ph = _c_cdr_payloads._buffer ? (*env)->NewDirectByteBuffer(env, _c_cdr_payloads._buffer, (jlong)(_c_cdr_payloads._maximum * sizeof(DDS_OctetSeq))) : NULL;\n" ++
                "        jobject _hh = _c_key_hashes._buffer ? (*env)->NewDirectByteBuffer(env, _c_key_hashes._buffer, (jlong)_c_key_hashes._maximum) : NULL;\n" ++
                "        jobject _ih = _c_sample_infos._buffer ? (*env)->NewDirectByteBuffer(env, _c_sample_infos._buffer, (jlong)(_c_sample_infos._maximum * sizeof(DDS_SampleInfo))) : NULL;\n" ++
                "        (*env)->SetObjectArrayElement(env, loanHandles, 0, _ph);\n" ++
                "        (*env)->SetObjectArrayElement(env, loanHandles, 1, _hh);\n" ++
                "        (*env)->SetObjectArrayElement(env, loanHandles, 2, _ih);\n" ++
                "    }\n" ++
                "    return _ret;\n" ++
                "}\n\n",
        );
    }

    fn emitJniBridgeOp(
        self: *JniBridgeGenerator,
        iface: *const ir.Interface,
        c_name: []const u8,
        jni_class_prefix: []const u8,
        op: *const ir.Operation,
    ) !void {
        return self.emitJniBridgeOpOrCtor(iface, c_name, jni_class_prefix, op, .instance);
    }

    /// `ctor`: `op` is a `@constructor`, bridged as a static native with no
    /// receiver. It calls the `_with_allocator` C export with the default
    /// (NULL) allocator and boxes the new handle, or returns null when
    /// creation failed.
    fn emitJniBridgeOpOrCtor(
        self: *JniBridgeGenerator,
        iface: *const ir.Interface,
        c_name: []const u8,
        jni_class_prefix: []const u8,
        op: *const ir.Operation,
        mode: enum { instance, ctor, static },
    ) !void {
        // A constructor calls `{C}_{op}_with_allocator(NULL, ...)` and a
        // static `{C}_{op}(...)`; neither has a receiver.
        const ctor = mode == .ctor;
        const no_self = mode != .instance;
        if (isWriteLoanBufferOp(iface.name, op.name)) return self.emitWriteLoanBufferJniOp(iface, c_name, jni_class_prefix, op);
        // See emitForwardingOp's matching comment -- iface may be a derived
        // interface here too.
        const decl_iface = findDeclaringInterface(iface, op.name);
        if (decl_iface != null and Generator.isReadLoanBufferOp(decl_iface.?.qualified_name, op.name)) return self.emitReadLoanBufferJniOp(iface, c_name, jni_class_prefix, op);
        const jni_ret = if (op.return_type) |rt| jniType(rt) else "void";
        const native_name = try std.fmt.allocPrint(self.alloc, "n_{s}", .{op.name});
        defer self.alloc.free(native_name);
        const jni_fn = try self.buildJniFnName(jni_class_prefix, native_name);
        defer self.alloc.free(jni_fn);

        if (no_self) {
            try self.print("JNIEXPORT {s} JNICALL {s}(\n    JNIEnv *env, jclass cls", .{ jni_ret, jni_fn });
        } else {
            try self.print("JNIEXPORT {s} JNICALL {s}(\n    JNIEnv *env, jobject self, jlong ptr", .{
                jni_ret, jni_fn,
            });
        }
        for (op.params) |p| {
            try self.print(", {s} {s}", .{ jniType(p.type_ref), p.name });
        }
        // `env` goes unused by an operation with nothing to convert.
        try self.write(if (no_self) ")\n{\n    (void)env; (void)cls;\n" else ")\n{\n    (void)env; (void)self;\n");

        // `op` may be inherited from a *cross-file* base rather than
        // declared directly on `iface` (or a same-file base) — see
        // `resolveCallTarget`'s doc for why that specifically needs a `self`
        // conversion + a different C symbol.
        const call_target = if (no_self) null else try self.resolveCallTarget(iface, c_name, op.name);
        defer if (call_target) |ct| ct.deinit(self.alloc);
        const call_c_name = if (call_target) |ct| ct.c_name else c_name;
        // A constructor's first argument is its allocator (NULL: the
        // provider's default); a static has none.
        const self_expr = if (call_target) |ct| ct.self_expr else if (mode == .static) "" else "NULL";
        const call_op_name = if (ctor) try std.fmt.allocPrint(self.alloc, "{s}_with_allocator", .{op.name}) else try self.alloc.dupe(u8, op.name);
        defer self.alloc.free(call_op_name);

        const ret_is_entity = if (op.return_type) |rt| classifyTypeRef(rt) == .entity else false;
        const ret_c_name: ?[]u8 = if (ret_is_entity) try self.typeRefToC(op.return_type.?) else null;
        defer if (ret_c_name) |n| self.alloc.free(n);

        // `get_listener()`: the real C ABI call returns the listener STRUCT
        // by value (function pointers + `listener_data`), not a pointer —
        // `_ret = (jobject)DDS_Foo_get_listener(...)` (the generic
        // scalar-return path below) would be a nonsense reinterpret-cast, so
        // this needs its own branch. No new C-ABI/core work needed: Java's
        // own `set_listener` already stashes a `zidl_java_listener_ctx *`
        // (a global ref to the original Java listener object) into
        // `listener_data` (see `emitListenerParamPrep`), and zzdds core's
        // real `get_listener()` vtable slot already returns that same
        // pointer un-flattened — so this is a genuine round-trip that hands
        // back the *same* Java object, not a freshly-boxed one (there is
        // nothing to box: the object never stopped being Java-side).
        // Known, accepted limitation: this cast is unsafe if some listener
        // was ever installed by a non-Java binding sharing this process —
        // not a real scenario for how these bindings are used today (each
        // generated binding owns the whole process), so not guarded against.
        const ret_is_callback = if (op.return_type) |rt| classifyTypeRef(rt) == .callback else false;
        const ret_listener_c_name: ?[]u8 = if (ret_is_callback) try self.typeRefToC(op.return_type.?) else null;
        defer if (ret_listener_c_name) |n| self.alloc.free(n);

        // A `.callback` param is the provider's once passed: a `create_*`
        // provider releases one it does not install (the core calls the
        // listener struct's `release_listener_data` hook), so the only
        // registration this generator releases itself is one a failed
        // `@success_result` call never took (see the post-call block).

        // Prep: unbox entity params; marshal `value_struct` params — `in`
        // builds a (possibly NULL, if the Java caller passed null for "use
        // default") native struct from the Java object; `out`/`inout` just
        // allocates a zeroed native struct to be filled in by the call
        // (`inout` also pre-populates it from the Java side first).
        //
        // In three steps, so that a failed conversion (an exception is
        // pending) runs no further JNI call and never reaches the provider:
        // handles and enums, then strings and structs, then, once those have
        // all succeeded, listeners, whose context references the provider
        // takes over.
        for (op.params) |p| {
            switch (classifyTypeRef(p.type_ref)) {
                .entity => {
                    const unbox_fn = try self.entityUnboxFnName(p.type_ref);
                    defer self.alloc.free(unbox_fn);
                    try self.print("    void *_n_{s} = {s}(env, {s});\n", .{ p.name, unbox_fn, p.name });
                },
                // `classifyTypeRef` lumps a bare enum/bitmask param into
                // `.scalar` ("a plain scalar on both sides of the boundary"),
                // but `jniType` actually gives it `jobject` (a real Java enum
                // *object*, matching how a struct-field enum member is
                // represented elsewhere in this file, e.g.
                // `emitMemberFromJava`'s `.enum_` case) — a bare `int`/`long`
                // scalar needs no prep at all, but an enum needs unboxing via
                // its `getValue()` method first, the same pattern
                // `emitMemberFromJava` already uses. Nothing triggered this
                // before: no operation anywhere in this project's IDL corpus
                // had a bare enum-typed *parameter* until now (every other
                // enum usage is a struct field, handled by a completely
                // different code path).
                .scalar => if (isBareEnum(p.type_ref)) {
                    try self.print(
                        "    jclass _ecls_{[name]s} = (*env)->GetObjectClass(env, {[name]s});\n" ++
                            "    jmethodID _gv_{[name]s} = (*env)->GetMethodID(env, _ecls_{[name]s}, \"getValue\", \"()I\");\n" ++
                            "    jint _n_{[name]s} = (*env)->CallIntMethod(env, {[name]s}, _gv_{[name]s});\n",
                        .{ .name = p.name },
                    );
                },
                .string, .value_struct, .callback => {},
            }
        }
        var fallible = false;
        for (op.params) |p| {
            switch (classifyTypeRef(p.type_ref)) {
                .string => {
                    try self.print(
                        "    char *_cs_{[name]s} = {[ok]s}zidl_java_to_utf8(env, {[name]s}, malloc);\n",
                        .{ .name = p.name, .ok = if (fallible) "(*env)->ExceptionCheck(env) ? NULL : " else "" },
                    );
                    fallible = true;
                },
                .value_struct => {
                    const pc = try self.typeRefToC(p.type_ref);
                    defer self.alloc.free(pc);
                    const pf = try self.valueFnPrefix(p.type_ref);
                    defer self.alloc.free(pf);
                    switch (p.mode) {
                        .in_ => try self.print(
                            "    {[pc]s} _c_{[name]s}; const {[pc]s} *_p_{[name]s} = NULL;\n" ++
                                "    if ({[name]s} != NULL{[ok]s}) {{ memset(&_c_{[name]s}, 0, sizeof(_c_{[name]s})); {[pf]s}_from_java(env, {[name]s}, &_c_{[name]s}); _p_{[name]s} = &_c_{[name]s}; }}\n",
                            .{ .pc = pc, .pf = pf, .name = p.name, .ok = if (fallible) " && !(*env)->ExceptionCheck(env)" else "" },
                        ),
                        .out => try self.print(
                            "    {[pc]s} _c_{[name]s}; memset(&_c_{[name]s}, 0, sizeof(_c_{[name]s}));\n",
                            .{ .pc = pc, .name = p.name },
                        ),
                        .inout => try self.print(
                            "    {[pc]s} _c_{[name]s}; memset(&_c_{[name]s}, 0, sizeof(_c_{[name]s})); {[ok]s}{[pf]s}_from_java(env, {[name]s}, &_c_{[name]s});\n",
                            .{ .pc = pc, .pf = pf, .name = p.name, .ok = if (fallible) "if (!(*env)->ExceptionCheck(env)) " else "" },
                        ),
                    }
                    if (p.mode != .out) fallible = true;
                },
                .entity, .scalar, .callback => {},
            }
        }
        if (fallible) {
            try self.write("    if ((*env)->ExceptionCheck(env)) {\n");
            for (op.params) |p| switch (classifyTypeRef(p.type_ref)) {
                .string => try self.print("        free(_cs_{s});\n", .{p.name}),
                .value_struct => if (p.mode != .out and valueParamOwnsHeapMemory(p.type_ref)) {
                    const pc = try self.valueFnPrefix(p.type_ref);
                    defer self.alloc.free(pc);
                    if (p.mode == .in_) try self.print("        if (_p_{s}) {s}_free(&_c_{s});\n", .{ p.name, pc, p.name }) else try self.print("        {s}_free(&_c_{s});\n", .{ pc, p.name });
                },
                else => {},
            };
            try self.print("        return{s};\n    }}\n", .{if (op.return_type == null) "" else " 0"});
        }
        for (op.params) |p| {
            if (classifyTypeRef(p.type_ref) == .callback) try self.emitListenerParamPrep(&p);
        }

        // Deleting an entity that may still have a listener registered no
        // longer needs any bookkeeping here — zzdds's own `deinit()` for
        // every entity type now releases whatever's installed via the
        // listener struct's `release_listener_data` hook, covering both an
        // explicit `delete_<entity>()` *and* `delete_contained_entities()`'s
        // per-child teardown (the latter already funnels through each
        // child's own `deinit()`).

        const ret_is_string = if (op.return_type) |rt| classifyTypeRef(rt) == .string else false;
        // An enum result is a Java enum object, made from the C value with
        // the enum's `valueOf(int)`, as a struct member's is.
        const ret_enum_bin: ?[]u8 = if (op.return_type) |rt| (if (!ret_is_entity and !ret_is_callback and isBareEnum(rt))
            try dataTypeBinaryClassName(self.alloc, self.opts, self.stem_class, self.cross_file, ir.typeDeclQualifiedName(resolveToNamedDecl(rt)))
        else
            null) else null;
        defer if (ret_enum_bin) |b| self.alloc.free(b);

        // Non-entity, non-void returns are captured in `_ret` rather than
        // returned immediately: an op can both return a scalar (e.g.
        // `ReturnCode_t`) *and* take an `out`/`inout` struct param (e.g.
        // `get_subscription_matched_status`) — the post-processing below
        // (writing that struct back to the Java side) has to run before the
        // function returns, not after an early `return` makes it dead code.
        // A `string`-typed return is captured as `const char *` (never cast
        // directly to `jstring` — that reinterprets a raw C pointer as a JNI
        // reference, garbage in exactly the way an unconverted `jstring`
        // *param* used to be) and converted via `zidl_java_from_utf8` at the return
        // below.
        // A call registering callbacks with a `@success_result` return keeps
        // the provider's own value in `_rc`: success is judged on that, not on
        // `_ret`, which the JNI type may have changed (an `unsigned short`
        // 65535 is a `jshort` -1).
        // A struct or union result comes back by value; `{C}_new_java` makes
        // the Java object, after the out/inout parameters are written back.
        const ret_value: ?[]u8 = if (op.return_type) |rt| (if (!ret_is_entity and !ret_is_callback and valueConverted(rt))
            try self.valueFnPrefix(rt)
        else
            null) else null;
        defer if (ret_value) |v| self.alloc.free(v);
        const ret_value_c: ?[]u8 = if (ret_value != null) try self.typeRefToC(op.return_type.?) else null;
        defer if (ret_value_c) |v| self.alloc.free(v);
        const callback_ok: ?i64 = if (ret_is_entity or ret_is_callback or ret_is_string or ret_value != null)
            null
        else
            interface.callbackSuccessResult(op);
        const ret_c: ?[]u8 = if (callback_ok != null) try self.typeRefToC(op.return_type.?) else null;
        defer if (ret_c) |c| self.alloc.free(c);

        if (ret_is_entity) {
            try self.print("    void *_h = (void *){s}_{s}({s}", .{ call_c_name, call_op_name, self_expr });
        } else if (ret_c) |c| {
            try self.print("    {s} _rc = {s}_{s}({s}", .{ c, call_c_name, call_op_name, self_expr });
        } else if (ret_is_callback) {
            try self.print("    {s} _l = {s}_{s}({s}", .{ ret_listener_c_name.?, call_c_name, call_op_name, self_expr });
        } else if (ret_is_string) {
            try self.print("    const char *_rets = (const char *){s}_{s}({s}", .{ call_c_name, call_op_name, self_expr });
        } else if (ret_enum_bin != null) {
            try self.print("    jint _rete = (jint){s}_{s}({s}", .{ call_c_name, call_op_name, self_expr });
        } else if (ret_value_c) |vc| {
            try self.print("    {s} _rv = {s}_{s}({s}", .{ vc, call_c_name, call_op_name, self_expr });
        } else if (op.return_type != null) {
            try self.print("    {s} _ret = ({s}){s}_{s}({s}", .{ jni_ret, jni_ret, call_c_name, call_op_name, self_expr });
        } else {
            try self.print("    {s}_{s}({s}", .{ call_c_name, call_op_name, self_expr });
        }
        for (op.params, 0..) |p, pi| {
            if (mode != .static or pi > 0) try self.write(", ");
            switch (classifyTypeRef(p.type_ref)) {
                .entity => try self.print("_n_{s}", .{p.name}),
                .callback => try self.print("_p_{s}", .{p.name}),
                .string => try self.print("_cs_{s}", .{p.name}),
                .value_struct => switch (p.mode) {
                    .in_ => try self.print("_p_{s}", .{p.name}),
                    .out, .inout => try self.print("&_c_{s}", .{p.name}),
                },
                else => {
                    const ct = try self.typeRefToC(p.type_ref);
                    defer self.alloc.free(ct);
                    // Mirror the prep loop's `.scalar` + enum special case:
                    // pass the unboxed `jint` local, not the raw `jobject`.
                    if (isBareEnum(p.type_ref)) {
                        try self.print("({s})_n_{s}", .{ ct, p.name });
                    } else {
                        try self.print("({s}){s}", .{ ct, p.name });
                    }
                },
            }
        }
        try self.write(");\n");
        if (ret_c != null and ret_enum_bin == null) try self.print("    {s} _ret = ({s})_rc;\n", .{ jni_ret, jni_ret });
        if (ret_enum_bin != null and ret_c != null) try self.write("    jint _rete = (jint)_rc;\n");
        try self.emitReleaseEviction(iface, op);

        // A call that fails registers none of its callbacks, so the provider
        // never releases the context references taken for them: drop them
        // here. Only `@success_result` on the return type says which value is
        // success (`interface.callbackSuccessResult`).
        if (callback_ok) |ok| for (op.params) |p| {
            if (classifyTypeRef(p.type_ref) != .callback) continue;
            try self.print(
                "    if (_rc != {[ok]d} && _p_{[name]s} != NULL) zidl_java_release_listener_ctx(env, _c_{[name]s}.listener_data);\n",
                .{ .ok = ok, .name = p.name },
            );
        };

        // Free the string params converted above: the native call only reads
        // the buffer while it runs.
        for (op.params) |p| {
            if (classifyTypeRef(p.type_ref) != .string) continue;
            try self.print("    free(_cs_{s});\n", .{p.name});
        }

        // Post: write out/inout structs back to the Java object's fields;
        // free whatever native buffers this call allocated (either ones we
        // built via `_from_java` for an `in` param, or ones the real zzdds
        // call itself allocated filling an `out`/`inout` param) via the real
        // generated `<CName>_free` — the same release path C/C++ callers use.
        // Only called when the type actually owns heap memory: the real ABI
        // has no `_free` at all for a plain `Duration_t`/scalar-only status
        // struct (see `structOwnsHeapMemory`).
        var filled = false;
        for (op.params) |p| {
            if (classifyTypeRef(p.type_ref) != .value_struct) continue;
            const pc = try self.valueFnPrefix(p.type_ref);
            defer self.alloc.free(pc);
            const owns_heap = valueParamOwnsHeapMemory(p.type_ref);
            switch (p.mode) {
                .in_ => if (owns_heap)
                    try self.print("    if (_p_{s}) {s}_free(&_c_{s});\n", .{ p.name, pc, p.name }),
                .out, .inout => {
                    const ok = if (filled) "if (!(*env)->ExceptionCheck(env)) " else "";
                    filled = true;
                    if (owns_heap)
                        try self.print(
                            "    {s}{s}_fill_java(env, &_c_{s}, {s}); {s}_free(&_c_{s});\n",
                            .{ ok, pc, p.name, p.name, pc, p.name },
                        )
                    else
                        try self.print("    {s}{s}_fill_java(env, &_c_{s}, {s});\n", .{ ok, pc, p.name, p.name });
                },
            }
        }
        // Making the result takes JNI calls too. (A constructor still boxes
        // its handle below: that path releases one it cannot hand over.)
        if (filled and (ret_is_string or ret_enum_bin != null or (ret_is_entity and !ctor)))
            try self.write("    if ((*env)->ExceptionCheck(env)) return NULL;\n");

        if (ret_is_entity) {
            const ret_iface = resolveToNamedDecl(op.return_type.?).interface;
            const box_fn = try mostDerivedBoxFnName(self.alloc, self.all_entity_ifaces, ret_c_name.?, ret_iface);
            defer self.alloc.free(box_fn);
            if (ctor) {
                // A handle the binding cannot box would leak: release it.
                const fallback = ir.fallbackReleaseOp(iface).?;
                try self.print(
                    "    if (_h == NULL) return NULL;\n" ++
                        "    jobject _o = {s}(env, _h);\n" ++
                        "    if (_o == NULL) (void){s}_{s}(_h);\n" ++
                        "    return _o;\n",
                    .{ box_fn, c_name, fallback.name },
                );
            } else {
                try self.print("    return {s}(env, _h);\n", .{box_fn});
            }
        } else if (ret_is_callback) {
            // The core retained the context before handing it back
            // (retain_listener_data); take a local ref to the listener, then
            // drop that reference. A registration another binding made holds
            // no Java listener.
            try self.write(
                "    jobject _lr = NULL;\n" ++
                    "    if (_l.listener_data != NULL && _l.release_listener_data == zidl_java_release_listener_data)\n" ++
                    "        _lr = (*env)->NewLocalRef(env, ((zidl_java_listener_ctx *)_l.listener_data)->ref);\n" ++
                    "    if (_l.listener_data != NULL && _l.retain_listener_data != NULL && _l.release_listener_data != NULL) _l.release_listener_data(_l.listener_data);\n" ++
                    "    return _lr;\n",
            );
        } else if (ret_is_string) {
            try self.write("    return zidl_java_from_utf8(env, _rets);\n");
        } else if (ret_enum_bin) |bin| {
            // Last: the out/inout parameters above are written back first,
            // and nothing calls into Java after `valueOf` may have thrown.
            try self.print(
                "    jobject _ret = NULL;\n" ++
                    "    {{ jclass _ecls = (*env)->FindClass(env, \"{[bin]s}\");\n" ++
                    "       jmethodID _vo = _ecls != NULL ? (*env)->GetStaticMethodID(env, _ecls, \"valueOf\", \"(I)L{[bin]s};\") : NULL;\n" ++
                    "       if (_vo != NULL) _ret = (*env)->CallStaticObjectMethod(env, _ecls, _vo, _rete);\n" ++
                    "       if (_ecls != NULL) (*env)->DeleteLocalRef(env, _ecls); }}\n" ++
                    "    return _ret;\n",
                .{ .bin = bin },
            );
        } else if (ret_value) |vf| {
            try self.print("    jobject _ret = (*env)->ExceptionCheck(env) ? NULL : {s}_new_java(env, &_rv);\n", .{vf});
            if (c_backend.typeRefHasSequence(op.return_type.?)) try self.print("    {s}_free(&_rv);\n", .{vf});
            try self.write("    return _ret;\n");
        } else if (op.return_type != null) {
            try self.write("    return _ret;\n");
        }
        try self.write("}\n\n");
    }

    /// The C name a value parameter's or result's converters and `_free`
    /// are named after: its struct's or union's, through typedefs.
    fn valueFnPrefix(self: *JniBridgeGenerator, tr: ir.TypeRef) ![]u8 {
        if (valueDecl(tr)) |td| return interface.prefixedCNameFromQualified(self.alloc, ir.typeDeclQualifiedName(td), self.opts.type_prefix);
        return self.typeRefToC(tr);
    }

    fn emitJniBridgeAttr(
        self: *JniBridgeGenerator,
        c_name: []const u8,
        jni_class_prefix: []const u8,
        attr: *const ir.Attribute,
    ) !void {
        const at_c = try self.typeRefToC(attr.type_ref);
        defer self.alloc.free(at_c);
        const at_jni = jniType(attr.type_ref);
        const is_entity = classifyTypeRef(attr.type_ref) == .entity;
        const is_string = classifyTypeRef(attr.type_ref) == .string;

        // Getter.
        const get_name = try std.fmt.allocPrint(self.alloc, "n_get_{s}", .{attr.name});
        defer self.alloc.free(get_name);
        const get_jni = try self.buildJniFnName(jni_class_prefix, get_name);
        defer self.alloc.free(get_jni);
        if (is_entity) {
            const attr_iface = resolveToNamedDecl(attr.type_ref).interface;
            const box_fn = try mostDerivedBoxFnName(self.alloc, self.all_entity_ifaces, at_c, attr_iface);
            defer self.alloc.free(box_fn);
            try self.print(
                "JNIEXPORT {s} JNICALL {s}(\n    JNIEnv *env, jobject self, jlong ptr)\n{{\n" ++
                    "    (void)self;\n" ++
                    "    void *_h = (void *){s}_get_{s}((void *)(intptr_t)ptr);\n" ++
                    "    return {s}(env, _h);\n}}\n\n",
                .{ at_jni, get_jni, c_name, attr.name, box_fn },
            );
        } else if (is_string) {
            // See emitJniBridgeOp's ret_is_string handling: a `const char *`
            // must go through zidl_java_from_utf8, never a raw cast to `jstring`.
            try self.print(
                "JNIEXPORT {s} JNICALL {s}(\n    JNIEnv *env, jobject self, jlong ptr)\n{{\n" ++
                    "    (void)self;\n" ++
                    "    const char *_rets = (const char *){s}_get_{s}((void *)(intptr_t)ptr);\n" ++
                    "    return zidl_java_from_utf8(env, _rets);\n}}\n\n",
                .{ at_jni, get_jni, c_name, attr.name },
            );
        } else {
            try self.print(
                "JNIEXPORT {s} JNICALL {s}(\n    JNIEnv *env, jobject self, jlong ptr)\n{{\n" ++
                    "    (void)env; (void)self;\n" ++
                    "    return ({s}){s}_get_{s}((void *)(intptr_t)ptr);\n}}\n\n",
                .{ at_jni, get_jni, at_jni, c_name, attr.name },
            );
        }

        if (!attr.readonly) {
            const set_name = try std.fmt.allocPrint(self.alloc, "n_set_{s}", .{attr.name});
            defer self.alloc.free(set_name);
            const set_jni = try self.buildJniFnName(jni_class_prefix, set_name);
            defer self.alloc.free(set_jni);
            if (is_entity) {
                const unbox_fn = try self.entityUnboxFnName(attr.type_ref);
                defer self.alloc.free(unbox_fn);
                try self.print(
                    "JNIEXPORT void JNICALL {s}(\n    JNIEnv *env, jobject self, jlong ptr, {s} value)\n{{\n" ++
                        "    (void)self;\n" ++
                        "    void *_n_value = {s}(env, value);\n" ++
                        "    {s}_set_{s}((void *)(intptr_t)ptr, _n_value);\n}}\n\n",
                    .{ set_jni, at_jni, unbox_fn, c_name, attr.name },
                );
            } else if (is_string) {
                try self.print(
                    "JNIEXPORT void JNICALL {s}(\n    JNIEnv *env, jobject self, jlong ptr, {s} value)\n{{\n" ++
                        "    (void)self;\n" ++
                        "    char *_cs_value = zidl_java_to_utf8(env, value, malloc);\n" ++
                        "    if (value != NULL && _cs_value == NULL) return;\n" ++
                        "    {s}_set_{s}((void *)(intptr_t)ptr, _cs_value);\n" ++
                        "    free(_cs_value);\n}}\n\n",
                    .{ set_jni, at_jni, c_name, attr.name },
                );
            } else {
                try self.print(
                    "JNIEXPORT void JNICALL {s}(\n    JNIEnv *env, jobject self, jlong ptr, {s} value)\n{{\n" ++
                        "    (void)env; (void)self;\n" ++
                        "    {s}_set_{s}((void *)(intptr_t)ptr, ({s})value);\n}}\n\n",
                    .{ set_jni, at_jni, c_name, attr.name, at_c },
                );
            }
        }
    }

    /// Build a full JNI function name: `<class_prefix>_<mangled_method>`.
    /// Mangling: each `_` in `method` becomes `_1` (JNI spec §2.2.1).
    fn buildJniFnName(self: *JniBridgeGenerator, class_prefix: []const u8, method: []const u8) ![]u8 {
        var mangled = std.ArrayListUnmanaged(u8).empty;
        defer mangled.deinit(self.alloc);
        for (method) |ch| {
            if (ch == '_') {
                try mangled.appendSlice(self.alloc, "_1");
            } else {
                try mangled.append(self.alloc, ch);
            }
        }
        return std.fmt.allocPrint(self.alloc, "{s}_{s}", .{ class_prefix, mangled.items });
    }

    /// Build JNI method name: `Java_<pkg_mangled>_<class>Impl_<method_mangled>`.
    /// (All `_` in method name → `_1`; package `.` → `_`; `_` in type_prefix → `_1`.)
    fn jniClassPrefix(self: *JniBridgeGenerator, iface_name: []const u8) ![]u8 {
        // Mangle type_prefix underscores for JNI: _ → _1
        var mangled_pfx = std.ArrayListUnmanaged(u8).empty;
        defer mangled_pfx.deinit(self.alloc);
        for (self.opts.type_prefix) |ch| {
            if (ch == '_') try mangled_pfx.appendSlice(self.alloc, "_1") else try mangled_pfx.append(self.alloc, ch);
        }
        const mpfx = mangled_pfx.items;
        const pkg = self.opts.java_package;
        if (pkg.len > 0) {
            // Replace '.' with '_' in package.
            const pkg_m = try self.alloc.dupe(u8, pkg);
            defer self.alloc.free(pkg_m);
            for (pkg_m) |*ch| if (ch.* == '.') {
                ch.* = '_';
            };
            return std.fmt.allocPrint(self.alloc, "Java_{s}_{s}{s}Impl", .{ pkg_m, mpfx, iface_name });
        }
        return std.fmt.allocPrint(self.alloc, "Java_{s}{s}Impl", .{ mpfx, iface_name });
    }

    fn collectMembers(
        self: *JniBridgeGenerator,
        iface: *const ir.Interface,
        ops: *std.ArrayListUnmanaged(ir.Operation),
        attrs: *std.ArrayListUnmanaged(ir.Attribute),
    ) anyerror!void {
        for (iface.bases) |base| {
            if (base == .interface) try self.collectMembers(base.interface, ops, attrs);
        }
        try ops.appendSlice(self.alloc, iface.operations);
        try attrs.appendSlice(self.alloc, iface.attributes);
    }

    /// Bare (unqualified-by-pointer) C type for `tr` — the real zzdds/zidl
    /// C ABI type name for named types (matching the `c.zig`/`zig.zig`
    /// convention, `type_prefix` included), not a JNI type. Pointer-ness for
    /// parameters is layered on top by `paramTypeC` based on `classifyTypeRef`.
    fn typeRefToC(self: *JniBridgeGenerator, tr: ir.TypeRef) ![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, baseToCJava(b)),
            .named => |td| interface.prefixedCNameFromQualified(self.alloc, ir.typeDeclQualifiedName(td), self.opts.type_prefix),
            .string => self.alloc.dupe(u8, "const char *"),
            .wstring => self.alloc.dupe(u8, "const uint16_t *"),
            .fixed_pt => self.alloc.dupe(u8, "double"),
            .map => self.alloc.dupe(u8, "void *"),
            .sequence => |seq| blk: {
                const elem = try self.alloc.dupe(u8, if (seq.element.* == .base)
                    baseToCJava(seq.element.base)
                else
                    "void");
                defer self.alloc.free(elem);
                break :blk std.fmt.allocPrint(self.alloc, "{s} *", .{elem});
            },
        };
    }

    /// Real C ABI parameter type honoring the actual pointer conventions:
    /// entities/scalars/strings cross by value (an entity is already a single
    /// opaque pointer); struct/listener values cross as `const T *` (`in`) or
    /// `T *` (`out`/`inout`), matching `dcps.h`.
    fn paramTypeC(self: *JniBridgeGenerator, p: ir.Parameter) ![]u8 {
        const base = try self.typeRefToC(p.type_ref);
        defer self.alloc.free(base);
        return switch (classifyTypeRef(p.type_ref)) {
            .entity, .scalar, .string => self.alloc.dupe(u8, base),
            .callback, .value_struct => switch (p.mode) {
                .in_ => std.fmt.allocPrint(self.alloc, "const {s} *", .{base}),
                .out, .inout => std.fmt.allocPrint(self.alloc, "{s} *", .{base}),
            },
        };
    }
};

fn collectStructs(
    alloc: std.mem.Allocator,
    items: []const ir.ModuleItem,
    out: *std.ArrayListUnmanaged(*const ir.Struct),
) !void {
    for (items) |item| {
        switch (item) {
            .module => |m| try collectStructs(alloc, m.items, out),
            .type_decl => |td| {
                if (td == .struct_) try out.append(alloc, td.struct_);
            },
            .const_ => {},
        }
    }
}

/// How a struct member crosses the JNI↔native boundary. Determined solely by
/// dcps.idl's actual member shapes (surveyed exhaustively — no unions,
/// bitsets, or bitmasks anywhere in it, and no member is `@optional`/`@key`);
/// this is deliberately not a fully general IDL-member marshaler.
const MemberShape = enum {
    /// A true Java primitive: `.base`, or a typedef/enum{-like}/bitmask chain
    /// resolving to one that still crosses as a primitive value. (`enum`
    /// itself is handled separately below — Java represents it as a real
    /// enum *object*, not a primitive, even though the C side is scalar.)
    scalar,
    /// A `enum`/`bitmask`: Java object with `int getValue()` / static
    /// `valueOf(int)` (per the Java data backend's generated shape).
    enum_,
    /// A nested `struct`: recursively marshaled via that struct's own
    /// generated `_from_java`/`_fill_java`.
    nested_struct,
    /// `string`/`wstring`.
    string_,
    /// `sequence<T>` of a scalar `T` — Java `List<Boxed>` ↔ C `{_buffer,
    /// _length, _maximum, _release}`.
    seq_scalar,
    /// `sequence<string>` — Java `List<String>` ↔ the same C shape with a
    /// `char **` buffer.
    seq_string,
    /// `sequence<T>` of a named (`struct`/`enum`) `T` — same C shape,
    /// recursing per-element through `T`'s own marshaling.
    seq_struct,
    /// A type `StructMarshalGenerator` cannot marshal across JNI (e.g. `map`,
    /// `union`, `bitset`, `any`, array typedefs).
    unsupported,
};

fn resolveMemberShape(tr: ir.TypeRef) MemberShape {
    return switch (tr) {
        .base => |b| switch (b) {
            .any, .object, .value_base => .unsupported,
            else => .scalar,
        },
        .fixed_pt => .scalar,
        .string, .wstring => .string_,
        .named => |td| switch (td) {
            .typedef => |t| if (t.dimensions.len > 0) .unsupported else resolveMemberShape(t.type_ref),
            .enum_, .bitmask => .enum_,
            .struct_ => .nested_struct,
            else => .unsupported,
        },
        .sequence => |seq| blk: {
            if (classifyTypeRef(seq.element.*) == .entity) break :blk .seq_struct;
            break :blk switch (resolveMemberShape(seq.element.*)) {
                .scalar => .seq_scalar,
                .string_ => .seq_string,
                .nested_struct, .seq_scalar, .seq_string, .seq_struct => .seq_struct,
                .enum_, .unsupported => .unsupported,
            };
        },
        .map => .unsupported,
    };
}

/// The struct or union a value parameter or result names, through
/// typedefs: `StructMarshalGenerator` marshals it.
/// A typedef naming a map, as a parameter or result names it: the JNI
/// bridge converts it through `{C}_from_java`/`_fill_java`/`_new_java`, as
/// it does a struct.
fn mapTypedef(tr: ir.TypeRef) ?*const ir.Typedef {
    const t = switch (tr) {
        .named => |td| switch (td) {
            .typedef => |t| t,
            else => return null,
        },
        else => return null,
    };
    if (t.dimensions.len > 0) return null;
    return switch (cdr_skip.resolveAlias(t.type_ref)) {
        .map => t,
        else => null,
    };
}

/// Whether the JNI bridge converts `tr` with `{C}_from_java` and friends.
fn valueConverted(tr: ir.TypeRef) bool {
    return valueDecl(tr) != null or mapTypedef(tr) != null;
}

fn valueDecl(tr: ir.TypeRef) ?ir.TypeDecl {
    return switch (tr) {
        .named => |td| switch (td) {
            .typedef => |t| if (t.dimensions.len > 0) null else valueDecl(t.type_ref),
            .struct_, .union_ => td,
            else => null,
        },
        else => null,
    };
}

/// Whether a `value_struct` parameter's C type has a `_free`, as the C
/// backend decides it: a struct or union that owns heap memory, or any
/// sequence (its `_buffer` is always allocated by `SeqParamMarshalGenerator`'s
/// `_from_java`, or NULL when empty).
fn valueParamOwnsHeapMemory(tr: ir.TypeRef) bool {
    return switch (resolveMemberShape(tr)) {
        .seq_scalar, .seq_string, .seq_struct => true,
        else => c_backend.typeRefHasSequence(tr),
    };
}

/// The scalar `TypeRef` a `.scalar`/`.seq_scalar`-shaped member ultimately
/// resolves to (needed for its exact Java primitive + JNI accessor name).
fn resolveScalarBase(tr: ir.TypeRef) ast.BaseTypeSpec {
    return switch (tr) {
        .base => |b| b,
        .fixed_pt => .double,
        .named => |td| switch (td) {
            .typedef => |t| resolveScalarBase(t.type_ref),
            else => unreachable,
        },
        else => unreachable,
    };
}

/// The element `TypeRef` of a `sequence<T>`-shaped member's `type_ref`.
/// The element `TypeRef` of a `sequence<T>`-shaped `TypeRef`, resolving
/// through typedefs first (e.g. `typedef sequence<QosPolicyCount>
/// QosPolicyCountSeq` — a member of that type has `tr == .named(typedef)`,
/// not `.sequence`, directly).
fn seqElementOf(tr: ir.TypeRef) ir.TypeRef {
    return switch (tr) {
        .sequence => |seq| seq.element.*,
        .named => |td| switch (td) {
            .typedef => |t| seqElementOf(t.type_ref),
            else => unreachable,
        },
        else => unreachable,
    };
}

/// An enum (through any typedefs): a Java enum object at the JNI boundary.
/// A bitmask is its `int` or `long` storage there instead.
fn isBareEnum(tr: ir.TypeRef) bool {
    const r = cdr_skip.resolveAlias(tr);
    return r == .named and r.named == .enum_;
}

/// Follows a (possibly-empty) typedef chain down to the concrete named decl
/// a `.enum_`/`.nested_struct`-shaped `TypeRef` ultimately names — needed
/// since `resolveMemberShape` resolves typedefs transparently but callers
/// still need the real underlying struct/enum decl, not a `.typedef` node.
fn resolveToNamedDecl(tr: ir.TypeRef) ir.TypeDecl {
    return switch (tr) {
        .named => |td| switch (td) {
            .typedef => |t| resolveToNamedDecl(t.type_ref),
            else => td,
        },
        else => unreachable,
    };
}

/// What kind of element a `MemberShape.seq_struct`-shaped `sequence<T>`
/// actually has — `resolveMemberShape` lumps these three (plus a genuinely
/// unsupported case, e.g. `sequence<SomeEnum>`) together under one shape
/// since none of them are `.scalar`/`.string_`; `SeqParamMarshalGenerator`
/// needs the finer distinction to pick the right marshaling strategy.
const SeqStructElemKind = enum { entity, plain_struct, nested_seq, unsupported };

fn seqStructElemKind(tr: ir.TypeRef) SeqStructElemKind {
    const elem = seqElementOf(tr);
    if (classifyTypeRef(elem) == .entity) return .entity;
    return switch (resolveMemberShape(elem)) {
        .nested_struct => .plain_struct,
        .seq_scalar, .seq_string, .seq_struct => .nested_seq,
        .scalar, .string_, .enum_, .unsupported => .unsupported,
    };
}

/// Like `resolveToNamedDecl`, but returns `null` instead of `unreachable`
/// when the typedef chain bottoms out at a bare `sequence`/`fixed_pt`/`map`
/// (e.g. `typedef sequence<string> StringSeq;`) rather than an actual named
/// struct/enum/etc decl — those classify as `.value_struct` too (see
/// `classifyTypeDecl`) but have no `TypeDecl` to resolve to. Callers that
/// only reach here for a `.value_struct`-classified type ref (which can
/// legitimately be one of these) should use this, not `resolveToNamedDecl`.
fn tryResolveToNamedDecl(tr: ir.TypeRef) ?ir.TypeDecl {
    return switch (tr) {
        .named => |td| switch (td) {
            .typedef => |t| tryResolveToNamedDecl(t.type_ref),
            else => td,
        },
        else => null,
    };
}

/// `Get`/`Set`/`Call` JNI accessor name fragment for a Java primitive, e.g.
/// `Int` in `GetIntField`/`CallIntMethod`/`GetIntArrayRegion`.
fn jniAccessorName(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "Boolean",
        .char, .wchar => "Char",
        .octet, .uint8, .int8 => "Byte",
        .short, .int16, .unsigned_short, .uint16 => "Short",
        .long, .int32, .unsigned_long, .uint32 => "Int",
        .long_long, .int64, .unsigned_long_long, .uint64 => "Long",
        .float => "Float",
        .double, .long_double => "Double",
        .any, .object, .value_base => "Object",
    };
}

/// JVM type descriptor for `tr` (as it appears in a Java data-type field —
/// struct/enum, not an interface/entity), e.g. `I`, `Ljava/lang/String;`,
/// `Ljava/util/List;` (raw — generics don't appear in descriptors).
fn javaFieldDescriptor(alloc: std.mem.Allocator, opts: interface.Options, stem_class: []const u8, cross_file: CrossFileResolver, tr: ir.TypeRef) ![]u8 {
    return switch (tr) {
        .base => |b| alloc.dupe(u8, &[_]u8{jniTypeDescriptorChar(b)}),
        .fixed_pt => alloc.dupe(u8, "D"),
        .string, .wstring => alloc.dupe(u8, "Ljava/lang/String;"),
        .sequence => alloc.dupe(u8, "Ljava/util/List;"),
        .named => |td| switch (td) {
            // Typedefs are transparent in Java (see `typeRefToJava`/`jniType`)
            // — a `typedef long InstanceHandle_t` field is a plain `int`
            // (`I`), not a reference type, even though it's a `.named` node.
            .typedef => |t| javaFieldDescriptor(alloc, opts, stem_class, cross_file, t.type_ref),
            else => blk: {
                const bin = try dataTypeBinaryClassName(alloc, opts, stem_class, cross_file, ir.typeDeclQualifiedName(td));
                defer alloc.free(bin);
                break :blk std.fmt.allocPrint(alloc, "L{s};", .{bin});
            },
        },
        else => alloc.dupe(u8, "Ljava/lang/Object;"),
    };
}

fn jniTypeDescriptorChar(b: ast.BaseTypeSpec) u8 {
    return switch (b) {
        .boolean => 'Z',
        .char, .wchar => 'C',
        .octet, .uint8, .int8 => 'B',
        .short, .int16, .unsigned_short, .uint16 => 'S',
        .long, .int32, .unsigned_long, .uint32 => 'I',
        .long_long, .int64, .unsigned_long_long, .uint64 => 'J',
        .float => 'F',
        .double, .long_double => 'D',
        .any, .object, .value_base => 'L', // unexpected in dcps.idl's data structs
    };
}

/// JNI *internal* (binary) class name for a module-nested Java data type
/// (struct/enum/…) — e.g. `DDS::TopicQos` with `stem_class="Dcps"` becomes
/// `Dcps$DDS$TopicQos` (`com/example/Dcps$DDS$TopicQos` with a
/// `--java-package`). This is the `$`-nested *internal* form `FindClass`/
/// method descriptors require — distinct from `qualNameToJavaStatic`'s
/// dotted *source-level* name, which only works inside the same file.
///
/// If `qualified_name`'s top-level module is a cross-file import (see
/// `CrossFileResolver`), uses the *declaring* file's stem class and Java
/// package instead of `stem_class`/`opts.java_package` — e.g. `DDS::TopicQos`
/// referenced from a file that imports dcps.idl resolves against dcps.idl's
/// own stem class/package, not the current file's.
fn dataTypeBinaryClassName(alloc: std.mem.Allocator, opts: interface.Options, stem_class: []const u8, cross_file: CrossFileResolver, qualified_name: []const u8) ![]u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(alloc);
    const entry = cross_file.lookup(qualified_name);
    const eff_package = if (entry) |e| e.package else opts.java_package;
    const eff_stem_class = if (entry) |e| e.stem_class else stem_class;
    if (eff_package.len > 0) {
        for (eff_package) |ch| try buf.append(alloc, if (ch == '.') '/' else ch);
        try buf.append(alloc, '/');
    }
    if (entry == null and opts.split_files) {
        const simple = if (std.mem.lastIndexOf(u8, qualified_name, "::")) |sep|
            qualified_name[sep + 2 ..]
        else
            qualified_name;
        try buf.appendSlice(alloc, opts.type_prefix);
        try buf.appendSlice(alloc, simple);
        return buf.toOwnedSlice(alloc);
    }
    try buf.appendSlice(alloc, eff_stem_class);
    try buf.append(alloc, '$');
    var i: usize = 0;
    while (i < qualified_name.len) {
        if (i + 1 < qualified_name.len and qualified_name[i] == ':' and qualified_name[i + 1] == ':') {
            try buf.append(alloc, '$');
            i += 2;
        } else {
            try buf.append(alloc, qualified_name[i]);
            i += 1;
        }
    }
    if (opts.type_prefix.len > 0) {
        // Insert the prefix right before the last `$`-segment (the type name).
        const last_dollar = std.mem.lastIndexOfScalar(u8, buf.items, '$') orelse buf.items.len - qualified_name.len;
        try buf.insertSlice(alloc, last_dollar + 1, opts.type_prefix);
    }
    return buf.toOwnedSlice(alloc);
}

// ── StructMarshalGenerator ────────────────────────────────────────────────────

/// Emits `<c_name>_from_java`/`<c_name>_fill_java` for every `struct`
/// declared in the spec (QoS policies, status structs, `Duration_t`, …),
/// letting struct-typed operation params/attrs (`JniCategory.value_struct`)
/// cross the JNI boundary field-by-field via each type's public
/// `get_<member>()`/`set_<member>(v)` Java accessors — the same accessor
/// convention `ImplFileGenerator` relies on for interface attributes.
const StructMarshalGenerator = struct {
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    stem_class: []const u8,
    /// See `CrossFileResolver`. Default-empty: every type reference resolves
    /// as local to the current file, today's behavior.
    cross_file: CrossFileResolver = .{},
    /// Numbers the C temporaries a converter declares.
    tmp: usize = 0,
    /// The helpers the converters called, written ahead of them.
    uses: JValueHelpers = .{},
    /// Imported structs and unions the converters call into: their own
    /// file's bridge defines them.
    externs: std.ArrayListUnmanaged([]const u8) = .empty,
    /// This file's entities, and those a handle may be widened to, as
    /// `JniBridgeGenerator` computes them: an entity inside a value boxes
    /// and unboxes through the same dispatchers a parameter does.
    all_entity_ifaces: []const *const ir.Interface = &.{},
    widening_targets: []const *const ir.Interface = &.{},
    widening_candidates: []const *const ir.Interface = &.{},
    /// Imported entities a converter boxes: their own file's bridge defines
    /// the box helper.
    entity_externs: std.ArrayListUnmanaged(*const ir.Interface) = .empty,

    fn write(self: *StructMarshalGenerator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *StructMarshalGenerator, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    fn cName(self: *StructMarshalGenerator, qualified_name: []const u8) ![]u8 {
        return interface.prefixedCNameFromQualified(self.alloc, qualified_name, self.opts.type_prefix);
    }

    fn binClass(self: *StructMarshalGenerator, qualified_name: []const u8) ![]u8 {
        return dataTypeBinaryClassName(self.alloc, self.opts, self.stem_class, self.cross_file, qualified_name);
    }

    fn next(self: *StructMarshalGenerator) usize {
        self.tmp += 1;
        return self.tmp;
    }

    /// The C name of a struct or union a converter calls into, declared
    /// `extern` ahead of the converters when its own file defines it.
    fn valueCName(self: *StructMarshalGenerator, qualified_name: []const u8) ![]u8 {
        if (self.cross_file.lookup(qualified_name) != null) {
            for (self.externs.items) |q| {
                if (std.mem.eql(u8, q, qualified_name)) break;
            } else try self.externs.append(self.alloc, qualified_name);
        }
        return self.cName(qualified_name);
    }

    fn emitSource(self: *StructMarshalGenerator, spec: *const ir.Spec) !void {
        defer self.externs.deinit(self.alloc);
        defer self.entity_externs.deinit(self.alloc);
        var types = JValueTypes{};
        defer types.deinit(self.alloc);
        try types.collect(self.alloc, spec, self.cross_file);
        if (types.structs.items.len == 0 and types.unions.items.len == 0 and types.maps.items.len == 0) return;

        // The converters first, so the helpers they call can go ahead of them.
        var body = std.ArrayList(u8).empty;
        defer body.deinit(self.alloc);
        const out = self.out;
        self.out = &body;
        defer self.out = out;
        for (types.structs.items) |s| try self.emitStruct(s);
        for (types.unions.items) |u| try self.emitUnion(u);
        for (types.maps.items) |t| try self.emitMapTypedef(t);
        self.out = out;

        try self.write("/* Struct and union marshaling (Java data types <-> C ABI values). */\n");
        for (types.structs.items) |s| try self.emitPrototypes(s.qualified_name, "");
        for (types.unions.items) |u| try self.emitPrototypes(u.qualified_name, "");
        // Each file that passes a map typedef defines its converters.
        for (types.maps.items) |t| try self.emitPrototypes(t.qualified_name, "static ");
        for (self.externs.items) |q| try self.emitPrototypes(q, "extern ");
        for (self.entity_externs.items) |iface| {
            const c = try self.cName(iface.qualified_name);
            defer self.alloc.free(c);
            try self.print("extern jobject zidl_java_box_{s}(JNIEnv *env, void *handle);\n", .{c});
        }
        try self.write("\n");
        try self.emitHelpers();
        try self.write(body.items);
    }

    fn emitPrototypes(self: *StructMarshalGenerator, qualified_name: []const u8, storage: []const u8) !void {
        const c = try self.cName(qualified_name);
        defer self.alloc.free(c);
        try self.print(
            "{[s]s}void {[c]s}_from_java(JNIEnv *env, jobject obj, {[c]s} *out);\n" ++
                "{[s]s}void {[c]s}_fill_java(JNIEnv *env, const {[c]s} *in, jobject obj);\n" ++
                "{[s]s}jobject {[c]s}_new_java(JNIEnv *env, const {[c]s} *in);\n",
            .{ .s = storage, .c = c },
        );
    }

    fn emitHelpers(self: *StructMarshalGenerator) !void {
        if (self.uses.throw) try self.write(
            "static void zidl_java_value_throw(JNIEnv *env, const char *cls_name, const char *msg) {\n" ++
                "    if ((*env)->ExceptionCheck(env)) return;\n" ++
                "    jclass cls = (*env)->FindClass(env, cls_name);\n" ++
                "    if (cls != NULL) (*env)->ThrowNew(env, cls, msg);\n" ++
                "}\n\n",
        );
        if (self.uses.f128) try self.write(
            "/* io.zidl.cdr.Float128 <-> ZidlFloat128: the bytes most significant first. */\n" ++
                "static void zidl_java_f128_to_c(JNIEnv *env, jobject j, ZidlFloat128 *out) {\n" ++
                "    jclass cls = (*env)->GetObjectClass(env, j);\n" ++
                "    jfieldID hi = (*env)->GetFieldID(env, cls, \"high\", \"J\");\n" ++
                "    jfieldID lo = hi != NULL ? (*env)->GetFieldID(env, cls, \"low\", \"J\") : NULL;\n" ++
                "    (*env)->DeleteLocalRef(env, cls);\n" ++
                "    if (lo == NULL) return;\n" ++
                "    uint64_t h = (uint64_t)(*env)->GetLongField(env, j, hi), l = (uint64_t)(*env)->GetLongField(env, j, lo);\n" ++
                "    for (int i = 0; i < 8; i++) {\n" ++
                "        out->bytes[i] = (uint8_t)(h >> (56 - 8 * i));\n" ++
                "        out->bytes[8 + i] = (uint8_t)(l >> (56 - 8 * i));\n" ++
                "    }\n" ++
                "}\n\n" ++
                "static jobject zidl_java_f128_from_c(JNIEnv *env, const ZidlFloat128 *in) {\n" ++
                "    uint64_t h = 0, l = 0;\n" ++
                "    for (int i = 0; i < 8; i++) {\n" ++
                "        h = (h << 8) | in->bytes[i];\n" ++
                "        l = (l << 8) | in->bytes[8 + i];\n" ++
                "    }\n" ++
                "    jclass cls = (*env)->FindClass(env, \"io/zidl/cdr/Float128\");\n" ++
                "    if (cls == NULL) return NULL;\n" ++
                "    jmethodID ctor = (*env)->GetMethodID(env, cls, \"<init>\", \"(JJ)V\");\n" ++
                "    jobject o = ctor != NULL ? (*env)->NewObject(env, cls, ctor, (jlong)h, (jlong)l) : NULL;\n" ++
                "    (*env)->DeleteLocalRef(env, cls);\n" ++
                "    return o;\n" ++
                "}\n\n",
        );
        if (self.uses.bounded) try self.write(
            "/* A bounded string: UTF-8 into the C array, which holds `cap - 1` bytes. */\n" ++
                "static void zidl_java_to_utf8_into(JNIEnv *env, jstring s, char *out, size_t cap) {\n" ++
                "    char *t = zidl_java_to_utf8(env, s, malloc);\n" ++
                "    if (t == NULL) return;\n" ++
                "    size_t n = strlen(t);\n" ++
                "    if (n >= cap) zidl_java_value_throw(env, \"java/lang/IllegalArgumentException\", \"string longer than its bound\");\n" ++
                "    else memcpy(out, t, n + 1);\n" ++
                "    free(t);\n" ++
                "}\n\n",
        );
        if (self.uses.utf16) try self.write(
            "/* A wide string is UTF-16, as a Java string is. `cap` is a bounded one's array size, else 0. */\n" ++
                "static uint16_t *zidl_java_to_utf16(JNIEnv *env, jstring s, uint16_t *into, size_t cap) {\n" ++
                "    jsize n = (*env)->GetStringLength(env, s);\n" ++
                "    if (cap != 0 && (size_t)n >= cap) {\n" ++
                "        zidl_java_value_throw(env, \"java/lang/IllegalArgumentException\", \"wide string longer than its bound\");\n" ++
                "        return NULL;\n" ++
                "    }\n" ++
                "    uint16_t *out = into != NULL ? into : (uint16_t *)zidl_java_alloc(((size_t)n + 1) * sizeof(uint16_t));\n" ++
                "    if (out == NULL) {\n" ++
                "        zidl_java_value_throw(env, \"java/lang/OutOfMemoryError\", \"wide string\");\n" ++
                "        return NULL;\n" ++
                "    }\n" ++
                "    (*env)->GetStringRegion(env, s, 0, n, (jchar *)out);\n" ++
                "    out[n] = 0;\n" ++
                "    return out;\n" ++
                "}\n\n" ++
                "static jstring zidl_java_from_utf16(JNIEnv *env, const uint16_t *s) {\n" ++
                "    static const jchar empty = 0;\n" ++
                "    jsize n = 0;\n" ++
                "    if (s != NULL) while (s[n] != 0) n++;\n" ++
                "    return (*env)->NewString(env, s != NULL ? (const jchar *)s : &empty, n);\n" ++
                "}\n\n",
        );
    }

    // ── Structs ────────────────────────────────────────────────────────────

    fn emitStruct(self: *StructMarshalGenerator, s: *const ir.Struct) !void {
        const c = try self.cName(s.qualified_name);
        defer self.alloc.free(c);
        const base: ?[]u8 = if (s.base) |b| try self.valueCName(ir.typeDeclQualifiedName(b)) else null;
        defer if (base) |b| self.alloc.free(b);

        try self.print("void {s}_from_java(JNIEnv *env, jobject obj, {s} *out) {{\n", .{ c, c });
        // An empty struct has nothing to read.
        try self.write("    (void)out;\n    jclass cls = (*env)->GetObjectClass(env, obj);\n");
        // The Java class extends its base's, so the base's converter reads
        // the same object.
        if (base) |b| try self.print("    {s}_from_java(env, obj, &out->_base);\n    if ((*env)->ExceptionCheck(env)) return;\n", .{b});
        var bit: u32 = 0;
        for (s.members) |m| {
            try self.emitSlotFromJava(structSlot(s, m, bit), "out->", "out->_present");
            if (cHasPresentBit(m)) bit += 1;
        }
        try self.write("    (*env)->DeleteLocalRef(env, cls);\n}\n\n");

        try self.print("void {s}_fill_java(JNIEnv *env, const {s} *in, jobject obj) {{\n", .{ c, c });
        try self.write("    (void)in;\n    jclass cls = (*env)->GetObjectClass(env, obj);\n");
        if (base) |b| try self.print("    {s}_fill_java(env, &in->_base, obj);\n    if ((*env)->ExceptionCheck(env)) return;\n", .{b});
        bit = 0;
        for (s.members) |m| {
            try self.emitSlotFillJava(structSlot(s, m, bit), "in->", "in->_present");
            if (cHasPresentBit(m)) bit += 1;
        }
        try self.write("    (*env)->DeleteLocalRef(env, cls);\n}\n\n");

        try self.emitNewJava(s.qualified_name, c);
    }

    fn emitNewJava(self: *StructMarshalGenerator, qualified_name: []const u8, c: []const u8) !void {
        const bin = try self.binClass(qualified_name);
        defer self.alloc.free(bin);
        try self.print(
            "jobject {[c]s}_new_java(JNIEnv *env, const {[c]s} *in) {{\n" ++
                "    jclass cls = (*env)->FindClass(env, \"{[bin]s}\");\n" ++
                "    if (cls == NULL) return NULL;\n" ++
                "    jmethodID ctor = (*env)->GetMethodID(env, cls, \"<init>\", \"()V\");\n" ++
                "    jobject o = ctor != NULL ? (*env)->NewObject(env, cls, ctor) : NULL;\n" ++
                "    (*env)->DeleteLocalRef(env, cls);\n" ++
                "    if (o == NULL) return NULL;\n" ++
                "    {[c]s}_fill_java(env, in, o);\n" ++
                "    if ((*env)->ExceptionCheck(env)) {{\n" ++
                "        (*env)->DeleteLocalRef(env, o);\n" ++
                "        return NULL;\n" ++
                "    }}\n" ++
                "    return o;\n" ++
                "}}\n\n",
            .{ .c = c, .bin = bin },
        );
    }

    // ── Map typedefs ───────────────────────────────────────────────────────

    /// A map typedef passed bare: `_fill_java` replaces the Java map's
    /// entries, as a bare sequence's replaces its list's.
    fn emitMapTypedef(self: *StructMarshalGenerator, t: *const ir.Typedef) !void {
        const m = cdr_skip.resolveAlias(t.type_ref).map;
        const c = try self.cName(t.qualified_name);
        defer self.alloc.free(c);
        try self.print("static void {s}_from_java(JNIEnv *env, jobject obj, {s} *out) {{\n", .{ c, c });
        try self.emitMapToC(m, "obj", "(*out)", "    ", "return;");
        try self.write("}\n\n");
        self.uses.throw = true;
        try self.print(
            "static void {[c]s}_fill_java(JNIEnv *env, const {[c]s} *in, jobject obj) {{\n" ++
                "    jclass _cc = (*env)->FindClass(env, \"java/util/Map\");\n" ++
                "    if (_cc == NULL) return;\n" ++
                "    jmethodID _clear = (*env)->GetMethodID(env, _cc, \"clear\", \"()V\");\n" ++
                "    (*env)->DeleteLocalRef(env, _cc);\n" ++
                "    if (_clear == NULL) return;\n" ++
                "    (*env)->CallVoidMethod(env, obj, _clear);\n" ++
                "    if ((*env)->ExceptionCheck(env)) return;\n",
            .{ .c = c },
        );
        try self.emitMapPutAll(m, "(*in)", "obj", "", "return;");
        try self.print(
            "}}\n\n" ++
                "static jobject {[c]s}_new_java(JNIEnv *env, const {[c]s} *in) {{\n" ++
                "    jclass cls = (*env)->FindClass(env, \"java/util/LinkedHashMap\");\n" ++
                "    if (cls == NULL) return NULL;\n" ++
                "    jmethodID ctor = (*env)->GetMethodID(env, cls, \"<init>\", \"()V\");\n" ++
                "    jobject o = ctor != NULL ? (*env)->NewObject(env, cls, ctor) : NULL;\n" ++
                "    (*env)->DeleteLocalRef(env, cls);\n" ++
                "    if (o == NULL) return NULL;\n" ++
                "    {[c]s}_fill_java(env, in, o);\n" ++
                "    if ((*env)->ExceptionCheck(env)) {{\n" ++
                "        (*env)->DeleteLocalRef(env, o);\n" ++
                "        return NULL;\n" ++
                "    }}\n" ++
                "    return o;\n" ++
                "}}\n\n",
            .{ .c = c },
        );
    }

    // ── Unions ─────────────────────────────────────────────────────────────

    /// A union crosses as C lays it out, `{ _d, _u }`. Java reads the case
    /// C's `_d` selects; Java's setters each set one label, so filling one
    /// sets `_discriminator` itself afterwards.
    fn emitUnion(self: *StructMarshalGenerator, u: *const ir.Union) !void {
        const c = try self.cName(u.qualified_name);
        defer self.alloc.free(c);
        const disc = jResolve(u.discriminant) catch return error.UnsupportedJavaInterfaceType;
        const disc_desc = try self.descriptor(disc, false);
        defer self.alloc.free(disc_desc);

        try self.print("void {s}_from_java(JNIEnv *env, jobject obj, {s} *out) {{\n", .{ c, c });
        try self.write("    jclass cls = (*env)->GetObjectClass(env, obj);\n");
        try self.emitSlotFromJava(.{
            .name = "discriminator",
            .owner = u.qualified_name,
            .resolved = disc,
            .c_name = "_d",
        }, "out->", "");
        for (u.cases, 0..) |cas, i| {
            const cond = try self.unionCondition(u, cas, "out->_d");
            defer self.alloc.free(cond);
            try self.print("    {s}if ({s}) {{\n", .{ if (i > 0) "else " else "", cond });
            try self.emitSlotFromJava(unionSlot(u, cas), "out->_u.", "");
            try self.write("    }\n");
        }
        try self.write("    (*env)->DeleteLocalRef(env, cls);\n}\n\n");

        try self.print("void {s}_fill_java(JNIEnv *env, const {s} *in, jobject obj) {{\n", .{ c, c });
        try self.write("    jclass cls = (*env)->GetObjectClass(env, obj);\n");
        for (u.cases, 0..) |cas, i| {
            const cond = try self.unionCondition(u, cas, "in->_d");
            defer self.alloc.free(cond);
            try self.print("    {s}if ({s}) {{\n", .{ if (i > 0) "else " else "", cond });
            try self.emitSlotFillJava(unionSlot(u, cas), "in->_u.", "");
            try self.write("    }\n");
        }
        // The case setter set its first label; C's `_d` may be another one,
        // or no case's.
        const n = self.next();
        try self.print(
            "    {{ jfieldID _f{[n]d} = (*env)->GetFieldID(env, cls, \"_discriminator\", \"{[desc]s}\");\n" ++
                "      if (_f{[n]d} == NULL) return;\n",
            .{ .n = n, .desc = disc_desc },
        );
        if (primitiveInfo(disc.kind)) |p| {
            try self.print("      (*env)->Set{s}Field(env, obj, _f{d}, ({s})in->_d); }}\n", .{ p.acc, n, p.jt });
        } else {
            try self.print("      jobject _d{d} = NULL;\n", .{n});
            const dvar = try std.fmt.allocPrint(self.alloc, "_d{d}", .{n});
            defer self.alloc.free(dvar);
            try self.emitToJava(disc, "in->_d", dvar, "      ", "return;");
            try self.print("      (*env)->SetObjectField(env, obj, _f{d}, _d{d});\n      (*env)->DeleteLocalRef(env, _d{d}); }}\n", .{ n, n, n });
        }
        try self.write("    (*env)->DeleteLocalRef(env, cls);\n}\n\n");

        try self.emitNewJava(u.qualified_name, c);
    }

    fn unionCondition(self: *StructMarshalGenerator, u: *const ir.Union, cas: ir.UnionCase, expr: []const u8) ![]u8 {
        return interface.cUnionCaseCondition(self.alloc, u, cas, expr) catch |err| switch (err) {
            error.UnsupportedUnionLabel => error.UnsupportedJavaInterfaceType,
            else => err,
        };
    }

    // ── Members and cases ──────────────────────────────────────────────────

    /// Java → C for one struct member or union case: its getter's value
    /// into `{prefix}{c_name}`.
    fn emitSlotFromJava(self: *StructMarshalGenerator, slot: JSlot, prefix: []const u8, present: []const u8) !void {
        const boxed = slot.optional and slot.resolved.dims.len == 0;
        const desc = try self.descriptor(slot.resolved, boxed);
        defer self.alloc.free(desc);
        const field = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ prefix, slot.c_name });
        defer self.alloc.free(field);
        const n = self.next();
        try self.print(
            "    {{ jmethodID _m{[n]d} = (*env)->GetMethodID(env, cls, \"get_{[name]s}\", \"(){[desc]s}\");\n" ++
                "      if (_m{[n]d} == NULL) return;\n",
            .{ .n = n, .name = slot.name, .desc = desc },
        );
        const prim = if (!boxed and slot.resolved.dims.len == 0) primitiveInfo(slot.resolved.kind) else null;
        if (prim) |p| {
            if (slot.external) {
                try self.emitAllocPointee(field, "      ");
                try self.print("      *{s} = (*env)->Call{s}Method(env, obj, _m{d}); }}\n", .{ field, p.acc, n });
            } else {
                try self.print("      {s} = (*env)->Call{s}Method(env, obj, _m{d}); }}\n", .{ field, p.acc, n });
            }
            return;
        }
        try self.print(
            "      jobject _v{[n]d} = (*env)->CallObjectMethod(env, obj, _m{[n]d});\n" ++
                "      if ((*env)->ExceptionCheck(env)) return;\n",
            .{ .n = n },
        );
        if (slot.optional) {
            try self.print("      if (_v{d} != NULL) {{\n", .{n});
        } else if (jNullable(slot.resolved)) {
            try self.write("      {\n");
        } else {
            self.uses.throw = true;
            try self.print(
                "      if (_v{[n]d} == NULL) {{ zidl_java_value_throw(env, \"java/lang/NullPointerException\", \"{[owner]s}.{[name]s} is null\"); return; }}\n" ++
                    "      {{\n",
                .{ .n = n, .owner = slot.owner, .name = slot.name },
            );
        }
        var target: []const u8 = field;
        var deref: ?[]u8 = null;
        defer if (deref) |d| self.alloc.free(d);
        if (slot.external) {
            try self.emitAllocPointee(field, "        ");
            deref = try std.fmt.allocPrint(self.alloc, "(*{s})", .{field});
            target = deref.?;
        } else if (slot.present_bit) |bit| {
            try self.print("        {s} |= (1ULL << {d}u);\n", .{ present, bit });
        }
        const v = try std.fmt.allocPrint(self.alloc, "_v{d}", .{n});
        defer self.alloc.free(v);
        try self.emitToC(slot.resolved, v, target, "        ", "return;");
        try self.print(
            "        (*env)->DeleteLocalRef(env, _v{[n]d});\n" ++
                "        if ((*env)->ExceptionCheck(env)) return;\n" ++
                "      }} }}\n",
            .{ .n = n },
        );
    }

    fn emitAllocPointee(self: *StructMarshalGenerator, field: []const u8, ind: []const u8) !void {
        self.uses.throw = true;
        try self.print(
            "{[i]s}{[f]s} = zidl_java_alloc(sizeof(*{[f]s}));\n" ++
                "{[i]s}if ({[f]s} == NULL) {{ zidl_java_value_throw(env, \"java/lang/OutOfMemoryError\", \"@external value\"); return; }}\n" ++
                "{[i]s}memset({[f]s}, 0, sizeof(*{[f]s}));\n",
            .{ .i = ind, .f = field },
        );
    }

    /// C → Java for one struct member or union case: `{prefix}{c_name}`
    /// through its setter.
    fn emitSlotFillJava(self: *StructMarshalGenerator, slot: JSlot, prefix: []const u8, present: []const u8) !void {
        const boxed = slot.optional and slot.resolved.dims.len == 0;
        const desc = try self.descriptor(slot.resolved, boxed);
        defer self.alloc.free(desc);
        const field = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ prefix, slot.c_name });
        defer self.alloc.free(field);
        const n = self.next();
        try self.print(
            "    {{ jmethodID _m{[n]d} = (*env)->GetMethodID(env, cls, \"set_{[name]s}\", \"({[desc]s})V\");\n" ++
                "      if (_m{[n]d} == NULL) return;\n",
            .{ .n = n, .name = slot.name, .desc = desc },
        );
        if (slot.external and !slot.optional) {
            self.uses.throw = true;
            try self.print(
                "      if ({[f]s} == NULL) {{ zidl_java_value_throw(env, \"java/lang/NullPointerException\", \"{[owner]s}.{[name]s} is null\"); return; }}\n",
                .{ .f = field, .owner = slot.owner, .name = slot.name },
            );
        }
        var src_buf: ?[]u8 = null;
        defer if (src_buf) |b| self.alloc.free(b);
        if (slot.external) src_buf = try std.fmt.allocPrint(self.alloc, "(*{s})", .{field});
        const src = src_buf orelse field;
        const prim = if (!boxed and slot.resolved.dims.len == 0) primitiveInfo(slot.resolved.kind) else null;
        if (prim) |p| {
            try self.print("      (*env)->CallVoidMethod(env, obj, _m{d}, ({s}){s}); }}\n", .{ n, p.jt, src });
            return;
        }
        try self.print("      jobject _v{d} = NULL;\n", .{n});
        const v = try std.fmt.allocPrint(self.alloc, "_v{d}", .{n});
        defer self.alloc.free(v);
        if (slot.optional) {
            if (slot.external) {
                try self.print("      if ({s} != NULL) {{\n", .{field});
            } else {
                try self.print("      if ({s} & (1ULL << {d}u)) {{\n", .{ present, slot.present_bit.? });
            }
            try self.emitToJava(slot.resolved, src, v, "        ", "return;");
            try self.write("      }\n");
        } else {
            try self.emitToJava(slot.resolved, src, v, "      ", "return;");
        }
        try self.print(
            "      (*env)->CallVoidMethod(env, obj, _m{[n]d}, _v{[n]d});\n" ++
                "      if (_v{[n]d} != NULL) (*env)->DeleteLocalRef(env, _v{[n]d});\n" ++
                "      if ((*env)->ExceptionCheck(env)) return; }}\n",
            .{ .n = n },
        );
    }

    // ── Values ─────────────────────────────────────────────────────────────

    /// The JNI descriptor of a value's Java type: a primitive one boxed when
    /// `boxed` (an `@optional` member, a sequence element).
    fn descriptor(self: *StructMarshalGenerator, r: JResolved, boxed: bool) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.alloc);
        for (r.dims) |_| try out.append(self.alloc, '[');
        const elem_boxed = boxed and r.dims.len == 0;
        switch (r.kind) {
            .prim => |b| if (elem_boxed) try out.print(self.alloc, "L{s};", .{boxedClassName(b)}) else try out.append(self.alloc, jniTypeDescriptorChar(b)),
            .bitmask => |wide| if (elem_boxed)
                try out.appendSlice(self.alloc, if (wide) "Ljava/lang/Long;" else "Ljava/lang/Integer;")
            else
                try out.append(self.alloc, if (wide) 'J' else 'I'),
            .f128 => try out.appendSlice(self.alloc, "Lio/zidl/cdr/Float128;"),
            .string, .wstring => try out.appendSlice(self.alloc, "Ljava/lang/String;"),
            .sequence => try out.appendSlice(self.alloc, "Ljava/util/List;"),
            .map => try out.appendSlice(self.alloc, "Ljava/util/Map;"),
            .entity => |iface| {
                const bin = try self.binClass(iface.qualified_name);
                defer self.alloc.free(bin);
                try out.print(self.alloc, "L{s};", .{bin});
            },
            .enum_, .struct_, .union_ => |q| {
                const bin = try self.binClass(q);
                defer self.alloc.free(bin);
                try out.print(self.alloc, "L{s};", .{bin});
            },
        }
        return out.toOwnedSlice(self.alloc);
    }

    /// Converts Java value `j` (a non-null `jobject`; a primitive arrives
    /// boxed) into the C lvalue `dst`. `fail` leaves the enclosing function
    /// when a JNI call has thrown.
    fn emitToC(self: *StructMarshalGenerator, r: JResolved, j: []const u8, dst: []const u8, ind: []const u8, fail: []const u8) anyerror!void {
        const n = self.next();
        if (r.dims.len > 0) {
            self.uses.throw = true;
            const inner = JResolved{ .kind = r.kind, .dims = r.dims[1..] };
            const elem = try std.fmt.allocPrint(self.alloc, "{s}[_i{d}]", .{ dst, n });
            defer self.alloc.free(elem);
            try self.print(
                "{[i]s}if ((*env)->GetArrayLength(env, (jarray){[j]s}) != {[len]d}) {{ zidl_java_value_throw(env, \"java/lang/IllegalArgumentException\", \"array length is not {[len]d}\"); {[fail]s} }}\n",
                .{ .i = ind, .j = j, .len = r.dims[0], .fail = fail },
            );
            const prim = if (inner.dims.len == 0) primitiveInfo(r.kind) else null;
            if (prim) |p| {
                // One JNI call when C stores the element as Java does; else
                // (a C `char`) through a buffer, a call per 256 elements.
                try self.print(
                    "{[i]s}if (sizeof(({[dst]s})[0]) == sizeof({[jt]s})) {{\n" ++
                        "{[i]s}    (*env)->Get{[acc]s}ArrayRegion(env, ({[jt]s}Array){[j]s}, 0, {[len]d}, ({[jt]s} *)(void *)({[dst]s}));\n" ++
                        "{[i]s}}} else {{\n" ++
                        "{[i]s}    {[jt]s} _b{[n]d}[256];\n" ++
                        "{[i]s}    for (jsize _o{[n]d} = 0; _o{[n]d} < {[len]d}; _o{[n]d} += 256) {{\n" ++
                        "{[i]s}        jsize _c{[n]d} = {[len]d} - _o{[n]d} < 256 ? {[len]d} - _o{[n]d} : 256;\n" ++
                        "{[i]s}        (*env)->Get{[acc]s}ArrayRegion(env, ({[jt]s}Array){[j]s}, _o{[n]d}, _c{[n]d}, _b{[n]d});\n" ++
                        "{[i]s}        for (jsize _i{[n]d} = 0; _i{[n]d} < _c{[n]d}; _i{[n]d}++) ({[dst]s})[_o{[n]d} + _i{[n]d}] = _b{[n]d}[_i{[n]d}];\n" ++
                        "{[i]s}    }}\n" ++
                        "{[i]s}}}\n",
                    .{ .i = ind, .jt = p.jt, .n = n, .acc = p.acc, .j = j, .dst = dst, .len = r.dims[0] },
                );
                return;
            }
            try self.print("{[i]s}for (jsize _i{[n]d} = 0; _i{[n]d} < {[len]d}; _i{[n]d}++) {{\n", .{ .i = ind, .n = n, .len = r.dims[0] });
            const ind2 = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ind});
            defer self.alloc.free(ind2);
            try self.print("{s}jobject _e{d} = (*env)->GetObjectArrayElement(env, (jobjectArray){s}, _i{d});\n", .{ ind2, n, j, n });
            if (!jNullable(inner)) try self.print(
                "{[i]s}if (_e{[n]d} == NULL) {{ zidl_java_value_throw(env, \"java/lang/NullPointerException\", \"array element is null\"); {[fail]s} }}\n",
                .{ .i = ind2, .n = n, .fail = fail },
            );
            const e = try std.fmt.allocPrint(self.alloc, "_e{d}", .{n});
            defer self.alloc.free(e);
            try self.emitToC(inner, e, elem, ind2, fail);
            try self.print(
                "{[i]s}(*env)->DeleteLocalRef(env, _e{[n]d});\n" ++
                    "{[i]s}if ((*env)->ExceptionCheck(env)) {[fail]s}\n" ++
                    "{[o]s}}}\n",
                .{ .i = ind2, .n = n, .fail = fail, .o = ind },
            );
            return;
        }
        switch (r.kind) {
            .prim, .bitmask => {
                const p = primitiveInfo(r.kind).?;
                try self.print(
                    "{[i]s}{{ jclass _c{[n]d} = (*env)->GetObjectClass(env, {[j]s});\n" ++
                        "{[i]s}  jmethodID _u{[n]d} = (*env)->GetMethodID(env, _c{[n]d}, \"{[unbox]s}Value\", \"(){[ch]c}\");\n" ++
                        "{[i]s}  (*env)->DeleteLocalRef(env, _c{[n]d});\n" ++
                        "{[i]s}  if (_u{[n]d} == NULL) {[fail]s}\n" ++
                        "{[i]s}  {[dst]s} = (*env)->Call{[acc]s}Method(env, {[j]s}, _u{[n]d}); }}\n",
                    .{ .i = ind, .n = n, .j = j, .unbox = p.unbox, .ch = p.ch, .fail = fail, .dst = dst, .acc = p.acc },
                );
            },
            .f128 => {
                self.uses.f128 = true;
                try self.print("{s}zidl_java_f128_to_c(env, {s}, &({s}));\n", .{ ind, j, dst });
            },
            .string => |bound| if (bound) |b| {
                self.uses.bounded = true;
                self.uses.throw = true;
                try self.print("{s}zidl_java_to_utf8_into(env, (jstring){s}, {s}, {d});\n", .{ ind, j, dst, b + 1 });
            } else {
                try self.print("{s}{s} = zidl_java_to_utf8(env, (jstring){s}, zidl_java_alloc);\n", .{ ind, dst, j });
            },
            .wstring => |bound| {
                self.uses.utf16 = true;
                self.uses.throw = true;
                if (bound) |b| {
                    try self.print("{s}(void)zidl_java_to_utf16(env, (jstring){s}, {s}, {d});\n", .{ ind, j, dst, b + 1 });
                } else {
                    try self.print("{s}{s} = zidl_java_to_utf16(env, (jstring){s}, NULL, 0);\n", .{ ind, dst, j });
                }
            },
            .enum_ => try self.print(
                "{[i]s}{{ jclass _c{[n]d} = (*env)->GetObjectClass(env, {[j]s});\n" ++
                    "{[i]s}  jmethodID _g{[n]d} = (*env)->GetMethodID(env, _c{[n]d}, \"getValue\", \"()I\");\n" ++
                    "{[i]s}  (*env)->DeleteLocalRef(env, _c{[n]d});\n" ++
                    "{[i]s}  if (_g{[n]d} == NULL) {[fail]s}\n" ++
                    "{[i]s}  {[dst]s} = (*env)->CallIntMethod(env, {[j]s}, _g{[n]d}); }}\n",
                .{ .i = ind, .n = n, .j = j, .fail = fail, .dst = dst },
            ),
            .struct_, .union_ => |q| {
                const c = try self.valueCName(q);
                defer self.alloc.free(c);
                try self.print("{s}{s}_from_java(env, {s}, &({s}));\n", .{ ind, c, j, dst });
            },
            .sequence => |seq| {
                self.uses.throw = true;
                const elem_r = jResolve(seq.element.*) catch return error.UnsupportedJavaInterfaceType;
                try self.print(
                    "{[i]s}{{ jclass _lc{[n]d} = (*env)->GetObjectClass(env, {[j]s});\n" ++
                        "{[i]s}  jmethodID _sz{[n]d} = (*env)->GetMethodID(env, _lc{[n]d}, \"size\", \"()I\");\n" ++
                        "{[i]s}  jmethodID _get{[n]d} = _sz{[n]d} != NULL ? (*env)->GetMethodID(env, _lc{[n]d}, \"get\", \"(I)Ljava/lang/Object;\") : NULL;\n" ++
                        "{[i]s}  (*env)->DeleteLocalRef(env, _lc{[n]d});\n" ++
                        "{[i]s}  if (_get{[n]d} == NULL) {[fail]s}\n" ++
                        "{[i]s}  jint _n{[n]d} = (*env)->CallIntMethod(env, {[j]s}, _sz{[n]d});\n" ++
                        "{[i]s}  if ((*env)->ExceptionCheck(env)) {[fail]s}\n",
                    .{ .i = ind, .n = n, .j = j, .fail = fail },
                );
                if (seq.bound) |b| try self.print(
                    "{[i]s}  if (_n{[n]d} > {[b]d}) {{ zidl_java_value_throw(env, \"java/lang/IllegalArgumentException\", \"sequence longer than its bound {[b]d}\"); {[fail]s} }}\n",
                    .{ .i = ind, .n = n, .b = b, .fail = fail },
                );
                try self.print(
                    "{[i]s}  if (_n{[n]d} > 0) {{\n" ++
                        "{[i]s}    {[dst]s}._buffer = zidl_java_alloc((size_t)_n{[n]d} * sizeof(*{[dst]s}._buffer));\n" ++
                        "{[i]s}    if ({[dst]s}._buffer == NULL) {{ zidl_java_value_throw(env, \"java/lang/OutOfMemoryError\", \"sequence\"); {[fail]s} }}\n" ++
                        "{[i]s}    memset({[dst]s}._buffer, 0, (size_t)_n{[n]d} * sizeof(*{[dst]s}._buffer));\n" ++
                        "{[i]s}  }}\n" ++
                        "{[i]s}  {[dst]s}._length = {[dst]s}._maximum = (uint32_t)_n{[n]d};\n" ++
                        "{[i]s}  {[dst]s}._release = _n{[n]d} > 0;\n" ++
                        "{[i]s}  for (jint _i{[n]d} = 0; _i{[n]d} < _n{[n]d}; _i{[n]d}++) {{\n" ++
                        "{[i]s}    jobject _e{[n]d} = (*env)->CallObjectMethod(env, {[j]s}, _get{[n]d}, _i{[n]d});\n" ++
                        "{[i]s}    if ((*env)->ExceptionCheck(env)) {[fail]s}\n",
                    .{ .i = ind, .n = n, .dst = dst, .fail = fail, .j = j },
                );
                if (!jNullable(elem_r)) try self.print(
                    "{[i]s}    if (_e{[n]d} == NULL) {{ zidl_java_value_throw(env, \"java/lang/NullPointerException\", \"sequence element is null\"); {[fail]s} }}\n",
                    .{ .i = ind, .n = n, .fail = fail },
                );
                const e = try std.fmt.allocPrint(self.alloc, "_e{d}", .{n});
                defer self.alloc.free(e);
                const elem = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_i{d}]", .{ dst, n });
                defer self.alloc.free(elem);
                const ind2 = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ind});
                defer self.alloc.free(ind2);
                try self.emitToC(elem_r, e, elem, ind2, fail);
                try self.print(
                    "{[i]s}    (*env)->DeleteLocalRef(env, _e{[n]d});\n" ++
                        "{[i]s}    if ((*env)->ExceptionCheck(env)) {[fail]s}\n" ++
                        "{[i]s}  }} }}\n",
                    .{ .i = ind, .n = n, .fail = fail },
                );
            },
            .map => |m| try self.emitMapToC(m, j, dst, ind, fail),
            // `j` may be null here: unboxing gives NULL.
            .entity => |iface| {
                const unbox = try entityUnboxFnNameFor(self.alloc, self.opts, self.widening_targets, self.widening_candidates, iface);
                defer self.alloc.free(unbox);
                try self.print("{s}{s} = {s}(env, {s});\n", .{ ind, dst, unbox, j });
            },
        }
    }

    /// `emitToC` for a `java.util.Map`: its entries, in the map's iteration
    /// order, become C's key/value pairs. Java's keys are already unique.
    fn emitMapToC(self: *StructMarshalGenerator, m: @FieldType(ir.TypeRef, "map"), j: []const u8, dst: []const u8, ind: []const u8, fail: []const u8) anyerror!void {
        const n = self.next();
        self.uses.throw = true;
        const key_r = jResolve(m.key.*) catch return error.UnsupportedJavaInterfaceType;
        const val_r = jResolve(m.value.*) catch return error.UnsupportedJavaInterfaceType;
        // An entity value may be null; no other key or value may.
        const null_test = if (jNullable(val_r))
            try std.fmt.allocPrint(self.alloc, "_k{d} == NULL", .{n})
        else
            try std.fmt.allocPrint(self.alloc, "(_k{d} == NULL || _v{d} == NULL)", .{ n, n });
        defer self.alloc.free(null_test);
        try self.print(
            "{[i]s}{{ jclass _mc{[n]d} = (*env)->FindClass(env, \"java/util/Map\");\n" ++
                "{[i]s}  jclass _ic{[n]d} = _mc{[n]d} != NULL ? (*env)->FindClass(env, \"java/util/Iterator\") : NULL;\n" ++
                "{[i]s}  jclass _xc{[n]d} = _ic{[n]d} != NULL ? (*env)->FindClass(env, \"java/util/Map$Entry\") : NULL;\n" ++
                "{[i]s}  jmethodID _sz{[n]d} = _xc{[n]d} != NULL ? (*env)->GetMethodID(env, _mc{[n]d}, \"size\", \"()I\") : NULL;\n" ++
                "{[i]s}  jmethodID _es{[n]d} = _sz{[n]d} != NULL ? (*env)->GetMethodID(env, _mc{[n]d}, \"entrySet\", \"()Ljava/util/Set;\") : NULL;\n" ++
                "{[i]s}  jclass _sc{[n]d} = _es{[n]d} != NULL ? (*env)->FindClass(env, \"java/util/Set\") : NULL;\n" ++
                "{[i]s}  jmethodID _it{[n]d} = _sc{[n]d} != NULL ? (*env)->GetMethodID(env, _sc{[n]d}, \"iterator\", \"()Ljava/util/Iterator;\") : NULL;\n" ++
                "{[i]s}  jmethodID _nx{[n]d} = _it{[n]d} != NULL ? (*env)->GetMethodID(env, _ic{[n]d}, \"next\", \"()Ljava/lang/Object;\") : NULL;\n" ++
                "{[i]s}  jmethodID _gk{[n]d} = _nx{[n]d} != NULL ? (*env)->GetMethodID(env, _xc{[n]d}, \"getKey\", \"()Ljava/lang/Object;\") : NULL;\n" ++
                "{[i]s}  jmethodID _gv{[n]d} = _gk{[n]d} != NULL ? (*env)->GetMethodID(env, _xc{[n]d}, \"getValue\", \"()Ljava/lang/Object;\") : NULL;\n" ++
                "{[i]s}  if (_mc{[n]d} != NULL) (*env)->DeleteLocalRef(env, _mc{[n]d});\n" ++
                "{[i]s}  if (_ic{[n]d} != NULL) (*env)->DeleteLocalRef(env, _ic{[n]d});\n" ++
                "{[i]s}  if (_xc{[n]d} != NULL) (*env)->DeleteLocalRef(env, _xc{[n]d});\n" ++
                "{[i]s}  if (_sc{[n]d} != NULL) (*env)->DeleteLocalRef(env, _sc{[n]d});\n" ++
                "{[i]s}  if (_gv{[n]d} == NULL) {[fail]s}\n" ++
                "{[i]s}  jint _n{[n]d} = (*env)->CallIntMethod(env, {[j]s}, _sz{[n]d});\n" ++
                "{[i]s}  if ((*env)->ExceptionCheck(env)) {[fail]s}\n",
            .{ .i = ind, .n = n, .j = j, .fail = fail },
        );
        if (m.bound) |b| try self.print(
            "{[i]s}  if (_n{[n]d} > {[b]d}) {{ zidl_java_value_throw(env, \"java/lang/IllegalArgumentException\", \"map larger than its bound {[b]d}\"); {[fail]s} }}\n",
            .{ .i = ind, .n = n, .b = b, .fail = fail },
        );
        try self.print(
            "{[i]s}  if (_n{[n]d} > 0) {{\n" ++
                "{[i]s}    {[dst]s}._buffer = zidl_java_alloc((size_t)_n{[n]d} * sizeof(*{[dst]s}._buffer));\n" ++
                "{[i]s}    if ({[dst]s}._buffer == NULL) {{ zidl_java_value_throw(env, \"java/lang/OutOfMemoryError\", \"map\"); {[fail]s} }}\n" ++
                "{[i]s}    memset({[dst]s}._buffer, 0, (size_t)_n{[n]d} * sizeof(*{[dst]s}._buffer));\n" ++
                "{[i]s}  }}\n" ++
                "{[i]s}  {[dst]s}._maximum = (uint32_t)_n{[n]d};\n" ++
                "{[i]s}  {[dst]s}._length = 0;\n" ++
                "{[i]s}  {[dst]s}._release = _n{[n]d} > 0;\n" ++
                "{[i]s}  jobject _set{[n]d} = (*env)->CallObjectMethod(env, {[j]s}, _es{[n]d});\n" ++
                "{[i]s}  if ((*env)->ExceptionCheck(env)) {[fail]s}\n" ++
                "{[i]s}  jobject _iter{[n]d} = (*env)->CallObjectMethod(env, _set{[n]d}, _it{[n]d});\n" ++
                "{[i]s}  (*env)->DeleteLocalRef(env, _set{[n]d});\n" ++
                "{[i]s}  if ((*env)->ExceptionCheck(env)) {[fail]s}\n" ++
                // Counted by `size()`: a map that grew meanwhile is cut
                // short rather than overrun.
                "{[i]s}  for (jint _i{[n]d} = 0; _i{[n]d} < _n{[n]d}; _i{[n]d}++) {{\n" ++
                "{[i]s}    jobject _x{[n]d} = (*env)->CallObjectMethod(env, _iter{[n]d}, _nx{[n]d});\n" ++
                "{[i]s}    if ((*env)->ExceptionCheck(env)) {{ (*env)->DeleteLocalRef(env, _iter{[n]d}); {[fail]s} }}\n" ++
                "{[i]s}    jobject _k{[n]d} = (*env)->CallObjectMethod(env, _x{[n]d}, _gk{[n]d});\n" ++
                "{[i]s}    jobject _v{[n]d} = (*env)->ExceptionCheck(env) ? NULL : (*env)->CallObjectMethod(env, _x{[n]d}, _gv{[n]d});\n" ++
                "{[i]s}    (*env)->DeleteLocalRef(env, _x{[n]d});\n" ++
                "{[i]s}    if (!(*env)->ExceptionCheck(env) && {[null]s}) zidl_java_value_throw(env, \"java/lang/NullPointerException\", \"{[what]s} is null\");\n" ++
                "{[i]s}    if ((*env)->ExceptionCheck(env)) {{ if (_k{[n]d} != NULL) (*env)->DeleteLocalRef(env, _k{[n]d}); if (_v{[n]d} != NULL) (*env)->DeleteLocalRef(env, _v{[n]d}); (*env)->DeleteLocalRef(env, _iter{[n]d}); {[fail]s} }}\n" ++
                // Counted before converting, so `_free` reaches a pair
                // that failed halfway (zeroed above).
                "{[i]s}    {[dst]s}._length++;\n",
            .{ .i = ind, .n = n, .dst = dst, .fail = fail, .j = j, .null = null_test, .what = if (jNullable(val_r)) "map key" else "map key or value" },
        );
        const ind2 = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ind});
        defer self.alloc.free(ind2);
        // A conversion that fails leaves through `fail`, past the
        // iterator's local reference, which the JNI frame reclaims.
        for ([_]struct { r: JResolved, j: []const u8, field: []const u8 }{
            .{ .r = key_r, .j = "_k", .field = "key" },
            .{ .r = val_r, .j = "_v", .field = "value" },
        }) |side| {
            const jv = try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ side.j, n });
            defer self.alloc.free(jv);
            const elem = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_i{d}].{s}", .{ dst, n, side.field });
            defer self.alloc.free(elem);
            try self.emitToC(side.r, jv, elem, ind2, fail);
        }
        try self.print(
            "{[i]s}    (*env)->DeleteLocalRef(env, _k{[n]d});\n" ++
                "{[i]s}    (*env)->DeleteLocalRef(env, _v{[n]d});\n" ++
                "{[i]s}    if ((*env)->ExceptionCheck(env)) {{ (*env)->DeleteLocalRef(env, _iter{[n]d}); {[fail]s} }}\n" ++
                "{[i]s}  }}\n" ++
                "{[i]s}  (*env)->DeleteLocalRef(env, _iter{[n]d}); }}\n",
            .{ .i = ind, .n = n, .fail = fail },
        );
    }

    /// Sets `jv`, a `jobject` the caller declared NULL, to the Java value
    /// of C `src`; a primitive is boxed.
    fn emitToJava(self: *StructMarshalGenerator, r: JResolved, src: []const u8, jv: []const u8, ind: []const u8, fail: []const u8) anyerror!void {
        const n = self.next();
        const ind2 = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ind});
        defer self.alloc.free(ind2);
        if (r.dims.len > 0) {
            const inner = JResolved{ .kind = r.kind, .dims = r.dims[1..] };
            const elem = try std.fmt.allocPrint(self.alloc, "{s}[_i{d}]", .{ src, n });
            defer self.alloc.free(elem);
            const prim = if (inner.dims.len == 0) primitiveInfo(r.kind) else null;
            if (prim) |p| {
                // As in `emitToC`: one call, or one per 256 elements.
                try self.print(
                    "{[i]s}{{ {[jt]s}Array _a{[n]d} = (*env)->New{[acc]s}Array(env, {[len]d});\n" ++
                        "{[i]s}  if (_a{[n]d} == NULL) {[fail]s}\n" ++
                        "{[i]s}  if (sizeof(({[src]s})[0]) == sizeof({[jt]s})) {{\n" ++
                        "{[i]s}    (*env)->Set{[acc]s}ArrayRegion(env, _a{[n]d}, 0, {[len]d}, (const {[jt]s} *)(const void *)({[src]s}));\n" ++
                        "{[i]s}  }} else {{\n" ++
                        "{[i]s}    {[jt]s} _b{[n]d}[256];\n" ++
                        "{[i]s}    for (jsize _o{[n]d} = 0; _o{[n]d} < {[len]d}; _o{[n]d} += 256) {{\n" ++
                        "{[i]s}      jsize _c{[n]d} = {[len]d} - _o{[n]d} < 256 ? {[len]d} - _o{[n]d} : 256;\n" ++
                        "{[i]s}      for (jsize _i{[n]d} = 0; _i{[n]d} < _c{[n]d}; _i{[n]d}++) _b{[n]d}[_i{[n]d}] = ({[jt]s})({[src]s})[_o{[n]d} + _i{[n]d}];\n" ++
                        "{[i]s}      (*env)->Set{[acc]s}ArrayRegion(env, _a{[n]d}, _o{[n]d}, _c{[n]d}, _b{[n]d});\n" ++
                        "{[i]s}    }}\n" ++
                        "{[i]s}  }}\n" ++
                        "{[i]s}  {[jv]s} = _a{[n]d}; }}\n",
                    .{ .i = ind, .jt = p.jt, .n = n, .acc = p.acc, .len = r.dims[0], .fail = fail, .src = src, .jv = jv },
                );
                return;
            }
            const elem_desc = try self.descriptor(inner, false);
            defer self.alloc.free(elem_desc);
            // FindClass takes an array's descriptor, a class's bare name.
            const cls_name = if (elem_desc[0] == 'L') elem_desc[1 .. elem_desc.len - 1] else elem_desc;
            try self.print(
                "{[i]s}{{ jclass _ec{[n]d} = (*env)->FindClass(env, \"{[cls]s}\");\n" ++
                    "{[i]s}  if (_ec{[n]d} == NULL) {[fail]s}\n" ++
                    "{[i]s}  jobjectArray _a{[n]d} = (*env)->NewObjectArray(env, {[len]d}, _ec{[n]d}, NULL);\n" ++
                    "{[i]s}  (*env)->DeleteLocalRef(env, _ec{[n]d});\n" ++
                    "{[i]s}  if (_a{[n]d} == NULL) {[fail]s}\n" ++
                    "{[i]s}  for (jsize _i{[n]d} = 0; _i{[n]d} < {[len]d}; _i{[n]d}++) {{\n" ++
                    "{[i2]s}jobject _e{[n]d} = NULL;\n",
                .{ .i = ind, .n = n, .cls = cls_name, .fail = fail, .len = r.dims[0], .i2 = ind2 },
            );
            const e = try std.fmt.allocPrint(self.alloc, "_e{d}", .{n});
            defer self.alloc.free(e);
            try self.emitToJava(inner, elem, e, ind2, fail);
            try self.print(
                "{[i2]s}(*env)->SetObjectArrayElement(env, _a{[n]d}, _i{[n]d}, _e{[n]d});\n" ++
                    "{[i2]s}(*env)->DeleteLocalRef(env, _e{[n]d});\n" ++
                    "{[i2]s}if ((*env)->ExceptionCheck(env)) {[fail]s}\n" ++
                    "{[i]s}  }}\n" ++
                    "{[i]s}  {[jv]s} = _a{[n]d}; }}\n",
                .{ .i = ind, .i2 = ind2, .n = n, .fail = fail, .jv = jv },
            );
            return;
        }
        switch (r.kind) {
            .prim, .bitmask => {
                const p = primitiveInfo(r.kind).?;
                try self.print(
                    "{[i]s}{{ jclass _c{[n]d} = (*env)->FindClass(env, \"{[boxed]s}\");\n" ++
                        "{[i]s}  if (_c{[n]d} == NULL) {[fail]s}\n" ++
                        "{[i]s}  jmethodID _vo{[n]d} = (*env)->GetStaticMethodID(env, _c{[n]d}, \"valueOf\", \"({[ch]c})L{[boxed]s};\");\n" ++
                        "{[i]s}  if (_vo{[n]d} != NULL) {[jv]s} = (*env)->CallStaticObjectMethod(env, _c{[n]d}, _vo{[n]d}, ({[jt]s}){[src]s});\n" ++
                        "{[i]s}  (*env)->DeleteLocalRef(env, _c{[n]d});\n" ++
                        "{[i]s}  if ((*env)->ExceptionCheck(env)) {[fail]s} }}\n",
                    .{ .i = ind, .n = n, .boxed = p.boxed, .fail = fail, .ch = p.ch, .jv = jv, .jt = p.jt, .src = src },
                );
            },
            .f128 => {
                self.uses.f128 = true;
                try self.print("{s}{s} = zidl_java_f128_from_c(env, &({s}));\n{s}if ({s} == NULL) {s}\n", .{ ind, jv, src, ind, jv, fail });
            },
            .string => |bound| {
                // A bounded string is an array, never NULL.
                if (bound != null)
                    try self.print("{s}{s} = zidl_java_from_utf8(env, {s});\n", .{ ind, jv, src })
                else
                    try self.print("{s}{s} = zidl_java_from_utf8(env, {s} != NULL ? {s} : \"\");\n", .{ ind, jv, src, src });
                try self.print("{s}if ({s} == NULL) {s}\n", .{ ind, jv, fail });
            },
            .wstring => {
                self.uses.utf16 = true;
                try self.print("{s}{s} = zidl_java_from_utf16(env, {s});\n{s}if ({s} == NULL) {s}\n", .{ ind, jv, src, ind, jv, fail });
            },
            .enum_ => |q| {
                const bin = try self.binClass(q);
                defer self.alloc.free(bin);
                try self.print(
                    "{[i]s}{{ jclass _c{[n]d} = (*env)->FindClass(env, \"{[bin]s}\");\n" ++
                        "{[i]s}  if (_c{[n]d} == NULL) {[fail]s}\n" ++
                        "{[i]s}  jmethodID _vo{[n]d} = (*env)->GetStaticMethodID(env, _c{[n]d}, \"valueOf\", \"(I)L{[bin]s};\");\n" ++
                        "{[i]s}  if (_vo{[n]d} != NULL) {[jv]s} = (*env)->CallStaticObjectMethod(env, _c{[n]d}, _vo{[n]d}, (jint){[src]s});\n" ++
                        "{[i]s}  (*env)->DeleteLocalRef(env, _c{[n]d});\n" ++
                        "{[i]s}  if ((*env)->ExceptionCheck(env)) {[fail]s} }}\n",
                    .{ .i = ind, .n = n, .bin = bin, .fail = fail, .jv = jv, .src = src },
                );
            },
            .struct_, .union_ => |q| {
                const c = try self.valueCName(q);
                defer self.alloc.free(c);
                try self.print("{s}{s} = {s}_new_java(env, &({s}));\n{s}if ({s} == NULL) {s}\n", .{ ind, jv, c, src, ind, jv, fail });
            },
            .sequence => |seq| {
                const elem_r = jResolve(seq.element.*) catch return error.UnsupportedJavaInterfaceType;
                try self.print(
                    "{[i]s}{{ jclass _lc{[n]d} = (*env)->FindClass(env, \"java/util/ArrayList\");\n" ++
                        "{[i]s}  if (_lc{[n]d} == NULL) {[fail]s}\n" ++
                        "{[i]s}  jmethodID _ctor{[n]d} = (*env)->GetMethodID(env, _lc{[n]d}, \"<init>\", \"(I)V\");\n" ++
                        "{[i]s}  jmethodID _add{[n]d} = _ctor{[n]d} != NULL ? (*env)->GetMethodID(env, _lc{[n]d}, \"add\", \"(Ljava/lang/Object;)Z\") : NULL;\n" ++
                        "{[i]s}  jobject _l{[n]d} = _add{[n]d} != NULL ? (*env)->NewObject(env, _lc{[n]d}, _ctor{[n]d}, (jint){[src]s}._length) : NULL;\n" ++
                        "{[i]s}  (*env)->DeleteLocalRef(env, _lc{[n]d});\n" ++
                        "{[i]s}  if (_l{[n]d} == NULL) {[fail]s}\n" ++
                        "{[i]s}  for (uint32_t _i{[n]d} = 0; _i{[n]d} < {[src]s}._length; _i{[n]d}++) {{\n" ++
                        "{[i2]s}jobject _e{[n]d} = NULL;\n",
                    .{ .i = ind, .n = n, .fail = fail, .src = src, .i2 = ind2 },
                );
                const e = try std.fmt.allocPrint(self.alloc, "_e{d}", .{n});
                defer self.alloc.free(e);
                const elem = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_i{d}]", .{ src, n });
                defer self.alloc.free(elem);
                try self.emitToJava(elem_r, elem, e, ind2, fail);
                try self.print(
                    "{[i2]s}(*env)->CallBooleanMethod(env, _l{[n]d}, _add{[n]d}, _e{[n]d});\n" ++
                        "{[i2]s}(*env)->DeleteLocalRef(env, _e{[n]d});\n" ++
                        "{[i2]s}if ((*env)->ExceptionCheck(env)) {[fail]s}\n" ++
                        "{[i]s}  }}\n" ++
                        "{[i]s}  {[jv]s} = _l{[n]d}; }}\n",
                    .{ .i = ind, .i2 = ind2, .n = n, .fail = fail, .jv = jv },
                );
            },
            .map => |m| {
                try self.print(
                    "{[i]s}{{ jclass _mc{[n]d} = (*env)->FindClass(env, \"java/util/LinkedHashMap\");\n" ++
                        "{[i]s}  if (_mc{[n]d} == NULL) {[fail]s}\n" ++
                        "{[i]s}  jmethodID _ctor{[n]d} = (*env)->GetMethodID(env, _mc{[n]d}, \"<init>\", \"()V\");\n" ++
                        "{[i]s}  jobject _m{[n]d} = _ctor{[n]d} != NULL ? (*env)->NewObject(env, _mc{[n]d}, _ctor{[n]d}) : NULL;\n" ++
                        "{[i]s}  (*env)->DeleteLocalRef(env, _mc{[n]d});\n" ++
                        "{[i]s}  if (_m{[n]d} == NULL) {[fail]s}\n",
                    .{ .i = ind, .n = n, .fail = fail },
                );
                const mv = try std.fmt.allocPrint(self.alloc, "_m{d}", .{n});
                defer self.alloc.free(mv);
                try self.emitMapPutAll(m, src, mv, ind, fail);
                try self.print("{s}  {s} = _m{d}; }}\n", .{ ind, jv, n });
            },
            // A NULL handle boxes as null.
            .entity => |iface| {
                const c = try self.cName(iface.qualified_name);
                defer self.alloc.free(c);
                if (self.cross_file.lookup(iface.qualified_name) != null) {
                    for (self.entity_externs.items) |e| {
                        if (e == iface) break;
                    } else try self.entity_externs.append(self.alloc, iface);
                }
                const box = try mostDerivedBoxFnName(self.alloc, self.all_entity_ifaces, c, iface);
                defer self.alloc.free(box);
                try self.print("{s}{s} = {s}(env, (void *)({s}));\n{s}if ((*env)->ExceptionCheck(env)) {s}\n", .{ ind, jv, box, src, ind, fail });
            },
        }
    }

    /// Adds C map `src`'s pairs to the Java map `map_var`, in order; the
    /// first of two equal keys wins, as in every other binding.
    fn emitMapPutAll(self: *StructMarshalGenerator, m: @FieldType(ir.TypeRef, "map"), src: []const u8, map_var: []const u8, ind: []const u8, fail: []const u8) anyerror!void {
        const n = self.next();
        const key_r = jResolve(m.key.*) catch return error.UnsupportedJavaInterfaceType;
        const val_r = jResolve(m.value.*) catch return error.UnsupportedJavaInterfaceType;
        const ind2 = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ind});
        defer self.alloc.free(ind2);
        try self.print(
            "{[i]s}  {{ jclass _pc{[n]d} = (*env)->FindClass(env, \"java/util/Map\");\n" ++
                "{[i]s}    if (_pc{[n]d} == NULL) {[fail]s}\n" ++
                "{[i]s}    jmethodID _put{[n]d} = (*env)->GetMethodID(env, _pc{[n]d}, \"{[put]s}\", \"(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;\");\n" ++
                "{[i]s}    jmethodID _has{[n]d} = _put{[n]d} != NULL ? (*env)->GetMethodID(env, _pc{[n]d}, \"containsKey\", \"(Ljava/lang/Object;)Z\") : NULL;\n" ++
                "{[i]s}    (*env)->DeleteLocalRef(env, _pc{[n]d});\n" ++
                "{[i]s}    if (_has{[n]d} == NULL) {[fail]s}\n" ++
                "{[i]s}    for (uint32_t _i{[n]d} = 0; _i{[n]d} < {[src]s}._length; _i{[n]d}++) {{\n" ++
                "{[i2]s}jobject _k{[n]d} = NULL;\n" ++
                "{[i2]s}jobject _v{[n]d} = NULL;\n",
            // `putIfAbsent` replaces a null value, which an entity may be.
            .{ .i = ind, .i2 = ind2, .n = n, .fail = fail, .src = src, .put = if (jNullable(val_r)) "put" else "putIfAbsent" },
        );
        const ind3 = try std.fmt.allocPrint(self.alloc, "{s}    ", .{ind2});
        defer self.alloc.free(ind3);
        // Each side converts in a block of its own, so a failure releases
        // the key converted before it.
        const kv = try std.fmt.allocPrint(self.alloc, "_k{d}", .{n});
        defer self.alloc.free(kv);
        const vv = try std.fmt.allocPrint(self.alloc, "_v{d}", .{n});
        defer self.alloc.free(vv);
        const ksrc = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_i{d}].key", .{ src, n });
        defer self.alloc.free(ksrc);
        const vsrc = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_i{d}].value", .{ src, n });
        defer self.alloc.free(vsrc);
        const vfail = try std.fmt.allocPrint(self.alloc, "{{ (*env)->DeleteLocalRef(env, _k{d}); {s} }}", .{ n, fail });
        defer self.alloc.free(vfail);
        try self.emitToJava(key_r, ksrc, kv, ind2, fail);
        try self.emitToJava(val_r, vsrc, vv, ind2, vfail);
        if (jNullable(val_r)) try self.print(
            "{[i2]s}jboolean _dup{[n]d} = (*env)->CallBooleanMethod(env, {[mv]s}, _has{[n]d}, _k{[n]d});\n" ++
                "{[i2]s}if (_dup{[n]d} || (*env)->ExceptionCheck(env)) {{\n" ++
                "{[i2]s}    (*env)->DeleteLocalRef(env, _k{[n]d});\n" ++
                "{[i2]s}    if (_v{[n]d} != NULL) (*env)->DeleteLocalRef(env, _v{[n]d});\n" ++
                "{[i2]s}    if ((*env)->ExceptionCheck(env)) {[fail]s}\n" ++
                "{[i2]s}    continue;\n" ++
                "{[i2]s}}}\n",
            .{ .i2 = ind2, .n = n, .mv = map_var, .fail = fail },
        );
        try self.print(
            "{[i2]s}jobject _old{[n]d} = (*env)->CallObjectMethod(env, {[mv]s}, _put{[n]d}, _k{[n]d}, _v{[n]d});\n" ++
                "{[i2]s}if (_old{[n]d} != NULL) (*env)->DeleteLocalRef(env, _old{[n]d});\n" ++
                "{[i2]s}(*env)->DeleteLocalRef(env, _k{[n]d});\n" ++
                "{[i2]s}(*env)->DeleteLocalRef(env, _v{[n]d});\n" ++
                "{[i2]s}if ((*env)->ExceptionCheck(env)) {[fail]s}\n" ++
                "{[i]s}    }}\n" ++
                "{[i]s}  }}\n",
            .{ .i = ind, .i2 = ind2, .n = n, .fail = fail, .mv = map_var },
        );
    }
};

/// Helpers `StructMarshalGenerator`'s converters called.
const JValueHelpers = struct {
    throw: bool = false,
    f128: bool = false,
    bounded: bool = false,
    utf16: bool = false,
};

/// How a value crosses between a Java data type and its C ABI value, with
/// typedefs resolved.
const JKind = union(enum) {
    /// A Java primitive (boxed in a sequence or an `@optional` member).
    prim: ast.BaseTypeSpec,
    /// A bitmask: a Java `int`, or `long` when it is wider than 32 bits.
    bitmask: bool,
    /// `long double`: `io.zidl.cdr.Float128` ↔ `ZidlFloat128`.
    f128,
    /// UTF-8 in C; a bound makes it an inline `char[bound + 1]`.
    string: ?u64,
    /// UTF-16 in C (`uint16_t`); a bound makes it inline.
    wstring: ?u64,
    enum_: []const u8,
    struct_: []const u8,
    union_: []const u8,
    sequence: @FieldType(ir.TypeRef, "sequence"),
    /// A `java.util.Map`; C holds its entries as a sequence of key/value
    /// pairs.
    map: @FieldType(ir.TypeRef, "map"),
    /// An entity: its `*Impl` object ↔ its C handle, borrowed. A null object
    /// is a NULL handle (the provider's nil).
    entity: *const ir.Interface,
};

/// Whether Java may hold null where a value of `r` goes: only an entity.
fn jNullable(r: JResolved) bool {
    return r.dims.len == 0 and r.kind == .entity;
}

const JResolved = struct {
    kind: JKind,
    /// Array dimensions, outermost first.
    dims: []const u64 = &.{},
};

/// `tr` as the Java C-ABI marshaller passes it, or the reason it can't:
/// `jUnsupported` names it.
fn jResolve(tr: ir.TypeRef) error{ JavaValueUnsupported, JavaArrayOfArrayTypedef }!JResolved {
    var cur = tr;
    var dims: []const u64 = &.{};
    while (true) {
        switch (cur) {
            .named => |td| switch (td) {
                .typedef => |t| {
                    if (t.dimensions.len > 0) {
                        if (dims.len > 0) return error.JavaArrayOfArrayTypedef;
                        dims = t.dimensions;
                    }
                    cur = t.type_ref;
                    continue;
                },
                .enum_ => |e| return .{ .kind = .{ .enum_ = e.qualified_name }, .dims = dims },
                .bitmask => |bm| return .{ .kind = .{ .bitmask = std.mem.eql(u8, bitmaskJavaType(bm.annotations), "long") }, .dims = dims },
                .struct_ => |s| return .{ .kind = .{ .struct_ = s.qualified_name }, .dims = dims },
                .union_ => |u| return .{ .kind = .{ .union_ = u.qualified_name }, .dims = dims },
                .interface => |iface| return if (interface.isCallbackInterface(iface))
                    error.JavaValueUnsupported
                else
                    .{ .kind = .{ .entity = iface }, .dims = dims },
                else => return error.JavaValueUnsupported,
            },
            .base => |b| return switch (b) {
                .any, .object, .value_base => error.JavaValueUnsupported,
                .long_double => .{ .kind = .f128, .dims = dims },
                else => .{ .kind = .{ .prim = b }, .dims = dims },
            },
            .string => |bound| return .{ .kind = .{ .string = bound }, .dims = dims },
            .wstring => |bound| return .{ .kind = .{ .wstring = bound }, .dims = dims },
            .sequence => |seq| return .{ .kind = .{ .sequence = seq }, .dims = dims },
            // C holds a fixed-point number as a `double`, as Java does.
            .fixed_pt => return .{ .kind = .{ .prim = .double }, .dims = dims },
            .map => |m| return .{ .kind = .{ .map = m }, .dims = dims },
        }
    }
}

/// What `jResolve` refused in `tr`, for a diagnostic.
fn jUnsupported(tr: ir.TypeRef) []const u8 {
    var cur = tr;
    while (true) switch (cur) {
        .named => |td| switch (td) {
            .typedef => |t| cur = t.type_ref,
            .interface => return "a listener",
            .bitset => return "a bitset",
            .native => return "a native type",
            .exception => return "an exception",
            else => return "this type",
        },
        .base => |b| return switch (b) {
            .any => "an any",
            .object => "an Object",
            .value_base => "a ValueBase",
            else => "this type",
        },
        .map => return "a map",
        else => return "this type",
    };
}

/// A struct member or union case whose value `StructMarshalGenerator` moves.
const JSlot = struct {
    /// The Java accessors' suffix: `get_{name}`/`set_{name}`.
    name: []const u8,
    owner: []const u8,
    resolved: JResolved,
    /// The C field.
    c_name: []const u8,
    optional: bool = false,
    /// C holds a pointer to the value.
    external: bool = false,
    /// The member's bit in its struct's `_present`.
    present_bit: ?u32 = null,
};

/// C gives an `@optional` member a `_present` bit, except an `@external`
/// one, which a NULL pointer marks absent.
fn cHasPresentBit(m: ir.StructMember) bool {
    return m.annotations.is_optional and !m.annotations.is_external;
}

/// The slot for a member `validateJavaJniValues` accepted.
fn structSlot(s: *const ir.Struct, m: ir.StructMember, bit: u32) JSlot {
    var r = jResolve(m.type_ref) catch unreachable;
    if (m.dimensions.len > 0) r.dims = m.dimensions;
    return .{
        .name = m.name,
        .owner = s.qualified_name,
        .resolved = r,
        .c_name = m.name,
        .optional = m.annotations.is_optional,
        .external = m.annotations.is_external,
        .present_bit = if (cHasPresentBit(m)) bit else null,
    };
}

fn unionSlot(u: *const ir.Union, cas: ir.UnionCase) JSlot {
    var r = jResolve(cas.type_ref) catch unreachable;
    if (cas.dimensions.len > 0) r.dims = cas.dimensions;
    return .{
        .name = cas.name,
        .owner = u.qualified_name,
        .resolved = r,
        .c_name = cas.name,
        .external = cas.annotations.is_external,
    };
}

const JPrimitive = struct {
    /// The JNI C type, e.g. `jint`.
    jt: []const u8,
    /// The `Call<acc>Method`/`Get<acc>ArrayRegion` infix.
    acc: []const u8,
    ch: u8,
    boxed: []const u8,
    unbox: []const u8,
};

/// A kind Java holds as a primitive when not boxed.
fn primitiveInfo(k: JKind) ?JPrimitive {
    return switch (k) {
        .prim => |b| .{ .jt = jniTypeForBase(b), .acc = jniAccessorName(b), .ch = jniTypeDescriptorChar(b), .boxed = boxedClassName(b), .unbox = unboxMethodName(b) },
        .bitmask => |wide| if (wide)
            .{ .jt = "jlong", .acc = "Long", .ch = 'J', .boxed = "java/lang/Long", .unbox = "long" }
        else
            .{ .jt = "jint", .acc = "Int", .ch = 'I', .boxed = "java/lang/Integer", .unbox = "int" },
        else => null,
    };
}

/// The structs and unions a JNI bridge marshals: every module-level struct
/// and union, and every struct or union a marshaled struct or an interface
/// operation holds. Imported ones are left to their own file's bridge, which
/// is why the module-level ones are all here: another file may use them.
const JValueTypes = struct {
    structs: std.ArrayListUnmanaged(*const ir.Struct) = .empty,
    unions: std.ArrayListUnmanaged(*const ir.Union) = .empty,
    /// Map typedefs an operation passes or returns bare: the bridge calls
    /// their converters as it does a struct's.
    maps: std.ArrayListUnmanaged(*const ir.Typedef) = .empty,
    seen: std.AutoHashMapUnmanaged(usize, void) = .empty,
    cross_file: CrossFileResolver = .{},

    fn deinit(self: *JValueTypes, alloc: std.mem.Allocator) void {
        self.structs.deinit(alloc);
        self.unions.deinit(alloc);
        self.maps.deinit(alloc);
        self.seen.deinit(alloc);
    }

    fn collect(self: *JValueTypes, alloc: std.mem.Allocator, spec: *const ir.Spec, cross_file: CrossFileResolver) !void {
        self.cross_file = cross_file;
        try self.items(alloc, spec.items, false);
        try self.items(alloc, spec.items, true);
    }

    /// Module-level structs and unions first; then what interfaces reach.
    fn items(self: *JValueTypes, alloc: std.mem.Allocator, list: []const ir.ModuleItem, interfaces: bool) anyerror!void {
        for (list) |item| switch (item) {
            .module => |m| try self.items(alloc, m.items, interfaces),
            .type_decl => |td| switch (td) {
                .struct_, .union_ => if (!interfaces) try self.decl(alloc, td),
                .interface => |iface| if (interfaces) {
                    for (iface.attributes) |a| try self.ref(alloc, a.type_ref);
                    for ([_][]const ir.Operation{ iface.operations, iface.constructors, iface.statics }) |ops| for (ops) |op| {
                        if (op.return_type) |rt| try self.bare(alloc, rt);
                        for (op.params) |p| try self.bare(alloc, p.type_ref);
                    };
                },
                else => {},
            },
            .const_ => {},
        };
    }

    /// A parameter's or result's type: a map typedef gets converters of
    /// its own.
    fn bare(self: *JValueTypes, alloc: std.mem.Allocator, tr: ir.TypeRef) anyerror!void {
        if (mapTypedef(tr)) |t| {
            if (!(try self.seen.getOrPut(alloc, @intFromPtr(t))).found_existing) try self.maps.append(alloc, t);
        }
        try self.ref(alloc, tr);
    }

    fn ref(self: *JValueTypes, alloc: std.mem.Allocator, tr: ir.TypeRef) anyerror!void {
        switch (tr) {
            .named => |td| switch (td) {
                .typedef => |t| try self.ref(alloc, t.type_ref),
                .struct_, .union_ => try self.decl(alloc, td),
                else => {},
            },
            .sequence => |seq| try self.ref(alloc, seq.element.*),
            .map => |m| {
                try self.ref(alloc, m.key.*);
                try self.ref(alloc, m.value.*);
            },
            else => {},
        }
    }

    fn decl(self: *JValueTypes, alloc: std.mem.Allocator, td: ir.TypeDecl) anyerror!void {
        if (self.cross_file.lookup(ir.typeDeclQualifiedName(td)) != null) return;
        const addr = switch (td) {
            inline else => |p| @intFromPtr(p),
        };
        if ((try self.seen.getOrPut(alloc, addr)).found_existing) return;
        switch (td) {
            .struct_ => |s| {
                try self.structs.append(alloc, s);
                if (s.base) |b| try self.decl(alloc, b);
                for (s.members) |m| try self.ref(alloc, m.type_ref);
            },
            .union_ => |u| {
                try self.unions.append(alloc, u);
                for (u.cases) |cas| try self.ref(alloc, cas.type_ref);
            },
            else => {},
        }
    }
};

// ── SeqParamMarshalGenerator ───────────────────────────────────────────────────

/// Emits `<c_name>_from_java`/`<c_name>_fill_java` for every *bare*
/// `sequence<T>` (`StringSeq`, `InstanceHandleSeq`, …) used directly as an
/// operation parameter's own type anywhere in the spec — as opposed to
/// `StructMarshalGenerator`, which handles a `sequence<T>`-typed *struct
/// member* (`PartitionQosPolicy.name`, …) via a `get_x()`/`set_x()` accessor
/// pair on the containing object.
///
/// A bare parameter has no containing object to call an accessor on: the
/// `jobject` the JNI bridge already has *is* the `java.util.List` (no getter
/// needed), and there is nothing to call a setter on to hand results back —
/// so unlike `StructMarshalGenerator`'s `*FillJava` (which builds a new
/// `ArrayList` and calls `set_x(list)`), this generator's `_fill_java`
/// mutates the caller's existing list in place (`clear()` then `add()` per
/// element), matching how an `inout`/`out` struct param is filled in place
/// via its own setters. Only `seq_scalar`/`seq_string` element shapes are
/// covered (see `paramIsSupportedValueStruct`'s doc comment for why
/// `seq_struct` is out of scope; no operation needs it today).
const SeqParamMarshalGenerator = struct {
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    /// See `CrossFileResolver`. A sequence typedef declared in an imported
    /// file (e.g. a zzdds.idl-local operation taking `DDS::StringSeq`) must
    /// NOT get a local definition here — dcps.idl's own JNI bridge already
    /// defines it (non-`static`, external linkage); a second definition
    /// would collide at link time. `collect` filters these out; the caller
    /// emits `extern` declarations for them instead (mirroring
    /// `StructMarshalGenerator`'s cross-file handling) — see
    /// `collectCrossFileReferences`'s `.seq_scalar`/`.seq_string` branch.
    cross_file: CrossFileResolver = .{},
    /// Every entity interface local to this file -- needed by `emitSeqEntity`
    /// for the same "does this target have derived siblings in this file"
    /// check `entityUnboxFnName`/`emitUnboxAsDispatcher` already do for a
    /// bare (non-sequence) entity param; always populated from
    /// `JniBridgeGenerator.all_entity_ifaces`.
    all_entity_ifaces: []const *const ir.Interface = &.{},
    /// See `JniBridgeGenerator.widening_targets`/`widening_candidates`.
    widening_targets: []const *const ir.Interface = &.{},
    widening_candidates: []const *const ir.Interface = &.{},
    /// Needed by `binClass` (`emitSeqPlainStruct`'s `_fill_java` direction,
    /// to `FindClass` a fresh element instance) — same purpose as
    /// `StructMarshalGenerator.stem_class`, unused before that case existed.
    stem_class: []const u8 = "",

    fn write(self: *SeqParamMarshalGenerator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *SeqParamMarshalGenerator, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    fn binClass(self: *SeqParamMarshalGenerator, qualified_name: []const u8) ![]u8 {
        return dataTypeBinaryClassName(self.alloc, self.opts, self.stem_class, self.cross_file, qualified_name);
    }

    fn cName(self: *SeqParamMarshalGenerator, qualified_name: []const u8) ![]u8 {
        return interface.prefixedCNameFromQualified(self.alloc, qualified_name, self.opts.type_prefix);
    }

    fn emitSource(self: *SeqParamMarshalGenerator, spec: *const ir.Spec) !void {
        var seen = std.StringHashMapUnmanaged(void).empty;
        defer seen.deinit(self.alloc);
        var types = std.ArrayListUnmanaged(ir.TypeRef).empty;
        defer types.deinit(self.alloc);
        try self.collect(spec.items, &seen, &types);
        if (types.items.len == 0) return;

        try self.write("/* Bare sequence<T> operation-parameter marshaling (Java List<T> <-> C ABI sequence structs). */\n");
        for (types.items) |tr| {
            const c_name = try self.cName(ir.typeDeclQualifiedName(tr.named));
            defer self.alloc.free(c_name);
            try self.print(
                "void {s}_from_java(JNIEnv *env, jobject list, {s} *out);\n" ++
                    "void {s}_fill_java(JNIEnv *env, const {s} *in, jobject list);\n",
                .{ c_name, c_name, c_name, c_name },
            );
        }
        try self.write("\n");
        for (types.items) |tr| try self.emitSeqType(tr);
    }

    /// Walks every interface's operations (recursing through modules), collecting
    /// each distinct named (`.named`) bare-sequence param type once — see
    /// `paramIsSupportedValueStruct`'s doc comment for why only `.named` types
    /// (a genuinely anonymous inline `sequence<T>` param has no name to hang a
    /// generated function on) and only `.seq_scalar`/`.seq_string` element
    /// shapes qualify. Dedup key is the qualified type name: a base interface's
    /// operations are declared once on the base itself (walked here directly,
    /// not via a derived interface's inherited view of them), so no interface-
    /// level dedup is needed, only across distinct sequence *types*.
    fn collect(
        self: *SeqParamMarshalGenerator,
        items: []const ir.ModuleItem,
        seen: *std.StringHashMapUnmanaged(void),
        out: *std.ArrayListUnmanaged(ir.TypeRef),
    ) !void {
        for (items) |item| {
            switch (item) {
                .module => |m| try self.collect(m.items, seen, out),
                .type_decl => |td| if (td == .interface) {
                    for (td.interface.operations) |op| {
                        for (op.params) |p| try self.maybeCollect(p.type_ref, seen, out);
                    }
                },
                .const_ => {},
            }
        }
    }

    fn maybeCollect(
        self: *SeqParamMarshalGenerator,
        tr: ir.TypeRef,
        seen: *std.StringHashMapUnmanaged(void),
        out: *std.ArrayListUnmanaged(ir.TypeRef),
    ) !void {
        if (classifyTypeRef(tr) != .value_struct) return;
        switch (resolveMemberShape(tr)) {
            .seq_scalar, .seq_string => {},
            .seq_struct => switch (seqStructElemKind(tr)) {
                .unsupported => return,
                .nested_seq => {
                    // The inner sequence type has its own `_from_java`/
                    // `_fill_java` pair (same as any bare sequence<T> param)
                    // -- ensure it's collected too, even if it's never used
                    // as a bare op param anywhere else in this file (e.g. a
                    // batch-only `sequence<octet_seq>` whose `octet_seq`
                    // element type happens not to appear standalone).
                    // Recurses naturally to arbitrary nesting depth; `seen`
                    // guards against duplicate emission either way.
                    try self.maybeCollect(seqElementOf(tr), seen, out);
                },
                .entity, .plain_struct => {},
            },
            else => return,
        }
        const td = switch (tr) {
            .named => |t| t,
            else => return,
        };
        const qname = ir.typeDeclQualifiedName(td);
        if (self.cross_file.lookup(qname) != null) return; // declared in an imported file -- extern-declared, not defined, here
        if (seen.contains(qname)) return;
        try seen.put(self.alloc, qname, {});
        try out.append(self.alloc, tr);
    }

    fn emitSeqType(self: *SeqParamMarshalGenerator, tr: ir.TypeRef) !void {
        const c_name = try self.cName(ir.typeDeclQualifiedName(tr.named));
        defer self.alloc.free(c_name);
        switch (resolveMemberShape(tr)) {
            .seq_scalar => try self.emitSeqScalar(c_name, resolveScalarBase(seqElementOf(tr))),
            .seq_string => try self.emitSeqString(c_name),
            .seq_struct => switch (seqStructElemKind(tr)) {
                .entity => try self.emitSeqEntity(c_name, resolveToNamedDecl(seqElementOf(tr)).interface),
                .plain_struct => try self.emitSeqPlainStruct(c_name, resolveToNamedDecl(seqElementOf(tr)).struct_),
                .nested_seq => try self.emitSeqNested(c_name, seqElementOf(tr)),
                .unsupported => unreachable, // collect() never appends an unsupported .seq_struct element
            },
            else => unreachable, // collect() only appends seq_scalar/seq_string/seq_struct
        }
    }

    fn emitSeqScalar(self: *SeqParamMarshalGenerator, c_name: []const u8, b: ast.BaseTypeSpec) !void {
        try self.print(
            "void {[c]s}_from_java(JNIEnv *env, jobject list, {[c]s} *out) {{\n" ++
                "    jclass _lc = (*env)->GetObjectClass(env, list);\n" ++
                "    jmethodID _sz = (*env)->GetMethodID(env, _lc, \"size\", \"()I\");\n" ++
                "    jmethodID _get = (*env)->GetMethodID(env, _lc, \"get\", \"(I)Ljava/lang/Object;\");\n" ++
                "    int32_t _n = (*env)->CallIntMethod(env, list, _sz);\n" ++
                "    out->_buffer = _n > 0 ? zidl_java_alloc(_n * sizeof(*out->_buffer)) : NULL;\n" ++
                "    out->_length = _n; out->_maximum = _n; out->_release = _n > 0;\n" ++
                "    for (int32_t _i = 0; _i < _n; _i++) {{\n" ++
                "        jobject _box = (*env)->CallObjectMethod(env, list, _get, _i);\n" ++
                "        jclass _bc = (*env)->GetObjectClass(env, _box);\n" ++
                "        jmethodID _uv = (*env)->GetMethodID(env, _bc, \"{[unbox]s}Value\", \"(){[ch]c}\");\n" ++
                "        out->_buffer[_i] = (*env)->Call{[acc]s}Method(env, _box, _uv);\n" ++
                "    }}\n}}\n\n",
            .{ .c = c_name, .unbox = unboxMethodName(b), .ch = jniTypeDescriptorChar(b), .acc = jniAccessorName(b) },
        );

        try self.print(
            "void {[c]s}_fill_java(JNIEnv *env, const {[c]s} *in, jobject list) {{\n" ++
                "    jclass _lc = (*env)->GetObjectClass(env, list);\n" ++
                "    jmethodID _clear = (*env)->GetMethodID(env, _lc, \"clear\", \"()V\");\n" ++
                "    (*env)->CallVoidMethod(env, list, _clear);\n" ++
                "    jmethodID _add = (*env)->GetMethodID(env, _lc, \"add\", \"(Ljava/lang/Object;)Z\");\n" ++
                "    jclass _bc = (*env)->FindClass(env, \"{[boxed]s}\");\n" ++
                "    jmethodID _vo = (*env)->GetStaticMethodID(env, _bc, \"valueOf\", \"({[ch]c})L{[boxed]s};\");\n" ++
                "    for (int32_t _i = 0; _i < in->_length; _i++) {{\n" ++
                "        jobject _box = (*env)->CallStaticObjectMethod(env, _bc, _vo, ({[jt]s})in->_buffer[_i]);\n" ++
                "        (*env)->CallBooleanMethod(env, list, _add, _box);\n" ++
                "    }}\n}}\n\n",
            .{ .c = c_name, .boxed = boxedClassName(b), .ch = jniTypeDescriptorChar(b), .jt = jniTypeForBase(b) },
        );
    }

    fn emitSeqString(self: *SeqParamMarshalGenerator, c_name: []const u8) !void {
        try self.print(
            "void {[c]s}_from_java(JNIEnv *env, jobject list, {[c]s} *out) {{\n" ++
                "    jclass _lc = (*env)->GetObjectClass(env, list);\n" ++
                "    jmethodID _sz = (*env)->GetMethodID(env, _lc, \"size\", \"()I\");\n" ++
                "    jmethodID _get = (*env)->GetMethodID(env, _lc, \"get\", \"(I)Ljava/lang/Object;\");\n" ++
                "    int32_t _n = (*env)->CallIntMethod(env, list, _sz);\n" ++
                "    out->_buffer = _n > 0 ? zidl_java_alloc(_n * sizeof(*out->_buffer)) : NULL;\n" ++
                "    out->_length = _n; out->_maximum = _n; out->_release = _n > 0;\n" ++
                "    for (int32_t _i = 0; _i < _n; _i++) {{\n" ++
                "        jstring _s = (jstring)(*env)->CallObjectMethod(env, list, _get, _i);\n" ++
                "        out->_buffer[_i] = zidl_java_to_utf8(env, _s, zidl_java_alloc);\n" ++
                "        if ((*env)->ExceptionCheck(env)) {{ out->_length = _i + 1; return; }}\n" ++
                "    }}\n}}\n\n",
            .{ .c = c_name },
        );

        try self.print(
            "void {[c]s}_fill_java(JNIEnv *env, const {[c]s} *in, jobject list) {{\n" ++
                "    jclass _lc = (*env)->GetObjectClass(env, list);\n" ++
                "    jmethodID _clear = (*env)->GetMethodID(env, _lc, \"clear\", \"()V\");\n" ++
                "    (*env)->CallVoidMethod(env, list, _clear);\n" ++
                "    jmethodID _add = (*env)->GetMethodID(env, _lc, \"add\", \"(Ljava/lang/Object;)Z\");\n" ++
                "    for (int32_t _i = 0; _i < in->_length; _i++) {{\n" ++
                "        jstring _s = zidl_java_from_utf8(env, in->_buffer[_i]);\n" ++
                "        if ((*env)->ExceptionCheck(env)) return;\n" ++
                "        (*env)->CallBooleanMethod(env, list, _add, _s);\n" ++
                "    }}\n}}\n\n",
            .{ .c = c_name },
        );
    }

    /// `sequence<EntityInterface>` (`ConditionSeq`, `DataReaderSeq`, …): a
    /// per-element box/unbox loop, same overall shape as `emitSeqScalar`/
    /// `emitSeqString` but converting entity handles instead of primitives.
    ///
    /// Unbox (Java `List` element → native handle) reuses the exact same
    /// machinery a bare single-entity param already uses:
    /// `entityUnboxFnNameFor` picks the plain `zidl_java_unbox` or a
    /// generated `zidl_java_unbox_as_<C>` widening dispatcher — the JVM
    /// already knows the element object's real runtime class, so
    /// `IsInstanceOf`-based dispatch (see `emitUnboxAsDispatcher`) is enough.
    ///
    /// Box (native handle → Java object, for the `out`/`inout` fill-back
    /// direction) is genuinely new: there is no Java object yet to reflect
    /// on, only a raw handle, so `emitBoxAsMostDerived` below walks zzdds's
    /// checked *narrowing* conversions (`<Base>_as_<Derived>`, returning
    /// NULL when not an instance — the mirror image of the widening
    /// dispatcher's always-succeeds `<Derived>_as_<Base>` upcasts) instead.
    fn emitSeqEntity(self: *SeqParamMarshalGenerator, c_name: []const u8, element_iface: *const ir.Interface) !void {
        const unbox_fn = try entityUnboxFnNameFor(self.alloc, self.opts, self.widening_targets, self.widening_candidates, element_iface);
        defer self.alloc.free(unbox_fn);

        try self.print(
            "void {[c]s}_from_java(JNIEnv *env, jobject list, {[c]s} *out) {{\n" ++
                "    jclass _lc = (*env)->GetObjectClass(env, list);\n" ++
                "    jmethodID _sz = (*env)->GetMethodID(env, _lc, \"size\", \"()I\");\n" ++
                "    jmethodID _get = (*env)->GetMethodID(env, _lc, \"get\", \"(I)Ljava/lang/Object;\");\n" ++
                "    int32_t _n = (*env)->CallIntMethod(env, list, _sz);\n" ++
                "    out->_buffer = _n > 0 ? zidl_java_alloc(_n * sizeof(*out->_buffer)) : NULL;\n" ++
                "    out->_length = _n; out->_maximum = _n; out->_release = _n > 0;\n" ++
                "    for (int32_t _i = 0; _i < _n; _i++) {{\n" ++
                "        jobject _el = (*env)->CallObjectMethod(env, list, _get, _i);\n" ++
                "        out->_buffer[_i] = {[unbox]s}(env, _el);\n" ++
                "    }}\n}}\n\n",
            .{ .c = c_name, .unbox = unbox_fn },
        );

        // The ELEMENT interface's own flat C name (e.g. "Condition"), not
        // the sequence typedef's (e.g. "ConditionSeq") -- names both the
        // C-ABI conversion/box calls (`Condition_as_...`,
        // `zidl_java_box_Condition`) and (if needed) the dispatcher
        // function, which is per-element-type and equally reusable by any
        // other sequence-of-Condition, were one to exist. The dispatcher
        // itself, if `element_iface` needs one, is emitted unconditionally
        // once per entity interface by `JniBridgeGenerator`'s own pass (see
        // `emitMostDerivedDispatcherIfNeeded`) -- not here, so a bare
        // (non-sequence) op return or attribute getter for the same
        // interface (`StatusCondition::get_entity()`, say) can share the
        // exact same dispatcher instead of risking a second, differently
        // -triggered emission racing this one for the same function name.
        const elem_c = try self.cName(element_iface.qualified_name);
        defer self.alloc.free(elem_c);
        const box_fn = try mostDerivedBoxFnName(self.alloc, self.all_entity_ifaces, elem_c, element_iface);
        defer self.alloc.free(box_fn);

        try self.print(
            "void {[c]s}_fill_java(JNIEnv *env, const {[c]s} *in, jobject list) {{\n" ++
                "    jclass _lc = (*env)->GetObjectClass(env, list);\n" ++
                "    jmethodID _clear = (*env)->GetMethodID(env, _lc, \"clear\", \"()V\");\n" ++
                "    (*env)->CallVoidMethod(env, list, _clear);\n" ++
                "    jmethodID _add = (*env)->GetMethodID(env, _lc, \"add\", \"(Ljava/lang/Object;)Z\");\n" ++
                "    for (int32_t _i = 0; _i < in->_length; _i++) {{\n" ++
                "        jobject _el = {[box]s}(env, in->_buffer[_i]);\n" ++
                "        (*env)->CallBooleanMethod(env, list, _add, _el);\n" ++
                "    }}\n}}\n\n",
            .{ .c = c_name, .box = box_fn },
        );
    }

    /// `sequence<T>` op param whose element `T` is a plain (non-entity)
    /// struct, e.g. `SampleInfoSeq` (`sequence<SampleInfo>`) — reuses `T`'s
    /// own `_from_java`/`_fill_java`, unconditionally emitted for every
    /// struct in the spec by `StructMarshalGenerator` regardless of whether
    /// `T` is ever used as a bare param anywhere (confirmed by reading
    /// `StructMarshalGenerator.emitSource`'s `collectStructs` call, which
    /// walks every struct type_decl in the spec, not just referenced ones).
    fn emitSeqPlainStruct(self: *SeqParamMarshalGenerator, c_name: []const u8, s: *const ir.Struct) !void {
        const elem_c = try self.cName(s.qualified_name);
        defer self.alloc.free(elem_c);
        try self.emitSeqElementFromJava(c_name, elem_c);
        const bin = try self.binClass(s.qualified_name);
        defer self.alloc.free(bin);
        try self.emitSeqElementFillJava(c_name, elem_c, bin);
    }

    /// `sequence<T>` op param whose element `T` is itself a sequence typedef
    /// (nested), e.g. `sequence<octet_seq>` — reuses `T`'s own bare
    /// `_from_java`/`_fill_java` pair (`maybeCollect` ensures `T` is
    /// collected and emitted too, even if never used as a bare param on its
    /// own). Java-side, `T` crosses as `java.util.List` regardless of its
    /// own element shape, so the OUT-direction element class is always
    /// `java/util/ArrayList` (`T`'s own `_fill_java` only needs an existing
    /// `List` to `clear()`+`add()` into, same convention every bare sequence
    /// param already follows — a freshly `NewObject`'d empty `ArrayList`
    /// satisfies that trivially).
    fn emitSeqNested(self: *SeqParamMarshalGenerator, c_name: []const u8, elem_tr: ir.TypeRef) !void {
        const elem_c = try self.cName(ir.typeDeclQualifiedName(elem_tr.named));
        defer self.alloc.free(elem_c);
        try self.emitSeqElementFromJava(c_name, elem_c);
        try self.emitSeqElementFillJava(c_name, elem_c, "java/util/ArrayList");
    }

    /// Shared Java→C direction for `emitSeqPlainStruct`/`emitSeqNested`:
    /// identical shape to `emitSeqEntity`'s own `_from_java` (loop over the
    /// incoming `List`, call the element's own marshaling function per
    /// entry) — the element is already a fully-constructed Java object
    /// either way, so unlike the C→Java direction below, no `NewObject` is
    /// needed here regardless of what kind of element this is.
    fn emitSeqElementFromJava(self: *SeqParamMarshalGenerator, c_name: []const u8, elem_c: []const u8) !void {
        try self.print(
            "void {[c]s}_from_java(JNIEnv *env, jobject list, {[c]s} *out) {{\n" ++
                "    jclass _lc = (*env)->GetObjectClass(env, list);\n" ++
                "    jmethodID _sz = (*env)->GetMethodID(env, _lc, \"size\", \"()I\");\n" ++
                "    jmethodID _get = (*env)->GetMethodID(env, _lc, \"get\", \"(I)Ljava/lang/Object;\");\n" ++
                "    int32_t _n = (*env)->CallIntMethod(env, list, _sz);\n" ++
                "    out->_buffer = _n > 0 ? zidl_java_alloc(_n * sizeof(*out->_buffer)) : NULL;\n" ++
                "    out->_length = _n; out->_maximum = _n; out->_release = _n > 0;\n" ++
                "    for (int32_t _i = 0; _i < _n; _i++) {{\n" ++
                "        jobject _el = (*env)->CallObjectMethod(env, list, _get, _i);\n" ++
                "        memset(&out->_buffer[_i], 0, sizeof(*out->_buffer));\n" ++
                "        {[elem]s}_from_java(env, _el, &out->_buffer[_i]);\n" ++
                "        if ((*env)->ExceptionCheck(env)) {{ out->_length = _i + 1; return; }}\n" ++
                "    }}\n}}\n\n",
            .{ .c = c_name, .elem = elem_c },
        );
    }

    /// Shared C→Java direction for `emitSeqPlainStruct`/`emitSeqNested`:
    /// unlike an entity element (whose box function atomically returns a
    /// ready-made object) a struct/nested-sequence element's own
    /// `_fill_java` only fills an *existing* object's state in place, so a
    /// fresh instance must be constructed first — same
    /// `FindClass`+`<init>`+`NewObject` shape `StructMarshalGenerator.
    /// emitSeqStructFillJava` already uses for the equivalent struct-*field*
    /// case, adapted here to `clear()`+`add()` directly into the passed-in
    /// `list` instead of calling a `set_x()` setter on a containing object
    /// (mirrors `emitSeqEntity`'s own `_fill_java` convention for that same
    /// reason — a bare param has no containing object to call a setter on).
    fn emitSeqElementFillJava(self: *SeqParamMarshalGenerator, c_name: []const u8, elem_c: []const u8, elem_bin: []const u8) !void {
        try self.print(
            "void {[c]s}_fill_java(JNIEnv *env, const {[c]s} *in, jobject list) {{\n" ++
                "    jclass _lc = (*env)->GetObjectClass(env, list);\n" ++
                "    jmethodID _clear = (*env)->GetMethodID(env, _lc, \"clear\", \"()V\");\n" ++
                "    (*env)->CallVoidMethod(env, list, _clear);\n" ++
                "    jmethodID _add = (*env)->GetMethodID(env, _lc, \"add\", \"(Ljava/lang/Object;)Z\");\n" ++
                "    jclass _ec = (*env)->FindClass(env, \"{[bin]s}\");\n" ++
                "    jmethodID _ector = (*env)->GetMethodID(env, _ec, \"<init>\", \"()V\");\n" ++
                "    for (int32_t _i = 0; _i < in->_length; _i++) {{\n" ++
                "        jobject _el = (*env)->NewObject(env, _ec, _ector);\n" ++
                "        {[elem]s}_fill_java(env, &in->_buffer[_i], _el);\n" ++
                "        if ((*env)->ExceptionCheck(env)) return;\n" ++
                "        (*env)->CallBooleanMethod(env, list, _add, _el);\n" ++
                "    }}\n}}\n\n",
            .{ .c = c_name, .elem = elem_c, .bin = elem_bin },
        );
    }
};

/// The Java boxed wrapper class's *internal* binary name for a primitive,
/// e.g. `java/lang/Integer` — used for `<Type>.valueOf`/`<type>Value()` when
/// marshaling `sequence<T>` (Java `List<Boxed>`) elements.
fn boxedClassName(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "java/lang/Boolean",
        .char, .wchar => "java/lang/Character",
        .octet, .uint8, .int8 => "java/lang/Byte",
        .short, .int16, .unsigned_short, .uint16 => "java/lang/Short",
        .long, .int32, .unsigned_long, .uint32 => "java/lang/Integer",
        .long_long, .int64, .unsigned_long_long, .uint64 => "java/lang/Long",
        .float => "java/lang/Float",
        .double, .long_double => "java/lang/Double",
        .any, .object, .value_base => "java/lang/Object",
    };
}

/// `<type>Value()` unboxing method name for a Java boxed wrapper, e.g.
/// `Integer.intValue()`.
fn unboxMethodName(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "boolean",
        .char, .wchar => "char",
        .octet, .uint8, .int8 => "byte",
        .short, .int16, .unsigned_short, .uint16 => "short",
        .long, .int32, .unsigned_long, .uint32 => "int",
        .long_long, .int64, .unsigned_long_long, .uint64 => "long",
        .float => "float",
        .double, .long_double => "double",
        .any, .object, .value_base => "",
    };
}

fn jniTypeForBase(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "jboolean",
        .char => "jchar",
        .wchar => "jchar",
        .octet, .uint8 => "jbyte",
        .int8 => "jbyte",
        .short, .int16, .unsigned_short, .uint16 => "jshort",
        .long, .int32, .unsigned_long, .uint32 => "jint",
        .long_long, .int64, .unsigned_long_long, .uint64 => "jlong",
        .float => "jfloat",
        .double, .long_double => "jdouble",
        .any, .object, .value_base => "jobject",
    };
}

/// IDL TypeRef → JNI C type (jint, jlong, jstring, jobject, …).
///
/// Typedefs resolve transparently to whatever JNI type their chain bottoms
/// out at (matching `ImplFileGenerator.typeRefToJava`'s Java-side typedef
/// transparency) — e.g. `typedef long ReturnCode_t` is a plain `jint` at the
/// JNI boundary, not `jobject`, since Java itself represents it as `int`.
/// Enums/bitmasks/interfaces/structs remain `jobject`: those *do* get a real
/// generated Java reference type.
fn jniType(tr: ir.TypeRef) []const u8 {
    return switch (tr) {
        .base => |b| jniTypeForBase(b),
        .named => |td| switch (td) {
            .typedef => |t| jniType(t.type_ref),
            // Java holds a bitmask as its `int` or `long` storage.
            .bitmask => |bm| if (std.mem.eql(u8, bitmaskJavaType(bm.annotations), "long")) "jlong" else "jint",
            else => "jobject",
        },
        .string, .wstring => "jstring",
        else => "jobject",
    };
}

/// C type for Java-exported IDL primitive (used in extern declarations for JNI bridge).
fn baseToCJava(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        // Matches the C backend's own `boolean` → `bool` mapping (see
        // c.zig) — needed for exact type match, not just same-size
        // compatibility: a listener trampoline gets assigned directly into
        // a real C ABI listener struct's function-pointer field (e.g.
        // `on_reliable_reader_ready(DDS_InstanceHandle_t, bool, void*)`),
        // and C requires function *pointer* types to match exactly, unlike
        // a plain struct-field assignment (which allows the implicit
        // conversion a `uint8_t`-typed trampoline param would need here) —
        // this mismatch was otherwise invisible because most `boolean`
        // fields are QoS struct members, not trampoline params.
        .boolean => "bool",
        .char => "char",
        .wchar => "uint16_t",
        .octet, .uint8 => "uint8_t",
        .int8 => "int8_t",
        .short, .int16, .unsigned_short, .uint16 => "int16_t",
        .long, .int32, .unsigned_long, .uint32 => "int32_t",
        .long_long, .int64, .unsigned_long_long, .uint64 => "int64_t",
        .float => "float",
        .double, .long_double => "double",
        .any, .object, .value_base => "void *",
    };
}

/// `Foo::Bar::Baz` → `Foo.Bar.Baz` (static version usable outside Generator).
/// Apply `prefix` to the last segment of a Java-dotted qualified name.
/// E.g. ("Foo.Bar.Baz", "DDS_") → "Foo.Bar.DDS_Baz"; ("Foo", "DDS_") → "DDS_Foo".
fn prefixJavaLastSegment(alloc: std.mem.Allocator, java_name: []const u8, prefix: []const u8) ![]u8 {
    if (prefix.len == 0) return alloc.dupe(u8, java_name);
    if (std.mem.lastIndexOf(u8, java_name, ".")) |dot| {
        return std.fmt.allocPrint(alloc, "{s}.{s}{s}", .{ java_name[0..dot], prefix, java_name[dot + 1 ..] });
    }
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, java_name });
}

/// Split-files mode's own class name for `qualified_name` (e.g.
/// `"A::B::Foo"`) — just the last segment, prefixed. Unlike single-file mode
/// (where every type nests as a static class inside one `<StemClass>.java`,
/// so referencing one needs its full module-dotted path), split mode emits
/// each type as its own *standalone top-level* `<Type>.java` regardless of
/// which IDL module it was declared in (see `generateSplitFiles`'s
/// `type_name = ir.typeDeclName(td)` — always the bare simple name). A
/// dotted module-qualified reference like `A.B.Foo` would point at a
/// container class that was never generated and fail to compile.
fn splitFileJavaClassName(alloc: std.mem.Allocator, qualified_name: []const u8, prefix: []const u8) ![]u8 {
    const simple = if (std.mem.lastIndexOf(u8, qualified_name, "::")) |sep|
        qualified_name[sep + 2 ..]
    else
        qualified_name;
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, simple });
}

fn qualNameToJavaStatic(alloc: std.mem.Allocator, qname: []const u8) ![]u8 {
    var out = try alloc.alloc(u8, qname.len);
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < qname.len) {
        if (i + 1 < qname.len and qname[i] == ':' and qname[i + 1] == ':') {
            out[out_i] = '.';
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

// ── File writing helper ───────────────────────────────────────────────────────

fn writeOutputFile(
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: interface.Options,
    filename: []const u8,
    content: []const u8,
) !void {
    const path = if (opts.output_dir.len > 0)
        try std.fs.path.join(alloc, &.{ opts.output_dir, filename })
    else
        try alloc.dupe(u8, filename);
    defer alloc.free(path);
    const f = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    var write_buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(f, io, &write_buf);
    try fw.interface.writeAll(content);
    try fw.interface.flush();
    if (opts.emitted_files) |ef| try ef.record(filename);
}

// ── Split-file mode ───────────────────────────────────────────────────────────

fn cdrUtilsPackage(opts: interface.Options) []const u8 {
    return if (opts.java_package.len > 0) opts.java_package else "zidl.generated";
}

/// Generate `<StemClass>CdrUtils.java` with public static CDR helper methods.
fn generateCdrUtils(
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    var gen = Generator{ .alloc = alloc, .opts = opts, .out = out };
    try gen.print("// Generated by zidl from {s}.idl — DO NOT EDIT\n", .{opts.input_stem});
    try gen.print("package {s};\n", .{cdrUtilsPackage(opts)});
    try gen.write("\n");
    const class_name = try stemToClassName(alloc, opts.input_stem);
    defer alloc.free(class_name);
    try gen.print("public class {s}CdrUtils {{\n", .{class_name});
    gen.depth = 1;
    try gen.emitKeyAlignmentHelper("public");
    try gen.emitWideStringHelpers("public");
    try gen.write("    static { io.zidl.cdr.Cdr.requireApi(6); }\n");
    try gen.write("    public static void _cdrAlign(java.nio.ByteBuffer _buf, int _cdrBase, int _align) { io.zidl.cdr.Cdr.align(_buf, _cdrBase, _align); }\n");
    try gen.emitStringHelpers("public");
    try gen.emitFrameHelpers("public");
    try gen.emitCollectionHelpers("public");
    try gen.emitFixedHelpers("public");
    try gen.emitBooleanHelper("public");
    try gen.emitOptionalHelpers("public");
    try gen.emitFinalizationHelpers("public");
    try gen.write("}\n");
}

/// Collect all TypeDecls from items recursively, flattened.
fn collectTypeDeclsFlat(
    alloc: std.mem.Allocator,
    items: []const ir.ModuleItem,
    out: *std.ArrayListUnmanaged(ir.TypeDecl),
) !void {
    for (items) |item| {
        switch (item) {
            .module => |m| try collectTypeDeclsFlat(alloc, m.items, out),
            .type_decl => |td| try out.append(alloc, td),
            .const_ => {},
        }
    }
}

/// Split-file entry point: one `.java` per named type plus `<Stem>CdrUtils.java`.
pub fn generateSplitFiles(
    alloc: std.mem.Allocator,
    io: std.Io,
    spec: *const ir.Spec,
    opts: interface.Options,
) !void {
    try validateJavaMapping(alloc, spec, opts);

    const class_name = try stemToClassName(alloc, opts.input_stem);
    defer alloc.free(class_name);

    var cross_file = try CrossFileResolver.build(alloc, spec, opts);
    defer cross_file.deinit(alloc);

    // Collect all type declarations.
    var type_decls = std.ArrayListUnmanaged(ir.TypeDecl).empty;
    defer type_decls.deinit(alloc);
    try collectTypeDeclsFlat(alloc, spec.items, &type_decls);
    // Preflight the flattened output before even writing the helper file.
    for (type_decls.items) |td| try JavaScope.declaration(null, alloc, opts, td);

    // Generate CdrUtils file.
    if (!opts.no_typesupport) {
        var utils_content = std.ArrayList(u8).empty;
        defer utils_content.deinit(alloc);
        try generateCdrUtils(alloc, opts, &utils_content);
        const utils_filename = try std.fmt.allocPrint(alloc, "{s}CdrUtils.java", .{class_name});
        defer alloc.free(utils_filename);
        try writeOutputFile(alloc, io, opts, utils_filename, utils_content.items);
    }

    // Determine if any type uses CDR (needs import static CdrUtils).
    const needs_cdr = !opts.no_typesupport;

    // Generate one file per type.
    for (type_decls.items) |td| {
        const type_name = ir.typeDeclName(td);
        var content = std.ArrayList(u8).empty;
        defer content.deinit(alloc);

        var gen = Generator{ .alloc = alloc, .opts = opts, .out = &content, .top_level = true, .cross_file = cross_file };

        // File header.
        try gen.print("// Generated by zidl from {s}.idl — DO NOT EDIT\n", .{opts.input_stem});
        if (opts.java_package.len > 0) {
            try gen.print("package {s};\n", .{opts.java_package});
        }
        try gen.write("\n");

        // Java static imports require helpers in a named package.
        if (needs_cdr) {
            switch (td) {
                .struct_, .union_, .exception, .bitset => {
                    try gen.print("import static {s}.{s}CdrUtils.*;\n", .{ cdrUtilsPackage(opts), class_name });
                },
                else => {},
            }
        }
        try gen.write("\n");

        // Type definition (top_level=true strips `static` from class decls).
        try gen.emitTypeDecl(td);

        const filename = try std.fmt.allocPrint(alloc, "{s}{s}.java", .{ opts.type_prefix, type_name });
        defer alloc.free(filename);
        try writeOutputFile(alloc, io, opts, filename, content.items);
    }

    // FooImpl.java + <stem>_jni.c (same as single-file mode).
    if (opts.generate_interfaces) {
        var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
        defer ifaces.deinit(alloc);
        try collectInterfaces(alloc, spec.items, &ifaces);

        for (ifaces.items) |iface| {
            var impl_buf = std.ArrayList(u8).empty;
            defer impl_buf.deinit(alloc);
            try generateImplFile(alloc, spec, iface, class_name, opts, &impl_buf);
            const impl_filename = try std.fmt.allocPrint(alloc, "{s}{s}Impl.java", .{ opts.type_prefix, iface.name });
            defer alloc.free(impl_filename);
            try writeOutputFile(alloc, io, opts, impl_filename, impl_buf.items);
        }

        var jni_buf = std.ArrayList(u8).empty;
        defer jni_buf.deinit(alloc);
        try generateJniSource(alloc, spec, opts, &jni_buf);
        const jni_filename = try std.fmt.allocPrint(alloc, "{s}_jni.c", .{opts.input_stem});
        defer alloc.free(jni_filename);
        try writeOutputFile(alloc, io, opts, jni_filename, jni_buf.items);
    }
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;
const parser_mod = @import("../parser.zig");
const semantic_mod = @import("../semantic/root.zig");

fn testGen(
    alloc: std.mem.Allocator,
    idl: []const u8,
    stem: []const u8,
    expected_fragment: []const u8,
) !void {
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(idl, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = stem };
    try generateFile(alloc, &ir_spec, opts, &out);
    const content = out.items;
    if (std.mem.indexOf(u8, content, expected_fragment) == null) {
        std.debug.print("\n=== Java output ===\n{s}\n=== expected fragment ===\n{s}\n", .{
            content, expected_fragment,
        });
        return error.FragmentNotFound;
    }
}

fn testGenOpts(
    alloc: std.mem.Allocator,
    idl: []const u8,
    stem: []const u8,
    opts: interface.Options,
    expected_fragment: []const u8,
) !void {
    _ = stem;
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(idl, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateFile(alloc, &ir_spec, opts, &out);
    const content = out.items;
    if (std.mem.indexOf(u8, content, expected_fragment) == null) {
        std.debug.print("\n=== Java output ===\n{s}\n=== expected fragment ===\n{s}\n", .{
            content, expected_fragment,
        });
        return error.FragmentNotFound;
    }
}

fn genJava(alloc: std.mem.Allocator, idl: []const u8, opts: interface.Options) ![]u8 {
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(idl, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try generateFile(alloc, &ir_spec, opts, &out);
    return out.toOwnedSlice(alloc);
}

test "java: reject emitted fields but allow method names and omitted constants" {
    const alloc = testing.allocator;
    var detail: std.Io.Writer.Allocating = .init(alloc);
    defer detail.deinit();
    try testing.expectError(error.GeneratedNameCollision, genJava(
        alloc,
        "module clash { struct MaskName { long KEY_FIELD_MASK; }; };",
        .{ .input_stem = "names", .diagnostic = &detail.writer },
    ));
    try testing.expect(std.mem.indexOf(u8, detail.written(), "Java: clash::MaskName.KEY_FIELD_MASK") != null);
    for ([_][]const u8{
        "struct S { long HAS_KEY; };",
        "struct S { @key long id; long KEY_HASH_FORCE_MD5; };",
        "struct B { @key long id; }; struct D : B { long KEY_HASH_FORCE_MD5; };",
        "struct B { long id; }; struct D : B { long KEY_FIELD_MASK; };",
        "interface I { struct S { long KEY_FIELD_MASK; }; };",
    }) |idl| try testing.expectError(error.GeneratedNameCollision, genJava(alloc, idl, .{ .input_stem = "names" }));

    for ([_][]const u8{ "struct S { long serialVersionUID; };", "exception E { long serialVersionUID; };" }) |idl|
        try testing.expectError(error.GeneratedNameCollision, genJava(alloc, idl, .{ .input_stem = "names", .no_typesupport = true }));
    const declarations = try genJava(alloc, "struct S { @key long id; long KEY_FIELD_MASK; long KEY_HASH_FORCE_MD5; long HAS_KEY; };", .{ .input_stem = "names", .no_typesupport = true });
    defer alloc.free(declarations);
    try testing.expect(std.mem.indexOf(u8, declarations, "private int HAS_KEY;") != null);
    try testGen(alloc, "@nested struct S { long KEY_FIELD_MASK; };", "names", "private int KEY_FIELD_MASK;");
    try testGen(alloc, "@mutable struct S { long KEY_FIELD_MASK; };", "names", "private int KEY_FIELD_MASK;");
}

test "java: union fields, discriminator accessors and enum storage exist even without codecs" {
    const alloc = testing.allocator;
    for ([_][]const u8{
        "union U switch(long) { case 0: long serialVersionUID; };",
        "union U switch(long) { case 0: long discriminator; };",
        "enum E { value, other };",
    }) |idl| {
        for ([_]bool{ false, true }) |no_typesupport| {
            try testing.expectError(error.GeneratedNameCollision, genJava(alloc, idl, .{ .input_stem = "names", .no_typesupport = no_typesupport }));
        }
    }
    try testGen(alloc, "union U switch(long) { case 0: long get_discriminator; };", "names", "private int get_discriminator;");
    try testGen(alloc, "enum E { VALUE, other };", "names", "VALUE(0)");
}

test "java: enclosing type checks follow emitted simple names and prefixes" {
    const alloc = testing.allocator;
    var detail: std.Io.Writer.Allocating = .init(alloc);
    defer detail.deinit();
    try testing.expectError(error.JavaEnclosingNameCollision, genJava(
        alloc,
        "module M { struct Reading { long id; }; };",
        .{ .input_stem = "reading", .diagnostic = &detail.writer },
    ));
    try testing.expect(std.mem.indexOf(u8, detail.written(), "M::Reading") != null);
    try testing.expect(std.mem.indexOf(u8, detail.written(), "--split-files") != null);
    for ([_][]const u8{
        "module Reading { struct S { long value; }; };",
        "const long Reading = 1;",
        "interface Device { struct Reading { long id; }; };",
        "interface Device { const long Reading = 1; };",
    }) |idl| try testing.expectError(error.JavaEnclosingNameCollision, genJava(alloc, idl, .{ .input_stem = "reading" }));
    try testing.expectError(error.JavaEnclosingNameCollision, genJava(alloc, "module PReading { struct Reading { long id; }; };", .{ .input_stem = "names", .type_prefix = "P" }));
    try testing.expectError(error.JavaEnclosingNameCollision, genJava(alloc, "struct Reading { long id; };", .{ .input_stem = "pReading", .type_prefix = "P" }));
    try testGenOpts(alloc, "struct Reading { long id; };", "reading", .{ .input_stem = "reading", .type_prefix = "P" }, "class PReading");
    try testGen(alloc, "typedef long Reading;", "reading", "IDL typedef Reading");
    try testGen(alloc, "native Reading;", "reading", "IDL native Reading");
}

/// The bytes generated method `name` returns, from the first match on, and
/// how many string literals hold them.
fn javaBytesMethod(alloc: std.mem.Allocator, code: []const u8, name: []const u8) !struct { []u8, usize } {
    const head = try std.fmt.allocPrint(alloc, "public static byte[] {s}() {{\n", .{name});
    defer alloc.free(head);
    const start = std.mem.indexOf(u8, code, head).? + head.len;
    const end = start + std.mem.indexOf(u8, code[start..], "));\n").?;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var literals: usize = 0;
    var it = std.mem.splitScalar(u8, code[start..end], '\n');
    _ = it.next(); // return ...decode(String.join("",
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ");
        if (!std.mem.startsWith(u8, trimmed, "+ ")) literals += 1;
        const q = std.mem.indexOfScalar(u8, trimmed, '"').?;
        const q_end = std.mem.lastIndexOfScalar(u8, trimmed, '"').?;
        try text.appendSlice(alloc, trimmed[q + 1 .. q_end]);
    }
    const dec = std.base64.standard.Decoder;
    const bytes = try alloc.alloc(u8, try dec.calcSizeForSlice(text.items));
    errdefer alloc.free(bytes);
    try dec.decode(bytes, text.items);
    return .{ bytes, literals };
}

test "java: TypeInformation and TypeObject methods return the bytes" {
    const alloc = std.testing.allocator;
    const src = "module M { struct T { @key long id; }; struct F { fixed<5,2> amount; }; struct D : T { fixed<5,2> amount; }; struct E : D { long y; }; };";
    const md = try xtypes.testMetadata(alloc, src, "M::T");
    defer md.deinit(alloc);
    const code = try genJava(alloc, src, .{ .input_stem = "metadata" });
    defer alloc.free(code);
    inline for (.{ "typeInformation", "typeObjects" }, .{ md.type_information, md.type_objects }) |name, bytes| {
        const got, const literals = try javaBytesMethod(alloc, code, name);
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, bytes, got);
        try std.testing.expectEqual(@as(usize, 1), literals);
    }
    // XTypes 1.3 cannot describe F, D or E; D hides T's methods, and E
    // inherits D's.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "typeInformation()"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, code, "typeInformation() { return null; }"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, code, "typeObjects() { return null; }"));

    inline for (.{ interface.Options{ .input_stem = "metadata", .no_typeobject_support = true }, interface.Options{ .input_stem = "metadata", .no_typesupport = true } }) |opts| {
        const without = try genJava(alloc, src, opts);
        defer alloc.free(without);
        try std.testing.expect(std.mem.indexOf(u8, without, "typeInformation") == null);
    }
}

test "java: TypeObject bytes past one string literal's limit span several" {
    const alloc = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(alloc);
    // A Java constructor takes at most 255 parameters, one per member.
    for (0..8) |j| {
        try src.print(alloc, "struct S{d} {{", .{j});
        for (0..200) |i| try src.print(alloc, " long member_with_a_long_name_{d};", .{i});
        try src.appendSlice(alloc, " }; ");
    }
    try src.appendSlice(alloc, "struct Big {");
    for (0..8) |j| try src.print(alloc, " S{d} part{d};", .{ j, j });
    try src.appendSlice(alloc, " };");
    const md = try xtypes.testMetadata(alloc, src.items, "Big");
    defer md.deinit(alloc);
    try std.testing.expect(std.base64.standard.Encoder.calcSize(md.type_objects.len) > java_base64_literal);
    const code = try genJava(alloc, src.items, .{ .input_stem = "t" });
    defer alloc.free(code);
    const big = code[std.mem.indexOf(u8, code, "class Big ").?..];
    const got, const literals = try javaBytesMethod(alloc, big, "typeObjects");
    defer alloc.free(got);
    try std.testing.expectEqualSlices(u8, md.type_objects, got);
    try std.testing.expectEqual(std.base64.standard.Encoder.calcSize(md.type_objects.len) / java_base64_literal + 1, literals);
}

test "java: copyKeyFieldsFrom sets the key members, a base type's included" {
    const alloc = testing.allocator;
    const idl =
        \\struct Base { @key long site; long other; };
        \\struct Derived : Base { @key long id; string note; };
    ;
    try testGenOpts(alloc, idl, "keys", .{ .input_stem = "keys" }, "public void copyKeyFieldsFrom(Derived _src) {\n            set_site(_src.get_site());\n            set_id(_src.get_id());\n        }");
    try testGenOpts(alloc, idl, "keys", .{ .input_stem = "keys" }, "public void copyKeyFieldsFrom(Base _src) {\n            set_site(_src.get_site());\n        }");
}

test "java: projectKeyFromCdr re-encodes a sample's key members key-only" {
    const alloc = testing.allocator;
    const idl = "@appendable struct K { long note; @key long id; };";
    const opts: interface.Options = .{ .input_stem = "keys" };
    try testGenOpts(alloc, idl, "keys", opts, "public static byte[] projectKeyFromCdr(byte[] _sample) {");
    try testGenOpts(alloc, idl, "keys", opts, "K _key = deserializeSelected(_in, 4, _xcdrVersion, KEY_FIELD_MASK);");
    try testGenOpts(alloc, idl, "keys", opts, "_out.put((byte)(_xcdrVersion == 1 ? 0x01 : 0x09));");
    try testGenOpts(alloc, idl, "keys", opts, "_key.serializeKey(_out, 4, _xcdrVersion);");
}

test "java: outer class capitalized from stem" {
    const alloc = testing.allocator;
    try testGen(alloc, "struct P { long x; };", "types", "public class Types {");
}

test "java: package declaration" {
    const alloc = testing.allocator;
    const opts = interface.Options{
        .input_stem = "test",
        .java_package = "com.example.dds",
    };
    try testGenOpts(alloc, "struct P { long x; };", "test", opts, "package com.example.dds;");
}

test "java: struct basic fields" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Point {
        \\    long x;
        \\    long y;
        \\};
    , "test", "public static class Point implements java.io.Serializable {");
    try testGen(alloc,
        \\struct Point {
        \\    long x;
        \\    long y;
        \\};
    , "test", "private int x;");
    try testGen(alloc,
        \\struct Point {
        \\    long x;
        \\    long y;
        \\};
    , "test", "public int get_x() { return x; }");
    try testGen(alloc,
        \\struct Point {
        \\    long x;
        \\    long y;
        \\};
    , "test", "public void set_x(int x) { this.x = x; }");
}

test "java: struct default constructor" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct S {
        \\    long val;
        \\    string name;
        \\    boolean flag;
        \\};
    , "test", "this.val = 0;");
    try testGen(alloc,
        \\struct S {
        \\    long val;
        \\    string name;
        \\    boolean flag;
        \\};
    , "test", "this.name = \"\";");
    try testGen(alloc,
        \\struct S {
        \\    long val;
        \\    string name;
        \\    boolean flag;
        \\};
    , "test", "this.flag = false;");
}

test "java: struct all-values constructor" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Point { long x; long y; };
    , "test", "public Point(int x, int y) {");
}

test "java: enum" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\enum Color { RED, GREEN, BLUE };
    , "test", "public enum Color {");
    try testGen(alloc,
        \\enum Color { RED, GREEN, BLUE };
    , "test", "RED(0),");
    try testGen(alloc,
        \\enum Color { RED, GREEN, BLUE };
    , "test", "BLUE(2);");
    try testGen(alloc,
        \\enum Color { RED, GREEN, BLUE };
    , "test", "public static Color valueOf(int v) {");
    try testGen(alloc,
        \\enum Color { RED, GREEN, BLUE };
    , "test", "public int getValue() { return value; }");
}

test "java: module → nested static class" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\module Nav {
        \\    struct Pose { double x; double y; };
        \\};
    , "test", "public static class Nav {");
    try testGen(alloc,
        \\module Nav {
        \\    struct Pose { double x; double y; };
        \\};
    , "test", "public static class Pose implements java.io.Serializable {");
}

test "java: const" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\const long MAX_SIZE = 256;
    , "test", "public static final class MAX_SIZE {");
    try testGen(alloc,
        \\const long MAX_SIZE = 256;
    , "test", "public static final int value = 256;");
    try testGen(alloc,
        \\const string VERSION = "1.0";
    , "test", "public static final java.lang.String value = \"1.0\";");
}

test "java: string field" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Msg { string text; string<128> bounded; };
    , "test", "private java.lang.String text;");
    // bounded string also maps to String
    try testGen(alloc,
        \\struct Msg { string text; string<128> bounded; };
    , "test", "private java.lang.String bounded;");
}

test "java: a type named String does not hide java.lang.String" {
    // DDS-XTypes 1.3 Annex E's DDS::String sits beside types with string
    // members: every Java string the generator writes is java.lang.String.
    const idl =
        \\module DDS {
        \\  @extensibility(APPENDABLE) struct _String { string value; };
        \\  @extensibility(APPENDABLE) struct KeyedString { @key string key; string value; };
        \\};
    ;
    const out = try genJava(testing.allocator, idl, .{ .input_stem = "builtin" });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "public static class String implements") != null);
    try testing.expect(std.mem.indexOf(u8, out, "private java.lang.String value;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "private java.lang.String key;") != null);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        // The only bare String is the class's own name and constructors.
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, line, i, "String")) |at| : (i = at + 6) {
            const before = if (at == 0) ' ' else line[at - 1];
            const after = if (at + 6 < line.len) line[at + 6] else ' ';
            if (std.ascii.isAlphanumeric(before) or before == '_' or before == '.') continue;
            if (std.ascii.isAlphanumeric(after) or after == '_') continue;
            const ok = std.mem.indexOf(u8, line, "class String") != null or
                std.mem.indexOf(u8, line, "public String(") != null or
                std.mem.indexOf(u8, line, "return new String(") != null or
                std.mem.indexOf(u8, line, "public static String ") != null or
                std.mem.indexOf(u8, line, "String _out = new String(") != null or
                std.mem.indexOf(u8, line, "} // String") != null;
            if (!ok) {
                std.debug.print("bare String: {s}\n", .{line});
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "java: sequence field" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct S { sequence<long> items; };
    , "test", "private java.util.List<Integer> items;");
    try testGen(alloc,
        \\struct S { sequence<long> items; };
    , "test", "this.items = new java.util.ArrayList<>();");
}

test "java: array field" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct S { long arr[10]; };
    , "test", "private int[] arr;");
    try testGen(alloc,
        \\struct S { long arr[10]; };
    , "test", "this.arr = new int[10];");
}

test "java: multi-dim array" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct S { short mat[3][4]; };
    , "test", "private short[][] mat;");
    try testGen(alloc,
        \\struct S { short mat[3][4]; };
    , "test", "this.mat = new short[3][4];");
}

test "java: typedef transparent" {
    const alloc = testing.allocator;
    // typedef struct member should resolve to int, not typedef name
    try testGen(alloc,
        \\typedef long MyLong;
        \\struct S { MyLong x; };
    , "test", "private int x;");
    // typedef itself emits a comment
    try testGen(alloc,
        \\typedef long MyLong;
    , "test", "// IDL typedef MyLong");
}

test "java: bitset basic" {
    const alloc = testing.allocator;
    // 3+1 = 4 bits total → int backing, byte wire
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "public static final class BS implements java.io.Serializable {");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "private int _value = 0;");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "public byte get_a()");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "public void set_a(byte val)");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "public boolean get_b()");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "public void set_b(boolean val)");
}

test "java: each name of a bitfield has its own position, and a base's fields come first" {
    const alloc = testing.allocator;
    const src =
        \\bitset Low { bitfield<3> x y; bitfield<2>; };
        \\bitset Packed : Low { bitfield<40> z; };
    ;
    try testGen(alloc, src, "test", "private long _value = 0;");
    try testGen(alloc, src, "test", "public byte get_y() { return (byte)((_value >>> 3) & 0x7L); }");
    try testGen(alloc, src, "test", "public long get_z() { return (long)((_value >>> 8) & 0xFFFFFFFFFFL); }");
    try testGen(alloc, src, "test", "_cdrAlign(_buf, _cdrBase, _xcdrVersion == 1 ? 8 : 4); _buf.putLong(_value);");
}

test "java: bitset cdr byte" {
    const alloc = testing.allocator;
    // 4 total bits → serialize as byte
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "public void serialize(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion)");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "_buf.put((byte)(_value & 0xFF));");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "public static BS deserializeFrom(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion)");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
    , "test", "_out._value = (_buf.get() & 0xFF);");
}

test "java: bitset cdr int" {
    const alloc = testing.allocator;
    // 16+16 = 32 bits → serialize as int
    try testGen(alloc,
        \\bitset Cfg { bitfield<16> lo; bitfield<16> hi; };
    , "test", "_cdrAlign(_buf, _cdrBase, 4); _buf.putInt(_value);");
    try testGen(alloc,
        \\bitset Cfg { bitfield<16> lo; bitfield<16> hi; };
    , "test", "_cdrAlign(_buf, _cdrBase, 4); _out._value = _buf.getInt();");
}

test "java: bitset cdr long gets conditional 8-byte alignment" {
    const alloc = testing.allocator;
    // 32+16 = 48 bits → serialize as long; alignment must follow xcdrVersion
    // like the wide-primitive-field case (natural 8-byte under XCDR1,
    // capped 4-byte under XCDR2), not the hardcoded 4-byte alignment every
    // other bitset width uses.
    try testGen(alloc,
        \\bitset Wide { bitfield<32> lo; bitfield<16> hi; };
    , "test", "_cdrAlign(_buf, _cdrBase, _xcdrVersion == 1 ? 8 : 4); _buf.putLong(_value);");
    try testGen(alloc,
        \\bitset Wide { bitfield<32> lo; bitfield<16> hi; };
    , "test", "_cdrAlign(_buf, _cdrBase, _xcdrVersion == 1 ? 8 : 4); _out._value = _buf.getLong();");
}

test "java: bitset member in struct" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
        \\struct S { BS bs; };
    , "test", "this.bs = new BS();");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
        \\struct S { BS bs; };
    , "test", "this.bs.serialize(_buf, _cdrBase, _xcdrVersion);");
    try testGen(alloc,
        \\bitset BS { bitfield<3> a; bitfield<1> b; };
        \\struct S { BS bs; };
    , "test", "_out.bs = BS.deserializeFrom(_buf, _cdrBase, _xcdrVersion);");
}

test "java: bitset padding field" {
    const alloc = testing.allocator;
    // 4 bits padding between a and c — no getter/setter for padding
    try testGen(alloc,
        \\bitset BS { bitfield<4> a; bitfield<4>; bitfield<4> c; };
    , "test", "public byte get_a()");
    try testGen(alloc,
        \\bitset BS { bitfield<4> a; bitfield<4>; bitfield<4> c; };
    , "test", "public byte get_c() { return (byte)((_value >>> 8) & 0xF); }");
}

test "java: map field declaration" {
    const alloc = testing.allocator;
    // Field type is the interface; initialization happens in the constructor.
    try testGen(alloc,
        \\struct S { map<long, string> m; };
    , "test", "private java.util.Map<Integer,java.lang.String> m;");
    try testGen(alloc,
        \\struct S { map<long, string> m; };
    , "test", "this.m = new java.util.LinkedHashMap<>();");
}

test "java: map cdr serialize" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct S { map<long, string> m; };
    , "test", "_buf.putInt(this.m.size());");
    try testGen(alloc,
        \\struct S { map<long, string> m; };
    , "test", "for (java.util.Map.Entry<Integer,java.lang.String> _me : this.m.entrySet())");
    try testGen(alloc,
        \\struct S { map<long, string> m; };
    , "test", "_buf.putInt(_me.getKey());");
}

test "java: map cdr deserialize" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct S { map<long, string> m; };
    , "test", "_out.m = new java.util.LinkedHashMap<>");
    try testGen(alloc,
        \\struct S { map<long, string> m; };
    , "test", "Integer _mk_");
    try testGen(alloc,
        \\struct S { map<long, string> m; };
    , "test", "_out.m.put(");
}

test "java: bitmask" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\bitmask Flags { FLAG_A, FLAG_B, FLAG_C };
    , "test", "public static final class Flags {");
    try testGen(alloc,
        \\bitmask Flags { FLAG_A, FLAG_B, FLAG_C };
    , "test", "public static final int FLAG_A = (int)(1 << 0);");
    try testGen(alloc,
        \\bitmask Flags { FLAG_A, FLAG_B, FLAG_C };
    , "test", "public static final int FLAG_C = (int)(1 << 2);");
}

test "java: interface" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\interface IFoo {
        \\    long add(in long a, in long b);
        \\    attribute long value;
        \\};
    , "test", "public interface IFoo {");
    try testGen(alloc,
        \\interface IFoo {
        \\    long add(in long a, in long b);
        \\    attribute long value;
        \\};
    , "test", "int add(int a, int b);");
    try testGen(alloc,
        \\interface IFoo {
        \\    long add(in long a, in long b);
        \\    attribute long value;
        \\};
    , "test", "int get_value();");
    try testGen(alloc,
        \\interface IFoo {
        \\    long add(in long a, in long b);
        \\    attribute long value;
        \\};
    , "test", "void set_value(int value);");
}

test "java: an unsigned byte or short constant past the signed range is cast from its bits" {
    const alloc = testing.allocator;
    try testGen(alloc, "const octet HI = 0xF1;", "test", "public static final byte value = (byte) 0xF1;");
    try testGen(alloc, "const octet LO = 0x7F;", "test", "public static final byte value = 127;");
    try testGen(alloc, "const unsigned short US = 40000;", "test", "public static final short value = (short) 0x9C40;");
    try testGen(alloc, "typedef octet Kind; const Kind K = 0xF3;", "test", "public static final byte value = (byte) 0xF3;");
}

test "java: exception" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\exception MyError { long code; string message; };
    , "test", "public static class MyError extends RuntimeException implements java.io.Serializable {");
    try testGen(alloc,
        \\exception MyError { long code; string message; };
    , "test", "public int get_code()");
    // Generated as its final struct: its codecs and its members' defaults.
    try testGen(alloc,
        \\exception MyError { long code; string message; };
    , "test", "public void serialize(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {");
    try testGen(alloc,
        \\exception MyError { @default(7) long code; @optional string note; };
    , "test", "this.code = 7;");
    try testGen(alloc,
        \\exception MyError { long code; string message; };
    , "test", "public void set_message(java.lang.String message)");
    try testGen(alloc,
        \\typedef long double Quad;
        \\exception WideError { Quad detail; };
    , "test", "static { io.zidl.cdr.Cdr.requireApi(3); }");
}

test "java: struct inheritance" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Base { long id; };
        \\struct Derived : Base { long value; };
    , "test", "public static class Derived extends Base implements java.io.Serializable {");
}

test "java: CDR helpers emitted" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct S { long x; };
    , "test", "private static void _cdrAlign(java.nio.ByteBuffer _buf, int _cdrBase, int _align) {");
    try testGen(alloc,
        \\struct S { long x; };
    , "test", "private static void _cdrWriteString(java.nio.ByteBuffer _buf, int _cdrBase, java.lang.String _s) {");
    try testGen(alloc,
        \\struct S { long x; };
    , "test", "private static java.lang.String _cdrReadString(java.nio.ByteBuffer _buf, int _cdrBase) {");
}

test "java: CDR primitive serialize" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Point { long x; long y; };
    , "test", "public void serialize(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {");
    try testGen(alloc,
        \\struct Point { long x; long y; };
    , "test", "_cdrAlign(_buf, _cdrBase, 4); _buf.putInt(this.x)");
    try testGen(alloc,
        \\struct Point { long x; long y; };
    , "test", "public static Point deserializeFrom(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {");
    try testGen(alloc,
        \\struct Point { long x; long y; };
    , "test", "_cdrAlign(_buf, _cdrBase, 4); _out.x = _buf.getInt();");
}

test "java: CDR string serialize" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Msg { string text; };
    , "test", "_cdrWriteString(_buf, _cdrBase, this.text);");
    try testGen(alloc,
        \\struct Msg { string text; };
    , "test", "_out.text = _cdrReadString(_buf, _cdrBase);");
}

test "java: CDR sequence serialize" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct S { sequence<long> items; };
    , "test", "_cdrAlign(_buf, _cdrBase, 4); _buf.putInt(this.items.size());");
    try testGen(alloc,
        \\struct S { sequence<long> items; };
    , "test", "for (Integer _e : this.items) {");
    try testGen(alloc,
        \\struct S { sequence<long> items; };
    , "test", "_out.items = new java.util.ArrayList<>(");
}

test "java: CDR appendable DHEADER" {
    const alloc = testing.allocator;
    // XCDR2 path (guarded by _xcdrVersion == 2 at runtime, not compiled out --
    // see the "XCDR1 write" / "XCDR2 write" tests below for the runtime split).
    try testGen(alloc,
        \\@appendable struct S { long x; };
    , "test", "if (_xcdrVersion == 2) { _cdrAlign(_buf, _cdrBase, 4); _dhPos = _buf.position(); _buf.putInt(0); }");
    try testGen(alloc,
        \\@appendable struct S { long x; };
    , "test", "if (_xcdrVersion == 2) { _buf.putInt(_dhPos, _buf.position() - _dhPos - 4); }");
    try testGen(alloc,
        \\@appendable struct S { long x; };
    , "test", "if (_xcdrVersion == 2) { _frameEnd = _cdrReadFrameEnd(_buf, _cdrBase); _buf.limit(_frameEnd); }");
}

// ── XCDR1/XCDR2 regression coverage ──────────────────────────────────────────
//
// The tests above cover the DHEADER conditional in isolation (a `long`-only
// appendable struct, so the write-side alignment for `x` stays the ordinary
// literal-4 call). These cover the pieces that don't show up there: a wide
// (8-byte) field combined with `@appendable`, the write-side encapsulation
// header/constructor selection, read-side auto-detection, `@mutable` staying
// unconditional, and the `skip()`/`deserializeKeyInto()` XCDR1 fallback that
// was a structural rewrite, not just a signature change.

test "java: appendable struct with a wide field gets conditional 8-byte alignment" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\@appendable struct W { double d; };
    , "test", "_cdrAlign(_buf, _cdrBase, _xcdrVersion == 1 ? 8 : 4); _buf.putDouble(this.d);");
    try testGen(alloc,
        \\@appendable struct W { double d; };
    , "test", "_cdrAlign(_buf, _cdrBase, _xcdrVersion == 1 ? 8 : 4); _out.d = _buf.getDouble();");
    // Still appendable: DHEADER guard present too, independent of the field width.
    try testGen(alloc,
        \\@appendable struct W { double d; };
    , "test", "if (_xcdrVersion == 2) { _cdrAlign(_buf, _cdrBase, 4); _dhPos = _buf.position(); _buf.putInt(0); }");
}

test "java: mutable struct framing follows _xcdrVersion" {
    const alloc = testing.allocator;
    // The runtime frames a mutable struct in either version: a DHEADER in
    // XCDR2, PID_LIST_END in XCDR1. Nothing refuses XCDR1.
    const idl = "@mutable struct M { long x; };";
    try testGen(alloc, idl, "test", "int _dhPos = io.zidl.cdr.Cdr.beginMutableWrite(_buf, _cdrBase, _xcdrVersion);");
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.endMutableWrite(_buf, _cdrBase, _dhPos);");
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.skipMutable(_buf, _cdrBase, _xcdrVersion);");
    try testGen(alloc, idl, "test", "static { io.zidl.cdr.Cdr.requireApi(4); }");
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(idl, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateFile(alloc, &ir_spec, .{ .input_stem = "test" }, &out);
    try testing.expect(std.mem.indexOf(u8, out.items, "requires XCDR2") == null);
}

test "java: appendable struct under XCDR1 falls back to per-member skip" {
    const alloc = testing.allocator;
    // skip(): no DHEADER length to trust under XCDR1, so it must fall back
    // to reading (and discarding) each member individually -- this was a
    // structural rewrite (skip() didn't even loop `s.members` in the
    // appendable branch before this fix), not just a signature change.
    try testGen(alloc,
        \\@appendable struct S { long a; string b; };
    , "test", "public static void skip(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {");
    try testGen(alloc,
        \\@appendable struct S { long a; string b; };
    , "test", "if (_xcdrVersion == 2) {\n");
    // The XCDR1 (else) branch drains the same fields skip() would for an
    // equivalent @final struct: read-and-discard `a` then `b`, in order.
    try testGen(alloc,
        \\@appendable struct S { long a; string b; };
    , "test", "} else {");
    try testGen(alloc,
        \\@appendable struct S { long a; string b; };
    , "test", "_cdrSkipString(_buf, _cdrBase);\n");
}

test "java: appendable struct with non-leading @key has no UnsupportedOperationException (guard removed)" {
    // The removed guard used to throw at runtime for this IDL shape under
    // XCDR1. Now legal: deserializeKey's key-only contract is unambiguous
    // regardless of @key position (serializeKeyFields never emits non-key
    // bytes), and a full-payload caller has its own correctly-decoding
    // method (computeKeyHashFromCdr, deserializeFrom-based) to reach for
    // instead.
    const alloc = testing.allocator;
    const idl = "@appendable struct S { long a; @key long b; };";
    try testGen(alloc, idl, "test", "_out.b = _buf.getInt();");

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(idl, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateFile(alloc, &ir_spec, .{ .input_stem = "test" }, &out);
    try testing.expect(std.mem.indexOf(u8, out.items, "UnsupportedOperationException") == null);
}

test "java: CDR @key serializeKey" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Topic {
        \\    @key long id;
        \\    string name;
        \\};
    , "test", "public static final boolean HAS_KEY = true;");
    try testGen(alloc,
        \\struct Topic {
        \\    @key long id;
        \\    string name;
        \\};
    , "test", "public void serializeKey(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion) {");
    // serializeKey should serialize the @key field
    try testGen(alloc,
        \\struct Topic {
        \\    @key long id;
        \\    string name;
        \\};
    , "test", "_cdrAlign(_buf, _cdrBase, 4); _buf.putInt(this.id)");
}

test "java: CDR enum field" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\enum Color { RED, GREEN, BLUE };
        \\struct S { Color c; };
    , "test", "_cdrAlign(_buf, _cdrBase, 4); _buf.putInt((int)(this.c.getValue()));");
    try testGen(alloc,
        \\enum Color { RED, GREEN, BLUE };
        \\struct S { Color c; };
    , "test", "_out.c = io.zidl.cdr.Cdr.knownEnumerator(Color::valueOf, (int) _buf.getInt());");
}

test "java: decoding keeps named bitmask bits; string<N> is bounded both ways" {
    const alloc = testing.allocator;
    const idl =
        \\@bit_bound(8) bitmask Perm { READ, WRITE };
        \\struct S { Perm p; sequence<Perm> ps; string<4> name; sequence<string<4>> names; };
    ;
    try testGen(alloc, idl, "test", "_out.p = (int) ((_buf.get() & 0xFF) & 0x3L);");
    try testGen(alloc, idl, "test", "_out.ps.add((int) ((_buf.get() & 0xFF) & 0x3L));");
    try testGen(alloc, idl, "test", "_out.name = _cdrReadString(_buf, _cdrBase, 4);");
    try testGen(alloc, idl, "test", "_out.names.add(_cdrReadString(_buf, _cdrBase, 4));");
    try testGen(alloc, idl, "test", "_cdrWriteString(_buf, _cdrBase, this.name, 4);");
}

test "java: an 8-byte enum value past int's range names no enumerator" {
    try testGen(testing.allocator,
        \\@bit_bound(64) enum Wide { A, B };
        \\struct S { Wide e; };
    , "test", "_out.e = io.zidl.cdr.Cdr.knownEnumerator(Wide::valueOf, (int) Math.max(-1L, Math.min(_buf.getLong(), (long) Integer.MAX_VALUE)));");
}

test "java: string bounds past int's range need no check" {
    const alloc = testing.allocator;
    const idl =
        \\struct S { string<2147483648> s; wstring<2147483648> w; string<8> b; };
    ;
    try testGen(alloc, idl, "test", "_cdrWriteString(_buf, _cdrBase, this.s);");
    try testGen(alloc, idl, "test", "_out.s = _cdrReadString(_buf, _cdrBase);");
    try testGen(alloc, idl, "test", "_cdrWriteString(_buf, _cdrBase, this.b, 8);");
    const out = try genJava(alloc, idl, .{ .input_stem = "test" });
    defer alloc.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "2147483648") == null);
}

test "java: CDR enum and bitmask wire width follows @bit_bound" {
    // XTypes encodes enums/bitmasks in 1/2/4/8 bytes by @bit_bound; Java used
    // to write every one as a 4-byte int.
    const alloc = testing.allocator;
    const idl =
        \\@bit_bound(8) enum Small { A, B };
        \\@bit_bound(8) bitmask Flags { F0, F1 };
        \\@bit_bound(16) bitmask Wide { W0 };
        \\struct S { Small e; Flags f; Wide w; sequence<Flags> fs; };
    ;
    try testGen(alloc, idl, "test", "_buf.put((byte)(int)(this.e.getValue()));");
    try testGen(alloc, idl, "test", "_out.e = io.zidl.cdr.Cdr.knownEnumerator(Small::valueOf, (int) (_buf.get() & 0xFF));");
    try testGen(alloc, idl, "test", "_buf.put((byte)(int)(this.f));");
    try testGen(alloc, idl, "test", "_cdrAlign(_buf, _cdrBase, 2); _buf.putShort((short)(int)(this.w));");
    try testGen(alloc, idl, "test", "_out.fs.add((int) ((_buf.get() & 0xFF) & 0x3L));");
}

test "java: CDR no typesupport" {
    const alloc = testing.allocator;
    const opts = interface.Options{
        .input_stem = "test",
        .no_typesupport = true,
    };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init("struct S { long x; };", ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    try generateFile(alloc, &ir_spec, opts, &out);
    const content = out.items;
    // No CDR helpers
    try testing.expect(std.mem.indexOf(u8, content, "_cdrAlign") == null);
    // No serialize method
    try testing.expect(std.mem.indexOf(u8, content, "serialize") == null);
}

test "java: has_key false when no @key" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct NoKey { long x; long y; };
    , "test", "public static final boolean HAS_KEY = false;");
}

test "java: @optional scalar field uses boxed type" {
    const alloc = testing.allocator;
    // @optional long → Integer (boxed, nullable)
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "private Integer maybe_x;");
    // Non-optional field stays primitive
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "private int y;");
    // Default constructor sets optional to null
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "this.maybe_x = null;");
}

test "java: @optional CDR serialize scopes versioned framing" {
    const alloc = testing.allocator;
    // Presence flag written before value
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "_cdrBeginOptionalWrite(_buf, _cdrBase, _xcdrVersion, 0, false, this.maybe_x != null);");
    // Value written inside null-check
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "if (this.maybe_x != null) {");
    // Non-optional field serialized normally
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "_cdrAlign(_buf, _cdrBase, 4); _buf.putInt(this.y);");
}

test "java: @optional CDR deserialize scopes framing and sets null" {
    const alloc = testing.allocator;
    // Presence flag read
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "io.zidl.cdr.Cdr.beginOptionalRead(_buf, _cdrBase, _xcdrVersion, 0);");
    // Value read on present
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "_out.maybe_x = _buf.getInt();");
    // Null assigned on absent
    try testGen(alloc,
        \\struct Opt { @optional long maybe_x; long y; };
    , "test", "_out.maybe_x = null;");
}

// ── --generate-interfaces tests ───────────────────────────────────────────────

fn buildIrSpec(alloc: std.mem.Allocator, idl: []const u8) !ir.Spec {
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(idl, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    return ir.build(alloc, &spec, az.global_scope, &.{});
}

/// Like `buildIrSpec`, but `derived_source` gets `base_source` preloaded as
/// an imported scope first (two independent Analyzers, mirroring main.zig's
/// real `import "file.idl";` pipeline — see `ir.builder`'s own
/// `testBuildWithImport`, which this mirrors at the Java-backend level).
/// `base_module_name` is the top-level IDL module `base_source` declares
/// (e.g. `"DDS"`); `base_stem` is the file stem the real pipeline would
/// derive from its (hypothetical) filename (e.g. `"dcps"` for
/// `import "dcps.idl";`) — both would normally come from real import
/// resolution (main.zig's Phase 2b), supplied directly here since a test has
/// no real files to resolve.
fn buildIrSpecWithImport(
    alloc: std.mem.Allocator,
    base_source: []const u8,
    base_module_name: []const u8,
    base_stem: []const u8,
    derived_source: []const u8,
) !ir.Spec {
    var base_ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer base_ast_arena.deinit();
    var base_p = parser_mod.Parser.init(base_source, base_ast_arena.allocator());
    const base_spec = try base_p.parseSpecification();

    var base_az = try semantic_mod.Analyzer.init(alloc);
    defer base_az.deinit();
    try base_az.analyze(&base_spec);

    var derived_ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer derived_ast_arena.deinit();
    var derived_p = parser_mod.Parser.init(derived_source, derived_ast_arena.allocator());
    const derived_spec = try derived_p.parseSpecification();

    var derived_az = try semantic_mod.Analyzer.init(alloc);
    defer derived_az.deinit();
    try derived_az.preloadScope(base_az.global_scope);
    try derived_az.analyze(&derived_spec);

    return ir.buildWithImportedUnits(
        alloc,
        &derived_spec,
        derived_az.global_scope,
        &.{base_module_name},
        &.{.{ .ast_spec = &base_spec, .scope = base_az.global_scope }},
        &.{base_stem},
        true, // matches main.zig's real pipeline: Java always fills cross-module entity bases.
    );
}

test "java: union basic fields" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\union Var switch (long) { case 0: long i; case 1: double d; };
    , "variants", "private int _discriminator");
}

test "java: union CDR serialize emitted" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\union Var switch (long) { case 0: long i; case 1: double d; };
    , "variants", "public void serialize(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion)");
}

test "java: union CDR deserializeFrom emitted" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\union Var switch (long) { case 0: long i; case 1: double d; };
    , "variants", "public static Var deserializeFrom(java.nio.ByteBuffer _buf, int _cdrBase, int _xcdrVersion)");
}

test "java: union CDR switch on discriminant" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\union Var switch (long) { case 0: long i; case 1: double d; };
    , "variants", "if ((false || (_discriminator == 0))) {");
}

test "java: FooImpl file basic structure" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\interface Calc { long add(in long a, in long b); void reset(); };
    );
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    try testing.expectEqual(@as(usize, 1), ifaces.items.len);

    const stem_class = try stemToClassName(alloc, "calc");
    defer alloc.free(stem_class);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "calc", .jni_library = "zidl_dds_jni" };
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], stem_class, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "public class CalcImpl implements Calc.Calc {") != null);
    try testing.expect(std.mem.indexOf(u8, s, "System.loadLibrary(\"zidl_dds_jni\")") != null);
    try testing.expect(std.mem.indexOf(u8, s, "private final long ptr_;") != null);
    try testing.expect(std.mem.indexOf(u8, s, "public CalcImpl(long ptr)") != null);
    try testing.expect(std.mem.indexOf(u8, s, "public int add(int a, int b)") != null);
    try testing.expect(std.mem.indexOf(u8, s, "return n_add(ptr_") != null);
    try testing.expect(std.mem.indexOf(u8, s, "public void reset()") != null);
    try testing.expect(std.mem.indexOf(u8, s, "n_reset(ptr_)") != null);
    try testing.expect(std.mem.indexOf(u8, s, "private native int n_add(long ptr, int a, int b);") != null);
    try testing.expect(std.mem.indexOf(u8, s, "private native void n_reset(long ptr);") != null);
}

test "java: FooImpl file with package" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\interface Greeter { string greet(in string name); };
    );
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);

    const stem_class = try stemToClassName(alloc, "greet");
    defer alloc.free(stem_class);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{
        .input_stem = "greet",
        .java_package = "com.example",
        .jni_library = "mylib",
    };
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], stem_class, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "package com.example;") != null);
    try testing.expect(std.mem.indexOf(u8, s, "System.loadLibrary(\"mylib\")") != null);
}

test "java: JNI bridge source" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\interface Calc { long add(in long a, in long b); void reset(); };
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "calc" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "#include <jni.h>") != null);
    try testing.expect(std.mem.indexOf(u8, s, "#include \"calc.h\"") != null);
    try testing.expect(std.mem.indexOf(u8, s, "Java_CalcImpl_n_1add") != null);
    try testing.expect(std.mem.indexOf(u8, s, "Java_CalcImpl_n_1reset") != null);
    try testing.expect(std.mem.indexOf(u8, s, "jint _ret = (jint)Calc_add") != null);
}

test "java: JNI bridge makes an enum result with the Java enum's valueOf" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\module M {
        \\    enum Mode { M_A, M_B };
        \\    struct Cfg { string name; };
        \\    interface Thing { Mode mode(); @static Mode default_mode(); Mode modes(inout Cfg c); };
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "thing" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "    jint _rete = (jint)M_Thing_mode(") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    jint _rete = (jint)M_Thing_default_mode(") != null);
    try testing.expect(std.mem.indexOf(u8, s, "GetStaticMethodID(env, _ecls, \"valueOf\", \"(I)LThing$M$Mode;\")") != null);
    try testing.expect(std.mem.indexOf(u8, s, "(jobject)M_Thing_mode") == null);
    // The out parameter is written back before valueOf, which may throw.
    const fn_start = std.mem.indexOf(u8, s, "Java_ThingImpl_n_1modes(").?;
    const fill = std.mem.indexOfPos(u8, s, fn_start, "_fill_java(").?;
    const value_of = std.mem.indexOfPos(u8, s, fn_start, "\"valueOf\"").?;
    try testing.expect(fill < value_of);
}

test "java: JNI bridge source with package" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\interface Foo { void bar(); };
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "foo", .java_package = "com.example" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "Java_com_example_FooImpl_n_1bar") != null);
}

test "java: set_listener populates release_listener_data, no ad-hoc release bookkeeping" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\const long RETCODE_OK = 0;
        \\@success_result(RETCODE_OK) typedef long ReturnCode_t;
        \\@callback interface FooListener { void on_event(); };
        \\interface Widget {
        \\    ReturnCode_t set_listener(in FooListener l);
        \\    FooListener get_listener();
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "widget" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // zzdds's core now releases whatever a listener replaces on its own
    // (via the listener struct's `release_listener_data` hook, called from
    // `vtSetListener`/`deinit` — see docs/decisions), so the generated
    // `set_listener` bridge just needs to populate that hook: no capturing
    // `Widget`'s prior listener, no post-call readback-and-compare. A failed
    // call installs nothing, so it drops the reference it took itself.
    try testing.expect(std.mem.indexOf(u8, s, "_c_l.release_listener_data = zidl_java_release_listener_data;") != null);
    try testing.expect(std.mem.indexOf(u8, s, "Widget_set_listener((void *)(intptr_t)ptr") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    if (_rc != 0 && _p_l != NULL) zidl_java_release_listener_ctx(env, _c_l.listener_data);\n") != null);
    // get_listener() is a real, supported round-trip now (see the dedicated
    // "java: get_listener() is a real round-trip" test below) — it DOES
    // call Widget_get_listener.
    try testing.expect(std.mem.indexOf(u8, s, "Widget_get_listener") != null);
}

test "java: a failed callback registration drops its context reference only with @success_result" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\const long DONE = 3;
        \\@success_result(DONE) typedef long Result;
        \\@callback interface FooListener { void on_event(); };
        \\@callback interface FooListenerEx : FooListener { void on_event_ex(); };
        \\interface Widget {
        \\    Result attach(in FooListenerEx l, in long mask);
        \\    long set_listener(in FooListener r);
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "widget" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "    if (_rc != 3 && _p_l != NULL) zidl_java_release_listener_ctx(env, _c_l.listener_data);\n") != null);
    // Without @success_result a return value says nothing about whether the
    // listener was installed, whatever the op's name.
    try testing.expect(std.mem.indexOf(u8, s, "_c_r.release_listener_data = zidl_java_release_listener_data;") != null);
    try testing.expect(std.mem.indexOf(u8, s, "zidl_java_release_listener_ctx(env, _c_r.listener_data)") == null);
}

test "java: callback aliases are callbacks to getters and @success_result" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\const long OK = 0;
        \\@success_result(OK) typedef long Result;
        \\@callback interface FooListener { void on_event(); };
        \\typedef FooListener FooAlias;
        \\interface Child {
        \\    FooAlias get_listener();
        \\    Result set_listener(in FooAlias l);
        \\};
        \\interface Parent {
        \\    Child create_child(in FooAlias c);
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "parent" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "Java_ChildImpl_n_1get_1listener") != null);
    try testing.expect(std.mem.indexOf(u8, s, "UnsupportedOperationException") == null);
    try testing.expect(std.mem.indexOf(u8, s, "Child_get_listener(_h)") == null);
    try testing.expect(std.mem.indexOf(u8, s, "    if (_rc != 0 && _p_l != NULL) zidl_java_release_listener_ctx(env, _c_l.listener_data);\n") != null);
}

test "java: @success_result is judged on the provider's value, not the JNI-converted one" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\@success_result(65535) typedef unsigned short Result;
        \\@callback interface FooListener { void on_event(); };
        \\interface Widget {
        \\    Result attach(in FooListener l);
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "widget" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // As a jshort, a successful 65535 is -1: compare the provider's own value.
    try testing.expect(std.mem.indexOf(u8, s, "Result _rc = Widget_attach(") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    jshort _ret = (jshort)_rc;\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    if (_rc != 65535 && _p_l != NULL) zidl_java_release_listener_ctx(env, _c_l.listener_data);\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "_ret != 65535") == null);
}

test "java: --handle-retire-hook retires wrappers of freed handles" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\module M {
        \\    @retired_result(ALREADY_DELETED) typedef long Result;
        \\    const Result ALREADY_DELETED = 9;
        \\    interface Bar {};
        \\    interface Foo {
        \\        Result enable();
        \\        Bar get_bar();
        \\        boolean busy();
        \\        void reset();
        \\    };
        \\};
    );
    defer ir_spec.deinit();
    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    const foo = for (ifaces.items) |i| {
        if (std.mem.eql(u8, i.name, "Foo")) break i;
    } else return error.FooNotFound;
    const stem_class = try stemToClassName(alloc, "widget");
    defer alloc.free(stem_class);
    const opts: interface.Options = .{ .input_stem = "widget", .handle_retire_hook = "w_retire" };

    var java_out = std.ArrayList(u8).empty;
    defer java_out.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, foo, stem_class, opts, &java_out);
    const j = java_out.items;
    // The bridge zeroes ptr_ on retire; each method then returns without
    // reaching the provider.
    try testing.expect(std.mem.indexOf(u8, j, "private volatile long ptr_;") != null);
    try testing.expect(std.mem.indexOf(u8, j, "        if (ptr_ == 0) return (int) 9;\n        return n_enable(ptr_);") != null);
    try testing.expect(std.mem.indexOf(u8, j, "        if (ptr_ == 0) return null;\n        return n_get_bar(ptr_);") != null);
    try testing.expect(std.mem.indexOf(u8, j, "        if (ptr_ == 0) return false;\n        return n_busy(ptr_);") != null);
    try testing.expect(std.mem.indexOf(u8, j, "        if (ptr_ == 0) return;\n        n_reset(ptr_);") != null);

    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, opts, &jni_out);
    const c = jni_out.items;
    // Every entity interface has a cache, evicted by this file's observer,
    // registered by the cache's first use.
    try testing.expect(std.mem.indexOf(u8, c, "extern int w_retire_observe(void (*fn)(void *ctx, void *handle), void *ctx);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "    _zidl_family_M_Bar_evict(env, handle);\n    _zidl_family_M_Foo_evict(env, handle);\n") != null);
    try testing.expect(std.mem.indexOf(u8, c, "    if (handle == NULL) return NULL;\n    ZIDL_JAVA_OBSERVE_RETIRE();\n") != null);
    try testing.expect(std.mem.indexOf(u8, c, "        zidl_java_mark_retired(env, obj);\n") != null);

    // Without the hook: final ptr_, no guards, no observer.
    var plain = std.ArrayList(u8).empty;
    defer plain.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, foo, stem_class, .{ .input_stem = "widget" }, &plain);
    try testing.expect(std.mem.indexOf(u8, plain.items, "private final long ptr_;") != null);
    try testing.expect(std.mem.indexOf(u8, plain.items, "ptr_ == 0") == null);
}

test "java: get_listener() is a real round-trip, not a stub" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\@callback interface FooListener { void on_event(); };
        \\interface Widget {
        \\    long set_listener(in FooListener l);
        \\    FooListener get_listener();
        \\};
    );
    defer ir_spec.deinit();

    // Java-side: a real forwarding call, not a stub throw.
    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    const widget_iface = for (ifaces.items) |i| {
        if (std.mem.eql(u8, i.name, "Widget")) break i;
    } else return error.WidgetNotFound;
    const stem_class = try stemToClassName(alloc, "widget");
    defer alloc.free(stem_class);
    var java_out = std.ArrayList(u8).empty;
    defer java_out.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, widget_iface, stem_class, .{ .input_stem = "widget" }, &java_out);
    const j = java_out.items;
    try testing.expect(std.mem.indexOf(u8, j, "public Widget.FooListener get_listener()") != null);
    try testing.expect(std.mem.indexOf(u8, j, "return n_get_listener(ptr_)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "private native Widget.FooListener n_get_listener(long ptr)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "throw new UnsupportedOperationException") == null);

    // C side: a genuine round-trip through the real get_listener() vtable
    // slot, extracting the Java global ref from listener_data -- not a
    // client-side cache, and not a bogus cast of a by-value struct return.
    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "widget" }, &jni_out);
    const c = jni_out.items;
    try testing.expect(std.mem.indexOf(u8, c, "JNIEXPORT jobject JNICALL") != null);
    try testing.expect(std.mem.indexOf(u8, c, "FooListener _l = Widget_get_listener((void *)(intptr_t)ptr);") != null);
    // Only this bridge's registrations hold a Java listener, and the core's
    // retained reference is dropped once a local ref is taken.
    try testing.expect(std.mem.indexOf(u8, c, "if (_l.listener_data != NULL && _l.release_listener_data == zidl_java_release_listener_data)\n        _lr = (*env)->NewLocalRef(env, ((zidl_java_listener_ctx *)_l.listener_data)->ref);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "if (_l.listener_data != NULL && _l.retain_listener_data != NULL && _l.release_listener_data != NULL) _l.release_listener_data(_l.listener_data);") != null);
}

test "java: a create_* listener param is the provider's: no old-listener capture, no read-back" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\@callback interface FooListener { void on_event(); };
        \\interface Child {
        \\    long set_listener(in FooListener l);
        \\    FooListener get_listener();
        \\};
        \\interface Parent {
        \\    Child create_child(in FooListener l);
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "parent" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // A brand-new Child can't already have a listener registered — its
    // creator (Parent, whose own get_listener doesn't exist here) must not
    // query *Parent's* listener at all for `create_child`'s listener param.
    try testing.expect(std.mem.indexOf(u8, s, "Java_ParentImpl_n_1create_1child") != null);
    try testing.expect(std.mem.indexOf(u8, s, "Parent_get_listener") == null);

    // Nor read the new Child's back: the provider releases a listener it
    // does not install, failed create or not, so the context is never the
    // bridge's to release.
    try testing.expect(std.mem.indexOf(u8, s, "Child_get_listener(_h)") == null);
    try testing.expect(std.mem.indexOf(u8, s, "zidl_java_release_listener_ctx(env, _c_l.listener_data)") == null);
}

test "java: a callback getter is known by its shape; a create_* reads none back" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\@callback interface FooListener { void on_event(); };
        \\@callback interface FooListenerEx : FooListener { void on_event_ex(); };
        \\@callback interface BarListener { void on_bar(); };
        \\interface Child {
        \\    FooListener current_listener();
        \\    BarListener bar_listener();
        \\};
        \\interface Twin {
        \\    FooListener first_listener();
        \\    FooListener second_listener();
        \\};
        \\interface Parent {
        \\    Child create_child(in FooListenerEx l);
        \\    Child create_bar_child(in BarListener b);
        \\    Twin create_twin(in FooListener t);
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "parent" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // Whatever its name, a no-argument op returning a callback is a getter.
    try testing.expect(std.mem.indexOf(u8, s, "Java_ChildImpl_n_1current_1listener") != null);
    // A create_* calls no getter on the new entity.
    try testing.expect(std.mem.indexOf(u8, s, "_now_") == null);
    try testing.expect(std.mem.indexOf(u8, s, "Child_current_listener(_h)") == null);
    try testing.expect(std.mem.indexOf(u8, s, "Child_bar_listener(_h)") == null);
}

test "java: delete_<entity> emits no listener bookkeeping of its own anymore" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\@callback interface FooListener { void on_event(); };
        \\interface Child {
        \\    long set_listener(in FooListener l);
        \\    FooListener get_listener();
        \\};
        \\interface Parent {
        \\    Child create_child(in FooListener l);
        \\    long delete_child(in Child c);
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "parent" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // zzdds's core now releases a deleted entity's listener context on its
    // own — via the same `release_listener_data` hook, called from that
    // entity's own `deinit()` — covering an explicit `delete_child()` *and*
    // `delete_contained_entities()`'s per-child teardown uniformly, neither
    // of which this generator can (or needs to) distinguish anymore. So
    // `delete_child`'s own bridge must not query or release Child's listener
    // itself at all.
    try testing.expect(std.mem.indexOf(u8, s, "Parent_delete_child((void *)(intptr_t)ptr") != null);
    try testing.expect(std.mem.indexOf(u8, s, "Child_get_listener(_n_c)") == null);
    try testing.expect(std.mem.indexOf(u8, s, "_old_c") == null);
}

test "java: cross-file interface base and struct field resolve to declaring file's stem class" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module DDS {
        \\    struct DomainId_t { long value; };
        \\    interface Entity { long get_qos(); };
        \\};
    ,
        "DDS",
        "dcps",
        \\import "dcps.idl";
        \\module ext {
        \\    interface Widget : DDS::Entity {
        \\        DDS::DomainId_t get_domain();
        \\    };
        \\};
        ,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "ext" };
    try generateFile(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // Widget's base interface (DDS::Entity, declared in dcps.idl) must
    // resolve to `Dcps.DDS.Entity` — the *declaring* file's stem class —
    // not `Ext.DDS.Entity` (there is no `DDS` nested under `Ext`, since
    // `Ext.java` never declares that module at all).
    try testing.expect(std.mem.indexOf(u8, s, "extends Dcps.DDS.Entity") != null);
    // The struct field type (DDS::DomainId_t, also cross-file) in
    // `get_domain()`'s return type must resolve the same way.
    try testing.expect(std.mem.indexOf(u8, s, "Dcps.DDS.DomainId_t get_domain()") != null);
}

test "java: --java-import-package qualifies a cross-file reference in a different package" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module DDS {
        \\    interface Entity { long get_qos(); };
        \\};
    ,
        "DDS",
        "dcps",
        \\import "dcps.idl";
        \\module ext {
        \\    interface Widget : DDS::Entity {};
        \\};
        ,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{
        .input_stem = "ext",
        .java_package = "io.zzdds.ext",
        .java_import_packages = &.{"DDS=io.zzdds.dcps"},
    };
    try generateFile(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // Different package from this file's own (`io.zzdds.ext`) — must be
    // fully qualified, not just `Dcps.DDS.Entity` (which would resolve
    // *inside* io.zzdds.ext, a package that never declares `Dcps` at all).
    try testing.expect(std.mem.indexOf(u8, s, "extends io.zzdds.dcps.Dcps.DDS.Entity") != null);
}

test "java: cross-file entity return type gets an extern box-helper declaration" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module DDS {
        \\    interface DomainParticipant { long get_qos(); };
        \\};
    ,
        "DDS",
        "dcps",
        \\import "dcps.idl";
        \\module ext {
        \\    interface DomainParticipantFactory {
        \\        DDS::DomainParticipant create_participant_ex();
        \\    };
        \\};
        ,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "ext" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // dcps.idl's own JNI bridge (a *separate* translation unit, not part of
    // this output at all) defines `zidl_java_box_DDS_DomainParticipant` —
    // as a plain (non-`static`) external symbol, once linked into the same
    // shared library. This file must NOT redefine it (duplicate symbol at
    // link time) — just `extern`-declare it, to box the handle
    // `create_participant_ex` returns.
    try testing.expect(std.mem.indexOf(u8, s, "extern jobject zidl_java_box_DDS_DomainParticipant(JNIEnv *env, void *handle);") != null);
    try testing.expect(std.mem.indexOf(u8, s, "jobject zidl_java_box_DDS_DomainParticipant(JNIEnv *env, void *handle) {") == null);
    try testing.expect(std.mem.indexOf(u8, s, "void *_h = (void *)ext_DomainParticipantFactory_create_participant_ex") != null);
    try testing.expect(std.mem.indexOf(u8, s, "return zidl_java_box_DDS_DomainParticipant(env, _h);") != null);
}

test "java: a value holding a cross-file entity gets an extern box-helper declaration" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module A {
        \\    interface J { long id(); };
        \\};
    ,
        "A",
        "base",
        \\import "base.idl";
        \\module B {
        \\    struct S { A::J one; };
        \\    interface I { S g(in S v); };
        \\};
        ,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "use", .generate_interfaces = true };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;
    // Declared once, though two converters box it.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "extern jobject zidl_java_box_A_J(JNIEnv *env, void *handle);"));
    try testing.expect(std.mem.indexOf(u8, s, "jobject zidl_java_box_A_J(JNIEnv *env, void *handle) {") == null);
    try testing.expect(std.mem.indexOf(u8, s, "\"get_one\", \"()LBase$A$J;\"") != null);
}

test "java: cross-file value_struct param gets extern marshaling declarations, not a duplicate" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module DDS {
        \\    struct DomainParticipantQos { long value; };
        \\    interface DomainParticipant { long get_qos(); };
        \\};
    ,
        "DDS",
        "dcps",
        \\import "dcps.idl";
        \\module ext {
        \\    interface DomainParticipantFactory {
        \\        DDS::DomainParticipant create_participant_ex(in DDS::DomainParticipantQos qos);
        \\    };
        \\};
        ,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "ext" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "extern void DDS_DomainParticipantQos_from_java(JNIEnv *env, jobject obj, DDS_DomainParticipantQos *out);") != null);
    try testing.expect(std.mem.indexOf(u8, s, "extern void DDS_DomainParticipantQos_fill_java(JNIEnv *env, const DDS_DomainParticipantQos *in, jobject obj);") != null);
    // Must not also define it locally — dcps.idl's own JNI bridge already
    // does, as a non-static (linkable) symbol; a duplicate definition here
    // would collide with it at link time.
    try testing.expect(std.mem.indexOf(u8, s, "void DDS_DomainParticipantQos_from_java(JNIEnv *env, jobject obj, DDS_DomainParticipantQos *out) {") == null);
    // The actual call site must still use it correctly.
    try testing.expect(std.mem.indexOf(u8, s, "DDS_DomainParticipantQos_from_java(env, qos, &_c_qos);") != null);
}

test "java: inherited cross-file op with a bare enum param unboxes it via getValue(), not a raw jobject cast" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module DDS {
        \\    enum Kind { A_KIND, B_KIND };
        \\    interface Base { long op(in Kind k); };
        \\};
    ,
        "DDS",
        "dcps",
        \\import "dcps.idl";
        \\module ext {
        \\    interface Derived : DDS::Base { };
        \\};
        ,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "ext" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // `Kind`'s JNI param type is `jobject` (a real Java enum object, see
    // jniType) -- must be unboxed via getValue() before the C-side call, not
    // cast directly (a real compile error: "cast to smaller integer type
    // from jobject"). Confirmed via a real zzdds build before this fix.
    try testing.expect(std.mem.indexOf(u8, s, "GetMethodID(env, _ecls_k, \"getValue\", \"()I\")") != null);
    try testing.expect(std.mem.indexOf(u8, s, "jint _n_k = (*env)->CallIntMethod(env, k, _gv_k);") != null);
    try testing.expect(std.mem.indexOf(u8, s, "(DDS_Kind)_n_k") != null);
    try testing.expect(std.mem.indexOf(u8, s, "(DDS_Kind)k") == null);
}

test "java: inherited cross-file op with a sequence-of-struct param gets extern seq marshaling declarations" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module DDS {
        \\    struct Point { long x; long y; };
        \\    typedef sequence<Point> PointSeq;
        \\    interface Base { long op(inout PointSeq points); };
        \\};
    ,
        "DDS",
        "dcps",
        \\import "dcps.idl";
        \\module ext {
        \\    interface Derived : DDS::Base { };
        \\};
        ,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "ext" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // dcps.idl's own JNI bridge (a separate translation unit, linked into
    // the same shared library) already defines these -- this file must only
    // extern-declare them, not redefine (duplicate symbol at link time) or
    // silently omit them (implicit-function-declaration compile error under
    // -std=c99, confirmed via a real zzdds build before this fix).
    try testing.expect(std.mem.indexOf(u8, s, "extern void DDS_PointSeq_from_java(JNIEnv *env, jobject list, DDS_PointSeq *out);") != null);
    try testing.expect(std.mem.indexOf(u8, s, "extern void DDS_PointSeq_fill_java(JNIEnv *env, const DDS_PointSeq *in, jobject list);") != null);
    try testing.expect(std.mem.indexOf(u8, s, "void DDS_PointSeq_from_java(JNIEnv *env, jobject list, DDS_PointSeq *out) {") == null);
    try testing.expect(std.mem.indexOf(u8, s, "DDS_PointSeq_from_java(env, points, &_c_points);") != null);
}

test "java: @optional scalar struct member gets boxed-type JNI marshaling in StructMarshalGenerator" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\module ext {
        \\    struct Config {
        \\        @optional unsigned long participant_id;
        \\        unsigned long lease_duration_ms;
        \\    };
        \\    interface Factory {
        \\        long configure(in Config cfg);
        \\    };
        \\};
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "ext" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // The Java getter/setter for an @optional scalar is boxed (Integer), not
    // primitive (see memberJavaType) -- using the plain "()I"/"(I)V"
    // descriptor here (as the non-optional branch does) looks up a method
    // that doesn't exist; GetMethodID silently returns NULL and the next
    // call crashes on it. Confirmed via a real JVM SIGSEGV inside
    // zzdds_UdpConfig_from_java (get_default_participant_config's JNI glue),
    // the first real exercise of this path.
    try testing.expect(std.mem.indexOf(u8, s, "\"get_participant_id\", \"()Ljava/lang/Integer;\"") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"set_participant_id\", \"(Ljava/lang/Integer;)V\"") != null);
    // Non-optional field still takes the plain primitive path.
    try testing.expect(std.mem.indexOf(u8, s, "\"get_lease_duration_ms\", \"()I\"") != null);
    // The presence bit must actually be threaded through (sequential index
    // among optional members only), not hardcoded/omitted.
    try testing.expect(std.mem.indexOf(u8, s, "out->_present |= (1ULL << 0u);") != null);
    try testing.expect(std.mem.indexOf(u8, s, "in->_present & (1ULL << 0u)") != null);
    // Regression guard: `obj` may be a reused Java object (an `inout`
    // caller-supplied instance, or one filled repeatedly in a loop), not
    // always a freshly `new`'d one -- when the native side reports the
    // field absent, `_fill_java` must explicitly pass a null boxed
    // reference to the setter so a stale prior value doesn't survive,
    // rather than silently skipping the call.
    try testing.expect(std.mem.indexOf(u8, s, "if (in->_present & (1ULL << 0u)) {") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"valueOf\", \"(I)Ljava/lang/Integer;\"") != null);
}

test "java: bare sequence<T> params get real JNI marshaling, not a stub throw" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\typedef sequence<string> StrSeq;
        \\typedef sequence<long> LongSeq;
        \\interface Widget {
        \\    void set_params(in StrSeq params);
        \\    void get_values(inout LongSeq values);
        \\};
    );
    defer ir_spec.deinit();

    // Java-side: real forwarding calls, not `throw new UnsupportedOperationException`.
    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    const stem_class = try stemToClassName(alloc, "widget");
    defer alloc.free(stem_class);
    var java_out = std.ArrayList(u8).empty;
    defer java_out.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], stem_class, .{ .input_stem = "widget" }, &java_out);
    const j = java_out.items;
    try testing.expect(std.mem.indexOf(u8, j, "public void set_params(java.util.List<java.lang.String> params)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "n_set_params(ptr_, params);") != null);
    try testing.expect(std.mem.indexOf(u8, j, "public void get_values(java.util.List<Integer> values)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "n_get_values(ptr_, values);") != null);
    try testing.expect(std.mem.indexOf(u8, j, "throw new UnsupportedOperationException") == null);

    // C side: standalone marshaling functions + correctly-wired call sites.
    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "widget" }, &jni_out);
    const c = jni_out.items;

    // Standalone functions declared and defined (not struct-member-shaped:
    // no `get_`/`set_` accessor call, no enclosing `cls`/`jclass obj` lookup).
    try testing.expect(std.mem.indexOf(u8, c, "void StrSeq_from_java(JNIEnv *env, jobject list, StrSeq *out);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void StrSeq_fill_java(JNIEnv *env, const StrSeq *in, jobject list);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void LongSeq_from_java(JNIEnv *env, jobject list, LongSeq *out) {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void LongSeq_fill_java(JNIEnv *env, const LongSeq *in, jobject list) {") != null);
    // fill_java mutates the existing list in place (clear + add), not a new
    // ArrayList handed to a setter -- there is no setter for a bare param.
    try testing.expect(std.mem.indexOf(u8, c, "\"clear\", \"()V\"") != null);
    try testing.expect(std.mem.indexOf(u8, c, "jclass _lc = (*env)->FindClass(env, \"java/util/ArrayList\");") == null);

    // set_params (in): from_java on the incoming list, passed by pointer.
    try testing.expect(std.mem.indexOf(u8, c, "StrSeq_from_java(env, params, &_c_params);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "Widget_set_params((void *)(intptr_t)ptr, _p_params);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "StrSeq_free(&_c_params);") != null);

    // get_values (inout): from_java before the call, fill_java + free after.
    try testing.expect(std.mem.indexOf(u8, c, "LongSeq_from_java(env, values, &_c_values);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "Widget_get_values((void *)(intptr_t)ptr, &_c_values);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "LongSeq_fill_java(env, &_c_values, values); LongSeq_free(&_c_values);") != null);
}

test "java: what JNI glue hands a generated _free comes from the allocator that frees it" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\typedef sequence<string> StrSeq;
        \\struct Named { string name; sequence<long> ids; sequence<string> tags; };
        \\interface Widget {
        \\    void set_params(in StrSeq params);
        \\    void set_named(in Named n);
        \\};
    );
    defer ir_spec.deinit();

    for ([_]bool{ false, true }) |cdr_allocator| {
        var jni_out = std.ArrayList(u8).empty;
        defer jni_out.deinit(alloc);
        try generateJniSource(alloc, &ir_spec, .{ .input_stem = "widget", .java_jni_cdr_allocator = cdr_allocator }, &jni_out);
        const c = jni_out.items;

        const helper = if (cdr_allocator)
            "void *zidl_java_alloc(size_t n) { return zidl_cdr_alloc(n); }"
        else
            "void *zidl_java_alloc(size_t n) { return malloc(n); }";
        try testing.expect(std.mem.indexOf(u8, c, helper) != null);
        try testing.expect(std.mem.indexOf(u8, c, "out->name = zidl_java_to_utf8(env, (jstring)_v") != null);
        try testing.expect(std.mem.indexOf(u8, c, "out->_buffer[_i] = zidl_java_to_utf8(env, _s, zidl_java_alloc);") != null);
        try testing.expect(std.mem.indexOf(u8, c, "out->tags._buffer = zidl_java_alloc((size_t)_n") != null);
        try testing.expect(std.mem.indexOf(u8, c, "] = zidl_java_to_utf8(env, (jstring)_e") != null);
        // Sequence parameters and sequence members alike.
        try testing.expect(std.mem.indexOf(u8, c, "out->_buffer = _n > 0 ? zidl_java_alloc(_n * sizeof(*out->_buffer)) : NULL;") != null);
        try testing.expect(std.mem.indexOf(u8, c, "out->ids._buffer = zidl_java_alloc((size_t)_n") != null);
        try testing.expect(std.mem.indexOf(u8, c, "._buffer = _n > 0 ? malloc(") == null);
    }
}

test "java: bare sequence<Entity> param (DataReaderSeq-shaped, no multi-implementor) gets real JNI marshaling" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\interface Entity {};
        \\interface DataReader : Entity {};
        \\typedef sequence<DataReader> DataReaderSeq;
        \\interface Subscriber {
        \\    long get_datareaders(inout DataReaderSeq readers);
        \\};
    );
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    const sub_iface = for (ifaces.items) |i| {
        if (std.mem.eql(u8, i.name, "Subscriber")) break i;
    } else return error.SubscriberNotFound;

    const stem_class = try stemToClassName(alloc, "widget");
    defer alloc.free(stem_class);
    var java_out = std.ArrayList(u8).empty;
    defer java_out.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, sub_iface, stem_class, .{ .input_stem = "widget" }, &java_out);
    const j = java_out.items;
    try testing.expect(std.mem.indexOf(u8, j, "public int get_datareaders(java.util.List<Widget.DataReader> readers)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "n_get_datareaders(ptr_, readers)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "throw new UnsupportedOperationException") == null);

    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "widget" }, &jni_out);
    const c = jni_out.items;
    try testing.expect(std.mem.indexOf(u8, c, "void DataReaderSeq_from_java(JNIEnv *env, jobject list, DataReaderSeq *out) {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "out->_buffer[_i] = zidl_java_unbox(env, _el);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void DataReaderSeq_fill_java(JNIEnv *env, const DataReaderSeq *in, jobject list) {") != null);
    // No multi-implementor cascade needed for a plain, subclass-free entity:
    // DataReader itself has no derived sibling, so the sequence element box
    // call goes straight to zidl_java_box_DataReader, not a dispatcher.
    try testing.expect(std.mem.indexOf(u8, c, "jobject _el = zidl_java_box_DataReader(env, in->_buffer[_i]);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "DataReader_box_as_most_derived") == null);
    // Entity itself DOES have a derived sibling (DataReader) in this IR, so
    // its dispatcher is still emitted unconditionally -- every entity with a
    // known derived sibling gets one, regardless of whether any call site in
    // this particular file happens to box a bare `Entity`-typed value (see
    // mostDerivedBoxFnName's doc comment).
    try testing.expect(std.mem.indexOf(u8, c, "static jobject Entity_box_as_most_derived(JNIEnv *env, void *handle) {") != null);
}

test "java: bare sequence<Entity> param with multiple concrete descendants (ConditionSeq-shaped) boxes most-derived-first" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\interface Entity {};
        \\interface Condition : Entity {};
        \\interface GuardCondition : Condition {};
        \\interface StatusCondition : Condition {};
        \\interface ReadCondition : Condition {};
        \\interface QueryCondition : ReadCondition {};
        \\typedef sequence<Condition> ConditionSeq;
        \\interface WaitSet {
        \\    long wait(inout ConditionSeq active_conditions);
        \\};
    );
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    const waitset_iface = for (ifaces.items) |i| {
        if (std.mem.eql(u8, i.name, "WaitSet")) break i;
    } else return error.WaitSetNotFound;

    const stem_class = try stemToClassName(alloc, "widget");
    defer alloc.free(stem_class);
    var java_out = std.ArrayList(u8).empty;
    defer java_out.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, waitset_iface, stem_class, .{ .input_stem = "widget" }, &java_out);
    const j = java_out.items;
    try testing.expect(std.mem.indexOf(u8, j, "public int wait(java.util.List<Widget.Condition> active_conditions)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "n_wait(ptr_, active_conditions)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "throw new UnsupportedOperationException") == null);

    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "widget" }, &jni_out);
    const c = jni_out.items;

    // Unbox (Java -> native): the existing widening dispatcher, not a plain unbox.
    try testing.expect(std.mem.indexOf(u8, c, "out->_buffer[_i] = zidl_java_unbox_as_Condition(env, _el);") != null);

    // Box (native -> Java): a dedicated most-derived dispatcher, trying the
    // two-hop QueryCondition BEFORE the shallower one-hop ReadCondition --
    // a genuine QueryCondition handle would also satisfy a ReadCondition
    // check, so order must put the deeper match first.
    const query_pos = std.mem.indexOf(u8, c, "ReadCondition_as_QueryCondition(_v0);") orelse return error.QueryConditionConversionNotFound;
    const readcond_only_pos = std.mem.indexOf(u8, c, "if (_v0 != NULL) return zidl_java_box_ReadCondition(env, _v0);") orelse return error.ReadConditionFallbackNotFound;
    try testing.expect(query_pos < readcond_only_pos);
    try testing.expect(std.mem.indexOf(u8, c, "static jobject Condition_box_as_most_derived(JNIEnv *env, void *handle) {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void *_v0 = Condition_as_GuardCondition(handle);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void *_v0 = Condition_as_StatusCondition(handle);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "return zidl_java_box_Condition(env, handle);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "jobject _el = Condition_box_as_most_derived(env, in->_buffer[_i]);") != null);
}

test "java: get_discovered_participants-shaped inout InstanceHandleSeq op is JNI-supported" {
    // Regression guard for the exact dcps.idl shape this fix targets --
    // `create_contentfilteredtopic`/`create_multitopic`'s `in StringSeq` and
    // `get_discovered_participants`/`get_discovered_topics`'s
    // `inout InstanceHandleSeq` all hit this same bare-named-sequence path.
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\typedef long InstanceHandle_t;
        \\typedef sequence<InstanceHandle_t> InstanceHandleSeq;
        \\interface DomainParticipant {
        \\    long get_discovered_participants(inout InstanceHandleSeq participant_handles);
        \\};
    );
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    try testing.expect(opIsJniSupported(&ifaces.items[0].operations[0]));
}

test "java: bare sequence<PlainStruct> param (SampleInfoSeq-shaped) gets real JNI marshaling, not a stub throw" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\struct Info { long x; long y; };
        \\typedef sequence<Info> InfoSeq;
        \\interface Reader {
        \\    long take_raw(inout InfoSeq infos, in long max_samples);
        \\};
    );
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    try testing.expect(opIsJniSupported(&ifaces.items[0].operations[0]));

    const stem_class = try stemToClassName(alloc, "widget");
    defer alloc.free(stem_class);
    var java_out = std.ArrayList(u8).empty;
    defer java_out.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], stem_class, .{ .input_stem = "widget" }, &java_out);
    const j = java_out.items;
    try testing.expect(std.mem.indexOf(u8, j, "n_take_raw(ptr_, infos, max_samples)") != null);
    try testing.expect(std.mem.indexOf(u8, j, "throw new UnsupportedOperationException") == null);

    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "widget" }, &jni_out);
    const c = jni_out.items;
    // Per-element loop calling Info's own (unconditionally-emitted) struct
    // marshal functions, not a reinterpret-cast/unbox shortcut.
    try testing.expect(std.mem.indexOf(u8, c, "void InfoSeq_from_java(JNIEnv *env, jobject list, InfoSeq *out) {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "Info_from_java(env, _el, &out->_buffer[_i]);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void InfoSeq_fill_java(JNIEnv *env, const InfoSeq *in, jobject list) {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "Info_fill_java(env, &in->_buffer[_i], _el);") != null);
    // Fresh element instance constructed before filling it (unlike an
    // entity's box function, which already returns a ready object).
    try testing.expect(std.mem.indexOf(u8, c, "jmethodID _ector = (*env)->GetMethodID(env, _ec, \"<init>\", \"()V\");") != null);
}

test "java: nested sequence<octet_seq> param (batch-payload-shaped) gets real JNI marshaling, not a stub throw" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc,
        \\typedef sequence<octet> OctetSeq;
        \\typedef sequence<OctetSeq> OctetSeqSeq;
        \\interface Reader {
        \\    long take_raw(inout OctetSeqSeq payloads, in long max_samples);
        \\};
    );
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    try testing.expect(opIsJniSupported(&ifaces.items[0].operations[0]));

    const stem_class = try stemToClassName(alloc, "widget");
    defer alloc.free(stem_class);
    var java_out = std.ArrayList(u8).empty;
    defer java_out.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], stem_class, .{ .input_stem = "widget" }, &java_out);
    const j = java_out.items;
    try testing.expect(std.mem.indexOf(u8, j, "java.util.List<java.util.List<Byte>> payloads") != null);
    try testing.expect(std.mem.indexOf(u8, j, "throw new UnsupportedOperationException") == null);

    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "widget" }, &jni_out);
    const c = jni_out.items;
    // The inner OctetSeq type gets its own bare _from_java/_fill_java too
    // (it's never used as a bare param on its own in this spec -- collected
    // solely because it's OctetSeqSeq's element).
    try testing.expect(std.mem.indexOf(u8, c, "void OctetSeq_from_java(JNIEnv *env, jobject list, OctetSeq *out) {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void OctetSeq_fill_java(JNIEnv *env, const OctetSeq *in, jobject list) {") != null);
    // The outer level calls the inner level's marshal functions per element.
    try testing.expect(std.mem.indexOf(u8, c, "void OctetSeqSeq_from_java(JNIEnv *env, jobject list, OctetSeqSeq *out) {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "OctetSeq_from_java(env, _el, &out->_buffer[_i]);") != null);
    try testing.expect(std.mem.indexOf(u8, c, "void OctetSeqSeq_fill_java(JNIEnv *env, const OctetSeqSeq *in, jobject list) {") != null);
    try testing.expect(std.mem.indexOf(u8, c, "OctetSeq_fill_java(env, &in->_buffer[_i], _el);") != null);
    // Each nested-level element is a plain java.util.List -- no user-defined
    // class to FindClass for it, just java/util/ArrayList.
    try testing.expect(std.mem.indexOf(u8, c, "jclass _ec = (*env)->FindClass(env, \"java/util/ArrayList\");") != null);
}

test "java: cross-file listener param gets extern trampoline declarations, not duplicates" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module DDS {
        \\    @callback interface FooListener { void on_event(); };
        \\    interface DomainParticipant { long get_qos(); };
        \\};
    ,
        "DDS",
        "dcps",
        \\import "dcps.idl";
        \\module ext {
        \\    interface DomainParticipantFactory {
        \\        DDS::DomainParticipant create_participant_ex(in DDS::FooListener l);
        \\    };
        \\};
        ,
    );
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "ext" };
    try generateJniSource(alloc, &ir_spec, opts, &out);
    const s = out.items;

    try testing.expect(std.mem.indexOf(u8, s, "extern void zidl_java_cb_DDS_FooListener_on_event(void *listener_data);") != null);
    // Must not also define it — dcps.idl's own JNI bridge does, non-static.
    try testing.expect(std.mem.indexOf(u8, s, "void zidl_java_cb_DDS_FooListener_on_event(void *listener_data) {") == null);
    // The listener struct's callback slot must still be wired to it.
    try testing.expect(std.mem.indexOf(u8, s, "_c_l.on_event = zidl_java_cb_DDS_FooListener_on_event;") != null);
}

test "java type_prefix: class name uses prefix" {
    const alloc = testing.allocator;
    try testGenOpts(alloc, "struct Foo { long x; };", "t", .{ .input_stem = "t", .type_prefix = "DDS_" }, "public static class DDS_Foo");
}

test "java type_prefix: enum class name uses prefix" {
    const alloc = testing.allocator;
    try testGenOpts(alloc, "enum Color { RED, GREEN };", "t", .{ .input_stem = "t", .type_prefix = "DDS_" }, "public enum DDS_Color {");
}

test "java type_prefix: field type reference uses prefix" {
    const alloc = testing.allocator;
    try testGenOpts(alloc,
        \\struct Point { long x; long y; };
        \\struct Line { Point start; Point end; };
    , "t", .{ .input_stem = "t", .type_prefix = "DDS_" }, "private DDS_Point start;");
}

test "java type_prefix: module-qualified name has prefix on last segment" {
    const alloc = testing.allocator;
    try testGenOpts(alloc, "module M { struct S { long x; }; };", "t", .{ .input_stem = "t", .type_prefix = "DDS_" }, "public static class DDS_S");
}

// ── @mutable EMHEADER tests ───────────────────────────────────────────────────

test "java: @mutable struct serialize emits DHEADER + EMHEADER per member" {
    const alloc = testing.allocator;
    const idl = "@mutable struct S { long x; string name; };";
    try testGen(alloc, idl, "test", "int _dhPos = io.zidl.cdr.Cdr.beginMutableWrite(_buf, _cdrBase, _xcdrVersion);");
    // `long x`: member 0, LC 2; `string name`: member 1, a NEXTINT (LC 4).
    try testGen(alloc, idl, "test", "int _emOff = io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, 0, false, 2);");
    try testGen(alloc, idl, "test", "int _emOff = io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, 1, false, 4);");
    // XCDR1 values align from their own origin, restored after each member.
    try testGen(alloc, idl, "test", "} finally { _cdrBase = _listBase; }");
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.endMemberWrite(_buf, _emOff); }");
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.endMutableWrite(_buf, _cdrBase, _dhPos);");
}

test "java: @mutable struct deserialize loops over EMHEADERs" {
    const alloc = testing.allocator;
    const idl = "@mutable struct S { long x; long y; };";
    // The list's end: a DHEADER in XCDR2, the buffer's limit in XCDR1.
    try testGen(alloc, idl, "test", "_emEnd = io.zidl.cdr.Cdr.beginMutableRead(_buf, _cdrBase, _xcdrVersion);");
    try testGen(alloc, idl, "test", "long _emMember = io.zidl.cdr.Cdr.nextMember(_buf, _listBase, _xcdrVersion, _emEnd); if (_emMember == -1) break;");
    // An XCDR1 member's value has its own alignment origin.
    try testGen(alloc, idl, "test", "if (_xcdrVersion != 2) _cdrBase = _buf.position();");
    try testGen(alloc, idl, "test", "switch (_memberId) {");
    try testGen(alloc, idl, "test", "case 0:");
    try testGen(alloc, idl, "test", "case 1:");
    // Each member, read or not, ends at its end.
    try testGen(alloc, idl, "test", "_buf.position(_memberEnd);");
}

test "java: @mutable struct @id annotation overrides member_id" {
    const alloc = testing.allocator;
    // @id(5) on x: the member header uses member_id=5 (LC=2).
    try testGen(alloc,
        \\@mutable struct S { @id(5) long x; };
    , "test", "io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, 5, false, 2);");
    try testGen(alloc,
        \\@mutable struct S { @id(5) long x; };
    , "test", "case 5:");
}

test "java: @mutable union serialize emits DHEADER + disc EMHEADER + case EMHEADER" {
    const alloc = testing.allocator;
    const idl = "@mutable union U switch (long) { case 0: long x; case 1: string s; };";
    try testGen(alloc, idl, "test", "int _dhPos = io.zidl.cdr.Cdr.beginMutableWrite(_buf, _cdrBase, _xcdrVersion);");
    // Discriminator: member 0, must understand, LC 2.
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, 0, true, 2);");
    // `long x`: member 1, LC 2; `string s`: member 2, a NEXTINT.
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, 1, false, 2);");
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, 2, false, 4);");
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.endMutableWrite(_buf, _cdrBase, _dhPos);");
}

test "java: @mutable union deserialize reads DHEADER then loops EMHEADERs" {
    const alloc = testing.allocator;
    const idl = "@mutable union U switch (long) { case 0: long x; case 1: long y; };";
    try testGen(alloc, idl, "test", "_emEnd = io.zidl.cdr.Cdr.beginMutableRead(_buf, _cdrBase, _xcdrVersion);");
    // Discriminant arm: member_id == 0
    try testGen(alloc, idl, "test", "if (_memberId == 0) {");
    try testGen(alloc, idl, "test", "_cdrAlign(_buf, _cdrBase, 4); _out._discriminator = _buf.getInt();");
    // XCDR1 lengths may be padded.
    try testGen(alloc, idl, "test", "if (!io.zidl.cdr.Cdr.memberComplete(_buf, _xcdrVersion, _memberEnd)) throw");
    try testGen(alloc, idl, "test", "} else {");
    try testGen(alloc, idl, "test", "switch (_memberId) {");
}

test "java: fixed<5,2> field type is double and serializes as BCD" {
    const alloc = testing.allocator;
    try testGen(alloc, "struct S { fixed<5,2> price; };", "fp", "double price");
    try testGen(alloc, "struct S { fixed<5,2> price; };", "fp", "_cdrWriteFixed(_buf, 5, 2, this.price)");
    try testGen(alloc, "struct S { fixed<5,2> price; };", "fp", "_out.price = _cdrReadFixed(_buf, 5, 2)");
}

test "java: @default integer sets constructor assignment" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default(7400) unsigned short base_port; };
    , "config", "this.base_port = 7400;");
}

test "java: @default boolean sets constructor assignment" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default(TRUE) boolean enabled; };
    , "config", "this.enabled = true;");
}

test "java: @default string sets constructor assignment" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default("hello") string label; };
    , "config", "this.label = \"hello\";");
}

test "java: @optional overrides @default and uses null" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @optional @default(42) long val; };
    , "config", "this.val = null;");
}

test "java: @default long long appends L suffix" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default(1000000) long long counter; };
    , "config", "this.counter = 1000000L;");
}

test "java: @default float appends f suffix" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default(3.14) float speed; };
    , "config", "this.speed = 3.14f;");
}

test "java: @default double has no type suffix" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default(2.718) double ratio; };
    , "config", "this.ratio = 2.718;");
}

test "java: @default char emits char literal" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default('A') char letter; };
    , "config", "this.letter = 'A';");
}

test "java: @default single-quote char emits escaped literal" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default('\'') char q; };
    , "config", "this.q = '\\'';");
}

test "java: @default backslash char emits escaped literal" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default('\\') char bk; };
    , "config", "this.bk = '\\\\';");
}

test "java: @default non-printable char emits unicode escape" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\struct Cfg { @default('\001') char ctrl; };
    , "config", "this.ctrl = '\\u0001';");
}

test "java: @default naming a constant emits its value" {
    const alloc = testing.allocator;
    // A Java constant is a holder class (MY_MAX.value), not the value itself.
    try testGen(alloc,
        \\const long MY_MAX = 100;
        \\struct Cfg { @default(MY_MAX) long limit; };
    , "config", "this.limit = 100;");
}

test "java: @default enum scoped_name emits enum value" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\enum Kind { FIRST, SECOND };
        \\struct Cfg { @default(SECOND) Kind kind; };
    , "config", "this.kind = Kind.SECOND;");
}

test "java: @default bitmask scoped_name emits bitmask constant" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\bitmask Flags { READ, WRITE };
        \\struct Cfg { @default(WRITE) Flags flags; };
    , "config", "this.flags = Flags.WRITE;");
}

test "java: @default module bitmask scoped_name emits module bitmask constant" {
    const alloc = testing.allocator;
    try testGen(alloc,
        \\module DDS {
        \\    bitmask Flags { READ, WRITE };
        \\    struct Cfg { @default(WRITE) Flags mask; };
        \\};
    , "config", "this.mask = DDS.Flags.WRITE;");
}

test "java: CDR helpers include _cdrWriteFixed and _cdrReadFixed" {
    const alloc = testing.allocator;
    try testGen(alloc, "struct S { long x; };", "helpers", "private static void _cdrWriteFixed");
    try testGen(alloc, "struct S { long x; };", "helpers", "private static double _cdrReadFixed");
}

// ── isReadLoanBufferOp / raw-loan identity-preserving codegen (zidl PR #53) ──
//
// Same shape as the C++ fixture in cpp.zig's matching test section: a
// minimal dcps.idl-shaped DDS::DataReader with the real raw-loan op
// signatures, plus a same-named-but-unrelated Foo::DataReader as the
// negative control for the qualified-name fix.
const raw_loan_fixture =
    \\module DDS {
    \\    typedef sequence<octet> OctetSeq;
    \\    typedef sequence<OctetSeq> OctetSeqSeq;
    \\    struct SampleInfo { boolean valid_data; };
    \\    typedef sequence<SampleInfo> SampleInfoSeq;
    \\    interface ReadCondition {};
    \\
    \\    interface DataReader {
    \\        long take_raw(inout OctetSeqSeq cdr_payloads, inout OctetSeq key_hashes, inout SampleInfoSeq sample_infos, in long instance_handle, in ReadCondition a_condition, in unsigned long sample_states, in unsigned long view_states, in unsigned long instance_states, in long max_samples);
    \\        long return_loan_raw(inout OctetSeqSeq cdr_payloads, inout OctetSeq key_hashes, inout SampleInfoSeq sample_infos);
    \\        long return_loan_raw_failed(inout OctetSeqSeq cdr_payloads, inout OctetSeq key_hashes, inout SampleInfoSeq sample_infos, in OctetSeq failed);
    \\    };
    \\};
    \\module Foo {
    \\    typedef sequence<octet> OctetSeq;
    \\    typedef sequence<OctetSeq> OctetSeqSeq;
    \\    struct SampleInfo { boolean valid_data; };
    \\    typedef sequence<SampleInfo> SampleInfoSeq;
    \\    interface ReadCondition {};
    \\    interface DataReader {
    \\        long take_raw(inout OctetSeqSeq cdr_payloads, inout OctetSeq key_hashes, inout SampleInfoSeq sample_infos, in long instance_handle, in ReadCondition a_condition, in unsigned long sample_states, in unsigned long view_states, in unsigned long instance_states, in long max_samples);
    \\    };
    \\};
;

test "java: raw-loan read ops get a trailing ByteBuffer[] loanHandles param in the interface declaration, only for the real DDS::DataReader" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc, raw_loan_fixture);
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "dcps" };
    try generateFile(alloc, &ir_spec, opts, &out);
    const s = out.items;

    // return_loan_raw drops the generic content params entirely -- nothing
    // left to read content from, it only ever releases.
    try testing.expect(std.mem.indexOf(u8, s, "int return_loan_raw(java.nio.ByteBuffer[] loanHandles);") != null);
    // take_raw keeps its content params (typed against DDS.*, since this
    // fixture's DataReader lives in module DDS) and gains the trailing
    // loanHandles.
    try testing.expect(std.mem.indexOf(u8, s, "int take_raw(java.util.List<java.util.List<Byte>> cdr_payloads, java.util.List<Byte> key_hashes, java.util.List<DDS.SampleInfo> sample_infos, int instance_handle, DDS.ReadCondition a_condition, int sample_states, int view_states, int instance_states, int max_samples, java.nio.ByteBuffer[] loanHandles);") != null);

    // Foo::DataReader -- same op name, same param shape, unrelated module:
    // must NOT get loanHandles. This is the regression test for the
    // Greptile-flagged bare-name-matching bug -- isReadLoanBufferOp gates on
    // the *declaring interface's qualified name*.
    try testing.expect(std.mem.indexOf(u8, s, "int take_raw(java.util.List<java.util.List<Byte>> cdr_payloads, java.util.List<Byte> key_hashes, java.util.List<Foo.SampleInfo> sample_infos, int instance_handle, Foo.ReadCondition a_condition, int sample_states, int view_states, int instance_states, int max_samples);") != null);
}

test "java: raw-loan read ops carry native loan identity through the impl and JNI bridge, only for the real DDS::DataReader" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc, raw_loan_fixture);
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);

    var dds_reader: ?*const ir.Interface = null;
    var foo_reader: ?*const ir.Interface = null;
    for (ifaces.items) |iface| {
        if (std.mem.eql(u8, iface.qualified_name, "DDS::DataReader")) dds_reader = iface;
        if (std.mem.eql(u8, iface.qualified_name, "Foo::DataReader")) foo_reader = iface;
    }
    try testing.expect(dds_reader != null);
    try testing.expect(foo_reader != null);

    const stem_class = try stemToClassName(alloc, "dcps");
    defer alloc.free(stem_class);

    var impl_out = std.ArrayList(u8).empty;
    defer impl_out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "dcps" };
    try generateImplFile(alloc, &ir_spec, dds_reader.?, stem_class, opts, &impl_out);
    try generateImplFile(alloc, &ir_spec, foo_reader.?, stem_class, opts, &impl_out);

    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, opts, &jni_out);

    const impl = impl_out.items;
    const jni = jni_out.items;

    // Impl: DDS::DataReader's take_raw/return_loan_raw carry the trailing
    // loanHandles through the forwarding method and the native declaration.
    try testing.expect(std.mem.indexOf(u8, impl,
        \\public int take_raw(java.util.List<java.util.List<Byte>> cdr_payloads, java.util.List<Byte> key_hashes, java.util.List<Dcps.DDS.SampleInfo> sample_infos, int instance_handle, Dcps.DDS.ReadCondition a_condition, int sample_states, int view_states, int instance_states, int max_samples, java.nio.ByteBuffer[] loanHandles) {
        \\        return n_take_raw(ptr_, cdr_payloads, key_hashes, sample_infos, instance_handle, a_condition, sample_states, view_states, instance_states, max_samples, loanHandles);
    ) != null);
    try testing.expect(std.mem.indexOf(u8, impl,
        \\public int return_loan_raw(java.nio.ByteBuffer[] loanHandles) {
        \\        return n_return_loan_raw(ptr_, loanHandles);
    ) != null);
    // Foo::DataReader's take_raw: no loanHandles anywhere in its signature.
    try testing.expect(std.mem.indexOf(u8, impl,
        \\public int take_raw(java.util.List<java.util.List<Byte>> cdr_payloads, java.util.List<Byte> key_hashes, java.util.List<Dcps.Foo.SampleInfo> sample_infos, int instance_handle, Dcps.Foo.ReadCondition a_condition, int sample_states, int view_states, int instance_states, int max_samples) {
        \\        return n_take_raw(ptr_, cdr_payloads, key_hashes, sample_infos, instance_handle, a_condition, sample_states, view_states, instance_states, max_samples);
    ) != null);

    // JNI: DDS::DataReader's take_raw gains jobjectArray loanHandles, and
    // populates it via NewDirectByteBuffer using the *real* native
    // pointers/sizes.
    try testing.expect(std.mem.indexOf(u8, jni,
        \\JNIEXPORT jint JNICALL Java_DataReaderImpl_n_1take_1raw(
        \\    JNIEnv *env, jobject self, jlong ptr, jobject cdr_payloads, jobject key_hashes, jobject sample_infos, jint instance_handle, jobject a_condition, jint sample_states, jint view_states, jint instance_states, jint max_samples, jobjectArray loanHandles)
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        jni,
        "jobject _ph = _c_cdr_payloads._buffer ? (*env)->NewDirectByteBuffer(env, _c_cdr_payloads._buffer, (jlong)(_c_cdr_payloads._maximum * sizeof(DDS_OctetSeq))) : NULL;",
    ) != null);
    // a_condition's unboxing resolves to the plain zidl_java_unbox here (no
    // widening dispatcher needed for this minimal fixture's ReadCondition) --
    // proves entityUnboxFnName is being called (not a hardcoded, possibly
    // undeclared-in-this-file zidl_java_unbox_as_DDS_ReadCondition, which is
    // `static`/file-local and only emitted where a real widening need
    // exists -- the bug this replaced).
    try testing.expect(std.mem.indexOf(u8, jni, "void *_n_a_condition = zidl_java_unbox(env, a_condition);") != null);

    // JNI: DDS::DataReader's return_loan_raw reconstructs the exact original
    // three C structs from loanHandles (pointer + maximum recovered via
    // GetDirectBufferAddress/Capacity) and calls the real C ABI function
    // directly -- no _from_java conversion of freshly-reconstructed structs.
    try testing.expect(std.mem.indexOf(u8, jni,
        \\JNIEXPORT jint JNICALL Java_DataReaderImpl_n_1return_1loan_1raw(
        \\    JNIEnv *env, jobject self, jlong ptr, jobjectArray loanHandles)
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        jni,
        "return (jint)DDS_DataReader_return_loan_raw((void *)(intptr_t)ptr, &_c_cdr_payloads, &_c_key_hashes, &_c_sample_infos);",
    ) != null);
    // return_loan_raw_failed: the same three structs, plus the failure flags.
    try testing.expect(std.mem.indexOf(u8, impl,
        \\public int return_loan_raw_failed(java.nio.ByteBuffer[] loanHandles, byte[] failed) {
        \\        return n_return_loan_raw_failed(ptr_, loanHandles, failed);
    ) != null);
    try testing.expect(std.mem.indexOf(u8, jni,
        \\JNIEXPORT jint JNICALL Java_DataReaderImpl_n_1return_1loan_1raw_1failed(
        \\    JNIEnv *env, jobject self, jlong ptr, jobjectArray loanHandles, jbyteArray failed)
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        jni,
        "jint _rc = (jint)DDS_DataReader_return_loan_raw_failed((void *)(intptr_t)ptr, &_c_cdr_payloads, &_c_key_hashes, &_c_sample_infos, &_c_failed);",
    ) != null);
    // Out of memory for the flags, the loan still goes back.
    try testing.expect(std.mem.indexOf(
        u8,
        jni,
        "if (_fb == NULL) return (jint)DDS_DataReader_return_loan_raw((void *)(intptr_t)ptr, &_c_cdr_payloads, &_c_key_hashes, &_c_sample_infos);",
    ) != null);

    // JNI: Foo::DataReader's take_raw uses the ordinary generic marshaling
    // (Foo_OctetSeqSeq_from_java/_fill_java/_free) -- no loanHandles
    // parameter, no NewDirectByteBuffer. Same regression test as the
    // interface/impl levels above, at the JNI layer.
    try testing.expect(std.mem.indexOf(u8, jni,
        \\JNIEXPORT jint JNICALL Java_DataReaderImpl_n_1take_1raw(
        \\    JNIEnv *env, jobject self, jlong ptr, jobject cdr_payloads, jobject key_hashes, jobject sample_infos, jint instance_handle, jobject a_condition, jint sample_states, jint view_states, jint instance_states, jint max_samples)
        \\{
        \\    (void)env; (void)self;
        \\    void *_n_a_condition = zidl_java_unbox(env, a_condition);
        \\    Foo_OctetSeqSeq _c_cdr_payloads; memset(&_c_cdr_payloads, 0, sizeof(_c_cdr_payloads)); Foo_OctetSeqSeq_from_java(env, cdr_payloads, &_c_cdr_payloads);
    ) != null);
}

test "java: nested and array-typedef sequence elements, enum elements, array typedef arrays" {
    const alloc = testing.allocator;
    const idl =
        \\enum Color { RED, GREEN };
        \\typedef long Triple[3];
        \\struct S { sequence<Color> c; sequence<Triple> t; sequence<sequence<long> > n; Triple ta[2]; };
    ;
    // Elements that are collections decode through a temporary.
    try testGen(alloc, idl, "test", "java.util.List<Integer> _ev1 = new java.util.ArrayList<>();");
    try testGen(alloc, idl, "test", "int[] _ev1 = new int[3];");
    try testGen(alloc, idl, "test", "_out.c.add(io.zidl.cdr.Cdr.knownEnumerator(Color::valueOf, (int) _buf.getInt()));");
    // An array of an array typedef is one multi-dimensional array.
    try testGen(alloc, idl, "test", "new int[2][3]");
}

test "java: @mutable key reads peek the NEXTINT for EMHEADER length codes 5-7" {
    const alloc = testing.allocator;
    const idl =
        \\@bit_bound(8) enum Small { A, B };
        \\@mutable struct K { @key string id; Small e; };
    ;
    // The runtime's nextMember reads EMHEADERs, peeking NEXTINTs for LC 5-7.
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.nextMember(_buf, _listBase, _xcdrVersion, _emEnd)");
    // The 1-byte enum member gets EMHEADER LC 0; the key must be understood.
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, 1, false, 0);");
    try testGen(alloc, idl, "test", "io.zidl.cdr.Cdr.beginMemberWrite(_buf, _cdrBase, _xcdrVersion, 0, true, 4);");
}

test "java: cross-file base parameter widening also accepts the imported file's own subtypes" {
    // zzdds.idl's create_datareader_ex declares a DDS::TopicDescription
    // parameter. A Java caller passes a plain DDS::Topic or
    // ContentFilteredTopic (imported types this file never names); each needs
    // its own `<X>_as_DDS_TopicDescription` conversion, or the native side
    // receives the wrong handle view.
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpecWithImport(
        alloc,
        \\module DDS {
        \\    interface TopicDescription { string get_name(); };
        \\    interface Topic : TopicDescription {};
        \\    interface ContentFilteredTopic : TopicDescription {};
        \\    interface Subscriber { long create_datareader(in TopicDescription a_topic); };
        \\};
    ,
        "DDS",
        "dcps",
        \\import "dcps.idl";
        \\module ext {
        \\    interface Topic : DDS::Topic {};
        \\    interface Subscriber : DDS::Subscriber {
        \\        long create_datareader_ex(in DDS::TopicDescription a_topic);
        \\    };
        \\};
        ,
    );
    defer ir_spec.deinit();
    try testing.expectEqual(@as(usize, 4), ir_spec.imported_interfaces.len);

    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    const opts = interface.Options{
        .input_stem = "ext",
        .java_package = "io.x.ext",
        .java_import_packages = &.{"DDS=io.x.dcps"},
    };
    try generateJniSource(alloc, &ir_spec, opts, &jni_out);
    const jni = jni_out.items;

    const start = std.mem.indexOf(u8, jni, "static void *zidl_java_unbox_as_DDS_TopicDescription(JNIEnv *env, jobject obj) {").?;
    const end = std.mem.indexOfPos(u8, jni, start, "    return raw;\n}").?;
    const dispatcher = jni[start..end];
    // This file's own subtype first (more derived), then the imported ones.
    const local = std.mem.indexOf(u8, dispatcher, "\"io/x/ext/TopicImpl\"").?;
    const imported_topic = std.mem.indexOf(u8, dispatcher, "\"io/x/dcps/TopicImpl\"").?;
    try testing.expect(local < imported_topic);
    try testing.expect(std.mem.indexOf(u8, dispatcher, "\"io/x/dcps/ContentFilteredTopicImpl\"") != null);
    try testing.expect(std.mem.indexOf(u8, dispatcher, "_v0 = (void *)ext_Topic_as_DDS_Topic(_v0);") != null);
    try testing.expect(std.mem.indexOf(u8, dispatcher, "(void *)DDS_ContentFilteredTopic_as_DDS_TopicDescription(") != null);
    // The extension op uses the dispatcher, and every referenced dispatcher
    // is defined.
    try testing.expect(std.mem.indexOf(u8, jni, "void *_n_a_topic = zidl_java_unbox_as_DDS_TopicDescription(env, a_topic);") != null);
    try testing.expect(std.mem.indexOf(u8, jni, "static ZIDL_JAVA_MAYBE_UNUSED void *zidl_java_unbox_as_DDS_TopicDescription(JNIEnv *env, jobject obj);") != null);
}

test "java: retirement query protects boxing and callback exception cleanup" {
    const alloc = testing.allocator;
    var spec = try buildIrSpec(alloc,
        \\module M {
        \\    @shared_c_abi_box interface Entity {};
        \\    @shared_c_abi_box interface Child : Entity {};
        \\    @callback interface Listener { void on_entity(in Entity entity); };
        \\    interface Factory { void set_listener(in Listener listener); Entity get_entity(); };
        \\};
    );
    defer spec.deinit();
    var output = std.ArrayList(u8).empty;
    defer output.deinit(alloc);
    try generateJniSource(alloc, &spec, .{ .input_stem = "widget", .handle_retire_hook = "retire", .handle_retire_query = "is_retired" }, &output);
    const src = output.items;
    try testing.expect(std.mem.indexOf(u8, src, "extern int is_retired(void *handle);") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pthread_mutex_lock(&_zidl_family_M_Entity_mtx);\n    if (ZIDL_JAVA_HANDLE_RETIRED(handle))") != null);
    try testing.expect(std.mem.indexOf(u8, src, "zidl_java_mark_retired(env, obj);\n        (*env)->DeleteLocalRef(env, obj);\n        return NULL;") != null);
    try testing.expect(std.mem.indexOf(u8, src, "if ((*env)->PushLocalFrame(env, 19) < 0) { zidl_java_callback_failed(env, 2); return; }") != null);
    try testing.expect(std.mem.indexOf(u8, src, "if (p0 != NULL && _a0 == NULL) { zidl_java_callback_failed(env, 2); (*env)->PopLocalFrame(env, NULL); return; }") != null);
}

test "java: a failure report replaces printing, and no step runs with an exception pending" {
    const alloc = testing.allocator;
    var spec = try buildIrSpec(alloc,
        \\module M {
        \\    interface Entity {};
        \\    struct Status { long count; };
        \\    @callback interface Listener { void on_entity(in Entity entity, in Status status); };
        \\    interface Factory { void set_listener(in Listener listener); };
        \\};
    );
    defer spec.deinit();
    var output = std.ArrayList(u8).empty;
    defer output.deinit(alloc);
    try generateJniSource(alloc, &spec, .{ .input_stem = "widget", .listener_failure_report = "failed" }, &output);
    const src = output.items;
    try testing.expect(std.mem.indexOf(u8, src, "extern _Bool failed(int reason);") != null);
    try testing.expect(std.mem.indexOf(u8, src, "    (*env)->ExceptionClear(env);\n    (void)failed(reason);") != null);
    try testing.expect(std.mem.indexOf(u8, src, "ExceptionDescribe") == null);
    try testing.expect(std.mem.indexOf(u8, src, "if (env == NULL) { (void)failed(2); return; }") != null);
    try testing.expect(std.mem.indexOf(u8, src, "jmethodID _ctor1 = _c1 != NULL ? (*env)->GetMethodID(env, _c1, \"<init>\", \"()V\") : NULL;") != null);
    // Checked after each argument, before any later JNI call, and after the
    // method lookup.
    try testing.expect(std.mem.indexOf(u8, src, "if (_a1 != NULL) M_Status_fill_java(env, p1, _a1);\n    if ((*env)->ExceptionCheck(env)) { zidl_java_callback_failed(env, 2); (*env)->PopLocalFrame(env, NULL); return; }\n    jclass cls") != null);
    try testing.expect(std.mem.indexOf(u8, src, "jobject _a0 = zidl_java_box_M_Entity(env, p0);\n    if ((*env)->ExceptionCheck(env)) { zidl_java_callback_failed(env, 2); (*env)->PopLocalFrame(env, NULL); return; }") != null);
    try testing.expect(std.mem.indexOf(u8, src, "if (mid == NULL) { zidl_java_callback_failed(env, 2); (*env)->PopLocalFrame(env, NULL); return; }") != null);
    try testing.expect(std.mem.indexOf(u8, src, "_a1);\n    zidl_java_callback_failed(env, 1);\n    (*env)->PopLocalFrame(env, NULL);\n}") != null);
}

const standalone_java_idl =
    \\module M {
    \\    const long OK = 0;
    \\    const long GONE = 9;
    \\    @success_result(OK) @retired_result(GONE) typedef long Code;
    \\    @standalone interface Thing {
    \\        @constructor Thing create();
    \\        @constructor Thing create_with(in long n);
    \\        @destructor Code destroy();
    \\        @finalizer void release();
    \\        long poke();
    \\    };
    \\};
;

test "java: a constructible interface has static factories and is AutoCloseable" {
    const alloc = testing.allocator;
    const opts = interface.Options{ .input_stem = "t", .generate_interfaces = true, .jni_library = "t_jni" };
    try testGenOpts(alloc, standalone_java_idl, "t", opts, "public interface Thing extends AutoCloseable {");
    try testGenOpts(alloc, standalone_java_idl, "t", opts, "static Thing create() { return ThingImpl.create(); }");
    try testGenOpts(alloc, standalone_java_idl, "t", opts, "static Thing create_with(int n) { return ThingImpl.create_with(n); }");
    try testGenOpts(alloc, standalone_java_idl, "t", opts, "@Override void close();");
}

test "java: a constructor's wrapper owns its object, and a release forgets the handle" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc, standalone_java_idl);
    defer ir_spec.deinit();
    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    const stem_class = try stemToClassName(alloc, "t");
    defer alloc.free(stem_class);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "t", .jni_library = "t_jni" };
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], stem_class, opts, &out);
    const s = out.items;
    // Without the retire hook ptr_ is still volatile: a release clears it.
    try testing.expect(std.mem.indexOf(u8, s, "    private volatile long ptr_;\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    private volatile boolean owned_;\n") != null);
    try testing.expect(std.mem.indexOf(u8, s,
        \\    public static ThingImpl create_with(int n) {
        \\        ThingImpl _o = n_create_with(n);
        \\        if (_o != null) _o.owned_ = true;
        \\        return _o;
        \\    }
    ) != null);
    try testing.expect(std.mem.indexOf(u8, s, "        if (owned_ && ptr_ != 0) release();\n") != null);
    try testing.expect(std.mem.indexOf(u8, s,
        \\        if (_p == 0) return (int) 9;
        \\        int _rc = n_destroy(_p);
        \\        if (_rc == 0) ptr_ = 0;
    ) != null);
    try testing.expect(std.mem.indexOf(u8, s, "        n_release(_p);\n        ptr_ = 0;\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    private static native ThingImpl n_create_with(int n);\n") != null);
    // Its other operations stop at the cleared handle, retire hook or not.
    try testing.expect(std.mem.indexOf(u8, s, "        if (ptr_ == 0) return (int) 0;\n        return n_poke(ptr_);\n") != null);
}

test "java: a constructor's JNI bridge is a static native that boxes the new handle" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc, standalone_java_idl);
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "t" }, &out);
    const s = out.items;
    try testing.expect(std.mem.indexOf(u8, s, "JNIEXPORT jobject JNICALL Java_ThingImpl_n_1create_1with(\n    JNIEnv *env, jclass cls, jint n)\n{\n    (void)env; (void)cls;\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    void *_h = (void *)M_Thing_create_with_with_allocator(NULL, (int32_t)n);\n") != null);
    // A released handle leaves the identity cache, so an object later made
    // at its address is not handed the released one's wrapper.
    try testing.expect(std.mem.indexOf(u8, s, "    if (_ret == 0) _zidl_family_M_Thing_evict(env, (void *)(intptr_t)ptr);\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    M_Thing_release((void *)(intptr_t)ptr);\n    _zidl_family_M_Thing_evict(env, (void *)(intptr_t)ptr);\n") != null);
    try testing.expect(std.mem.indexOf(u8, s,
        \\    if (_h == NULL) return NULL;
        \\    jobject _o = zidl_java_box_M_Thing(env, _h);
        \\    if (_o == NULL) (void)M_Thing_release(_h);
        \\    return _o;
    ) != null);
}

test "java: a union no interface uses gets converters, for another file to call" {
    const alloc = testing.allocator;
    const idl = "union U switch (long) { case 1: long a; case 2: string s; }; struct P { long q; }; interface I { void f(in P val); };";
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();
    var jni_buf = std.ArrayList(u8).empty;
    defer jni_buf.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "u", .generate_interfaces = true, .no_typesupport = true }, &jni_buf);
    try testing.expect(std.mem.indexOf(u8, jni_buf.items, "void U_from_java(JNIEnv *env, jobject obj, U *out) {") != null);
    try testing.expect(std.mem.indexOf(u8, jni_buf.items, "void U_fill_java(JNIEnv *env, const U *in, jobject obj) {") != null);
}

test "java: bitmask parameters and results are their int or long storage; a listener gets enums and bitmasks" {
    const alloc = testing.allocator;
    const idl =
        \\enum E { EA, EB };
        \\bitmask B { BA, BB };
        \\@bit_bound(40) bitmask WM { WA, WB };
        \\@callback interface L { void on(in E e1, in B b1, in WM w1); };
        \\interface I { void set_l(in L cb); B k(in B b2); WM w(in WM w2); };
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();
    const opts: interface.Options = .{ .input_stem = "bm", .generate_interfaces = true, .no_typesupport = true };

    var jni_buf = std.ArrayList(u8).empty;
    defer jni_buf.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, opts, &jni_buf);
    const jni = jni_buf.items;
    try testing.expect(std.mem.indexOf(u8, jni, "JNICALL Java_IImpl_n_1k(\n    JNIEnv *env, jobject self, jlong ptr, jint b2)") != null);
    try testing.expect(std.mem.indexOf(u8, jni, "JNICALL Java_IImpl_n_1w(\n    JNIEnv *env, jobject self, jlong ptr, jlong w2)") != null);
    try testing.expect(std.mem.indexOf(u8, jni, "\"getValue\"") == null);
    // The listener's enum is made by valueOf; its bitmasks pass as I and J.
    try testing.expect(std.mem.indexOf(u8, jni, "\"valueOf\", \"(I)LBm$E;\")") != null);
    try testing.expect(std.mem.indexOf(u8, jni, "jint _a1 = (jint)p1;") != null);
    try testing.expect(std.mem.indexOf(u8, jni, "jlong _a2 = (jlong)p2;") != null);
    try testing.expect(std.mem.indexOf(u8, jni, "\"on\", \"(LBm$E;IJ)V\"") != null);
    // Its local references are freed each call, retirement query or not.
    try testing.expect(std.mem.indexOf(u8, jni, "PushLocalFrame") != null);

    // The impl class declares the same storage types.
    const iface = for (ir_spec.items) |item| {
        if (item == .type_decl and item.type_decl == .interface and std.mem.eql(u8, item.type_decl.interface.name, "I")) break item.type_decl.interface;
    } else return error.TestUnexpectedResult;
    var impl_buf = std.ArrayList(u8).empty;
    defer impl_buf.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, iface, "Bm", opts, &impl_buf);
    try testing.expect(std.mem.indexOf(u8, impl_buf.items, "public int k(int b2)") != null);
    try testing.expect(std.mem.indexOf(u8, impl_buf.items, "public long w(long w2)") != null);
}

test "java: --java-jni-onload-hook is called from JNI_OnLoad, failing the load when it fails" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc, "interface Widget { long poke(); };");
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "w", .java_jni_onload_hook = "app_on_load" }, &out);
    const s = out.items;
    try testing.expect(std.mem.indexOf(u8, s, "jint app_on_load(JavaVM *vm, JNIEnv *env);\n") != null);
    try testing.expect(std.mem.indexOf(u8, s,
        \\    zidl_java_vm = vm;
        \\    JNIEnv *env = NULL;
        \\    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
        \\    if (app_on_load(vm, env) != 0) return JNI_ERR;
        \\    return JNI_VERSION_1_6;
    ) != null);

    var plain = std.ArrayList(u8).empty;
    defer plain.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "w" }, &plain);
    try testing.expect(std.mem.indexOf(u8, plain.items, "    zidl_java_vm = vm;\n    return JNI_VERSION_1_6;\n}\n") != null);
}

const static_java_idl =
    \\module M {
    \\    struct Cfg { long n; };
    \\    interface Thing {
    \\        @static Thing get_instance();
    \\        @static long count_with(in Thing t, in Cfg c, in long n);
    \\        @static void reset();
    \\        long poke();
    \\    };
    \\};
;

test "java: @static operations are static interface methods, and confer no ownership" {
    const alloc = testing.allocator;
    const opts = interface.Options{ .input_stem = "t", .generate_interfaces = true, .jni_library = "t_jni" };
    try testGenOpts(alloc, static_java_idl, "t", opts, "static M.Thing get_instance() { return ThingImpl.get_instance(); }");
    try testGenOpts(alloc, static_java_idl, "t", opts, "static int count_with(M.Thing t, M.Cfg c, int n) { return ThingImpl.count_with(t, c, n); }");
    try testGenOpts(alloc, static_java_idl, "t", opts, "static void reset() { ThingImpl.reset(); }");
    try testGenOpts(alloc, static_java_idl, "t", opts, "public interface Thing {");
}

test "java: a @static's Impl method calls a static native" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc, static_java_idl);
    defer ir_spec.deinit();
    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    const stem_class = try stemToClassName(alloc, "t");
    defer alloc.free(stem_class);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], stem_class, .{ .input_stem = "t", .jni_library = "t_jni" }, &out);
    const s = out.items;
    try testing.expect(std.mem.indexOf(u8, s, "    public static T.M.Thing get_instance() {\n        return n_get_instance();\n    }\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    public static void reset() {\n        n_reset();\n    }\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    private static native T.M.Thing n_get_instance();\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "owned_") == null);
}

test "java: a @static's JNI bridge has no receiver and boxes a borrowed result" {
    const alloc = testing.allocator;
    var ir_spec = try buildIrSpec(alloc, static_java_idl);
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "t" }, &out);
    const s = out.items;
    try testing.expect(std.mem.indexOf(u8, s,
        \\JNIEXPORT jobject JNICALL Java_ThingImpl_n_1get_1instance(
        \\    JNIEnv *env, jclass cls)
        \\{
        \\    (void)env; (void)cls;
        \\    void *_h = (void *)M_Thing_get_instance();
        \\    return zidl_java_box_M_Thing(env, _h);
    ) != null);
    try testing.expect(std.mem.indexOf(u8, s, "    jint _ret = (jint)M_Thing_count_with(_n_t, _p_c, (int32_t)n);\n") != null);
    try testing.expect(std.mem.indexOf(u8, s, "    M_Thing_reset();\n") != null);
}

/// An integer default for a field of IDL type `tr`. Java's integer types are
/// signed, so an unsigned value beyond the signed range (an `unsigned long`
/// 0xFFFFFFFF, say) is written as its bit pattern in hex, as constants are,
/// and cast for a `short` or `byte` field. Caller owns the result.
fn javaIntegerDefault(alloc: std.mem.Allocator, v: i128, tr: ir.TypeRef) ![]u8 {
    const b = switch (tr) {
        .base => |b| b,
        .named => |td| switch (td) {
            .typedef => |t| if (t.dimensions.len == 0) return javaIntegerDefault(alloc, v, t.type_ref) else return std.fmt.allocPrint(alloc, "{d}", .{v}),
            else => return std.fmt.allocPrint(alloc, "{d}", .{v}),
        },
        else => return std.fmt.allocPrint(alloc, "{d}", .{v}),
    };
    const bits: u64 = @truncate(@as(u128, @bitCast(v)));
    return switch (b) {
        .long_long, .int64, .unsigned_long_long, .uint64 => if (v > std.math.maxInt(i64))
            std.fmt.allocPrint(alloc, "0x{X}L", .{bits})
        else
            std.fmt.allocPrint(alloc, "{d}L", .{v}),
        .long, .int32, .unsigned_long, .uint32 => if (std.math.cast(i32, v) != null)
            std.fmt.allocPrint(alloc, "{d}", .{v})
        else
            std.fmt.allocPrint(alloc, "0x{X}", .{@as(u32, @truncate(bits))}),
        .short, .int16, .unsigned_short, .uint16 => if (std.math.cast(i16, v) != null)
            std.fmt.allocPrint(alloc, "{d}", .{v})
        else
            std.fmt.allocPrint(alloc, "(short)0x{X}", .{@as(u16, @truncate(bits))}),
        .octet, .int8, .uint8 => if (std.math.cast(i8, v) != null)
            std.fmt.allocPrint(alloc, "{d}", .{v})
        else
            std.fmt.allocPrint(alloc, "(byte)0x{X}", .{@as(u8, @truncate(bits))}),
        else => std.fmt.allocPrint(alloc, "{d}", .{v}),
    };
}

/// A Java string literal of a wide string's code points: a String is UTF-16,
/// so one outside the BMP is a surrogate pair. Quotes, backslashes and line
/// breaks take ordinary escapes, as Java reads `\u` escapes before it reads
/// string literals; other control and non-ASCII characters take `\u` ones.
/// Caller owns the result.
fn javaWideLiteral(alloc: std.mem.Allocator, cps: []const u32) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '"');
    for (cps) |cp| switch (cp) {
        '"' => try out.appendSlice(alloc, "\\\""),
        '\\' => try out.appendSlice(alloc, "\\\\"),
        '\n' => try out.appendSlice(alloc, "\\n"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        0x20...'!', '#'...'[', ']'...0x7E => try out.append(alloc, @intCast(cp)),
        0x10000...0x10FFFF => {
            const v = cp - 0x10000;
            try out.print(alloc, "\\u{X:0>4}\\u{X:0>4}", .{ 0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF) });
        },
        else => try out.print(alloc, "\\u{X:0>4}", .{cp}),
    };
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}

test "java: wide string constants and defaults are their UTF-16 text" {
    const idl = "module M { const wstring W = L\"h\\\"\u{1F600}\"; struct T { @default(W) wstring named; @default(L\"a\u{E9}\") wstring lit; }; };";
    // The constant's holder, and both defaults.
    try testGen(testing.allocator, idl, "constants", "public static final java.lang.String value = \"h\\\"\\uD83D\\uDE00\";");
    try testGen(testing.allocator, idl, "constants", "this.named = \"h\\\"\\uD83D\\uDE00\";");
    try testGen(testing.allocator, idl, "constants", "this.lit = \"a\\u00E9\";");
}

test "java: a default naming a constant is its value, not the constant's holder class" {
    const idl =
        \\const long TOP = 7;
        \\module M { const long long BIG = 5; const string NAME = "nm"; const wchar W = L'w';
        \\  struct Cfg { @default(BIG) long long n; @default(NAME) string s; @default(TOP) long top; @default(W) wchar w; }; };
    ;
    try testGen(testing.allocator, idl, "constants", "this.n = 5L;");
    try testGen(testing.allocator, idl, "constants", "this.s = \"nm\";");
    try testGen(testing.allocator, idl, "constants", "this.top = 7;");
    try testGen(testing.allocator, idl, "constants", "this.w = (char)0x0077;");
}

test "java: an unsigned default beyond the signed range keeps its bits" {
    const idl =
        \\const unsigned long BIG = 0xFFFFFFFF;
        \\struct Cfg { @default(BIG) unsigned long named; @default(4294967295) unsigned long lit;
        \\  @default(65535) unsigned short half; @default(255) octet small; @default(7) unsigned long plain; };
    ;
    try testGen(testing.allocator, idl, "config", "this.named = 0xFFFFFFFF;");
    try testGen(testing.allocator, idl, "config", "this.lit = 0xFFFFFFFF;");
    try testGen(testing.allocator, idl, "config", "this.half = (short)0xFFFF;");
    try testGen(testing.allocator, idl, "config", "this.small = (byte)0xFF;");
    try testGen(testing.allocator, idl, "config", "this.plain = 7;");
    // Through a typedef too.
    try testGen(testing.allocator,
        \\typedef unsigned long Mask; struct Cfg { @default(4294967295) Mask m; };
    , "config", "this.m = 0xFFFFFFFF;");
}

test "java: integer defaults that fit, or are not for an integer field, are written as they are" {
    const cases = [_]struct { tr: ir.TypeRef, v: i64, want: []const u8 }{
        .{ .tr = .{ .base = .short }, .v = -5, .want = "-5" },
        .{ .tr = .{ .base = .octet }, .v = 100, .want = "100" },
        .{ .tr = .{ .base = .double }, .v = 2, .want = "2" },
        .{ .tr = .{ .string = null }, .v = 3, .want = "3" },
    };
    for (cases) |c| {
        const got = try javaIntegerDefault(testing.allocator, c.v, c.tr);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
    // A named type other than a typedef (a bitmask's storage, say).
    try testGen(testing.allocator,
        \\bitmask Flags { A, B }; struct Cfg { @default(3) Flags f; };
    , "config", "this.f = 3;");
}

test "java: a wide literal escapes what Java reads before string literals" {
    const lit = try javaWideLiteral(testing.allocator, &.{ 'a', '\n', '\r', 0x0007, '\\' });
    defer testing.allocator.free(lit);
    try testing.expectEqualStrings("\"a\\n\\r\\u0007\\\\\"", lit);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            alloc.free(try javaWideLiteral(alloc, &.{ 'a', 0x1F600, 'b', 'c', 'd', 'e', 'f', 'g' }));
        }
    }.run, .{});
}

test "java: generate_interfaces rejects long double even with no_typesupport" {
    const alloc = testing.allocator;
    // On its own: inside a struct, union or sequence it crosses as a
    // ZidlFloat128 (see the next test).
    const sources = [_][]const u8{
        "interface Calc { long double echo(in long double x); };",
        "interface Calc { attribute long double factor; };",
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var parser = @import("../parser.zig").Parser.init(source, arena.allocator());
        const ast_spec = try parser.parseSpecification();
        var analyzer = try @import("../semantic/root.zig").Analyzer.init(alloc);
        defer analyzer.deinit();
        try analyzer.analyze(&ast_spec);
        var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
        defer ir_spec.deinit();

        for ([_]bool{ false, true }) |no_typesupport| {
            var out = std.ArrayList(u8).empty;
            defer out.deinit(alloc);
            try testing.expectError(
                error.UnsupportedLongDoubleCdrValue,
                generateFile(alloc, &ir_spec, .{
                    .input_stem = "wide",
                    .generate_interfaces = true,
                    .no_typesupport = no_typesupport,
                }, &out),
            );
        }

        var jni_out = std.ArrayList(u8).empty;
        defer jni_out.deinit(alloc);
        try testing.expectError(
            error.UnsupportedLongDoubleCdrValue,
            generateJniSource(alloc, &ir_spec, .{
                .input_stem = "wide",
                .generate_interfaces = true,
            }, &jni_out),
        );
    }

    // Declarations that the JNI bridge does not marshal must still generate.
    const allowed =
        \\union WideUnion switch (long) { case 1: long double v; default: long n; };
        \\exception WideErr { long double detail; };
        \\interface Calc {
        \\    typedef long double LocalWide;
        \\    struct NestedUnused { long double x; };
        \\    long add(in long a, in long b);
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = @import("../parser.zig").Parser.init(allowed, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try @import("../semantic/root.zig").Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    var java_out = std.ArrayList(u8).empty;
    defer java_out.deinit(alloc);
    try generateFile(alloc, &ir_spec, .{ .input_stem = "allowed", .generate_interfaces = true }, &java_out);
    var jni_out = std.ArrayList(u8).empty;
    defer jni_out.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, .{ .input_stem = "allowed", .generate_interfaces = true }, &jni_out);
}

test "java: emits bulk Float128 array, list, and skip codecs" {
    const alloc = testing.allocator;
    const idl =
        \\module Bulk {
        \\    typedef long double Real;
        \\    typedef long double Row[3];
        \\    @appendable
        \\    struct Packet {
        \\        @key long double id;
        \\        long double vec[4];
        \\        Real alias_vec[2];
        \\        Row grid[2];
        \\        sequence<long double, 8> series;
        \\        sequence<Real> unbounded;
        \\    };
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try generateFile(alloc, &ir_spec, .{ .input_stem = "bulk_data" }, &buf);
    const out = buf.items;
    try testing.expect(std.mem.indexOf(u8, out, "io.zidl.cdr.Cdr.writeF128Array(_buf, this.vec, 4);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_out.vec = io.zidl.cdr.Cdr.readF128Array(_buf, 4);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "io.zidl.cdr.Cdr.skipF128Array(_buf, 4);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "io.zidl.cdr.Cdr.writeF128Array(_buf, this.alias_vec, 2);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "io.zidl.cdr.Cdr.writeF128Array(_buf, this.grid[_d0], 3);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_out.grid[_d0] = io.zidl.cdr.Cdr.readF128Array(_buf, 3);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "io.zidl.cdr.Cdr.writeF128List(_buf, this.series);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "io.zidl.cdr.Cdr.readF128List(_buf, _n__out_series);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "io.zidl.cdr.Cdr.skipF128Array(_buf, _n);") != null);
}

test "java: allocates arrays during deserialization for optional members and map values" {
    const alloc = testing.allocator;
    const idl =
        \\module ArrDeser {
        \\    typedef long IntTriple[3];
        \\    typedef string StrPair[2];
        \\    typedef sequence<long> IntSeq;
        \\    typedef IntSeq SeqPair[2];
        \\    struct Holder {
        \\        @optional long opt_arr[3];
        \\        @optional SeqPair opt_seq_arr;
        \\        map<string, IntTriple> int_map;
        \\        map<long, StrPair> str_map;
        \\    };
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try generateFile(alloc, &ir_spec, .{ .input_stem = "arr_deser" }, &buf);
    const out = buf.items;
    try testing.expect(std.mem.indexOf(u8, out, "if (_out.opt_arr == null) _out.opt_arr = new int[3];") != null);
    try testing.expect(std.mem.indexOf(u8, out, "if (_out.opt_seq_arr == null) { @SuppressWarnings(\"unchecked\") java.util.List<Integer>[] _arr = new java.util.List[2]; _out.opt_seq_arr = _arr; }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_mv__out_int_map = new int[3];") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_mv__out_str_map = new java.lang.String[2];") != null);
}

test "java: union char, wchar, and bit-bound enum discriminators use exact wire widths" {
    const alloc = testing.allocator;
    const idl =
        \\module DiscWidth {
        \\    @bit_bound(8) enum E8 { A8, B8 };
        \\    @bit_bound(16) enum E16 { A16, B16 };
        \\    @final union CharU switch (char) { case 'a': octet v; };
        \\    @appendable union WcharU switch (wchar) { case L'a': octet v; };
        \\    @final union E8U switch (E8) { case A8: octet v; };
        \\    @appendable union E16U switch (E16) { case A16: octet v; };
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try generateFile(alloc, &ir_spec, .{ .input_stem = "disc_width" }, &buf);
    const out = buf.items;
    try testing.expect(std.mem.indexOf(u8, out, "_buf.put((byte)(char)this._discriminator);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_cdrAlign(_buf, _cdrBase, 2); _buf.putShort((short)(char)this._discriminator);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_buf.put((byte)(int)(this._discriminator.getValue()));") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_out._discriminator = io.zidl.cdr.Cdr.knownEnumerator(DiscWidth.E8::valueOf, (int) (_buf.get() & 0xFF));") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_cdrAlign(_buf, _cdrBase, 2); _buf.putShort((short)(int)(this._discriminator.getValue()));") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_cdrAlign(_buf, _cdrBase, 2); _out._discriminator = io.zidl.cdr.Cdr.knownEnumerator(DiscWidth.E16::valueOf, (int) (_buf.getShort() & 0xFFFF));") != null);
}

test "java: boxed char and wchar unbox before narrowing casts in serialization" {
    const alloc = testing.allocator;
    const idl =
        \\module OptBoxed {
        \\    struct Sample {
        \\        @key long id;
        \\        @optional char opt_ch;
        \\        @optional wchar opt_wch;
        \\        sequence<char> chars;
        \\        sequence<wchar> wchars;
        \\    };
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try generateFile(alloc, &ir_spec, .{ .input_stem = "opt_boxed" }, &buf);
    const out = buf.items;
    try testing.expect(std.mem.indexOf(u8, out, "_buf.put((byte)(char)this.opt_ch);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_buf.putShort((short)(char)this.opt_wch);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_buf.put((byte)(char)_e);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_buf.putShort((short)(char)_e);") != null);
}

test "java: keyed mutable and nested structs omit selection helpers and project via deserializeFrom" {
    const alloc = testing.allocator;
    const idl =
        \\@mutable struct MutKeyed { @key long id; string name; };
        \\@nested struct NestedKeyed { @key long id; long val; };
        \\@appendable struct TopicKeyed { @key long id; long val; };
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try generateFile(alloc, &ir_spec, .{ .input_stem = "mut_sel" }, &buf);
    const out = buf.items;

    const mut_start = std.mem.indexOf(u8, out, "public static class MutKeyed ") orelse return error.TestUnexpectedResult;
    const nest_start = std.mem.indexOf(u8, out, "public static class NestedKeyed ") orelse return error.TestUnexpectedResult;
    const topic_start = std.mem.indexOf(u8, out, "public static class TopicKeyed ") orelse return error.TestUnexpectedResult;

    const mut_slice = out[mut_start..nest_start];
    try testing.expect(std.mem.indexOf(u8, mut_slice, "deserializeSelected") == null);
    try testing.expect(std.mem.indexOf(u8, mut_slice, "KEY_FIELD_MASK") == null);
    try testing.expect(std.mem.indexOf(u8, mut_slice, "MutKeyed _key = deserializeFrom(_in, 4, _xcdrVersion);") != null);

    const nest_slice = out[nest_start..topic_start];
    try testing.expect(std.mem.indexOf(u8, nest_slice, "deserializeSelected") == null);
    try testing.expect(std.mem.indexOf(u8, nest_slice, "NestedKeyed _key = deserializeFrom(_in, 4, _xcdrVersion);") != null);

    const topic_slice = out[topic_start..];
    try testing.expect(std.mem.indexOf(u8, topic_slice, "TopicKeyed _key = deserializeSelected(_in, 4, _xcdrVersion, KEY_FIELD_MASK);") != null);
    try testing.expect(std.mem.indexOf(u8, topic_slice, "public static int fieldIndex(") != null);
}

test "java: --generate-interfaces marshals long double, unions, bases and arrays held by value" {
    const alloc = testing.allocator;
    const sources = [_]struct { idl: []const u8, expect: []const []const u8 }{
        .{ .idl = "struct Payload { long double value; }; interface Calc { void submit(in Payload p); };", .expect = &.{"zidl_java_f128_to_c(env, _v"} },
        .{ .idl = "typedef long double Wide; struct Base { Wide v; }; struct Child : Base { long n; };", .expect = &.{ "Base_from_java(env, obj, &out->_base);", "Base_fill_java(env, &in->_base, obj);" } },
        .{ .idl = "union WideUnion switch (long) { case 1: long double v; default: long n; }; interface Calc { WideUnion use_u(in WideUnion u); };", .expect = &.{ "if ((out->_d) == 1) {", "else if ((out->_d) != 1) {", "\"_discriminator\", \"I\"", "jobject _ret = (*env)->ExceptionCheck(env) ? NULL : WideUnion_new_java(env, &_rv);" } },
        .{ .idl = "union U switch (long) { case 1: long a; }; struct HasUnion { U u; string a[2]; long m[2][2]; };", .expect = &.{ "U_from_java(env, _v", "jobject _e", "GetIntArrayRegion" } },
        .{ .idl = "typedef long Pair[2]; struct HasPair { Pair p; @optional sequence<Pair> ps; };", .expect = &.{ "out->_present |= (1ULL << 0u);", "GetIntArrayRegion" } },
        // A bitmask is a Java int; a typedef names its struct's converters.
        .{ .idl = "bitmask Bits { b0, b1 }; struct S { Bits m; }; typedef S Alias; interface I { void f(in Alias a); };", .expect = &.{ "\"get_m\", \"()I\"", "out->m = (*env)->CallIntMethod(env, obj, _m", "Alias _c_a;", "S_from_java(env, a, &_c_a);" } },
        // C holds a wide string as UTF-16, a bounded string inline.
        .{ .idl = "struct Texts { wstring w; string<4> b; wstring<3> bw; @optional wstring ow; }; interface I { Texts f(in Texts v); };", .expect = &.{ "out->w = zidl_java_to_utf16(env, (jstring)_v", "zidl_java_to_utf8_into(env, (jstring)_v", ", out->b, 5);", ", out->bw, 4);", "= zidl_java_from_utf16(env, in->ow);" } },
        // C holds an @external value by pointer; NULL is an absent optional one.
        .{ .idl = "struct Item { long n; }; struct Ext { @external Item it; @optional @external Item oit; @external long x; }; union U switch (short) { case 1: @external Item et; case 2: long a; }; interface I { void f(in Ext e, out U un); };", .expect = &.{ "out->it = zidl_java_alloc(sizeof(*out->it));", "Item_from_java(env, _v", "&((*out->it)));", "if (in->oit != NULL) {", "*out->x = (*env)->CallIntMethod(env, obj, _m", "out->_u.et = zidl_java_alloc(sizeof(*out->_u.et));" } },
    };
    for (sources) |case| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var parser = parser_mod.Parser.init(case.idl, arena.allocator());
        const ast_spec = try parser.parseSpecification();
        var analyzer = try semantic_mod.Analyzer.init(alloc);
        defer analyzer.deinit();
        try analyzer.analyze(&ast_spec);
        var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
        defer ir_spec.deinit();
        const opts = interface.Options{ .input_stem = "held", .generate_interfaces = true };
        try validateJavaMapping(alloc, &ir_spec, opts);
        var jni_buf = std.ArrayList(u8).empty;
        defer jni_buf.deinit(alloc);
        try generateJniSource(alloc, &ir_spec, opts, &jni_buf);
        for (case.expect) |want| testing.expect(std.mem.indexOf(u8, jni_buf.items, want) != null) catch |err| {
            std.debug.print("missing {s} in:\n{s}\n", .{ want, jni_buf.items });
            return err;
        };
    }
}

test "java: --generate-interfaces passes entities inside values as their handles" {
    const alloc = testing.allocator;
    const idl =
        \\module M {
        \\    interface J { long id(); };
        \\    interface K : J { long k(); };
        \\    struct S { J one; sequence<J> many; map<string, J> named; };
        \\    interface I { S f(in S s); };
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    const opts = interface.Options{ .input_stem = "ents", .generate_interfaces = true };
    try validateJavaMapping(alloc, &ir_spec, opts);
    var jni_buf = std.ArrayList(u8).empty;
    defer jni_buf.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, opts, &jni_buf);
    const c = jni_buf.items;
    try testing.expect(std.mem.indexOf(u8, c, "\"get_one\", \"()LEnts$M$J;\"") != null);
    // J has a derived K: a K object unboxes, and a handle boxes, as its most
    // derived type, as a bare J parameter or result does.
    try testing.expect(std.mem.indexOf(u8, c, "out->one = zidl_java_unbox_as_M_J(env, _v") != null);
    try testing.expect(std.mem.indexOf(u8, c, " = M_J_box_as_most_derived(env, (void *)(in->one));") != null);
    // null is a NULL handle, not a NullPointerException.
    try testing.expect(std.mem.indexOf(u8, c, "M.one is null") == null);
    try testing.expect(std.mem.indexOf(u8, c, "sequence element is null") == null);
    try testing.expect(std.mem.indexOf(u8, c, "\"map key is null\"") != null);
    // putIfAbsent would replace a null value: the first key wins by
    // containsKey.
    try testing.expect(std.mem.indexOf(u8, c, "\"containsKey\"") != null);
    try testing.expect(std.mem.indexOf(u8, c, "\"putIfAbsent\"") == null);
}

test "java: --generate-interfaces passes maps as members, cases and typedef parameters" {
    const alloc = testing.allocator;
    const idl =
        \\module M {
        \\    typedef map<string, long> Scores;
        \\    struct P { string name; };
        \\    struct Holder { map<long, P> people; sequence<map<short, string>> many; };
        \\    union U switch (long) { case 1: Scores s; default: long n; };
        \\    interface I { Scores f(in Scores a, inout Scores b, out Scores c, in Holder h, in U u); };
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    const opts = interface.Options{ .input_stem = "maps", .generate_interfaces = true };
    try validateJavaMapping(alloc, &ir_spec, opts);
    var jni_buf = std.ArrayList(u8).empty;
    defer jni_buf.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, opts, &jni_buf);
    const c = jni_buf.items;
    // A member's accessors take a java.util.Map; its entries become pairs.
    try testing.expect(std.mem.indexOf(u8, c, "\"get_people\", \"()Ljava/util/Map;\"") != null);
    try testing.expect(std.mem.indexOf(u8, c, "\"entrySet\", \"()Ljava/util/Set;\"") != null);
    try testing.expect(std.mem.indexOf(u8, c, "out->people._buffer[_i") != null);
    // The first of two equal C keys wins.
    try testing.expect(std.mem.indexOf(u8, c, "\"putIfAbsent\"") != null);
    // A map typedef passed bare has converters of its own, which replace
    // an out or inout map's entries.
    for ([_][]const u8{
        "static void M_Scores_from_java(JNIEnv *env, jobject obj, M_Scores *out) {",
        "static void M_Scores_fill_java(JNIEnv *env, const M_Scores *in, jobject obj) {",
        "static jobject M_Scores_new_java(JNIEnv *env, const M_Scores *in) {",
        "(*env)->CallVoidMethod(env, obj, _clear);",
        "M_Scores_fill_java(env, &_c_b, b); M_Scores_free(&_c_b);",
        "M_Scores_new_java(env, &_rv);",
    }) |want| {
        if (std.mem.indexOf(u8, c, want) == null) {
            std.debug.print("missing: {s}\n", .{want});
            return error.TestExpectedMatch;
        }
    }

    // The impl's methods spell the map's types, as the interface does.
    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    const stem_class = try stemToClassName(alloc, "maps");
    defer alloc.free(stem_class);
    var impl_buf = std.ArrayList(u8).empty;
    defer impl_buf.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], stem_class, opts, &impl_buf);
    try testing.expect(std.mem.indexOf(u8, impl_buf.items, "public java.util.Map<java.lang.String,Integer> f(java.util.Map<java.lang.String,Integer> a") != null);
}

test "java: --generate-interfaces marshals fixed_pt and rejects unsupported struct member shapes" {
    const alloc = testing.allocator;

    // fixed<D,S> marshals as double in JNI without panicking (#172).
    {
        const idl =
            \\struct Fix {
            \\    fixed<5,2> f;
            \\    fixed<5,2> arr[2];
            \\    sequence<fixed<5,2>> seq;
            \\};
        ;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var parser = parser_mod.Parser.init(idl, arena.allocator());
        const ast_spec = try parser.parseSpecification();
        var analyzer = try semantic_mod.Analyzer.init(alloc);
        defer analyzer.deinit();
        try analyzer.analyze(&ast_spec);
        var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
        defer ir_spec.deinit();

        var jni_buf = std.ArrayList(u8).empty;
        defer jni_buf.deinit(alloc);
        const opts = interface.Options{ .input_stem = "fix", .generate_interfaces = true };
        try validateJavaMapping(alloc, &ir_spec, opts);
        try generateJniSource(alloc, &ir_spec, opts, &jni_buf);
        try testing.expect(std.mem.indexOf(u8, jni_buf.items, "CallDoubleMethod") != null);
        try testing.expect(std.mem.indexOf(u8, jni_buf.items, "GetDoubleArrayRegion") != null);
    }

    // Unsupported struct member shapes fail cleanly instead of panicking.
    const bad_cases = [_]struct { idl: []const u8, message: []const u8 }{
        .{ .idl = "struct BadMap { map<string, any> m; };", .message = "Java: BadMap.m: the C ABI does not pass an any yet." },
        .{ .idl = "struct BadAny { any a; };", .message = "Java: BadAny.a: the C ABI does not pass an any yet." },
        .{ .idl = "@callback interface L { void on(); }; struct BadL { L l; }; interface I { void f(in BadL b); };", .message = "Java: BadL.l: the C ABI does not pass a listener yet." },
        .{ .idl = "typedef long Pair[2]; struct BadArrTd { Pair p[3]; };", .message = "Java: BadArrTd.p: the C ABI does not pass an array of an array typedef yet." },
        .{ .idl = "struct BadSeqMap { sequence<map<any, long>> s; };", .message = "Java: BadSeqMap.s: the C ABI does not pass an any yet." },
        .{ .idl = "interface I { void f(in map<long, long> m); };", .message = "Java: I::f.m: the JNI bridge does not marshal this type here yet." },
        .{ .idl = "typedef map<long, long> Counts; @callback interface L { void on(in Counts c); }; interface I { void set_l(in L cb); };", .message = "Java: L::on.c: the JNI bridge does not pass a map to a listener yet." },
        .{ .idl = "interface I { void f(in wstring w); };", .message = "Java: I::f.w: the C ABI does not pass a wide string on its own yet; put it in a struct." },
        .{ .idl = "interface I { void f(in long a, in sequence<long> s); };", .message = "Java: I::f.s: the JNI bridge does not marshal this type here yet." },
        .{ .idl = "struct S { long a; }; interface I { attribute S s; };", .message = "Java: I.s: the JNI bridge does not marshal this attribute's type yet." },
        .{ .idl = "typedef sequence<long> Longs; interface I { Longs f(); };", .message = "Java: I::f.result: the JNI bridge does not marshal this type here yet." },
        .{ .idl = "interface I { void f(in any val); };", .message = "Java: I::f.val: the C ABI does not pass any, Object or ValueBase yet." },
        .{ .idl = "interface I { Object f(); };", .message = "Java: I::f.result: the C ABI does not pass any, Object or ValueBase yet." },
        .{ .idl = "interface I { void m(out long x); };", .message = "Java: I::m.x: the JNI bridge does not return a value through an out or inout parameter of this type yet." },
        .{ .idl = "enum E { EA, EB }; interface I { void m(inout E e1); };", .message = "Java: I::m.e1: the JNI bridge does not return a value through an out or inout parameter of this type yet." },
        .{ .idl = "@callback interface L { long on(); }; interface I { void set_l(in L cb); };", .message = "Java: L::on.result: the JNI bridge does not return a value from a listener yet." },
        .{ .idl = "@callback interface L { void on(out long x); }; interface I { void set_l(in L cb); };", .message = "Java: L::on.x: the JNI bridge passes a listener only in parameters yet." },
        .{ .idl = "@callback interface L { void on(in sequence<long double> xs); }; interface I { void set_l(in L cb); };", .message = "Java: L::on.xs: the JNI bridge does not pass a sequence to a listener yet." },
        .{ .idl = "@callback interface L { void on(in ValueBase v); }; interface I { void set_l(in L cb); };", .message = "Java: L::on.v: the C ABI does not pass any, Object or ValueBase yet." },
        .{ .idl = "@callback interface L { void on(in fixed<5,2> f1); }; interface I { void set_l(in L cb); };", .message = "Java: L::on.f1: the JNI bridge does not pass a fixed to a listener yet." },
        .{ .idl = "typedef long Pair[2]; @callback interface L { void on(in Pair pr); }; interface I { void set_l(in L cb); };", .message = "Java: L::on.pr: the JNI bridge does not pass an array to a listener yet." },
        .{ .idl = "@callback interface Lb { void on2(); }; @callback interface L { void on(in Lb inner); }; interface I { void set_l(in L cb); };", .message = "Java: L::on.inner: the JNI bridge does not pass a listener to a listener yet." },
        .{ .idl = "interface I { @static long f(in sequence<long> xs); };", .message = "Java: I::f.xs: the JNI bridge does not marshal this type here yet." },
    };
    for (bad_cases) |case| {
        const idl = case.idl;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var parser = parser_mod.Parser.init(idl, arena.allocator());
        const ast_spec = try parser.parseSpecification();
        var analyzer = try semantic_mod.Analyzer.init(alloc);
        defer analyzer.deinit();
        try analyzer.analyze(&ast_spec);
        var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
        defer ir_spec.deinit();

        var diag: std.Io.Writer.Allocating = .init(alloc);
        defer diag.deinit();
        try testing.expectError(
            error.UnsupportedJavaInterfaceType,
            validateJavaMapping(alloc, &ir_spec, .{ .input_stem = "bad", .generate_interfaces = true, .diagnostic = &diag.writer }),
        );
        try testing.expectEqualStrings(case.message, diag.written());
    }
}

test "java: split-files --generate-interfaces references top-level prefixed types" {
    const alloc = testing.allocator;
    const idl =
        \\module demo {
        \\    struct Point { long x; };
        \\    struct Box { Point p; };
        \\    interface Service {
        \\        long send(in Box b);
        \\    };
        \\};
    ;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = parser_mod.Parser.init(idl, arena.allocator());
    const ast_spec = try parser.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(alloc);
    defer analyzer.deinit();
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    var ifaces = std.ArrayListUnmanaged(*const ir.Interface).empty;
    defer ifaces.deinit(alloc);
    try collectInterfaces(alloc, ir_spec.items, &ifaces);
    try testing.expectEqual(@as(usize, 1), ifaces.items.len);

    const opts = interface.Options{
        .input_stem = "split_demo",
        .split_files = true,
        .generate_interfaces = true,
        .type_prefix = "Pfx",
        .java_package = "com.example",
    };
    var impl_buf = std.ArrayList(u8).empty;
    defer impl_buf.deinit(alloc);
    try generateImplFile(alloc, &ir_spec, ifaces.items[0], "SplitDemo", opts, &impl_buf);
    try testing.expect(std.mem.indexOf(u8, impl_buf.items, "public class PfxServiceImpl implements PfxService {") != null);
    try testing.expect(std.mem.indexOf(u8, impl_buf.items, "public int send(PfxBox b)") != null);

    var jni_buf = std.ArrayList(u8).empty;
    defer jni_buf.deinit(alloc);
    try generateJniSource(alloc, &ir_spec, opts, &jni_buf);
    try testing.expect(std.mem.indexOf(u8, jni_buf.items, "\"com/example/PfxPoint\"") != null);
    try testing.expect(std.mem.indexOf(u8, jni_buf.items, "\"com/example/PfxService\"") != null);
    try testing.expect(std.mem.indexOf(u8, jni_buf.items, "SplitDemo$demo$") == null);
}
