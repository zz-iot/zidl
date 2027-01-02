//! C language mapping backend (OMG formal/99-07-35 baseline + IDL4 extensions).
//!
//! Generates a single `.h` header per IDL spec containing:
//!   - Sequence typedefs (pre-scanned, emitted before first use)
//!   - Struct / union / enum / bitmask / bitset / typedef / native / exception
//!     declarations in source order
//!   - Interface forward pointer typedef + operation prototypes
//!   - Module-level `#define` constants
//!
//! ## Primitive type mapping
//!
//!   IDL short / long / long long       → int16_t / int32_t / int64_t
//!   IDL unsigned short / long / …      → uint16_t / uint32_t / uint64_t
//!   IDL float / double / long double   → float / double / ZidlFloat128
//!   IDL char / wchar                   → char / uint16_t
//!   IDL boolean / octet                → bool / uint8_t
//!   IDL int8 … uint64                  → int8_t … uint64_t (IDL4 extended)
//!   IDL string / wstring               → char * / uint16_t *
//!   IDL any / object / value_base      → void *
//!   IDL fixed<D,S>                     → double (approximate; exact mapping TBD)
//!   IDL map<K,V>                       → typed entry buffer (checked C extension)
//!
//! ## Sequence typedefs
//!
//!   sequence<long> → `int32_t_seq` (struct with _maximum/_length/_buffer/_release)
//!
//! ## Enum enumerators
//!
//!   IDL: `enum Color { RED, GREEN, BLUE };`
//!   C:   enumerators prefixed with the enum name: `Color_RED`, `Color_GREEN`, …

const std = @import("std");
const ast = @import("../ast.zig");
const ir = @import("../ir/root.zig");
const memo = @import("memo.zig");
const cdr_skip = @import("cdr_skip.zig");
const canonical = @import("canonical_key.zig");
const encapKindC = cdr_skip.encapKindC;
const interface = @import("interface.zig");
const xtypes = @import("../xtypes/root.zig");

// ── Public backend struct ─────────────────────────────────────────────────────

pub const CBackend = struct {
    alloc: std.mem.Allocator,

    pub fn create(alloc: std.mem.Allocator) !*CBackend {
        const self = try alloc.create(CBackend);
        self.* = .{ .alloc = alloc };
        return self;
    }

    /// Return a `Backend` value that dispatches to this instance.
    pub fn backend(self: *CBackend) interface.Backend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = interface.Backend.Vtable{
        .language_id = "c",
        .generate = vtableGenerate,
        .deinit = vtableDeinit,
    };

    fn vtableGenerate(
        ctx: *anyopaque,
        spec: *const ir.Spec,
        opts: interface.Options,
    ) anyerror!void {
        const self: *CBackend = @ptrCast(@alignCast(ctx));
        if (viewsEnabledC(opts)) try opts.rejectExternal(spec, "C", "views and builders (--generate-views) do not support @external members yet");
        try rejectIncompleteExternalArrays(self.alloc, opts, spec);
        if (!opts.no_typesupport) try @import("codec_validation.zig").validateWithOptions(self.alloc, spec, .{ .reject_long_double = false });
        const io = std.Io.Threaded.global_single_threaded.io();

        if (opts.split_files) {
            try generateSplitFiles(self.alloc, io, spec, opts);
            return;
        }

        // ── <stem>.h ──────────────────────────────────────────────────────────

        var header_content = std.ArrayList(u8).empty;
        defer header_content.deinit(self.alloc);
        try generateHeader(self.alloc, spec, opts, &header_content);
        const h_filename = try std.fmt.allocPrint(self.alloc, "{s}.h", .{opts.input_stem});
        defer self.alloc.free(h_filename);
        try writeOutputFile(self.alloc, io, opts, h_filename, header_content.items);

        // ── <stem>_cdr.c ─────────────────────────────────────────────────────

        if (!opts.no_typesupport) {
            var cdr_content = std.ArrayList(u8).empty;
            defer cdr_content.deinit(self.alloc);
            try generateCdrSource(self.alloc, spec, opts, &cdr_content);
            const c_filename = try std.fmt.allocPrint(self.alloc, "{s}_cdr.c", .{opts.input_stem});
            defer self.alloc.free(c_filename);
            try writeOutputFile(self.alloc, io, opts, c_filename, cdr_content.items);
        }
    }

    fn vtableDeinit(ctx: *anyopaque) void {
        const self: *CBackend = @ptrCast(@alignCast(ctx));
        self.alloc.destroy(self);
    }
};

// ── Public entry point (testable) ─────────────────────────────────────────────

/// Generate C header content into `out`.
///
/// This is the heart of the backend; exposed for unit testing without touching
/// the filesystem.  The vtable's `vtableGenerate` calls this then writes the
/// result to `<opts.output_dir>/<opts.input_stem>.h`.
pub fn generateHeader(
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    if (itemsHaveMaps(spec.items) and opts.generate_interfaces) return error.UnsupportedCMapBindings;

    if (!opts.no_typesupport) try @import("codec_validation.zig").validateWithOptions(alloc, spec, .{ .reject_long_double = false });
    var gen = Generator{
        .alloc = alloc,
        .opts = opts,
        .out = out,
        .seq_emitted = .empty,
        .scalar_typedef_emitted = .empty,
        .forward_decl_emitted = .empty,
        .enum_emitted = .empty,
    };
    defer {
        var it = gen.seq_emitted.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        gen.seq_emitted.deinit(alloc);
        gen.maps.deinit(alloc);
        var it2 = gen.scalar_typedef_emitted.keyIterator();
        while (it2.next()) |k| alloc.free(k.*);
        gen.scalar_typedef_emitted.deinit(alloc);
        var itf = gen.forward_decl_emitted.keyIterator();
        while (itf.next()) |k| alloc.free(k.*);
        gen.forward_decl_emitted.deinit(alloc);
        var it3 = gen.enum_emitted.keyIterator();
        while (it3.next()) |k| alloc.free(k.*);
        gen.enum_emitted.deinit(alloc);
        if (gen.local_composites) |*set| {
            var it4 = set.keyIterator();
            while (it4.next()) |k| alloc.free(k.*);
            set.deinit(alloc);
        }
    }
    gen.local_composites = .empty;
    try gen.collectLocalComposites(spec.items);
    try gen.emitHeader(spec);
}

/// Returns true if any type reference anywhere in the spec is a map<K,V>.
/// Used to reject unimplemented map binding adapters with a clear error.
fn itemsHaveMaps(items: []const ir.ModuleItem) bool {
    for (items) |item| switch (item) {
        .module => |m| if (itemsHaveMaps(m.items)) return true,
        .type_decl => |td| if (tdHasMap(td)) return true,
        .const_ => {},
    };
    return false;
}

fn tdHasMap(td: ir.TypeDecl) bool {
    switch (td) {
        .struct_ => |s| for (s.members) |m| if (typeRefHasMap(m.type_ref)) return true,
        .union_ => |u| for (u.cases) |c| if (typeRefHasMap(c.type_ref)) return true,
        .exception => |e| return tdHasMap(.{ .struct_ = e.as_struct }),
        .typedef => |t| return typeRefHasMap(t.type_ref),
        .interface => |iface| {
            for (iface.operations) |op| {
                if (op.return_type) |tr| if (typeRefHasMap(tr)) return true;
                for (op.params) |param| if (typeRefHasMap(param.type_ref)) return true;
            }
            for (iface.attributes) |attr| if (typeRefHasMap(attr.type_ref)) return true;
        },
        else => {},
    }
    return false;
}

fn typeRefHasMap(tr: ir.TypeRef) bool {
    return switch (tr) {
        .map => true,
        .sequence => |s| typeRefHasMap(s.element.*),
        .named => |td| switch (td) {
            .typedef => |t| typeRefHasMap(t.type_ref),
            else => false,
        },
        else => false,
    };
}

// ── Generator (private implementation) ───────────────────────────────────────

const Generator = struct {
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    /// Sequence element keys for which we have already emitted a sequence typedef.
    seq_emitted: std.StringHashMapUnmanaged(void),
    /// C names of scalar typedefs already emitted in pass-0.
    scalar_typedef_emitted: std.StringHashMapUnmanaged(void),
    /// C names that already have `typedef struct Foo_s Foo;` forward declarations.
    forward_decl_emitted: std.StringHashMapUnmanaged(void),
    /// C names of enums/bitmasks already emitted in pass-0.
    enum_emitted: std.StringHashMapUnmanaged(void),
    /// Single-file output: C names of the structs, unions and exceptions
    /// this file declares. Any other is an imported one, which its included
    /// header declares, so it is never forward-declared here. Null in split
    /// output (see `declaredByDependencyHeader`).
    local_composites: ?std.StringHashMapUnmanaged(void) = null,
    /// When true, wrap each sequence typedef in `#ifndef`/`#define`/`#endif`
    /// guards so that multiple split headers defining the same typedef can be
    /// safely included together.  Always true: prevents conflicts when multiple
    /// generated headers (e.g. dcps.h and shape.h) define the same sequence type.
    guarded_seqs: bool = true,
    maps: std.ArrayList(ir.TypeRef) = .empty,
    /// Split-file mode: C name of the one type this header defines. Every other
    /// named type is declared by a dependency header this one `#include`s, so
    /// only this type may be forward-declared or hoisted here (a sequence of
    /// itself); re-declaring anything else is a duplicate typedef under C99.
    split_self_c_name: ?[]const u8 = null,

    // ── Low-level output helpers ──────────────────────────────────────────────

    fn write(self: *Generator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    fn print(self: *Generator, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    // ── Top-level header emission ─────────────────────────────────────────────

    fn emitHeader(self: *Generator, spec: *const ir.Spec) !void {
        const guard = try self.headerGuard();
        defer self.alloc.free(guard);

        // Banner + include guard.
        try self.print(
            "/* Generated by zidl from {s}.idl — DO NOT EDIT */\n\n",
            .{self.opts.input_stem},
        );
        if (self.opts.pragma_once) {
            try self.write("#pragma once\n\n");
        } else {
            try self.print("#ifndef {s}\n#define {s}\n\n", .{ guard, guard });
        }
        try self.write("#include <stdint.h>\n");
        if (self.opts.no_typesupport and interface.itemsUseBinary128(spec.items)) try self.write("#include \"zidl_cdr.h\"\n");
        try self.write("#include <stdbool.h>\n");
        if (!self.opts.no_typesupport) {
            try self.write("#include \"zidl_cdr.h\"\n");
        }
        if (self.opts.generate_interfaces and itemsHaveConstructors(spec.items)) {
            try self.write("#include \"zidl_allocator.h\"\n");
        }
        if (spec.import_files.len != 0) {
            for (spec.import_files) |stem| {
                try self.print("#include \"{s}.h\"\n", .{stem});
            }
        } else {
            for (spec.imports) |import_name| {
                const stem = try interface.includeStemForImport(self.alloc, import_name);
                defer self.alloc.free(stem);
                try self.print("#include \"{s}.h\"\n", .{stem});
            }
        }
        try self.write("\n");
        // Always emit extern "C" when generating interfaces: the DDS C API is
        // explicitly designed for C/C++ interop, and the guard is harmless for
        // pure-C compilation units.  The --c-extern-c flag still forces it on
        // for non-interface headers if the user wants it.
        if (self.opts.extern_c or self.opts.generate_interfaces) {
            try self.write("#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n");
        }

        // Pass 0: emit simple scalar typedefs and enum typedefs before sequences.
        try self.scanItemsForScalarTypedefs(spec.items);

        // Pass 1 (interfaces, part a): emit entity opaque handle typedefs before
        // sequences, so that `DDS_DataReader *_buffer` compiles.
        if (self.opts.generate_interfaces) {
            try self.scanItemsForEntityTypedefs(spec.items);
        }

        // Sequence structs are emitted by the source-order walk, each just
        // before the first declaration that uses it, once its element type
        // is (a struct element not yet defined is forward-declared by
        // ensureSeqTypedef, so `DDS_SampleInfo *_buffer` compiles).

        // Pass 1 (interfaces, part b): forward-declare listener callback
        // structs, which entity functions take by pointer; each is defined at
        // its place in source order, once its parameters' types are.
        if (self.opts.generate_interfaces) {
            try self.scanItemsForListenerStructs(spec.items);
        }

        // Emit all declarations in source order.
        try self.emitItems(spec.items);
        try self.emitMapEntries();

        // Closing guard.
        if (self.opts.extern_c or self.opts.generate_interfaces) {
            try self.write("\n#ifdef __cplusplus\n}\n#endif\n");
        }
        if (!self.opts.pragma_once) {
            try self.print("#endif /* {s} */\n", .{guard});
        }
    }

    fn headerGuard(self: *Generator) ![]u8 {
        const prefix = self.opts.header_guard_prefix;
        const stem = self.opts.input_stem;
        const g = try std.fmt.allocPrint(self.alloc, "{s}{s}_H", .{ prefix, stem });
        for (g) |*c| {
            c.* = if (std.ascii.isAlphanumeric(c.*)) std.ascii.toUpper(c.*) else '_';
        }
        return g;
    }

    // ── Pass-0: scalar/enum typedef pre-scan ──────────────────────────────────
    // Emit `typedef <base> TypeName` and enum declarations before sequence
    // structs, so that sequence _buffer fields can reference them.

    fn scanItemsForScalarTypedefs(self: *Generator, items: []const ir.ModuleItem) !void {
        for (items) |item| {
            switch (item) {
                .module => |m| try self.scanItemsForScalarTypedefs(m.items),
                .type_decl => |td| try self.emitScalarTypedefIfNeeded(td),
                .const_ => {},
            }
        }
    }

    fn emitScalarTypedefIfNeeded(self: *Generator, td: ir.TypeDecl) !void {
        switch (td) {
            // Typedef of a base type (e.g. `typedef unsigned long DomainId_t`)
            .typedef => |t| switch (t.type_ref) {
                // Only pre-emit plain scalar typedefs (no array dimensions).
                // Array typedefs like `typedef long Matrix[2][4]` must be
                // emitted by the main pass which knows how to print the dims.
                .base => if (t.dimensions.len == 0) {
                    const c_name = try self.prefixedCName(t.qualified_name);
                    defer self.alloc.free(c_name);
                    if (self.scalar_typedef_emitted.get(c_name) != null) return;
                    const k = try self.alloc.dupe(u8, c_name);
                    errdefer self.alloc.free(k);
                    try self.scalar_typedef_emitted.put(self.alloc, k, {});
                    const c_type = try self.typeRefToC(t.type_ref);
                    defer self.alloc.free(c_type);
                    try self.print("typedef {s} {s};\n", .{ c_type, c_name });
                },
                else => {},
            },
            // Enums: emit the typedef so enum values are usable in seq buffers.
            .enum_ => |e| try self.emitEnum(e),
            .bitmask => |bm| try self.emitBitmask(bm),
            // Self-contained, like enums: declared before any sequence or
            // listener that takes one.
            .bitset => |bs| try self.emitBitset(bs),
            .native => |n| try self.emitNative(n),
            else => {},
        }
    }

    // ── Sequence pre-scan ─────────────────────────────────────────────────────

    fn scanTypeDeclForSeqs(self: *Generator, td: ir.TypeDecl) !void {
        switch (td) {
            .struct_ => |s| {
                for (s.members) |m| {
                    try self.scanTypeRefForSeqs(m.type_ref);
                }
            },
            .union_ => |u| {
                try self.scanTypeRefForSeqs(u.discriminant);
                for (u.cases) |c| {
                    try self.scanTypeRefForSeqs(c.type_ref);
                }
            },
            .typedef => |t| try self.scanTypeRefForSeqs(t.type_ref),
            .exception => |e| try self.scanTypeDeclForSeqs(.{ .struct_ = e.as_struct }),
            .interface => |iface| {
                for ([_][]const ir.Operation{ iface.operations, iface.constructors, iface.statics }) |ops| {
                    for (ops) |op| {
                        if (op.return_type) |rt| try self.scanTypeRefForSeqs(rt);
                        for (op.params) |p| try self.scanTypeRefForSeqs(p.type_ref);
                    }
                }
                for (iface.attributes) |a| {
                    try self.scanTypeRefForSeqs(a.type_ref);
                }
            },
            else => {},
        }
    }

    fn scanTypeRefForSeqs(self: *Generator, tr: ir.TypeRef) !void {
        switch (tr) {
            .sequence => |seq| {
                // Recurse first so the inner typedef is emitted before the outer.
                try self.scanTypeRefForSeqs(seq.element.*);
                try self.ensureSeqTypedef(seq.element.*);
            },
            .map => try self.ensureMapTypedef(tr),
            else => {},
        }
    }

    /// Emit a sequence typedef for element type `elem` if not already done.
    fn ensureSeqTypedef(self: *Generator, elem: ir.TypeRef) !void {
        const key = try self.seqElemKey(elem);
        defer self.alloc.free(key);

        if (self.seq_emitted.get(key) != null) {
            return;
        }

        const key_dup = try self.alloc.dupe(u8, key);
        errdefer self.alloc.free(key_dup);
        try self.seq_emitted.put(self.alloc, key_dup, {});

        // For named struct/exception element types, emit a forward typedef so
        // `ElemType *_buffer` compiles before the full struct definition appears.
        try self.emitForwardDeclIfStruct(elem);
        // Likewise for a typedef element (e.g. `octet_seq` used as
        // `sequence<octet_seq>`'s element, or `typedef Point PointAlias` used
        // as `sequence<PointAlias>`'s): its own `typedef` line's normal
        // emission point (`emitTypedef`, via the per-item walk) runs after
        // this whole pre-scan pass -- too late for the guarded outer sequence
        // struct below, which references it by name.
        try self.emitForwardDeclIfAlias(elem);

        const seq_name = try std.fmt.allocPrint(self.alloc, "{s}_seq", .{key});
        defer self.alloc.free(seq_name);

        const elem_c = try self.typeRefToC(elem);
        defer self.alloc.free(elem_c);

        // In split mode, guard against duplicate definitions across headers.
        if (self.guarded_seqs) {
            const guard = try std.fmt.allocPrint(self.alloc, "{s}_DEFINED", .{seq_name});
            defer self.alloc.free(guard);
            for (guard) |*c| c.* = std.ascii.toUpper(c.*);
            try self.print("#ifndef {s}\n#define {s}\n", .{ guard, guard });
        }
        try self.print("typedef struct {{\n", .{});
        try self.print("    uint32_t _maximum;\n", .{});
        try self.print("    uint32_t _length;\n", .{});
        if (boundedStringElem(elem)) |bs| {
            // Inline bounded strings: pointer to `char[N + 1]` elements.
            try self.print("    {s} (*_buffer)[{d}];\n", .{ if (bs.wide) "uint16_t" else "char", bs.n + 1 });
        } else {
            try self.print("    {s} *_buffer;\n", .{elem_c});
        }
        try self.print("    bool _release;\n", .{});
        try self.print("}} {s};\n", .{seq_name});
        if (self.guarded_seqs) {
            try self.print("#endif\n", .{});
        }
        try self.write("\n");
    }

    fn ensureMapTypedef(self: *Generator, tr: ir.TypeRef) anyerror!void {
        const m = tr.map;
        if (!mapKeySupported(m.key.*) or !mapValueSupported(m.value.*, 0)) return error.UnsupportedCMapType;
        try self.scanTypeRefForSeqs(m.key.*);
        try self.scanTypeRefForSeqs(m.value.*);
        const name = try seqElemKeyC(self.alloc, self.opts.type_prefix, tr);
        defer self.alloc.free(name);
        const map_key = try std.fmt.allocPrint(self.alloc, "map:{s}", .{name});
        defer self.alloc.free(map_key);
        if (self.seq_emitted.contains(map_key)) return;
        try self.seq_emitted.put(self.alloc, try self.alloc.dupe(u8, map_key), {});
        try self.maps.append(self.alloc, tr);
        try self.print("#ifndef {s}_DEFINED\n#define {s}_DEFINED\n", .{ name, name });
        try self.print("typedef struct {s}_entry_s {s}_entry;\n", .{ name, name });
        try self.print("typedef struct {{ uint32_t _maximum, _length; {s}_entry *_buffer; bool _release; }} {s};\n#endif\n\n", .{ name, name });
    }

    fn emitMapEntries(self: *Generator) !void {
        for (self.maps.items) |tr| {
            const name = try seqElemKeyC(self.alloc, self.opts.type_prefix, tr);
            defer self.alloc.free(name);
            try self.print("#ifndef {s}_ENTRY_DEFINED\n#define {s}_ENTRY_DEFINED\nstruct {s}_entry_s {{\n", .{ name, name, name });
            try self.emitMemberDecl(tr.map.key.*, "key", &.{}, "    ");
            try self.emitMemberDecl(tr.map.value.*, "value", &.{}, "    ");
            try self.write("};\n#endif\n\n");
        }
    }

    // ── Item / declaration emission ───────────────────────────────────────────

    fn emitItems(self: *Generator, items: []const ir.ModuleItem) anyerror!void {
        for (items) |item| {
            switch (item) {
                .module => |m| try self.emitModule(m),
                .type_decl => |td| {
                    // The sequences it uses, as split output does per header.
                    try self.scanTypeDeclForSeqs(td);
                    try self.emitTypeDecl(td);
                },
                .const_ => |c| try self.emitConst(c),
            }
        }
    }

    fn emitModule(self: *Generator, m: *const ir.Module) anyerror!void {
        if (m.items.len == 0) {
            return;
        }
        try self.print("/* --- module {s} --- */\n\n", .{m.qualified_name});
        try self.emitItems(m.items);
        try self.print("/* --- end module {s} --- */\n\n", .{m.qualified_name});
    }

    fn emitTypeDecl(self: *Generator, td: ir.TypeDecl) !void {
        switch (td) {
            .struct_ => |s| try self.emitStruct(s),
            .union_ => |u| try self.emitUnion(u),
            .enum_ => |e| try self.emitEnum(e),
            .typedef => |t| try self.emitTypedef(t),
            .bitmask => |bm| try self.emitBitmask(bm),
            .bitset => |bs| try self.emitBitset(bs),
            .native => |n| try self.emitNative(n),
            .exception => |e| {
                try self.write("/* IDL exception */\n");
                try self.emitStruct(e.as_struct);
            },
            .interface => |iface| try self.emitInterface(iface),
        }
    }

    // ── @verbatim emission ────────────────────────────────────────────────────

    /// Emit raw `@verbatim` annotation text filtered by `language="c"` (or
    /// `"*"`) and matching `placement`.
    fn emitVerbatimForPlacement(
        self: *Generator,
        raw: []const ir.RawAnnotation,
        placement: []const u8,
    ) anyerror!void {
        for (raw) |ann| {
            if (!std.mem.eql(u8, ann.name, "verbatim")) continue;
            var lang: []const u8 = "*";
            var place: []const u8 = "after-declaration";
            var text: []const u8 = "";
            for (ann.params) |p| {
                if (p.name) |pname| {
                    if (std.mem.eql(u8, pname, "language")) {
                        if (p.value == .string) lang = p.value.string;
                    } else if (std.mem.eql(u8, pname, "placement")) {
                        if (p.value == .string) place = p.value.string;
                    } else if (std.mem.eql(u8, pname, "text")) {
                        if (p.value == .string) text = p.value.string;
                    }
                } else {
                    if (p.value == .string) text = p.value.string;
                }
            }
            if (!std.mem.eql(u8, lang, "*") and !std.mem.eql(u8, lang, "c")) continue;
            if (!std.mem.eql(u8, place, placement)) continue;
            try self.write(text);
            if (text.len > 0 and text[text.len - 1] != '\n') try self.write("\n");
        }
    }

    // ── Struct ────────────────────────────────────────────────────────────────

    fn emitStruct(self: *Generator, s: *const ir.Struct) !void {
        const c_name = try self.prefixedCName(s.qualified_name);
        defer self.alloc.free(c_name);

        var opt_count: u32 = 0;
        for (s.members) |m| {
            if (hasPresentBit(m)) {
                opt_count += 1;
            }
        }
        const has_optional = opt_count > 0;
        if (opt_count > 64) return error.TooManyOptionalMembers;

        const was_forward_declared = self.forward_decl_emitted.get(c_name) != null;

        try self.emitVerbatimForPlacement(s.annotations.raw, "before-declaration");
        if (was_forward_declared) {
            try self.print("struct {s}_s {{\n", .{c_name});
        } else {
            try self.markDeclared(c_name);
            try self.print("typedef struct {s}_s {{\n", .{c_name});
        }
        if (s.base) |base| {
            const base_c = try self.prefixedCName(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(base_c);
            try self.print("    {s} _base;\n", .{base_c});
        }
        if (has_optional) {
            try self.write("    uint64_t _present;\n");
        }
        for (s.members) |m| {
            if (m.annotations.is_external) {
                if (m.annotations.default_value != null) return self.opts.unsupportedMember("C", s.qualified_name, m.name, "an @external member takes no @default", error.UnsupportedExternalMember);
                try self.emitExternalMemberDecl(m.type_ref, m.name, m.dimensions, "    ");
            } else try self.emitMemberDecl(m.type_ref, m.name, m.dimensions, "    ");
        }
        // C requires a member (an empty struct is a GNU extension MSVC refuses);
        // every C ABI mirror of the struct carries this byte too.
        if (s.base == null and s.members.len == 0) try self.write("    uint8_t _zidl_empty;\n");
        if (was_forward_declared) {
            try self.write("};\n\n");
        } else {
            try self.print("}} {s};\n\n", .{c_name});
        }

        if (has_optional) {
            for (s.members, 0..) |m, idx| {
                if (!hasPresentBit(m)) continue;
                const bit_idx = optBitIdxForMember(s.*, idx);
                try self.print(
                    "#define {s}_has_{s}(p)   ((p)->_present & (1ULL << {d}u))\n",
                    .{ c_name, m.name, bit_idx },
                );
                // _set_ macros use scalar assignment; skip for array-backed fields
                // (fixed-length arrays and bounded strings/wstrings).
                const is_array_backed = m.dimensions.len > 0 or typeRefIsArrayBacked(m.type_ref);
                const resolved = cdr_skip.resolveAlias(m.type_ref);
                const is_struct_value = resolved == .sequence or (resolved == .base and resolved.base == .long_double);
                if (!is_array_backed and is_struct_value) {
                    try self.print(
                        "#define {s}_set_{s}(p, v) ((p)->{s} = (v), (void)((p)->_present |= (1ULL << {d}u)))\n",
                        .{ c_name, m.name, m.name, bit_idx },
                    );
                } else if (!is_array_backed) {
                    const ct = try self.typeRefToC(m.type_ref);
                    defer self.alloc.free(ct);
                    try self.print(
                        "#define {s}_set_{s}(p, v) ((p)->{s} = ({s})(v), (void)((p)->_present |= (1ULL << {d}u)))\n",
                        .{ c_name, m.name, m.name, ct, bit_idx },
                    );
                }
            }
            try self.write("\n");
        }

        if (!self.opts.no_typesupport) {
            try self.emitStructCdrProtos(c_name, s);
            try self.emitTypeObjectDecls(s, c_name);
            const em = self.opts.export_macro;
            const sp: []const u8 = if (em.len > 0) " " else "";
            try self.write("/* Initialize uninitialized storage using IDL defaults and zero values.");
            if (structHasOwnedFields(s)) {
                try self.write(" Not a reset operation: release any owned fields before reinitializing an existing object.");
            }
            if (structHasStringDefault(s)) {
                try self.write(" String defaults are applied only when strdup succeeds; NULL remains the zero-initialized fallback.");
            }
            try self.write(" */\n");
            try self.print("{s}{s}void {s}_default({s} *_v);\n", .{ em, sp, c_name, c_name });
            if (structHasDefault(s)) {
                try self.write("/* Overlay IDL defaults on an existing object. Non-optional @default fields overwrite current values; optional fields are set only when absent. Returns ZIDL_CDR_OVERFLOW if a default string cannot be allocated.");
                if (structHasNonOptionalStringDefault(s)) {
                    try self.write(" Non-NULL string fields overwritten by this function must be heap-allocated, for example via strdup, or NULL.");
                }
                try self.write(" */\n");
                try self.print("{s}{s}int {s}_apply_defaults({s} *_v);\n\n", .{ em, sp, c_name, c_name });
            } else {
                try self.write("\n");
            }
            if (viewsEnabledC(self.opts)) {
                try self.emitStructView(s, c_name);
                try self.emitStructBuilder(s, c_name);
            }
        }
        if (structHasSequenceFields(s)) {
            // Declared unconditionally, even under --c-no-free: the function
            // still exists (it's just defined elsewhere -- see emitStructFree's
            // gating below) and generated code in this same translation unit
            // needs the prototype in scope to legally call it.
            const em = self.opts.export_macro;
            const sp: []const u8 = if (em.len > 0) " " else "";
            try self.print("{s}{s}void {s}_free({s} *v);\n\n", .{ em, sp, c_name, c_name });
        }
        try self.emitVerbatimForPlacement(s.annotations.raw, "after-declaration");
    }

    /// Declares `<name>_type_information` and `<name>_type_objects`, defined
    /// in the CDR source (`CdrGenerator.emitTypeObjectDefs`).
    fn emitTypeObjectDecls(self: *Generator, s: *const ir.Struct, c_name: []const u8) !void {
        if (self.opts.no_typeobject_support) return;
        const md = (try xtypes.structMetadata(self.alloc, s)) orelse return;
        defer md.deinit(self.alloc);
        const em = self.opts.export_macro;
        const sp: []const u8 = if (em.len > 0) " " else "";
        try self.write("/* XTypes TypeInformation (the PID_TYPE_INFORMATION value) and the\n");
        try self.write(" * TypeIdentifierTypeObjectPairSeq of the type and its dependencies,\n");
        try self.write(" * XCDR2 little-endian without encapsulation. */\n");
        try self.print("{s}{s}extern const uint8_t {s}_type_information[{d}];\n", .{ em, sp, c_name, md.type_information.len });
        try self.print("{s}{s}extern const uint8_t {s}_type_objects[{d}];\n\n", .{ em, sp, c_name, md.type_objects.len });
    }

    fn emitStructCdrProtos(self: *Generator, c_name: []const u8, s: *const ir.Struct) !void {
        const has_key = structHasKeyC(s);
        const em = self.opts.export_macro;
        const sp: []const u8 = if (em.len > 0) " " else "";
        try self.print("#define {s}_has_key {d}\n", .{ c_name, @intFromBool(has_key) });
        if (has_key) try self.print("#define {s}_KEY_HASH_FORCE_MD5 {d}\n", .{ c_name, @intFromBool(try canonical.forceMd5(self.alloc, s)) });
        try self.print("{s}{s}int {s}_serialize(ZidlCdrWriter *_w, const {s} *_v);\n", .{ em, sp, c_name, c_name });
        try self.print("{s}{s}int {s}_serialize_key_holder(ZidlCdrWriter *_w, const {s} *_v);\n", .{ em, sp, c_name, c_name });
        try self.print("{s}{s}int {s}_serialize_key_value(ZidlCdrWriter *_w, const {s} *_v);\n", .{ em, sp, c_name, c_name });
        try self.print("{s}{s}int {s}_deserialize_key_value(ZidlCdrReader *_r, {s} *_v);\n", .{ em, sp, c_name, c_name });
        try self.print("{s}{s}int {s}_skip_key_value(ZidlCdrReader *_r);\n", .{ em, sp, c_name });
        try self.print("{s}{s}int {s}_deserialize(ZidlCdrReader *_r, {s} *_v);\n", .{ em, sp, c_name, c_name });
        try self.write("/* Structural traversal only; success is not sample admission. */\n");
        try self.print("{s}{s}int {s}_skip(ZidlCdrReader *_r);\n", .{ em, sp, c_name });
        if (!self.opts.c_no_free or !structHasSequenceFields(s)) {
            try self.write("/* Checked ordinary decode and hash; output is untouched on failure. */\n");
            try self.print("{s}{s}int {s}_process_sample_from_cdr(const uint8_t *, size_t, int key_only, uint8_t hash[16]);\n", .{ em, sp, c_name });
        }
        if (has_key) {
            try self.print("{s}{s}int {s}_serialize_key(ZidlCdrWriter *_w, const {s} *_v);\n", .{ em, sp, c_name, c_name });
            try self.print("{s}{s}int {s}_deserialize_key(ZidlCdrReader *_r, {s} *_v);\n", .{ em, sp, c_name, c_name });
            try self.print("{s}{s}int {s}_compute_key_hash(const {s} *_v, uint8_t _hash[16]);\n", .{ em, sp, c_name, c_name });
            // Genuine key-only wire payload (RTPS DISPOSE/UNREGISTER): nothing
            // but the @key members, back to back. Do not feed this a full
            // sample -- see _compute_key_hash_from_cdr below for that.
            try self.print("{s}{s}int {s}_compute_key_hash_from_cdr_key_only(const uint8_t *_payload, size_t _len, uint8_t _hash[16]);\n", .{ em, sp, c_name });
            // Complete ALIVE sample -> key hash. Decodes the whole sample via
            // _deserialize (so a non-leading @key member is read correctly --
            // no key-only-decoder skip hazard) and extracts just the key. The
            // name to reach for by default; see _compute_key_hash_from_cdr_key_only
            // above for the narrower key-only case.
            try self.print("{s}{s}int {s}_compute_key_hash_from_cdr(const uint8_t *_payload, size_t _len, uint8_t _hash[16]);\n", .{ em, sp, c_name });
        }
        // Selective-parse family (see zig.zig's emitSelectiveFns): decode only
        // the members whose bit is set in `_want`, skip the rest.
        if (interface.supportsSelection(s)) {
            try self.print("#define {s}_KEY_FIELD_MASK ((uint64_t)(", .{c_name});
            var first_k = true;
            for (s.members, 0..) |m, idx| {
                if (!m.annotations.is_key or !interface.usesFieldMask(s)) continue;
                if (!first_k) try self.write(" | ");
                try self.print("(1ull << {d})", .{idx});
                first_k = false;
            }
            if (first_k) try self.write("0");
            try self.write("))\n");
            try self.print("{s}{s}bool {s}_field_index(const char *_name, size_t _name_len, uint32_t *_out_idx);\n", .{ em, sp, c_name });
            try self.write("/* Field projection only; skipped content is not validated. */\n");
            try self.print("{s}{s}int {s}_deserialize_selected(ZidlCdrReader *_r, uint64_t _want, {s} *_v);\n", .{ em, sp, c_name, c_name });
            try self.print("{s}{s}void {s}_deinit_selected({s} *_v, uint64_t _want);\n", .{ em, sp, c_name, c_name });
        }
        try self.write("\n");
    }

    /// `{Type}View`: the struct as decoded in place from its CDR input
    /// (`cdr_skip.viewKind`), with `{Type}_deserialize_view` and `{Type}View_free`.
    fn emitStructView(self: *Generator, s: *const ir.Struct, c_name: []const u8) !void {
        const em = self.opts.export_macro;
        const sp: []const u8 = if (em.len > 0) " " else "";
        try self.print("/* {s}View: {s} decoded in place. Primitive sequences and arrays point into\n", .{ c_name, c_name });
        try self.write(" * the CDR input, strings are zero-copy and nested structs are views, all\n");
        try self.write(" * valid while that input is; other members are decoded as in the struct and\n");
        try self.print(" * owned by the view until {s}View_free. */\n", .{c_name});
        try self.print("typedef struct {s}View_s {{\n", .{c_name});
        if (s.base) |base| {
            const base_c = try self.prefixedCName(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(base_c);
            try self.print("    {s}View _base;\n", .{base_c});
        }
        for (s.members) |m| {
            if (m.annotations.is_optional) {
                try self.write("    uint64_t _present;\n");
                break;
            }
        }
        for (s.members) |m| {
            switch (viewKindOf(m)) {
                .primitives => try self.print("    ZidlCdrPrimitivesView {s};\n", .{m.name}),
                .string => try self.print("    const char *{s};\n", .{m.name}),
                .struct_view => {
                    const nested = try self.prefixedCName(cdr_skip.viewStructQname(m.type_ref));
                    defer self.alloc.free(nested);
                    try self.print("    {s}View {s};\n", .{ nested, m.name });
                },
                .owned => try self.emitMemberDecl(m.type_ref, m.name, m.dimensions, "    "),
            }
        }
        // As in the struct: C requires a member.
        if (s.base == null and s.members.len == 0) try self.write("    uint8_t _zidl_empty;\n");
        try self.print("}} {s}View;\n", .{c_name});
        try self.write("/* Decodes a view of the sample at the reader; on failure the view is zeroed and owns nothing. */\n");
        try self.print("{s}{s}int {s}_deserialize_view(ZidlCdrReader *_r, {s}View *_v);\n", .{ em, sp, c_name, c_name });
        try self.write("/* Releases what a view owns and zeroes it; its input is not touched. */\n");
        try self.print("{s}{s}void {s}View_free({s}View *v);\n\n", .{ em, sp, c_name, c_name });
    }

    /// `{Type}Builder`: the struct as written in place in a write loan
    /// (zzdds's docs/design/loaned-builders.md). It mirrors the view: a member
    /// the view decodes in place is reserved, borrowed or nested here, and key
    /// members are always as declared.
    fn emitStructBuilder(self: *Generator, s: *const ir.Struct, c_name: []const u8) !void {
        const em = self.opts.export_macro;
        const sp: []const u8 = if (em.len > 0) " " else "";
        try self.print("/* {s}Builder: {s} written in place. Key members, and members a view\n", .{ c_name, c_name });
        try self.write(" * decodes as in the struct, are as in the struct; strings are borrowed and\n");
        try self.write(" * copied in; nested structs are builders. A primitive sequence or array is a\n");
        try self.write(" * reservation: set a sequence's `count` (an array reserves its declared\n");
        try self.write(" * length) and, once serialized, fill every element in place in host byte\n");
        try self.write(" * order. */\n");
        try self.print("typedef struct {s}Builder_s {{\n", .{c_name});
        if (s.base) |base| {
            const base_c = try self.prefixedCName(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(base_c);
            try self.print("    {s}Builder _base;\n", .{base_c});
        }
        for (s.members) |m| {
            if (m.annotations.is_optional) {
                try self.write("    uint64_t _present;\n");
                break;
            }
        }
        for (s.members) |m| {
            if (m.annotations.is_key) {
                try self.emitMemberDecl(m.type_ref, m.name, m.dimensions, "    ");
                continue;
            }
            switch (viewKindOf(m)) {
                .primitives => try self.print("    ZidlCdrReservation {s};\n", .{m.name}),
                .string => try self.print("    const char *{s};\n", .{m.name}),
                .struct_view => {
                    const nested = try self.prefixedCName(cdr_skip.viewStructQname(m.type_ref));
                    defer self.alloc.free(nested);
                    try self.print("    {s}Builder {s};\n", .{ nested, m.name });
                },
                .owned => try self.emitMemberDecl(m.type_ref, m.name, m.dimensions, "    "),
            }
        }
        // As in the struct: C requires a member.
        if (s.base == null and s.members.len == 0) try self.write("    uint8_t _zidl_empty;\n");
        try self.print("}} {s}Builder;\n", .{c_name});
        try self.write("/* Serializes the builder, reserving its primitive members instead of writing\n");
        try self.write(" * them: each reservation records where its elements go in the writer. */\n");
        try self.print("{s}{s}int {s}_serialize_builder(ZidlCdrWriter *_w, {s}Builder *_v);\n", .{ em, sp, c_name, c_name });
        try self.write("/* Commits every present reservation (zidl_cdr_commit_primitives). */\n");
        try self.print("{s}{s}int {s}_commit_builder(ZidlCdrWriter *_w, {s}Builder *_v);\n", .{ em, sp, c_name, c_name });
        // A keyless struct's key holder is the whole struct, which a builder
        // does not hold; its key hash is a constant anyway.
        if (structHasKeyC(s)) try self.print("{s}{s}int {s}Builder_serialize_key_holder(ZidlCdrWriter *_w, const {s}Builder *_v);\n", .{ em, sp, c_name, c_name });
        try self.write("\n");
    }

    // ── Union ─────────────────────────────────────────────────────────────────

    fn emitUnion(self: *Generator, u: *const ir.Union) !void {
        for (u.cases) |c| if (c.annotations.is_external and c.annotations.default_value != null)
            return self.opts.unsupportedMember("C", u.qualified_name, c.name, "an @external case takes no @default", error.UnsupportedExternalMember);
        const c_name = try self.prefixedCName(u.qualified_name);
        defer self.alloc.free(c_name);

        const disc_c = try self.typeRefToC(u.discriminant);
        defer self.alloc.free(disc_c);

        // Forward-declared when used as a sequence element (see
        // `emitForwardDeclIfStruct`); complete the struct without repeating
        // the typedef, exactly like `emitStruct`.
        const was_forward_declared = self.forward_decl_emitted.get(c_name) != null;

        try self.emitVerbatimForPlacement(u.annotations.raw, "before-declaration");
        if (was_forward_declared) {
            try self.print("struct {s}_s {{\n", .{c_name});
        } else {
            try self.markDeclared(c_name);
            try self.print("typedef struct {s}_s {{\n", .{c_name});
        }
        try self.print("    {s}{s}_d;\n", .{ disc_c, ptrSep(disc_c) });
        try self.write("    union {\n");
        for (u.cases) |cas| {
            if (cas.annotations.is_external) {
                try self.emitExternalMemberDecl(cas.type_ref, cas.name, cas.dimensions, "        ");
            } else try self.emitMemberDecl(cas.type_ref, cas.name, cas.dimensions, "        ");
        }
        try self.write("    } _u;\n");
        if (was_forward_declared) {
            try self.write("};\n\n");
        } else {
            try self.print("}} {s};\n\n", .{c_name});
        }

        if (!self.opts.no_typesupport) {
            try self.emitUnionCdrProtos(c_name);
        }
        if (unionHasSequenceFields(u)) {
            // Declared unconditionally, even under --c-no-free -- see the
            // matching struct _free prototype comment above (emitStruct).
            const em = self.opts.export_macro;
            const sp: []const u8 = if (em.len > 0) " " else "";
            try self.print("{s}{s}void {s}_free({s} *v);\n\n", .{ em, sp, c_name, c_name });
        }
        try self.emitVerbatimForPlacement(u.annotations.raw, "after-declaration");
    }

    fn emitUnionCdrProtos(self: *Generator, c_name: []const u8) !void {
        const em = self.opts.export_macro;
        const sp: []const u8 = if (em.len > 0) " " else "";
        try self.print("#define {s}_has_key 0\n", .{c_name});
        try self.print("{s}{s}int {s}_serialize(ZidlCdrWriter *_w, const {s} *_v);\n", .{ em, sp, c_name, c_name });
        try self.print("{s}{s}int {s}_serialize_key_holder(ZidlCdrWriter *_w, const {s} *_v);\n", .{ em, sp, c_name, c_name });
        try self.print("{s}{s}int {s}_deserialize(ZidlCdrReader *_r, {s} *_v);\n", .{ em, sp, c_name, c_name });
        try self.write("/* Structural traversal only; success is not sample admission. */\n");
        try self.print("{s}{s}int {s}_skip(ZidlCdrReader *_r);\n", .{ em, sp, c_name });
        try self.write("\n");
    }

    // ── Enum ──────────────────────────────────────────────────────────────────

    fn emitEnum(self: *Generator, e: *const ir.Enum) !void {
        const c_name = try self.prefixedCName(e.qualified_name);
        defer self.alloc.free(c_name);
        // Guard against double-emission (pass-0 may have already emitted this).
        if (self.enum_emitted.get(c_name) != null) return;
        const k = try self.alloc.dupe(u8, c_name);
        errdefer self.alloc.free(k);
        try self.enum_emitted.put(self.alloc, k, {});

        try self.emitVerbatimForPlacement(e.annotations.raw, "before-declaration");
        try self.write("typedef enum {\n");
        for (e.enumerators, 0..) |en, i| {
            const comma = if (i + 1 < e.enumerators.len) "," else "";
            try self.print("    {s}_{s} = {d}{s}\n", .{ c_name, en.name, en.value, comma });
        }
        try self.print("}} {s};\n\n", .{c_name});
        try self.emitVerbatimForPlacement(e.annotations.raw, "after-declaration");
    }

    // ── Bitmask ───────────────────────────────────────────────────────────────

    fn emitBitmask(self: *Generator, bm: *const ir.Bitmask) !void {
        const c_name = try self.prefixedCName(bm.qualified_name);
        defer self.alloc.free(c_name);
        // Guard against double-emission (pass-0 may have already emitted this).
        if (self.enum_emitted.get(c_name) != null) return;
        const k = try self.alloc.dupe(u8, c_name);
        errdefer self.alloc.free(k);
        try self.enum_emitted.put(self.alloc, k, {});

        const storage = bitmaskStorageType(bm.annotations);
        try self.print("typedef {s} {s};\n", .{ storage, c_name });
        for (bm.bits) |bit| {
            // Shifted in the storage type: a position may be past 31.
            try self.print(
                "#define {s}_{s} (({s})(({s})1 << {d}))\n",
                .{ c_name, bit.name, c_name, c_name, bit.position },
            );
        }
        try self.write("\n");
    }

    // ── Bitset ────────────────────────────────────────────────────────────────

    fn emitBitset(self: *Generator, bs: *const ir.Bitset) !void {
        const c_name = try self.prefixedCName(bs.qualified_name);
        defer self.alloc.free(c_name);
        // Pass 0 may have emitted it.
        if (self.forward_decl_emitted.get(c_name) != null) return;
        try self.markDeclared(c_name);

        try self.print("typedef struct {s}_s {{\n", .{c_name});
        var named: usize = 0;
        const slots = try bs.slots(self.alloc);
        defer self.alloc.free(slots);
        for (slots) |slot| {
            const fname = slot.name orelse continue;
            named += 1;
            // Without a destination type, a field over 32 bits needs a
            // 64-bit one (IDL 4.2 §7.4.13.4.3.2).
            const field_c_type = if (slot.type_ref) |tr|
                try self.typeRefToC(tr)
            else
                try self.alloc.dupe(u8, if (slot.bits > 32) "unsigned long long" else "unsigned int");
            defer self.alloc.free(field_c_type);
            try self.print("    {s}{s}{s} : {d};\n", .{ field_c_type, ptrSep(field_c_type), fname, slot.bits });
        }
        // C requires a named member, as for a struct.
        if (named == 0) try self.write("    uint8_t _zidl_empty;\n");
        try self.print("}} {s};\n\n", .{c_name});
    }

    // ── Typedef ───────────────────────────────────────────────────────────────

    fn emitTypedef(self: *Generator, t: *const ir.Typedef) !void {
        const c_name = try self.prefixedCName(t.qualified_name);
        defer self.alloc.free(c_name);
        // Skip scalar typedefs already emitted in pass-0.
        switch (t.type_ref) {
            .base => if (self.scalar_typedef_emitted.get(c_name) != null) return,
            else => {},
        }

        // Sequence element aliases may already have been emitted by the pre-scan.
        if (self.forward_decl_emitted.get(c_name) == null) {
            // An alias of a struct or union forward-declared in IDL and
            // defined later (IDL 4.2 §7.4.1.4.4.4.4).
            try self.emitForwardDeclIfStruct(t.type_ref);
            try self.markDeclared(c_name);
            try self.emitMemberDecl(t.type_ref, c_name, t.dimensions, "typedef ");
            try self.write("\n");
        }

        // Declare the free function for typedefs that can transfer an owned buffer.
        if (typedefHasStandaloneFree(t) and !self.opts.c_no_free) {
            const em = self.opts.export_macro;
            const sp: []const u8 = if (em.len > 0) " " else "";
            try self.print("{s}{s}void {s}_free({s} *v);\n\n", .{ em, sp, c_name, c_name });
        }
    }

    // ── Native ────────────────────────────────────────────────────────────────

    fn emitNative(self: *Generator, n: *const ir.Native) !void {
        const c_name = try self.prefixedCName(n.qualified_name);
        defer self.alloc.free(c_name);

        // Pass 0 may have emitted it.
        if (self.forward_decl_emitted.get(c_name) != null) return;
        try self.markDeclared(c_name);
        try self.print("typedef void *{s}; /* @native */\n\n", .{c_name});
    }

    // ── Interface ─────────────────────────────────────────────────────────────

    fn emitInterface(self: *Generator, iface: *const ir.Interface) !void {
        const c_name = try self.prefixedCName(iface.qualified_name);
        defer self.alloc.free(c_name);

        if (!self.opts.generate_interfaces) {
            try self.print(
                "/* IDL interface {s} — use --generate-interfaces for C declarations */\n\n",
                .{c_name},
            );
            return;
        }

        // A listener is a callback struct, forward-declared by the pre-scan
        // and defined here, after the types its callbacks take. Entity opaque
        // typedefs are emitted in the pre-scan; only free function
        // declarations remain for them here.
        if (isListenerInterface(iface)) {
            try self.emitListenerStruct(iface);
            try self.emitInterfaceCastDecls(iface);
            return;
        }

        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
        defer attrs.deinit(self.alloc);
        try self.collectInterfaceMembers(iface, &ops, &attrs);

        try self.print("/* IDL interface: {s} */\n", .{c_name});
        try self.emitConstructorDecls(c_name, iface);
        try self.emitStaticDecls(c_name, iface);
        for (ops.items) |op| try self.emitFreeFunctionDecl(c_name, &op);
        for (attrs.items) |attr| try self.emitFreeAttrDecls(c_name, &attr);
        try self.emitInterfaceCastDecls(iface);
        try self.write("\n");
    }

    /// Declares each `@constructor` of a `@standalone` interface twice: once
    /// allocating through the provider's default allocator, and once through
    /// a caller's `ZidlAllocator`, which must outlive the object. Both
    /// return NULL on failure. See docs/design/standalone-construction.md.
    fn emitConstructorDecls(self: *Generator, c_name: []const u8, iface: *const ir.Interface) !void {
        if (iface.constructors.len == 0) return;
        const dtor = ir.destructorOp(iface).?;
        try self.print("/* Constructors return NULL on failure. Destroy the object with {s}_{s}. */\n", .{ c_name, dtor.name });
        for (iface.constructors) |*op| {
            for ([_]bool{ false, true }) |with_allocator| {
                try self.print("{s} {s}_{s}{s}(", .{ c_name, c_name, op.name, if (with_allocator) "_with_allocator" else "" });
                var first = true;
                if (with_allocator) {
                    try self.write("const ZidlAllocator *allocator");
                    first = false;
                }
                for (op.params) |p| {
                    const pt = try self.vtableParamC(p);
                    defer self.alloc.free(pt);
                    try self.print("{s}{s}{s}{s}", .{ if (first) "" else ", ", pt, ptrSep(pt), p.name });
                    first = false;
                }
                if (first) try self.write("void");
                try self.write(");\n");
            }
        }
    }

    /// Declares each `@static` operation of `iface`: a function with no
    /// receiver. An interface it returns is borrowed, and NULL when there is
    /// none. See docs/design/static-operations.md.
    fn emitStaticDecls(self: *Generator, c_name: []const u8, iface: *const ir.Interface) !void {
        for (iface.statics) |*op| {
            const ret = if (op.return_type) |rt|
                try self.typeRefToC(rt)
            else
                try self.alloc.dupe(u8, "void");
            defer self.alloc.free(ret);
            try self.print("{s}{s}{s}_{s}(", .{ ret, ptrSep(ret), c_name, op.name });
            for (op.params, 0..) |p, i| {
                const pt = try self.vtableParamC(p);
                defer self.alloc.free(pt);
                try self.print("{s}{s}{s}{s}", .{ if (i > 0) ", " else "", pt, ptrSep(pt), p.name });
            }
            if (op.params.len == 0) try self.write("void");
            try self.write(");\n");
        }
    }

    /// Emit per-inheritance-edge C helper declarations.
    ///
    /// Entity interfaces are opaque handles, but the concrete object each handle
    /// points to differs in shape between parent and child views, so these helpers
    /// are not raw pointer casts. Listener interfaces are callback structs, so their
    /// adapters are field-copy helpers. Runtime backends provide the bodies because
    /// only they know the concrete parent/child view layouts.
    fn emitInterfaceCastDecls(self: *Generator, iface: *const ir.Interface) !void {
        const child_name = try self.prefixedCName(iface.qualified_name);
        defer self.alloc.free(child_name);
        var wrote_cast_note = false;
        for (iface.bases) |base| {
            if (base != .interface) continue;
            const base_iface = base.interface;
            const base_name = try self.prefixedCName(base_iface.qualified_name);
            defer self.alloc.free(base_name);
            if (!wrote_cast_note) {
                try self.write("/* Cast helpers are emitted for direct inheritance edges; compose helpers for transitive casts. */\n");
                wrote_cast_note = true;
            }
            const child_is_listener = isListenerInterface(iface);
            const base_is_listener = isListenerInterface(base_iface);
            if (child_is_listener != base_is_listener) return error.MixedEntityListenerInheritance;
            if (child_is_listener) {
                try self.print("void {s}_as_{s}(const {s} *child, {s} *out);\n", .{
                    child_name, base_name, child_name, base_name,
                });
                try self.print("bool {s}_as_{s}(const {s} *base, {s} *out);\n", .{
                    base_name, child_name, base_name, child_name,
                });
            } else {
                try self.print("/* Upcast {s} to {s}; NULL for NULL. */\n", .{ child_name, base_name });
                try self.print("{s} {s}_as_{s}({s} child);\n", .{
                    base_name, child_name, base_name, child_name,
                });
                try self.print("/* Downcast {s} to {s}; returns a null handle when the base object is NULL or not an instance of {s}. */\n", .{ base_name, child_name, child_name });
                try self.print("{s} {s}_as_{s}({s} base);\n", .{
                    child_name, base_name, child_name, base_name,
                });
            }
        }
    }

    /// Emit a free C function declaration for one interface operation.
    fn emitFreeFunctionDecl(self: *Generator, c_name: []const u8, op: *const ir.Operation) !void {
        for (op.params) |p| {
            if (p.mode == .in_) continue;
            const resolved = ir.resolveAlias(p.type_ref);
            if (resolved == .base and resolved.base == .long_double) {
                try self.write(
                    "/* With a generated Zig provider, each binary128 out/inout argument has its own\n" ++
                        " * temporary. Copy-back follows parameter order, so a later argument wins\n" ++
                        " * if two binary128 output arguments use the same storage. */\n",
                );
                break;
            }
        }
        const ret = if (op.return_type) |rt|
            try self.typeRefToC(rt)
        else
            try self.alloc.dupe(u8, "void");
        defer self.alloc.free(ret);

        try self.print("{s}{s}{s}_{s}({s} self", .{ ret, ptrSep(ret), c_name, op.name, c_name });
        for (op.params) |p| {
            const pt = try self.vtableParamC(p);
            defer self.alloc.free(pt);
            try self.print(", {s}{s}{s}", .{ pt, ptrSep(pt), p.name });
        }
        try self.write(");\n");
    }

    /// Emit free C function declarations for an attribute getter (and setter).
    fn emitFreeAttrDecls(self: *Generator, c_name: []const u8, attr: *const ir.Attribute) !void {
        const at = try self.typeRefToC(attr.type_ref);
        defer self.alloc.free(at);
        try self.print("{s}{s}{s}_get_{s}({s} self);\n", .{ at, ptrSep(at), c_name, attr.name, c_name });
        if (!attr.readonly) {
            try self.print("void {s}_set_{s}({s} self, {s}{s}value);\n", .{ c_name, attr.name, c_name, at, ptrSep(at) });
        }
    }

    /// Pre-scan pass 1: emit opaque handle typedefs for all non-listener interfaces.
    fn scanItemsForEntityTypedefs(self: *Generator, items: []const ir.ModuleItem) !void {
        var any = false;
        for (items) |item| {
            switch (item) {
                .module => |m| try self.scanItemsForEntityTypedefs(m.items),
                .type_decl => |td| switch (td) {
                    .interface => |iface| if (!isListenerInterface(iface)) {
                        const c_name = try self.prefixedCName(iface.qualified_name);
                        defer self.alloc.free(c_name);
                        // Opaque handle: matches the OMG C PSM binding and the idioms of
                        // major C DDS implementations (Cyclone DDS, RTI Connext C API).
                        // `struct {c_name}_s` is intentionally never defined in the public
                        // header; only the runtime backend that implements these free
                        // functions knows (and owns) its layout.
                        try self.print("typedef struct {s}_s *{s};\n", .{ c_name, c_name });
                        any = true;
                    },
                    else => {},
                },
                .const_ => {},
            }
        }
        if (any) try self.write("\n");
    }

    /// True when `c_name` is declared by an included dependency header (split
    /// mode) rather than by this header -- see `split_self_c_name`.
    fn declaredByDependencyHeader(self: *const Generator, c_name: []const u8) bool {
        const own = self.split_self_c_name orelse return false;
        return !std.mem.eql(u8, own, c_name);
    }

    /// Records that `c_name`'s typedef is written, so a later forward
    /// declaration of it is skipped (C99 rejects a repeated typedef).
    fn markDeclared(self: *Generator, c_name: []const u8) !void {
        if (self.forward_decl_emitted.get(c_name) != null) return;
        const k = try self.alloc.dupe(u8, c_name);
        errdefer self.alloc.free(k);
        try self.forward_decl_emitted.put(self.alloc, k, {});
    }

    /// Fills `local_composites` from this file's declarations, those nested
    /// in its interfaces included.
    fn collectLocalComposites(self: *Generator, items: []const ir.ModuleItem) !void {
        for (items) |item| switch (item) {
            .module => |m| try self.collectLocalComposites(m.items),
            .type_decl => |td| try self.collectLocalComposite(td),
            .const_ => {},
        };
    }

    fn collectLocalComposite(self: *Generator, td: ir.TypeDecl) !void {
        switch (td) {
            .struct_, .exception, .union_ => {
                const c_name = try self.prefixedCName(ir.typeDeclQualifiedName(td));
                errdefer self.alloc.free(c_name);
                const gop = try self.local_composites.?.getOrPut(self.alloc, c_name);
                if (gop.found_existing) self.alloc.free(c_name);
            },
            .interface => |iface| for (iface.type_decls) |nested| try self.collectLocalComposite(nested),
            else => {},
        }
    }

    fn emitForwardDeclIfStruct(self: *Generator, tr: ir.TypeRef) !void {
        switch (tr) {
            .named => |td| switch (td) {
                // Unions are emitted as `typedef struct X_s {...} X;` too, so the
                // same incomplete-struct forward typedef works for them.
                .struct_, .exception, .union_ => {
                    const qn = ir.typeDeclQualifiedName(td);
                    const c_name = try self.prefixedCName(qn);
                    defer self.alloc.free(c_name);
                    if (self.forward_decl_emitted.get(c_name) != null) return;
                    if (self.declaredByDependencyHeader(c_name)) return;
                    if (self.local_composites) |set| if (!set.contains(c_name)) return;
                    const k = try self.alloc.dupe(u8, c_name);
                    errdefer self.alloc.free(k);
                    try self.forward_decl_emitted.put(self.alloc, k, {});
                    try self.print("typedef struct {s}_s {s};\n", .{ c_name, c_name });
                },
                else => {},
            },
            else => {},
        }
    }

    /// A `.named .typedef` element (e.g. `typedef sequence<octet> octet_seq;`
    /// used as `sequence<octet_seq>`'s element, or `typedef Point PointAlias;`
    /// used as `sequence<PointAlias>`'s) needs its plain `typedef {rhs}
    /// {c_name};` line emitted early, same reasoning as
    /// `emitForwardDeclIfStruct` above: the guarded outer sequence struct
    /// `ensureSeqTypedef` is about to emit references this name, but the
    /// element's own typedef normally isn't written out until `emitTypedef`
    /// reaches it in the later per-item walk. The aliased type is made
    /// nameable first (forward struct/union typedef, its own sequence struct,
    /// or -- for alias chains -- the next alias down). Registers into the
    /// same `forward_decl_emitted` set `emitForwardDeclIfStruct` uses (no
    /// namespace collision -- struct and typedef qualified names can never
    /// coincide in valid IDL) so `emitTypedef` can skip re-emitting the same
    /// line as a duplicate, which `-std=c99 -Werror` (this project's C
    /// standard, see build.zig) does not tolerate even when the redeclared
    /// typedef is identical -- unlike the struct case, a plain typedef has no
    /// "forward-declare incomplete, complete it later" split to exploit, so
    /// the later emission must be suppressed outright rather than reshaped.
    /// Scalar aliases were already emitted by pass 0 and are skipped here.
    fn emitForwardDeclIfAlias(self: *Generator, tr: ir.TypeRef) anyerror!void {
        const td = switch (tr) {
            .named => |td| td,
            else => return,
        };
        const t = switch (td) {
            .typedef => |t| t,
            else => return,
        };
        const c_name = try self.prefixedCName(t.qualified_name);
        defer self.alloc.free(c_name);
        if (self.forward_decl_emitted.get(c_name) != null) return;
        if (self.scalar_typedef_emitted.get(c_name) != null) return;
        if (self.declaredByDependencyHeader(c_name)) return;

        switch (t.type_ref) {
            .sequence => |seq| try self.ensureSeqTypedef(seq.element.*),
            else => {
                try self.emitForwardDeclIfStruct(t.type_ref);
                try self.emitForwardDeclIfAlias(t.type_ref);
            },
        }

        const k = try self.alloc.dupe(u8, c_name);
        errdefer self.alloc.free(k);
        try self.forward_decl_emitted.put(self.alloc, k, {});

        try self.emitMemberDecl(t.type_ref, c_name, t.dimensions, "typedef ");
        try self.write("\n");
    }

    /// Pre-scan pass 2: forward-declare the callback struct of each listener
    /// interface; `emitInterface` defines it.
    fn scanItemsForListenerStructs(self: *Generator, items: []const ir.ModuleItem) !void {
        var any = false;
        for (items) |item| {
            switch (item) {
                .module => |m| try self.scanItemsForListenerStructs(m.items),
                .type_decl => |td| switch (td) {
                    .interface => |iface| if (isListenerInterface(iface)) {
                        const c_name = try self.prefixedCName(iface.qualified_name);
                        defer self.alloc.free(c_name);
                        try self.print("typedef struct {s} {s};\n", .{ c_name, c_name });
                        any = true;
                    },
                    else => {},
                },
                .const_ => {},
            }
        }
        if (any) try self.write("\n");
    }

    /// Emit the C callback struct for a listener interface.
    fn emitListenerStruct(self: *Generator, iface: *const ir.Interface) !void {
        const c_name = try self.prefixedCName(iface.qualified_name);
        defer self.alloc.free(c_name);

        var ops = std.ArrayListUnmanaged(ir.Operation).empty;
        defer ops.deinit(self.alloc);
        var attrs = std.ArrayListUnmanaged(ir.Attribute).empty;
        defer attrs.deinit(self.alloc);
        try self.collectInterfaceMembers(iface, &ops, &attrs);

        try self.print("/* IDL listener interface: {s} */\n", .{c_name});
        try self.print("struct {s} {{\n", .{c_name});
        try self.write("    void *listener_data;\n");
        for (ops.items) |op| try self.emitListenerCallbackField(&op);
        // Trailing (not right after listener_data — some backends build these
        // via positional aggregate init, e.g. C++'s `{this, &s_op1, ...}`; a
        // field inserted mid-struct would silently shift every subsequent
        // positional initializer). Optional: null for callers (C/C++/Zig)
        // that manage listener_data's lifetime themselves. A binding that
        // needs an explicit teardown hook (e.g. Java/JNI releasing a global
        // ref) sets this to a function that frees whatever listener_data
        // points to; the core calls it exactly once, right before the old
        // listener value is overwritten or the owning entity is destroyed —
        // covering explicit set_listener() replacement/clearing *and*
        // delete_contained_entities()'s per-child teardown, since the latter
        // already funnels through each child's own destructor.
        try self.write("    void (*release_listener_data)(void *listener_data);\n");
        // Also trailing, after release_listener_data for the same reason.
        // The application object this registration stands for, when that is
        // not listener_data: a middleware treats registrations with the same
        // non-null identity (or, when it is null, the same non-null
        // listener_data) as one listener. Set by bindings whose
        // listener_data is per registration (C++: an owning reference).
        try self.write("    void *listener_identity;\n");
        // Also trailing. Optional: when set, a callee that hands this
        // registration's listener_data back to a caller other than through a
        // callback (a get_listener) calls it first, and the caller then owns
        // that reference and drops it with release_listener_data. Lets a
        // binding recover its listener object from the callee without racing
        // a concurrent replacement that releases the registration.
        try self.write("    void (*retain_listener_data)(void *listener_data);\n");
        try self.write("};\n\n");
    }

    /// Emit one function-pointer field of a listener callback struct.
    /// All listener callbacks are void-returning; the trailing `void *listener_data`
    /// is appended so the runtime can pass the user context on each call.
    fn emitListenerCallbackField(self: *Generator, op: *const ir.Operation) !void {
        try self.print("    void (*{s})(", .{op.name});
        for (op.params, 0..) |p, i| {
            if (i > 0) try self.write(", ");
            const pt = try self.vtableParamC(p);
            defer self.alloc.free(pt);
            try self.print("{s}{s}{s}", .{ pt, ptrSep(pt), p.name });
        }
        if (op.params.len > 0) try self.write(", ");
        try self.write("void *listener_data);\n");
    }

    /// C type for an operation parameter respecting in/out/inout mode.
    fn vtableParamC(self: *Generator, p: ir.Parameter) ![]u8 {
        const base = try self.typeRefToC(p.type_ref);
        defer self.alloc.free(base);
        return switch (p.mode) {
            .in_ => switch (p.type_ref) {
                // A3: in string/wstring → const char * / const uint16_t *
                .string => self.alloc.dupe(u8, "const char *"),
                .wstring => self.alloc.dupe(u8, "const uint16_t *"),
                else => if (isCPrimitive(p.type_ref))
                    self.alloc.dupe(u8, base) // scalars: pass by value
                else
                    std.fmt.allocPrint(self.alloc, "const {s} *", .{base}), // structs: const pointer
            },
            .out, .inout => std.fmt.allocPrint(self.alloc, "{s} *", .{base}),
        };
    }

    /// True when a C type can be passed by value (scalar, enum, non-listener entity handle).
    /// Used to decide whether `in` params in function declarations use T vs const T*.
    /// Listener interfaces are intentionally NOT primitive — they're passed as const T* so
    /// callers can pass NULL to request the noop listener.
    fn isCPrimitive(tr: ir.TypeRef) bool {
        return switch (tr) {
            .base => true,
            .string, .wstring => true, // char* — already pointer-sized
            .named => |td| switch (td) {
                .typedef => |t| isCPrimitive(t.type_ref),
                .enum_, .bitmask, .bitset => true,
                // Non-listener entity interfaces: opaque handles passed by value.
                .interface => |iface| !isListenerInterface(iface),
                else => false, // struct, union, exception: pass by const pointer
            },
            else => false,
        };
    }

    /// Flatten inherited operations and attributes into `ops`/`attrs`.
    fn collectInterfaceMembers(
        self: *Generator,
        iface: *const ir.Interface,
        ops: *std.ArrayListUnmanaged(ir.Operation),
        attrs: *std.ArrayListUnmanaged(ir.Attribute),
    ) anyerror!void {
        for (iface.bases) |base| {
            if (base == .interface) try self.collectInterfaceMembers(base.interface, ops, attrs);
        }
        try ops.appendSlice(self.alloc, iface.operations);
        try attrs.appendSlice(self.alloc, iface.attributes);
    }

    // ── Const ─────────────────────────────────────────────────────────────────

    fn emitConst(self: *Generator, c: *const ir.Const) !void {
        const c_name = try self.prefixedCName(c.qualified_name);
        defer self.alloc.free(c_name);

        const c_type = try self.typeRefToC(c.type_ref);
        defer self.alloc.free(c_type);

        switch (c.value) {
            .enumerator => |name| {
                const e = resolveTypeRef(c.type_ref).named.enum_;
                const enum_name = try self.prefixedCName(e.qualified_name);
                defer self.alloc.free(enum_name);
                try self.print("#define {s} ({s}_{s})\n", .{ c_name, enum_name, name });
            },
            .integer => |v| try self.print(
                "#define {s} (({s}){f})\n",
                .{ c_name, c_type, interface.cIntegerLiteral(v) },
            ),
            .long_float => |v| {
                // C static storage requires an initializer list for this aggregate.
                try self.print("#define ZIDL_INIT_{s} {{{{{f}}}}}\n", .{ c_name, interface.binary128Octets(v) });
                try self.print("#define {s} (({s})ZIDL_INIT_{s})\n", .{ c_name, c_type, c_name });
            },
            .float => |v| try self.print(
                "#define {s} (({s}){f})\n",
                .{ c_name, c_type, interface.floatLiteral(v) },
            ),
            .boolean => |v| try self.print(
                "#define {s} ({s})\n",
                .{ c_name, if (v) "true" else "false" },
            ),
            .character => |ch| {
                if (std.ascii.isPrint(ch) and ch != '\'' and ch != '\\') {
                    try self.print("#define {s} ('{c}')\n", .{ c_name, ch });
                } else {
                    try self.print("#define {s} ((char)0x{X:0>2})\n", .{ c_name, ch });
                }
            },
            .string => |s| try self.print("#define {s} \"{s}\"\n", .{ c_name, s }),
            .wide_character => |wc| try self.print(
                "#define {s} ((uint16_t)0x{X:0>4})\n",
                .{ c_name, wc },
            ),
            .wide_string => try self.print(
                "/* {s}: wide string const — not directly representable in C */\n",
                .{c_name},
            ),
            .fixed_pt => |fp| try self.print(
                "/* {s}: fixed-point const {s} */\n",
                .{ c_name, fp },
            ),
        }
    }

    // ── Member declaration helper ─────────────────────────────────────────────

    /// Emit a single member/field declaration: `{indent}{c_type}[sep]{name}[dims];\n`.
    /// Uses `ptrSep` to omit the space when `c_type` ends with `'*'` so that
    /// pointer declarations follow the C convention `char *name` not `char * name`.
    ///
    /// Bounded strings emit a C array declarator: `char name[N+1]` / `uint16_t name[N+1]`
    /// rather than a pointer, per the OMG C language mapping (formal-99-07-35).
    fn emitMemberDecl(
        self: *Generator,
        type_ref: ir.TypeRef,
        name: []const u8,
        dims: []const u64,
        indent: []const u8,
    ) !void {
        // Bounded string / wstring → C fixed-length char array.
        switch (type_ref) {
            .string => |bound| if (bound) |n| {
                try self.print("{s}char {s}", .{ indent, name });
                for (dims) |d| try self.print("[{d}]", .{d});
                try self.print("[{d}];\n", .{n + 1});
                return;
            },
            .wstring => |bound| if (bound) |n| {
                try self.print("{s}uint16_t {s}", .{ indent, name });
                for (dims) |d| try self.print("[{d}]", .{d});
                try self.print("[{d}];\n", .{n + 1});
                return;
            },
            else => {},
        }

        const c_type = try self.typeRefToC(type_ref);
        defer self.alloc.free(c_type);

        try self.print("{s}{s}{s}{s}", .{ indent, c_type, ptrSep(c_type), name });
        for (dims) |d| {
            try self.print("[{d}]", .{d});
        }
        try self.write(";\n");
    }

    /// An `@external` member: a pointer to its value (IDL4 to C++ 1.0 Table
    /// C.5), NULL until set. A struct or union is named by its tag, so a
    /// type may point at itself or at one declared later.
    fn emitExternalMemberDecl(self: *Generator, type_ref: ir.TypeRef, name: []const u8, dims: []const u64, indent: []const u8) !void {
        const pointee: []u8 = switch (type_ref) {
            .string => |bound| if (bound != null) try self.alloc.dupe(u8, "char") else try self.typeRefToC(type_ref),
            .wstring => |bound| if (bound != null) try self.alloc.dupe(u8, "uint16_t") else try self.typeRefToC(type_ref),
            .named => |td| switch (td) {
                .struct_, .union_ => blk: {
                    const c = try self.prefixedCName(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(c);
                    break :blk try std.fmt.allocPrint(self.alloc, "struct {s}_s", .{c});
                },
                else => try self.typeRefToC(type_ref),
            },
            else => try self.typeRefToC(type_ref),
        };
        defer self.alloc.free(pointee);
        // A bounded string is a char array, one more dimension.
        const string_len: ?u64 = switch (type_ref) {
            .string, .wstring => |bound| if (bound) |n| n + 1 else null,
            else => null,
        };
        if (dims.len == 0 and string_len == null) {
            try self.print("{s}{s}{s}*{s};\n", .{ indent, pointee, ptrSep(pointee), name });
            return;
        }
        try self.print("{s}{s}{s}(*{s})", .{ indent, pointee, ptrSep(pointee), name });
        for (dims) |d| try self.print("[{d}]", .{d});
        if (string_len) |n| try self.print("[{d}]", .{n});
        try self.write(";\n");
    }

    // ── Type-ref → C type string ──────────────────────────────────────────────

    /// Convert a `TypeRef` to its C type expression string.
    /// Caller owns the returned slice.
    fn typeRefToC(self: *Generator, tr: ir.TypeRef) ![]u8 {
        return cTypeName(self.alloc, self.opts.type_prefix, tr);
    }

    /// Return the deduplication key for a sequence element type.
    /// This is also the base for the sequence typedef name (`key + "_seq"`).
    /// Caller owns the returned slice.
    fn seqElemKey(self: *Generator, elem: ir.TypeRef) ![]u8 {
        return seqElemKeyC(self.alloc, self.opts.type_prefix, elem);
    }

    /// Return the prefixed flat C name for a qualified IDL name.
    /// Combines `cNameFromQualified` with `opts.type_prefix`.
    /// Caller owns the returned slice.
    fn prefixedCName(self: *Generator, qname: []const u8) ![]u8 {
        return interface.prefixedCNameFromQualified(self.alloc, qname, self.opts.type_prefix);
    }
};

// ── Static helpers ────────────────────────────────────────────────────────────

/// The C spelling of `tr` as a value (a struct member, a result, the target
/// of an `out` pointer). Shared with the C++ binding, which declares C locals
/// of these types. Caller owns the returned slice.
pub fn cTypeName(alloc: std.mem.Allocator, type_prefix: []const u8, tr: ir.TypeRef) ![]u8 {
    return switch (tr) {
        .base => |b| alloc.dupe(u8, baseToCType(b)),
        .named => |td| interface.prefixedCNameFromQualified(alloc, ir.typeDeclQualifiedName(td), type_prefix),
        .sequence => |seq| blk: {
            const key = try seqElemKeyC(alloc, type_prefix, seq.element.*);
            defer alloc.free(key);
            break :blk std.fmt.allocPrint(alloc, "{s}_seq", .{key});
        },
        .string => alloc.dupe(u8, "char *"),
        .wstring => alloc.dupe(u8, "uint16_t *"),
        .fixed_pt => alloc.dupe(u8, "double"),
        .map => seqElemKeyC(alloc, type_prefix, tr),
    };
}

/// Deduplication key for a sequence element type, and the base of the
/// sequence typedef name (`key ++ "_seq"`). Shared by the header and `_cdr.c`
/// generators so both spell nested sequence types the same way.
fn seqElemKeyC(alloc: std.mem.Allocator, type_prefix: []const u8, elem: ir.TypeRef) anyerror![]u8 {
    return switch (elem) {
        .base => |b| alloc.dupe(u8, baseToSeqKey(b)),
        .named => |td| interface.prefixedCNameFromQualified(alloc, ir.typeDeclQualifiedName(td), type_prefix),
        .sequence => |seq| blk: {
            const inner = try seqElemKeyC(alloc, type_prefix, seq.element.*);
            defer alloc.free(inner);
            break :blk std.fmt.allocPrint(alloc, "{s}_seq", .{inner});
        },
        // Bounded strings are stored inline (`char[N + 1]`), like bounded
        // string struct fields, so they get their own sequence type.
        .string => |b| if (b) |n| std.fmt.allocPrint(alloc, "string{d}", .{n}) else alloc.dupe(u8, "string"),
        .wstring => |b| if (b) |n| std.fmt.allocPrint(alloc, "wstring{d}", .{n}) else alloc.dupe(u8, "wstring"),
        .fixed_pt => alloc.dupe(u8, "fixed_pt"),
        .map => |m| blk: {
            const key = try seqElemKeyC(alloc, type_prefix, m.key.*);
            defer alloc.free(key);
            const value = try seqElemKeyC(alloc, type_prefix, m.value.*);
            defer alloc.free(value);
            // A closing map marker distinguishes map<K, sequence<V>> from
            // sequence<map<K, V>> when recursive collection names are composed.
            break :blk std.fmt.allocPrint(alloc, "zidl_map_{s}_{s}_map", .{ key, value });
        },
    };
}

/// Whether a named alias carries C array storage (which cannot be assigned).
fn typeRefIsArrayBacked(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string => |b| b != null,
        .wstring => |b| b != null,
        .named => |td| switch (td) {
            .typedef => |t| t.dimensions.len > 0 or typeRefIsArrayBacked(t.type_ref),
            else => false,
        },
        else => false,
    };
}

/// Primitive-only initial C map slice.
fn mapKeySupported(tr: ir.TypeRef) bool {
    return switch (cdr_skip.resolveAlias(tr)) {
        .string, .wstring => true,
        .named => |td| td == .enum_ or td == .bitmask,
        else => primitiveMapKey(tr),
    };
}

fn mapValueSupported(tr: ir.TypeRef, depth: usize) bool {
    var path: [64]?usize = @splat(null);
    return mapValueSupportedPath(tr, depth, &path);
}

fn mapValueSupportedPath(tr: ir.TypeRef, depth: usize, path: *[64]?usize) bool {
    if (depth >= path.len) return false;
    path[depth] = null;
    if (tr == .named) {
        const address = switch (tr.named) {
            inline else => |p| @intFromPtr(p),
        };
        for (path[0..depth]) |ancestor| if (ancestor == address) return true;
        path[depth] = address;
    }
    return switch (tr) {
        .base => primitiveMapValue(tr),
        .string, .wstring, .fixed_pt => true,
        .sequence => |q| mapValueSupportedPath(q.element.*, depth + 1, path),
        .map => |m| mapKeySupported(m.key.*) and mapValueSupportedPath(m.value.*, depth + 1, path),
        .named => |td| switch (td) {
            .typedef => |t| mapValueSupportedPath(t.type_ref, depth + 1, path),
            .enum_, .bitmask => true,
            .struct_ => |v| blk: {
                if (v.base) |base| if (!mapValueSupportedPath(.{ .named = base }, depth + 1, path)) break :blk false;
                for (v.members) |m| if (!mapValueSupportedPath(m.type_ref, depth + 1, path)) break :blk false;
                break :blk true;
            },
            .union_ => |u| blk: {
                for (u.cases) |c| if (!mapValueSupportedPath(c.type_ref, depth + 1, path)) break :blk false;
                break :blk true;
            },
            else => false,
        },
    };
}

fn primitiveMapValue(tr: ir.TypeRef) bool {
    return switch (cdr_skip.resolveAlias(tr)) {
        .base => |b| b != .any and b != .object and b != .value_base,
        else => false,
    };
}

fn primitiveMapKey(tr: ir.TypeRef) bool {
    return switch (cdr_skip.resolveAlias(tr)) {
        .base => |b| switch (b) {
            .float, .double, .long_double, .any, .object, .value_base => false,
            else => true,
        },
        else => false,
    };
}

/// Bound of a bounded string / wstring element (through aliases), if any.
fn boundedStringElem(tr: ir.TypeRef) ?struct { n: u64, wide: bool } {
    return switch (cdr_skip.resolveAlias(tr)) {
        .string => |b| if (b) |n| .{ .n = n, .wide = false } else null,
        .wstring => |b| if (b) |n| .{ .n = n, .wide = true } else null,
        else => null,
    };
}

/// Recursively unwrap typedef chains to the underlying base or enum TypeRef.
/// Array typedefs (dimensions.len > 0) are not unwrapped.
fn resolveTypeRef(tr: ir.TypeRef) ir.TypeRef {
    var current = tr;
    while (true) {
        switch (current) {
            .named => |td| switch (td) {
                .typedef => |t| if (t.dimensions.len == 0) {
                    current = t.type_ref;
                    continue;
                },
                else => {},
            },
            else => {},
        }
        return current;
    }
}

/// Returns true if a union case is the `default:` arm.
/// EMHEADER LC value (0–3) for a fixed-size scalar type, or null for LC=4.
fn lcForCTypeRef(type_ref: ir.TypeRef, dimensions: []const u64) ?u2 {
    if (dimensions.len > 0) return null;
    return switch (resolveTypeRef(type_ref)) {
        .base => |b| switch (b) {
            .boolean, .octet, .char, .int8, .uint8 => 0,
            .short, .int16, .unsigned_short, .uint16, .wchar => 1,
            .long, .int32, .unsigned_long, .uint32, .float => 2,
            .long_long, .int64, .unsigned_long_long, .uint64, .double => 3,
            else => null,
        },
        .named => |td| switch (td) {
            .enum_ => |e| cdr_skip.enumLengthCode(e.annotations.bit_bound),
            else => null,
        },
        else => null,
    };
}

/// Resolved XTypes ID; index supports manually constructed IR.
fn memberIdAtC(m: ir.StructMember, idx: usize) u32 {
    return m.annotations.memberId(@intCast(idx));
}

/// Returns the sequential index of `s.members[target_idx]` among optional
/// members (0, 1, 2, …).  Used as the bit position in `_present`; distinct
/// from the XTYPES `@id` value which is used only for EMHEADER member IDs.
fn optBitIdxForMember(s: ir.Struct, target_idx: usize) u32 {
    var count: u32 = 0;
    for (s.members[0..target_idx]) |m| {
        if (hasPresentBit(m)) count += 1;
    }
    return count;
}

/// Whether struct member `m` has a bit in `_present`: an optional member,
/// unless it is external, which is absent when NULL (IDL4 to C++ 1.0 Table
/// D.5: external and optional maps as external).
fn hasPresentBit(m: ir.StructMember) bool {
    return m.annotations.is_optional and !m.annotations.is_external;
}

/// Whether struct member or union case `m` owns heap memory its `_free`
/// releases. An external one always does; deciding it first also keeps
/// these checks from following a type that contains itself.
fn memberOwnsHeap(m: anytype) bool {
    return m.annotations.is_external or typeRefHasSequence(m.type_ref);
}

/// Re-escape a decoded string value for embedding in a C/C++ string literal.
fn escapeStringC(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(alloc, "\\\\"),
            '"' => try buf.appendSlice(alloc, "\\\""),
            '\n' => try buf.appendSlice(alloc, "\\n"),
            '\r' => try buf.appendSlice(alloc, "\\r"),
            '\t' => try buf.appendSlice(alloc, "\\t"),
            0 => try buf.appendSlice(alloc, "\\000"),
            else => if (c >= 0x20 and c <= 0x7e) {
                try buf.append(alloc, c);
            } else {
                // Octal escapes (\OOO) instead of \xHH: C/C++ \x is greedy
                // and would consume any following hex digit as part of the
                // escape, silently producing the wrong character.
                var tmp: [4]u8 = undefined;
                const oct = std.fmt.bufPrint(&tmp, "\\{o:0>3}", .{c}) catch unreachable;
                try buf.appendSlice(alloc, oct);
            },
        }
    }
    return buf.toOwnedSlice(alloc);
}

fn typeDeclHasKeyC(td: ir.TypeDecl) bool {
    return switch (td) {
        .struct_ => |s| structHasKeyC(s),
        else => false,
    };
}

fn structHasKeyC(s: *const ir.Struct) bool {
    return memo.of(structHasKeyCUncached, s);
}

fn structHasKeyCUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        if (typeDeclHasKeyC(base)) return true;
    }
    for (s.members) |m| {
        if (m.annotations.is_key) return true;
    }
    return false;
}

fn itemsHaveConstructors(items: []const ir.ModuleItem) bool {
    for (items) |item| {
        switch (item) {
            .type_decl => |td| switch (td) {
                .interface => |i| if (i.constructors.len > 0) return true,
                else => {},
            },
            .module => |m| if (itemsHaveConstructors(m.items)) return true,
            else => {},
        }
    }
    return false;
}

/// Standalone containers that can hand ownership to C callers have a
/// generated `Name_free` function.
fn typedefHasStandaloneFree(t: *const ir.Typedef) bool {
    return t.dimensions.len == 0 and switch (t.type_ref) {
        .sequence => |seq| seq.bound == null or switch (ir.resolveAlias(seq.element.*)) {
            .base => |base| base == .long_double,
            else => false,
        },
        .map => true,
        else => false,
    };
}

fn structHasSequenceFields(s: *const ir.Struct) bool {
    return memo.of(structHasSequenceFieldsUncached, s);
}

fn structHasSequenceFieldsUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        switch (base) {
            .struct_ => |bs| if (structHasSequenceFields(bs)) return true,
            else => {},
        }
    }
    for (s.members) |m| {
        if (memberOwnsHeap(m)) return true;
    }
    return false;
}

/// Whether struct view types are generated: `--generate-views` with codecs
/// and `_free` functions, which a view's owned members rely on.
fn viewsEnabledC(opts: interface.Options) bool {
    return opts.generate_views and !opts.no_typesupport and !opts.c_no_free;
}

/// Whether a value of `tr` owns heap memory, so its C type has a `_free`.
pub fn typeRefHasSequence(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string => |b| b == null,
        .wstring => |b| b == null,
        .sequence, .map => true,
        .named => |td| switch (td) {
            // Whether the typedef is itself an array (t.dimensions.len > 0)
            // doesn't change whether its *element* type owns heap memory --
            // an array of unbounded strings still needs each element freed,
            // it just needs a loop to do it (emitFreeArrayElementsGeneral),
            // not a reason to skip generating a _free() at all.
            .typedef => |t| typeRefHasSequence(t.type_ref),
            .struct_ => |s| structHasSequenceFields(s),
            .union_ => |u| unionHasSequenceFields(u),
            else => false,
        },
        else => false,
    };
}

/// True if any of `u`'s cases owns heap memory (an unbounded string/wstring,
/// a sequence, or a nested struct/union that itself does) -- the union
/// equivalent of `structHasSequenceFields`. Found missing during review
/// (Greptile, PR #38): without this, a struct member typed as a named union
/// was invisible to `typeRefHasSequence`, so a union case's owned content
/// was never freed by anything -- not `_free()` gating, not `emitUnionFree`
/// (which didn't exist at all before this fix either, for any consumer, not
/// just struct members). Confirmed via direct inspection, not just the
/// review comment: `emitUnionFns` (serialize/deserialize) never emitted a
/// `_free` function for any union, and `typeRefHasSequence`'s `.named`
/// switch had no `.union_` arm at all.
fn unionHasSequenceFields(u: *const ir.Union) bool {
    return memo.of(unionHasSequenceFieldsUncached, u);
}

fn unionHasSequenceFieldsUncached(u: *const ir.Union) bool {
    for (u.cases) |cas| {
        if (memberOwnsHeap(cas)) return true;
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

fn structHasOptional(s: *const ir.Struct) bool {
    return memo.of(structHasOptionalUncached, s);
}

fn structHasOptionalUncached(s: *const ir.Struct) bool {
    for (s.members) |m| {
        if (m.annotations.is_optional) return true;
    }
    return false;
}

/// A member's default: its `@default`, else for a non-optional enum member
/// the enum's default literal (XTypes 1.3 Table 9, §7.3.1.2.1.10) when its
/// value is not the zero a zeroed struct already holds.
fn memberDefault(m: ir.StructMember) ?ir.AnnotationParamValue {
    if (m.annotations.default_value) |dv| return dv;
    if (m.annotations.is_optional or m.annotations.is_external or m.dimensions.len > 0) return null;
    if (cdr_skip.arrayTypedefOf(m.type_ref) != null) return null;
    const resolved = cdr_skip.resolveAlias(m.type_ref);
    if (resolved != .named or resolved.named != .enum_) return null;
    const def = resolved.named.enum_.defaultEnumerator() orelse return null;
    return if (def.value != 0) .{ .scoped_name = def.name } else null;
}

/// An enum's default literal when it isn't the zero a fresh value holds.
/// How a C view has member `m` (`cdr_skip.viewKind`): a string it cuts
/// under `@try_construct(TRIM)` is its own copy, as the view can't end the
/// data's string where it cuts it.
fn viewKindOf(m: ir.StructMember) cdr_skip.ViewKind {
    const kind = cdr_skip.viewKind(m.type_ref, m.dimensions);
    return if (kind == .string and m.annotations.try_construct == .trim) .owned else kind;
}

fn enumDefaultLiteral(e: *const ir.Enum) ?[]const u8 {
    const def = e.defaultEnumerator() orelse return null;
    return if (def.value != 0) def.name else null;
}

/// An enum, through typedefs and arrays, whose default literal isn't zero.
fn typeRefHasEnumDefault(tr: ir.TypeRef) bool {
    return switch (tr) {
        .named => |td| switch (td) {
            .enum_ => |e| enumDefaultLiteral(e) != null,
            .typedef => |t| typeRefHasEnumDefault(t.type_ref),
            else => false,
        },
        else => false,
    };
}

/// A member whose default is set element by element or by a nested struct's
/// helper: a struct with defaults, or a non-optional array of enums with a
/// non-zero default literal (a scalar enum's is `memberDefault`).
fn memberHasNestedDefault(m: ir.StructMember) bool {
    if (m.annotations.is_external) return false;
    if (typeRefHasStructDefault(m.type_ref)) return true;
    if (m.annotations.is_optional or memberDefault(m) != null) return false;
    return (m.dimensions.len > 0 or cdr_skip.arrayTypedefOf(m.type_ref) != null) and typeRefHasEnumDefault(m.type_ref);
}

fn structHasDefault(s: *const ir.Struct) bool {
    return memo.of(structHasDefaultUncached, s);
}

fn structHasDefaultUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        switch (base) {
            .struct_ => |bs| if (structHasDefault(bs)) return true,
            else => {},
        }
    }
    for (s.members) |m| {
        if (memberDefault(m) != null) return true;
        if (memberHasNestedDefault(m)) return true;
    }
    return false;
}

fn typeRefHasStructDefault(tr: ir.TypeRef) bool {
    return switch (tr) {
        .named => |td| switch (td) {
            .struct_ => |s| structHasDefault(s),
            .typedef => |t| typeRefHasStructDefault(t.type_ref),
            else => false,
        },
        else => false,
    };
}

fn structHasOwnedFields(s: *const ir.Struct) bool {
    return memo.of(structHasOwnedFieldsUncached, s);
}

fn structHasOwnedFieldsUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        switch (base) {
            .struct_ => |bs| if (structHasOwnedFields(bs)) return true,
            else => {},
        }
    }
    for (s.members) |m| {
        if (m.annotations.is_external or typeRefHasOwnedFields(m.type_ref)) return true;
    }
    return false;
}

fn typeRefHasOwnedFields(tr: ir.TypeRef) bool {
    return switch (tr) {
        .string => |bound| bound == null,
        .wstring => |bound| bound == null,
        .sequence => |seq| seq.bound == null,
        .map => true,
        .named => |td| switch (td) {
            .struct_ => |s| structHasOwnedFields(s),
            .typedef => |t| typeRefHasOwnedFields(t.type_ref),
            else => false,
        },
        else => false,
    };
}

fn structHasStringDefault(s: *const ir.Struct) bool {
    return memo.of(structHasStringDefaultUncached, s);
}

fn structHasStringDefaultUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        switch (base) {
            .struct_ => |bs| if (structHasStringDefault(bs)) return true,
            else => {},
        }
    }
    for (s.members) |m| {
        if (m.annotations.default_value) |dv| {
            switch (dv) {
                .string => return true,
                else => {},
            }
        }
        if (!m.annotations.is_external and typeRefHasStringDefault(m.type_ref)) return true;
    }
    return false;
}

fn typeRefHasStringDefault(tr: ir.TypeRef) bool {
    return switch (tr) {
        .named => |td| switch (td) {
            .struct_ => |s| structHasStringDefault(s),
            .typedef => |t| typeRefHasStringDefault(t.type_ref),
            else => false,
        },
        else => false,
    };
}

fn structHasNonOptionalStringDefault(s: *const ir.Struct) bool {
    return memo.of(structHasNonOptionalStringDefaultUncached, s);
}

fn structHasNonOptionalStringDefaultUncached(s: *const ir.Struct) bool {
    if (s.base) |base| {
        switch (base) {
            .struct_ => |bs| if (structHasNonOptionalStringDefault(bs)) return true,
            else => {},
        }
    }
    for (s.members) |m| {
        if (!m.annotations.is_optional) {
            if (m.annotations.default_value) |dv| {
                switch (dv) {
                    .string => return true,
                    else => {},
                }
            }
        }
        if (!m.annotations.is_external and typeRefHasNonOptionalStringDefault(m.type_ref)) return true;
    }
    return false;
}

fn typeRefHasNonOptionalStringDefault(tr: ir.TypeRef) bool {
    return switch (tr) {
        .named => |td| switch (td) {
            .struct_ => |s| structHasNonOptionalStringDefault(s),
            .typedef => |t| typeRefHasNonOptionalStringDefault(t.type_ref),
            else => false,
        },
        else => false,
    };
}

fn bitsetCStorageSuffix(bs: *const ir.Bitset) []const u8 {
    const total = bs.totalBits();
    return if (total <= 8) "u8" else if (total <= 16) "u16" else if (total <= 32) "u32" else "u64";
}

fn bitsetCStorageType(bs: *const ir.Bitset) []const u8 {
    const total = bs.totalBits();
    return if (total <= 8) "uint8_t" else if (total <= 16) "uint16_t" else if (total <= 32) "uint32_t" else "uint64_t";
}

fn baseToCType(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .float => "float",
        .double => "double",
        .long_double => "ZidlFloat128",
        .short => "int16_t",
        .long => "int32_t",
        .long_long => "int64_t",
        .unsigned_short => "uint16_t",
        .unsigned_long => "uint32_t",
        .unsigned_long_long => "uint64_t",
        .char => "char",
        .wchar => "uint16_t",
        .boolean => "bool",
        .octet => "uint8_t",
        .int8 => "int8_t",
        .uint8 => "uint8_t",
        .int16 => "int16_t",
        .int32 => "int32_t",
        .int64 => "int64_t",
        .uint16 => "uint16_t",
        .uint32 => "uint32_t",
        .uint64 => "uint64_t",
        .any => "void *",
        .object => "void *",
        .value_base => "void *",
    };
}

/// A clean identifier fragment for a base type, used when constructing
/// sequence typedef names (e.g. `"int32_t"` → `"int32_t_seq"`).
fn baseToSeqKey(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .float => "float",
        .double => "double",
        .long_double => "long_double",
        .short => "int16_t",
        .long => "int32_t",
        .long_long => "int64_t",
        .unsigned_short => "uint16_t",
        .unsigned_long => "uint32_t",
        .unsigned_long_long => "uint64_t",
        .char => "char",
        .wchar => "wchar",
        .boolean => "bool",
        .octet => "uint8_t",
        .int8 => "int8_t",
        .uint8 => "uint8_t",
        .int16 => "int16_t",
        .int32 => "int32_t",
        .int64 => "int64_t",
        .uint16 => "uint16_t",
        .uint32 => "uint32_t",
        .uint64 => "uint64_t",
        .any, .object, .value_base => "void_ptr",
    };
}

fn bitmaskStorageType(annotations: ir.EnumAnnotations) []const u8 {
    const bound = annotations.bit_bound orelse 32;
    return if (bound <= 8) "uint8_t" else if (bound <= 16) "uint16_t" else if (bound <= 32) "uint32_t" else "uint64_t";
}

/// Return `""` when `c_type` ends with `'*'` (pointer type), otherwise `" "`.
/// Used to produce idiomatic C declarations: `char *name` not `char * name`.
/// `@callback` interfaces are user-implemented callbacks (DataReaderListener,
/// DataWriterListener, etc.). All others are entity interfaces implemented by
/// the provider (DataWriter, DataReader, etc.).
fn isListenerInterface(iface: *const ir.Interface) bool {
    return ir.isCallbackInterface(iface);
}

fn ptrSep(c_type: []const u8) []const u8 {
    return if (c_type.len > 0 and c_type[c_type.len - 1] == '*') "" else " ";
}

// ── CDR source generation ─────────────────────────────────────────────────────

/// Generate C serializers, bounded readers and key helpers using zidl_cdr.h.
pub fn generateCdrSource(
    alloc: std.mem.Allocator,
    spec: *const ir.Spec,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    if (itemsHaveMaps(spec.items) and opts.generate_interfaces) return error.UnsupportedCMapBindings;

    if (!opts.no_typesupport) try @import("codec_validation.zig").validateWithOptions(alloc, spec, .{ .reject_long_double = false });
    var gen = CdrGenerator{
        .alloc = alloc,
        .opts = opts,
        .out = out,
    };
    try gen.emitSource(spec);
}

const CdrGenerator = struct {
    /// Nesting depth of the collection whose element code is being emitted;
    /// suffixes loop locals so nested loops never shadow (see cdr_skip.collName).
    coll_depth: u32 = 0,
    reader_window_id: usize = 0,
    canonical_key: bool = false,
    wire_key: bool = false,
    /// Decoding a view type: a base type's fields are reached through its
    /// view (`openWireField`).
    view_owner: bool = false,
    /// Serializing a builder type: members are written as the builder has
    /// them (`emitStructMemberWrite`), and a base type's fields are reached
    /// through its builder.
    builder_owner: bool = false,
    alloc: std.mem.Allocator,
    opts: interface.Options,
    out: *std.ArrayList(u8),
    /// Indentation depth within a function body.
    /// 1 = function body (4 sp), 2 = one block deep (8 sp), 3 = two deep (12 sp).
    indent_depth: u32 = 1,

    /// When non-null, emitRcCheck / emitReturnRc emit goto instead of return.
    /// Used in _compute_key_hash_from_cdr_key_only to ensure all exit paths
    /// free heap-allocated key fields before returning, and by
    /// `emitContainedRead` to catch a value its reader can't construct.
    goto_label: ?[]const u8 = null,
    /// The next skip checks its sequence's or map's own bound
    /// (`cdr_skip.preflightSequence`).
    skip_checks_bound: bool = false,
    /// The next string, sequence or map read is `@try_construct(TRIM)`.
    tc_trim: bool = false,
    tc_count: usize = 0,

    pub fn write(self: *CdrGenerator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }

    pub fn print(self: *CdrGenerator, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    pub fn ind(self: *CdrGenerator) []const u8 {
        return switch (self.indent_depth) {
            1 => "    ",
            2 => "        ",
            3 => "            ",
            else => "                ",
        };
    }

    pub fn writeI(self: *CdrGenerator, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, self.ind());
        try self.out.appendSlice(self.alloc, s);
    }

    pub fn printI(self: *CdrGenerator, comptime fmt: []const u8, args: anytype) !void {
        try self.out.appendSlice(self.alloc, self.ind());
        const s = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(s);
        try self.out.appendSlice(self.alloc, s);
    }

    fn emitSource(self: *CdrGenerator, spec: *const ir.Spec) !void {
        try self.print(
            "/* Generated by zidl from {s}.idl — DO NOT EDIT */\n\n",
            .{self.opts.input_stem},
        );
        try self.print("#include \"{s}.h\"\n", .{self.opts.input_stem});
        try self.write("#include \"zidl_cdr.h\"\n");
        if (self.opts.generate_interfaces and itemsHaveConstructors(spec.items)) {
            try self.write("#include \"zidl_allocator.h\"\n");
        }
        try self.write("#include <string.h>\n");
        if (self.opts.generate_interfaces and itemsHaveConstructors(spec.items)) {
            try self.write("#include \"zidl_allocator.h\"\n");
        }
        try self.write("\n");
        try self.emitItems(spec.items);
    }

    fn emitItems(self: *CdrGenerator, items: []const ir.ModuleItem) anyerror!void {
        for (items) |item| {
            switch (item) {
                .module => |m| try self.emitItems(m.items),
                .type_decl => |td| try self.emitTypeDecl(td),
                .const_ => {},
            }
        }
    }

    fn emitTypeDecl(self: *CdrGenerator, td: ir.TypeDecl) !void {
        switch (td) {
            .struct_ => |s| try self.emitStructAll(s),
            .exception => |e| try self.emitStructAll(e.as_struct),
            .union_ => |u| {
                try self.emitUnionFns(u);
                if (unionHasSequenceFields(u) and !self.opts.c_no_free) try self.emitUnionFree(u);
            },
            .typedef => |t| if (typedefHasStandaloneFree(t) and !self.opts.c_no_free) try self.emitSeqTypedefFree(t),
            else => {},
        }
    }

    /// Emit `void <CName>_free(<CName> *v)` for a standalone container typedef --
    /// the definition matching the declaration `Generator.emitTypedef` writes
    /// into the header. Frees heap-owning elements, then the buffer, honouring
    /// `_release` like any other sequence field.
    fn emitSeqTypedefFree(self: *CdrGenerator, t: *const ir.Typedef) !void {
        const c_name = try self.prefixedCName(t.qualified_name);
        defer self.alloc.free(c_name);
        try self.print("void {s}_free({s} *v) {{\n", .{ c_name, c_name });
        try self.emitFreeTypeRefGeneral(t.type_ref, "(*v)", 0);
        try self.write("}\n\n");
    }

    // ── Struct / Exception ────────────────────────────────────────────────────

    fn emitMutableStructWrite(self: *CdrGenerator, s: *const ir.Struct, key_only: bool) anyerror!void {
        const wire_fields = try canonical.wireFields(self.alloc, s, key_only);
        defer self.alloc.free(wire_fields);
        const previous = self.wire_key;
        self.wire_key = key_only;
        defer self.wire_key = previous;
        // @mutable: a DHEADER and EMHEADERs in XCDR2, a parameter list in XCDR1.
        try self.writeI("size_t _dh;\n");
        try self.writeI("_rc = zidl_cdr_begin_mutable_write(_w, &_dh);\n");
        try self.writeI("if (_rc) return _rc;\n");
        for (wire_fields) |field| {
            const m = field.member.*;
            const idx = field.index;
            try self.openWireField(field, true, true);
            const member_id: u32 = memberIdAtC(m, idx);
            const mu: u8 = if (m.annotations.wireMustUnderstand()) 1 else 0;
            const lc: u8 = lcForCTypeRef(m.type_ref, m.dimensions) orelse 4;
            const access = try self.memberWriteAccess(m);
            defer self.alloc.free(access);
            if (m.annotations.is_optional) {
                // @mutable + @optional: an absent member has no member header.
                const present = try self.presentCond(field.owner.*, m, idx);
                defer self.alloc.free(present);
                try self.printI("if ({s}) {{\n", .{present});
                self.indent_depth += 1;
            }
            try cdr_skip.emitMemberWrite(self, idx, member_id, mu, lc, m, access);
            if (m.annotations.is_optional) {
                self.indent_depth -= 1;
                if (self.builderReserves(m)) {
                    try self.printI("}} else memset(&{s}, 0, sizeof {s});\n", .{ access, access });
                } else try self.writeI("}\n");
            }
            try self.closeWireField(field, true);
        }
        try self.writeI("_rc = zidl_cdr_end_mutable_write(_w, _dh); if (_rc) return _rc;\n");
    }

    fn openWireField(self: *CdrGenerator, field: canonical.Field, read_only: bool, scope: bool) !void {
        if (field.base_depth == 0) return;
        if (scope) {
            try self.writeI("{\n");
            self.indent_depth += 1;
        }
        const name = try self.prefixedCName(field.owner_name);
        defer self.alloc.free(name);
        const view: []const u8 = if (self.view_owner) "View" else if (self.builder_owner) "Builder" else "";
        const qualifier: []const u8 = if (read_only and !self.builder_owner) "const " else "";
        var path = std.ArrayList(u8).empty;
        defer path.deinit(self.alloc);
        try path.appendSlice(self.alloc, "_v->");
        for (0..field.base_depth) |i| try path.appendSlice(self.alloc, if (i == 0) "_base" else "._base");
        try self.printI("{s}{s}{s} *_base_value = &{s};\n", .{ qualifier, name, view, path.items });
        try self.printI("{s}{s}{s} *_v = _base_value;\n", .{ qualifier, name, view });
    }

    fn closeWireField(self: *CdrGenerator, field: canonical.Field, scope: bool) !void {
        if (field.base_depth == 0 or !scope) return;
        self.indent_depth -= 1;
        try self.writeI("}\n");
    }

    /// Whether a member the writer's data leaves out needs a statement to take
    /// its default (XTypes 1.3 §7.2.4.4.8, Table 19): an optional one is
    /// absent, as the decoder clears `_present` first, and others hold zero,
    /// which is their default unless `memberDefault`, an enum array's literal
    /// or a nested struct's says otherwise.
    fn absentNeedsDefault(field: canonical.Field, view: bool) bool {
        const m = field.member.*;
        if (view) return viewMemberHasDefault(m);
        if (m.annotations.is_optional) return false;
        if (m.annotations.is_external) return true;
        if (memberDefault(m) != null) return true;
        return memberHasNestedDefault(m);
    }

    /// `absentNeedsDefault` for a view's member: a nested struct is a view
    /// of its own, and a string borrows, so its default is a static literal.
    fn viewMemberHasDefault(m: ir.StructMember) bool {
        if (m.annotations.is_optional) return false;
        return switch (viewKindOf(m)) {
            .struct_view => viewStructHasDefault(cdr_skip.resolveAlias(m.type_ref).named.struct_),
            .string => if (viewDefault(m)) |dv| dv == .string else false,
            .primitives => false,
            .owned => memberDefault(m) != null or memberHasNestedDefault(m),
        };
    }

    fn viewStructHasDefault(s: *const ir.Struct) bool {
        if (s.base) |base| switch (base) {
            .struct_ => |parent| if (viewStructHasDefault(parent)) return true,
            else => {},
        };
        for (s.members) |m| if (viewMemberHasDefault(m)) return true;
        return false;
    }

    /// A view member's default as a value: one naming a constant is the
    /// constant's (`emitMemberDefaultAssign`).
    fn viewDefault(m: ir.StructMember) ?ir.AnnotationParamValue {
        const dv = memberDefault(m) orelse return null;
        return if (dv == .scoped_name) m.annotations.default_constant orelse dv else dv;
    }

    fn anyAbsentDefault(wire_fields: []const canonical.Field, view: bool) bool {
        for (wire_fields) |field| if (absentNeedsDefault(field, view)) return true;
        return false;
    }

    /// Sets an absent member to its default. The struct is zeroed or holds
    /// its `_default` values, so a string default replaces NULL or itself.
    fn emitAbsentDefault(self: *CdrGenerator, field: canonical.Field, view: bool) !void {
        if (view) return self.emitViewAbsentDefault(field);
        const m = field.member.*;
        try self.openWireField(field, false, true);
        if (memberDefault(m)) |dv| {
            try self.emitMemberDefaultAssign(field.owner, m, field.index, dv, false);
        } else if (m.annotations.is_external) {
            const ptr = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
            defer self.alloc.free(ptr);
            try self.emitAllocExternal(ptr);
        } else {
            const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
            defer self.alloc.free(lval);
            try self.emitNestedStructApplyDefaults(lval, m.type_ref, m.dimensions, 0);
        }
        try self.closeWireField(field, true);
    }

    /// `emitAbsentDefault` in a view, which starts zeroed: a nested view's
    /// members take theirs in place, through `_v` rebound to it.
    fn emitViewAbsentDefault(self: *CdrGenerator, field: canonical.Field) anyerror!void {
        const m = field.member.*;
        try self.openWireField(field, false, true);
        switch (viewKindOf(m)) {
            .struct_view => {
                const nested = cdr_skip.resolveAlias(m.type_ref).named.struct_;
                const nested_c = try self.prefixedCName(cdr_skip.viewStructQname(m.type_ref));
                defer self.alloc.free(nested_c);
                try self.printI("{{ {s}View *const _vn = &_v->{s};\n", .{ nested_c, m.name });
                self.indent_depth += 1;
                try self.printI("{s}View *_v = _vn;\n", .{nested_c});
                const fields = try canonical.wireFields(self.alloc, nested, false);
                defer self.alloc.free(fields);
                for (fields) |f| if (viewMemberHasDefault(f.member.*)) try self.emitViewAbsentDefault(f);
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            .string => {
                const esc = try escapeStringC(self.alloc, viewDefault(m).?.string);
                defer self.alloc.free(esc);
                try self.printI("_v->{s} = \"{s}\";\n", .{ m.name, esc });
            },
            .primitives => {},
            .owned => if (memberDefault(m)) |dv| {
                try self.emitMemberDefaultAssign(field.owner, m, field.index, dv, false);
            } else {
                const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
                defer self.alloc.free(lval);
                try self.emitNestedStructApplyDefaults(lval, m.type_ref, m.dimensions, 0);
            },
        }
        try self.closeWireField(field, true);
    }

    /// Before an appendable struct's member: the writer's data may end here
    /// (the DHEADER's frame in XCDR2; in XCDR1 the parameter's or payload's),
    /// leaving this member and those after it absent.
    fn emitFrameEndCheck(self: *CdrGenerator, k: usize, defaults: bool) !void {
        if (defaults) {
            try self.printI("if (_r->pos >= _r->data_len) {{ _absent = {d}u; goto _absent_members; }}\n", .{k});
        } else try self.writeI("if (_r->pos >= _r->data_len) return ZIDL_CDR_OK;\n");
    }

    /// The absent members' defaults, from `_absent` on.
    /// In a selected decode (`selected`), only the members `_want` names.
    fn emitAbsentMembers(self: *CdrGenerator, wire_fields: []const canonical.Field, from: usize, view: bool, selected: bool) !void {
        try self.write("_absent_members:\n");
        for (wire_fields, 0..) |field, k| {
            if (k < from or !absentNeedsDefault(field, view)) continue;
            if (selected) {
                try self.printI("if (_absent <= {d}u && (_want & (1ull << {d}))) {{\n", .{ k, k });
            } else try self.printI("if (_absent <= {d}u) {{\n", .{k});
            self.indent_depth += 1;
            try self.emitAbsentDefault(field, view);
            self.indent_depth -= 1;
            try self.writeI("}\n");
        }
        try self.writeI("return ZIDL_CDR_OK;\n");
    }

    /// A mutable struct's members its data left out take their defaults.
    fn emitUnseenDefaults(self: *CdrGenerator, wire_fields: []const canonical.Field, view: bool) !void {
        for (wire_fields, 0..) |field, k| {
            if (!absentNeedsDefault(field, view) or field.member.annotations.is_external) continue;
            try self.printI("if (!_seen_{d}) {{\n", .{k});
            self.indent_depth += 1;
            try self.emitAbsentDefault(field, view);
            self.indent_depth -= 1;
            try self.writeI("}\n");
        }
    }

    fn emitSeenFlags(self: *CdrGenerator, wire_fields: []const canonical.Field, view: bool) !void {
        for (wire_fields, 0..) |field, k| {
            if (!absentNeedsDefault(field, view) or field.member.annotations.is_external) continue;
            try self.printI("bool _seen_{d} = false;\n", .{k});
        }
    }

    fn emitMarkSeen(self: *CdrGenerator, field: canonical.Field, k: usize, view: bool) !void {
        if (!absentNeedsDefault(field, view) or field.member.annotations.is_external) return;
        try self.printI("_seen_{d} = true;\n", .{k});
    }

    fn emitOptionalValueFns(self: *CdrGenerator, c_name: []const u8, suffix: []const u8, field: canonical.Field) !void {
        const m = field.member.*;
        const id = m.annotations.memberId(@intCast(field.index));
        const owner = try self.prefixedCName(field.owner_name);
        defer self.alloc.free(owner);
        try self.emitOptionalWriteFns(c_name, suffix, field);
        try self.print("static int {s}_optional_read_value_{d}{s}(ZidlCdrReader *_r, {s} *_v) {{\n", .{ c_name, id, suffix, owner });
        try self.writeI("int _rc = 0; (void)_rc;\n");
        try self.emitReadPresentMember(m, field.owner, field.index);
        try self.writeI("return 0;\n");
        try self.write("}\n\n");
        try self.print("static int {s}_optional_read_{d}{s}(ZidlCdrReader *_r, {s} *_v) {{\n", .{ c_name, id, suffix, owner });
        try self.writeI("ZidlCdrOptionalRead _scope; bool _present;\n");
        try self.printI("int _rc = zidl_cdr_begin_optional_read(_r, {d}, &_scope, &_present);\n", .{id});
        try self.writeI("if (_rc) return _rc;\n");

        try self.printI("if (_present) _rc = {s}_optional_read_value_{d}{s}(_r, _v);\n", .{ c_name, id, suffix });
        if (m.annotations.is_external) {
            try self.writeI("else {\n");
            self.indent_depth += 1;
            const ptr = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
            defer self.alloc.free(ptr);
            try self.emitFreeExternal(m.type_ref, m.dimensions, ptr);
            self.indent_depth -= 1;
            try self.writeI("}\n");
        } else try self.printI("else _v->_present &= ~(1ULL << {d}u);\n", .{optBitIdxForMember(field.owner.*, field.index)});
        try self.writeI("zidl_cdr_end_optional_read(_r, &_scope);\n");
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");
    }

    /// `_optional_write_value_{id}{suffix}` and `_optional_write_{id}{suffix}`
    /// for an optional member of a non-mutable struct, or of its builder.
    fn emitOptionalWriteFns(self: *CdrGenerator, c_name: []const u8, suffix: []const u8, field: canonical.Field) !void {
        const m = field.member.*;
        const id = m.annotations.memberId(@intCast(field.index));
        const owner = try self.prefixedCName(field.owner_name);
        defer self.alloc.free(owner);
        const owner_type = if (self.builder_owner)
            try std.fmt.allocPrint(self.alloc, "{s}Builder", .{owner})
        else
            try std.fmt.allocPrint(self.alloc, "const {s}", .{owner});
        defer self.alloc.free(owner_type);
        const access = if (m.annotations.is_external) try std.fmt.allocPrint(self.alloc, "(*_v->{s})", .{m.name}) else try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
        defer self.alloc.free(access);
        try self.print("static int {s}_optional_write_value_{d}{s}(ZidlCdrWriter *_w, {s} *_v) {{\n", .{ c_name, id, suffix, owner_type });
        try self.writeI("int _rc = 0; (void)_rc;\n");
        try self.emitStructMemberWrite(m, access);
        try self.writeI("return 0;\n");
        try self.write("}\n\n");
        try self.print("static int {s}_optional_write_{d}{s}(ZidlCdrWriter *_w, {s} *_v) {{\n", .{ c_name, id, suffix, owner_type });
        try self.writeI("ZidlCdrOptionalWrite _scope;\n");
        const present = try self.presentCond(field.owner.*, m, field.index);
        defer self.alloc.free(present);
        try self.printI("bool _present = {s};\n", .{present});
        // Nothing reserved for an absent member: its loan data is NULL.
        if (self.builderReserves(m)) try self.printI("if (!_present) memset(&{s}, 0, sizeof {s});\n", .{ access, access });
        try self.printI("int _rc = zidl_cdr_begin_optional_write(_w, {d}, {d}, _present, &_scope);\n", .{ id, @intFromBool(m.annotations.wireMustUnderstand()) });
        try self.writeI("if (_rc) return _rc;\n");

        try self.printI("if (_present) _rc = {s}_optional_write_value_{d}{s}(_w, _v);\n", .{ c_name, id, suffix });
        try self.writeI("if (_rc) { zidl_cdr_cancel_optional_write(_w, &_scope); return _rc; }\n");
        try self.writeI("return zidl_cdr_end_optional_write(_w, &_scope);\n");
        try self.write("}\n\n");
    }

    /// Whether member `m` is a reservation in its builder.
    fn builderReserves(self: *const CdrGenerator, m: ir.StructMember) bool {
        return self.builder_owner and !m.annotations.is_key and cdr_skip.viewKind(m.type_ref, m.dimensions) == .primitives;
    }

    /// Writes member `m` at `access`: as the struct has it, or as its builder
    /// has it (`builder_owner`), where a key member is still as declared.
    pub fn emitStructMemberWrite(self: *CdrGenerator, m: ir.StructMember, access: []const u8) !void {
        const kind = if (self.builder_owner and !m.annotations.is_key) cdr_skip.viewKind(m.type_ref, m.dimensions) else .owned;
        switch (kind) {
            .owned => if (m.dimensions.len > 0) {
                try self.emitWriteArray(m.type_ref, access, m.dimensions, 0);
            } else {
                try self.emitWriteForTypeRef(m.type_ref, m.name, access);
            },
            // Padded and counted as zidl_cdr_write_primitives would write it;
            // the elements are left to fill. XCDR2 gives a primitive
            // collection no DHEADER.
            .primitives => if (m.dimensions.len > 0) {
                var total: u64 = 1;
                for (m.dimensions) |d| total *= d;
                const width = cdr_skip.baseWireSize(cdr_skip.bulkBase(m.type_ref).?).?;
                try self.printI("_rc = zidl_cdr_reserve_primitives(_w, {d}u, {d}u, &{s});\n", .{ total, width, access });
                try self.writeI("if (_rc) return _rc;\n");
            } else {
                const seq = cdr_skip.resolveAlias(m.type_ref).sequence;
                const width = cdr_skip.baseWireSize(cdr_skip.bulkBase(seq.element.*).?).?;
                if (seq.bound) |n| try self.printI("if ({s}.count > {d}u) return ZIDL_CDR_INVALID;\n", .{ access, n });
                try self.printI("if ((uint64_t){s}.count > UINT32_MAX) return ZIDL_CDR_OVERFLOW;\n", .{access});
                try self.printI("_rc = zidl_cdr_write_u32(_w, (uint32_t){s}.count);\n", .{access});
                try self.writeI("if (_rc) return _rc;\n");
                try self.printI("_rc = zidl_cdr_reserve_primitives(_w, {s}.count, {d}u, &{s});\n", .{ access, width, access });
                try self.writeI("if (_rc) return _rc;\n");
            },
            // Borrowed: NULL is the empty string, as in the struct.
            .string => {
                try self.printI("{{ const char *_bs = {s}; size_t _bl = _bs ? strlen(_bs) : 0;\n", .{access});
                self.indent_depth += 1;
                if (cdr_skip.resolveAlias(m.type_ref).string) |n| try self.printI("if (_bl > {d}u) return ZIDL_CDR_INVALID;\n", .{n});
                try self.writeI("if (_bl >= UINT32_MAX) return ZIDL_CDR_OVERFLOW;\n");
                try self.writeI("_rc = zidl_cdr_write_string(_w, _bs ? _bs : \"\", (uint32_t)_bl);\n");
                try self.writeI("if (_rc) return _rc;\n");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            .struct_view => {
                const nested = try self.prefixedCName(cdr_skip.viewStructQname(m.type_ref));
                defer self.alloc.free(nested);
                try self.printI("_rc = {s}_serialize_builder(_w, &{s});\n", .{ nested, access });
                try self.writeI("if (_rc) return _rc;\n");
            },
        }
    }

    /// `{Type}_serialize_builder`, `{Type}_commit_builder` and
    /// `{Type}Builder_serialize_key_holder` for the builder type the header
    /// declares (`Generator.emitStructBuilder`).
    fn emitStructBuilderFns(self: *CdrGenerator, s: *const ir.Struct, c_name: []const u8) !void {
        const previous = self.builder_owner;
        self.builder_owner = true;
        defer self.builder_owner = previous;
        if (s.annotations.extensibility != .mutable) {
            const wire_fields = try canonical.wireFields(self.alloc, s, false);
            defer self.alloc.free(wire_fields);
            for (wire_fields) |field| {
                if (field.member.annotations.is_optional) try self.emitOptionalWriteFns(c_name, "_builder", field);
            }
        }
        try self.emitStructSerializeFn(s, c_name, "_builder", false);

        try self.print("int {s}_commit_builder(ZidlCdrWriter *_w, {s}Builder *_v) {{\n", .{ c_name, c_name });
        try self.writeI("int _rc = ZIDL_CDR_OK; (void)_rc; (void)_w; (void)_v;\n");
        if (s.base) |base| {
            const base_c = try self.prefixedCName(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(base_c);
            try self.printI("_rc = {s}_commit_builder(_w, &_v->_base);\n", .{base_c});
            try self.writeI("if (_rc) return _rc;\n");
        }
        for (s.members, 0..) |m, idx| {
            if (m.annotations.is_key) continue;
            const kind = cdr_skip.viewKind(m.type_ref, m.dimensions);
            if (kind != .primitives and kind != .struct_view) continue;
            const guard = if (m.annotations.is_optional)
                try std.fmt.allocPrint(self.alloc, "if (_v->_present & (1ULL << {d}u)) ", .{optBitIdxForMember(s.*, idx)})
            else
                try self.alloc.dupe(u8, "");
            defer self.alloc.free(guard);
            if (kind == .primitives) {
                try self.printI("{s}_rc = zidl_cdr_commit_primitives(_w, &_v->{s});\n", .{ guard, m.name });
            } else {
                const nested = try self.prefixedCName(cdr_skip.viewStructQname(m.type_ref));
                defer self.alloc.free(nested);
                try self.printI("{s}_rc = {s}_commit_builder(_w, &_v->{s});\n", .{ guard, nested, m.name });
            }
            try self.writeI("if (_rc) return _rc;\n");
        }
        try self.writeI("return ZIDL_CDR_OK;\n");
        try self.write("}\n\n");

        if (structHasKeyC(s)) {
            const builder_type = try std.fmt.allocPrint(self.alloc, "{s}Builder", .{c_name});
            defer self.alloc.free(builder_type);
            try canonical.emitCStruct(self, s, builder_type, builder_type, false, true, "Builder");
        }
    }

    /// Reads member `m` into `lval` as its view type has it (`cdr_skip.viewKind`).
    /// Reads member `m` of a view into `lval`, as its `@try_construct` has
    /// it (`emitContainedRead`): a string or a primitive sequence its view
    /// borrows is cut to its bound under TRIM, or set to its default (`bit`
    /// cleared if optional) and skipped under USE_DEFAULT.
    fn emitViewMemberRead(self: *CdrGenerator, m: ir.StructMember, lval: []const u8, owner: *const ir.Struct, idx: usize) !void {
        const kind = m.annotations.try_construct;
        const bit: ?u32 = if (m.annotations.is_optional) optBitIdxForMember(owner.*, idx) else null;
        switch (viewKindOf(m)) {
            .owned => try self.emitContainedRead(m.type_ref, m.dimensions, m.name, lval, kind, .{ .member = .{ .owner = owner, .m = m, .idx = idx, .bit = bit } }),
            .primitives => if (m.dimensions.len > 0) {
                var total: u64 = 1;
                for (m.dimensions) |d| total *= d;
                const width = cdr_skip.baseWireSize(cdr_skip.bulkBase(m.type_ref).?).?;
                try self.printI("_rc = zidl_cdr_read_primitives_view(_r, {d}u, {d}u, &{s});\n", .{ total, width, lval });
                try self.emitRcCheck();
            } else {
                const seq = cdr_skip.resolveAlias(m.type_ref).sequence;
                const width = cdr_skip.baseWireSize(cdr_skip.bulkBase(seq.element.*).?).?;
                const contained = seq.bound != null and kind != .discard;
                try self.writeI("{ uint32_t _vn;\n");
                self.indent_depth += 1;
                try self.printI("_rc = zidl_cdr_read_sequence_count(_r, {d}u, {d}u, &_vn);\n", .{ width, if (contained) 0 else seq.bound orelse 0 });
                try self.emitRcCheck();
                if (contained) {
                    const bound = seq.bound.?;
                    try self.printI("if (_vn > {d}u) {{\n", .{bound});
                    self.indent_depth += 1;
                    if (kind == .trim) {
                        try self.printI("_rc = zidl_cdr_read_primitives_view(_r, {d}u, {d}u, &{s});\n", .{ bound, width, lval });
                        try self.emitRcCheck();
                        try self.printI("_rc = zidl_cdr_skip_primitives(_r, _vn - {d}u, {d}u);\n", .{ bound, width });
                    } else {
                        try self.printI("_rc = zidl_cdr_skip_primitives(_r, _vn, {d}u);\n", .{width});
                        try self.emitRcCheck();
                        try self.emitViewFallback(m, lval, bit);
                    }
                    self.indent_depth -= 1;
                    try self.writeI("} else ");
                    try self.write("{\n");
                    self.indent_depth += 1;
                    try self.printI("_rc = zidl_cdr_read_primitives_view(_r, _vn, {d}u, &{s});\n", .{ width, lval });
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                } else try self.printI("_rc = zidl_cdr_read_primitives_view(_r, _vn, {d}u, &{s});\n", .{ width, lval });
                try self.emitRcCheck();
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            .string => {
                try self.writeI("{ uint32_t _vl;\n");
                self.indent_depth += 1;
                try self.printI("_rc = zidl_cdr_read_string_zerocopy(_r, &{s}, &_vl);\n", .{lval});
                try self.emitRcCheck();
                if (cdr_skip.resolveAlias(m.type_ref).string) |n| {
                    try self.printI("if (_vl > {d}u) {{\n", .{n});
                    self.indent_depth += 1;
                    switch (kind) {
                        .use_default => try self.emitViewFallback(m, lval, bit),
                        // A cut string is owned (`viewKindOf`).
                        .discard, .trim => try self.emitReturnRc("ZIDL_CDR_CANNOT_CONSTRUCT"),
                    }
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                }
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            .struct_view => {
                const nested = try self.prefixedCName(cdr_skip.viewStructQname(m.type_ref));
                defer self.alloc.free(nested);
                if (kind != .use_default) {
                    try self.printI("_rc = {s}_deserialize_view(_r, &{s});\n", .{ nested, lval });
                    try self.emitRcCheck();
                    return;
                }
                try self.printI("{{ ZidlCdrReader _tc_view_saved = *_r;\n", .{});
                try self.printI("_rc = {s}_deserialize_view(_r, &{s});\n", .{ nested, lval });
                try self.writeI("if (_rc == ZIDL_CDR_CANNOT_CONSTRUCT) {\n");
                self.indent_depth += 1;
                try self.writeI("*_r = _tc_view_saved;\n");
                try self.printI("{s}View_free(&{s});\n", .{ nested, lval });
                try self.printI("memset(&{s}, 0, sizeof({s}));\n", .{ lval, lval });
                try self.emitViewFallback(m, lval, bit);
                try self.writeI("_rc = ZIDL_CDR_OK;\n");
                try cdr_skip.emitSkipForTypeRef(self, m.type_ref);
                self.indent_depth -= 1;
                try self.writeI("}\n");
                try self.emitRcCheck();
                try self.writeI("}\n");
            },
        }
    }

    /// A view member its reader can't construct under
    /// `@try_construct(USE_DEFAULT)`: absent if optional, else its default.
    fn emitViewFallback(self: *CdrGenerator, m: ir.StructMember, lval: []const u8, bit: ?u32) !void {
        if (bit) |b| return self.printI("_v->_present &= ~(1ULL << {d}u);\n", .{b});
        switch (viewKindOf(m)) {
            .string => if (viewDefault(m)) |dv| {
                const esc = try escapeStringC(self.alloc, dv.string);
                defer self.alloc.free(esc);
                try self.printI("{s} = \"{s}\";\n", .{ lval, esc });
            } else try self.printI("{s} = \"\";\n", .{lval}),
            .primitives => try self.printI("memset(&{s}, 0, sizeof({s}));\n", .{ lval, lval }),
            .struct_view => {
                const nested = cdr_skip.resolveAlias(m.type_ref).named.struct_;
                const nested_c = try self.prefixedCName(cdr_skip.viewStructQname(m.type_ref));
                defer self.alloc.free(nested_c);
                try self.printI("{{ {s}View *const _vn = &{s};\n", .{ nested_c, lval });
                self.indent_depth += 1;
                try self.printI("{s}View *_v = _vn;\n", .{nested_c});
                const fields = try canonical.wireFields(self.alloc, nested, false);
                defer self.alloc.free(fields);
                for (fields) |f| if (viewMemberHasDefault(f.member.*)) try self.emitViewAbsentDefault(f);
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            .owned => unreachable,
        }
    }

    /// The view counterparts of `emitOptionalValueFns`' read helpers.
    fn emitOptionalViewReadFns(self: *CdrGenerator, c_name: []const u8, field: canonical.Field) !void {
        const m = field.member.*;
        const id = m.annotations.memberId(@intCast(field.index));
        const bit = optBitIdxForMember(field.owner.*, field.index);
        const owner = try self.prefixedCName(field.owner_name);
        defer self.alloc.free(owner);
        const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
        defer self.alloc.free(lval);
        try self.print("static int {s}_optional_read_view_value_{d}(ZidlCdrReader *_r, {s}View *_v) {{\n", .{ c_name, id, owner });
        try self.writeI("int _rc = 0; (void)_rc;\n");
        try self.printI("_v->_present |= (1ULL << {d}u);\n", .{bit});
        try self.emitViewMemberRead(m, lval, field.owner, field.index);
        try self.writeI("return 0;\n");
        try self.write("}\n\n");
        try self.print("static int {s}_optional_read_view_{d}(ZidlCdrReader *_r, {s}View *_v) {{\n", .{ c_name, id, owner });
        try self.writeI("ZidlCdrOptionalRead _scope; bool _present;\n");
        try self.printI("int _rc = zidl_cdr_begin_optional_read(_r, {d}, &_scope, &_present);\n", .{id});
        try self.writeI("if (_rc) return _rc;\n");
        try self.printI("if (_present) _rc = {s}_optional_read_view_value_{d}(_r, _v);\n", .{ c_name, id });
        try self.writeI("zidl_cdr_end_optional_read(_r, &_scope);\n");
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");
    }

    /// `{Type}_deserialize_view` and `{Type}View_free`: the view
    /// counterparts of `_deserialize` (whose framing, member order and
    /// optional and mutable handling they share) and `_free`.
    fn emitStructViewFns(self: *CdrGenerator, s: *const ir.Struct, c_name: []const u8) !void {
        const mutable = s.annotations.extensibility == .mutable;
        const appendable = s.annotations.extensibility != .final;
        const wire_fields = try canonical.wireFields(self.alloc, s, false);
        defer self.alloc.free(wire_fields);
        const previous = self.view_owner;
        self.view_owner = true;
        defer self.view_owner = previous;
        const frame = try std.fmt.allocPrint(self.alloc, "{s}_deserialize_view_frame", .{c_name});
        defer self.alloc.free(frame);
        const view_type = try std.fmt.allocPrint(self.alloc, "{s}View", .{c_name});
        defer self.alloc.free(view_type);

        if (!mutable) for (wire_fields) |field| {
            if (field.member.annotations.is_optional) try self.emitOptionalViewReadFns(c_name, field);
        };

        // The frame: _deserialize's body, reading members as the view has them.
        try self.print("int {s}(ZidlCdrReader *_r, {s} *_v);\n", .{ frame, view_type });
        try cdr_skip.emitReadFunction(self, frame, view_type, false, if (mutable or appendable) "_r->xcdr_version == ZIDL_XCDR2" else "0");
        try self.writeI("int _rc = ZIDL_CDR_OK; (void)_rc;\n");
        try cdr_skip.markEmptyParams(self, s, "_r, _v");
        if (mutable) {
            try self.emitSeenFlags(wire_fields, true);
            try cdr_skip.openMutableRead(self);
            try cdr_skip.openMemberLoop(self);
            try self.writeI("switch (_emh.member_id) {\n");
            self.indent_depth += 1;
            for (wire_fields, 0..) |field, k| {
                const m = field.member.*;
                try self.printI("case {d}: {{\n", .{memberIdAtC(m, field.index)});
                self.indent_depth += 1;
                try self.emitMarkSeen(field, k, true);
                try self.openWireField(field, false, false);
                if (m.annotations.is_optional) {
                    try self.printI("_v->_present |= (1ULL << {d}u);\n", .{optBitIdxForMember(field.owner.*, field.index)});
                }
                const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
                defer self.alloc.free(lval);
                try self.emitViewMemberRead(m, lval, field.owner, field.index);
                try self.writeI("break;\n");
                try self.closeWireField(field, false);
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            try self.writeI("default:\n");
            self.indent_depth += 1;
            try self.writeI("if (_emh.must_understand) return ZIDL_CDR_INVALID;\n");
            try self.writeI("break;\n");
            self.indent_depth -= 2;
            try self.writeI("}\n");
            self.indent_depth -= 1;
            try self.writeI("}\n");
            try self.emitUnseenDefaults(wire_fields, true);
        } else {
            if (appendable) {
                try self.writeI("if (_r->xcdr_version == ZIDL_XCDR2) {\n");
                self.indent_depth += 1;
                try self.writeI("size_t _body_end;\n");
                try self.writeI("_rc = zidl_cdr_read_mutable_dheader(_r, &_body_end);\n");
                try cdr_skip.readRcCheck(self);
                try cdr_skip.limitReader(self, "_body_end");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            const absent_from = canonical.absentFrom(wire_fields);
            const defaults = appendable and anyAbsentDefault(wire_fields[absent_from..], true);
            if (defaults) try self.writeI("size_t _absent = 0;\n");
            for (wire_fields, 0..) |field, k| {
                const m = field.member.*;
                if (appendable and k >= absent_from) try self.emitFrameEndCheck(k, defaults);
                try self.openWireField(field, false, true);
                if (m.annotations.is_optional) {
                    try self.printI("_rc = {s}_optional_read_view_{d}(_r, _v);\n", .{ c_name, m.annotations.memberId(@intCast(field.index)) });
                    try self.writeI("if (_rc) return _rc;\n");
                } else {
                    const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
                    defer self.alloc.free(lval);
                    try self.emitViewMemberRead(m, lval, field.owner, field.index);
                }
                try self.closeWireField(field, true);
            }
            try self.writeI("return ZIDL_CDR_OK;\n");
            if (defaults) try self.emitAbsentMembers(wire_fields, absent_from, true, false);
        }
        if (mutable) try self.writeI("return ZIDL_CDR_OK;\n");
        try self.write("}\n\n");

        // The public entry: a failed decode leaves nothing to free.
        try self.print("int {s}_deserialize_view(ZidlCdrReader *_r, {s} *_v) {{\n", .{ c_name, view_type });
        try self.writeI("memset(_v, 0, sizeof *_v);\n");
        try self.printI("int _rc = {s}(_r, _v);\n", .{frame});
        try self.printI("if (_rc) {s}_free(_v);\n", .{view_type});
        try self.writeI("return _rc;\n");
        try self.write("}\n\n");

        try self.emitStructViewFree(s, view_type);
    }

    /// `{Type}View_free`: frees what the view owns, its owned members and
    /// nested views, and zeroes it. Views and zero-copy strings own nothing.
    fn emitStructViewFree(self: *CdrGenerator, s: *const ir.Struct, view_type: []const u8) !void {
        try self.print("void {s}_free({s} *v) {{\n", .{ view_type, view_type });
        try self.writeI("if (!v) return;\n");
        if (s.base) |base| {
            const base_c = try self.prefixedCName(ir.typeDeclQualifiedName(base));
            defer self.alloc.free(base_c);
            try self.printI("{s}View_free(&v->_base);\n", .{base_c});
        }
        for (s.members) |m| {
            const lval = try std.fmt.allocPrint(self.alloc, "v->{s}", .{m.name});
            defer self.alloc.free(lval);
            switch (viewKindOf(m)) {
                .primitives, .string => {},
                // An absent optional nested view is zero, which frees as nothing.
                .struct_view => {
                    const nested = try self.prefixedCName(cdr_skip.viewStructQname(m.type_ref));
                    defer self.alloc.free(nested);
                    try self.printI("{s}View_free(&{s});\n", .{ nested, lval });
                },
                .owned => {
                    if (!typeRefHasSequence(m.type_ref)) continue;
                    if (m.dimensions.len > 0) {
                        try self.emitFreeArrayElementsGeneral(m.type_ref, lval, m.dimensions, 0);
                    } else {
                        try self.emitFreeTypeRefGeneral(m.type_ref, lval, 0);
                    }
                },
            }
        }
        try self.writeI("memset(v, 0, sizeof *v);\n");
        try self.write("}\n\n");
    }

    /// `{Type}_serialize{suffix}`: the struct's, its key projection's, or
    /// (`builder_owner`) its builder's.
    fn emitStructSerializeFn(self: *CdrGenerator, s: *const ir.Struct, c_name: []const u8, suffix: []const u8, projection: bool) !void {
        const mutable = s.annotations.extensibility == .mutable;
        const appendable = s.annotations.extensibility != .final;
        const wire_fields = try canonical.wireFields(self.alloc, s, projection);
        defer self.alloc.free(wire_fields);
        const previous = self.wire_key;
        self.wire_key = projection;
        defer self.wire_key = previous;
        if (self.builder_owner) {
            try self.print("int {s}_serialize{s}(ZidlCdrWriter *_w, {s}Builder *_v) {{\n", .{ c_name, suffix, c_name });
        } else {
            try self.print("int {s}_serialize{s}(ZidlCdrWriter *_w, const {s} *_v) {{\n", .{ c_name, suffix, c_name });
        }
        try self.writeI("int _rc = ZIDL_CDR_OK; (void)_rc;\n");
        try cdr_skip.markEmptyParams(self, s, "_w, _v");
        if (mutable) {
            try self.emitMutableStructWrite(s, projection);
            try self.writeI("return ZIDL_CDR_OK;\n");
            try self.write("}\n\n");
            return;
        }
        if (appendable) {
            try self.writeI("size_t _dh;\n");
            try self.writeI("_rc = zidl_cdr_reserve_dheader_maybe(_w, &_dh);\n");
            try self.writeI("if (_rc) return _rc;\n");
        }

        for (wire_fields) |field| {
            const m = field.member.*;
            try self.openWireField(field, true, true);
            if (m.annotations.is_optional) {
                try self.printI("_rc = {s}_optional_write_{d}{s}(_w, _v);\n", .{ c_name, m.annotations.memberId(@intCast(field.index)), suffix });
                try self.writeI("if (_rc) return _rc;\n");
                try self.closeWireField(field, true);
                continue;
            }
            const access = try self.memberWriteAccess(m);
            defer self.alloc.free(access);
            try self.emitStructMemberWrite(m, access);

            try self.closeWireField(field, true);
        }
        if (appendable) {
            try self.writeI("if (_dh != (size_t)-1) { _rc = zidl_cdr_patch_dheader_checked(_w, _dh); if (_rc) return _rc; }\n");
        }
        try self.writeI("return ZIDL_CDR_OK;\n");
        try self.write("}\n\n");
    }

    fn emitStructValueFns(self: *CdrGenerator, s: *const ir.Struct, c_name: []const u8, projection: bool) !void {
        const mutable = s.annotations.extensibility == .mutable;
        const appendable = s.annotations.extensibility != .final;
        const suffix: []const u8 = if (projection) "_key_value" else "";
        const wire_fields = try canonical.wireFields(self.alloc, s, projection);
        defer self.alloc.free(wire_fields);
        const previous = self.wire_key;
        self.wire_key = projection;
        defer self.wire_key = previous;
        if (!mutable) for (wire_fields) |field| {
            if (field.member.annotations.is_optional) try self.emitOptionalValueFns(c_name, suffix, field);
        };
        try self.emitStructSerializeFn(s, c_name, suffix, projection);

        // ── deserialize ──────────────────────────────────────────────────────

        {
            const name = try std.fmt.allocPrint(self.alloc, "{s}_deserialize{s}", .{ c_name, suffix });
            defer self.alloc.free(name);
            try cdr_skip.emitReadFunction(self, name, c_name, false, if (mutable or appendable) "_r->xcdr_version == ZIDL_XCDR2" else "0");
        }
        try cdr_skip.markEmptyParams(self, s, "_r, _v");
        if (mutable) {
            try self.writeI("int _rc = ZIDL_CDR_OK; (void)_rc;\n");
            for (wire_fields) |field| {
                if (!hasPresentBit(field.member.*) or optBitIdxForMember(field.owner.*, @intCast(field.index)) != 0) continue;
                try self.openWireField(field, false, true);
                try self.writeI("_v->_present = 0;\n");
                try self.closeWireField(field, true);
            }
            try self.emitSeenFlags(wire_fields, false);
            try cdr_skip.openMutableRead(self);
            try cdr_skip.openMemberLoop(self);
            try self.writeI("switch (_emh.member_id) {\n");
            self.indent_depth += 1;
            for (wire_fields, 0..) |field, k| {
                const m = field.member.*;
                const idx = field.index;
                const member_id: u32 = memberIdAtC(m, idx);
                try self.printI("case {d}: {{\n", .{member_id});
                self.indent_depth += 1;
                try self.emitMarkSeen(field, k, false);
                try self.openWireField(field, false, false);
                if (hasPresentBit(m)) {
                    // @mutable + @optional: receiving the EMHEADER means the field is present.
                    // Zero it first so a partial read stays freeable.
                    const bit_idx = optBitIdxForMember(field.owner.*, idx);
                    try self.printI("memset(&_v->{s}, 0, sizeof(_v->{s}));\n", .{ m.name, m.name });
                    try self.printI("_v->_present |= (1ULL << {d}u);\n", .{bit_idx});
                }
                try self.emitReadMember(m, field.owner, field.index);
                try self.writeI("break;\n");

                try self.closeWireField(field, false);
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            try self.writeI("default:\n");
            self.indent_depth += 1;
            try self.writeI("if (_emh.must_understand) return ZIDL_CDR_INVALID;\n");
            try self.writeI("break;\n");
            self.indent_depth -= 1;
            self.indent_depth -= 1;
            try self.writeI("}\n"); // switch
            self.indent_depth -= 1;
            try self.writeI("}\n"); // while
            try self.emitUnseenDefaults(wire_fields, false);
            try self.emitExternalDefaultsC(wire_fields);
            try self.writeI("return ZIDL_CDR_OK;\n");
            try self.write("}\n\n");
        } else {
            try self.writeI("int _rc = ZIDL_CDR_OK; (void)_rc;\n");
            for (wire_fields) |field| {
                if (!hasPresentBit(field.member.*) or optBitIdxForMember(field.owner.*, @intCast(field.index)) != 0) continue;
                try self.openWireField(field, false, true);
                try self.writeI("_v->_present = 0;\n");
                try self.closeWireField(field, true);
            }
            if (appendable) {
                try self.writeI("if (_r->xcdr_version == ZIDL_XCDR2) {\n");
                self.indent_depth += 1;
                try self.writeI("size_t _body_end;\n");
                try self.writeI("_rc = zidl_cdr_read_mutable_dheader(_r, &_body_end);\n");
                try cdr_skip.readRcCheck(self);
                try cdr_skip.limitReader(self, "_body_end");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }

            const absent_from = canonical.absentFrom(wire_fields);
            const defaults = appendable and anyAbsentDefault(wire_fields[absent_from..], false);
            if (defaults) try self.writeI("size_t _absent = 0;\n");
            for (wire_fields, 0..) |field, k| {
                const m = field.member.*;
                if (appendable and k >= absent_from) try self.emitFrameEndCheck(k, defaults);
                try self.openWireField(field, false, true);
                if (m.annotations.is_optional) {
                    try self.printI("_rc = {s}_optional_read_{d}{s}(_r, _v);\n", .{ c_name, m.annotations.memberId(@intCast(field.index)), suffix });
                    try self.writeI("if (_rc) return _rc;\n");
                    try self.closeWireField(field, true);
                    continue;
                }
                try self.emitReadMember(m, field.owner, field.index);

                try self.closeWireField(field, true);
            }
            try self.writeI("return ZIDL_CDR_OK;\n");
            if (defaults) try self.emitAbsentMembers(wire_fields, absent_from, false, false);
            try self.write("}\n\n");
        }
    }

    /// Defines the arrays `Generator.emitTypeObjectDecls` declares.
    fn emitTypeObjectDefs(self: *CdrGenerator, s: *const ir.Struct, c_name: []const u8) !void {
        if (self.opts.no_typeobject_support) return;
        const md = (try xtypes.structMetadata(self.alloc, s)) orelse return;
        defer md.deinit(self.alloc);
        inline for (.{ "type_information", "type_objects" }, .{ md.type_information, md.type_objects }) |name, bytes| {
            const lines = try interface.hexByteLines(self.alloc, bytes, "    ");
            defer self.alloc.free(lines);
            try self.print("const uint8_t {s}_" ++ name ++ "[{d}] = {{\n{s}}};\n\n", .{ c_name, bytes.len, lines });
        }
    }

    fn emitStructFns(self: *CdrGenerator, s: *const ir.Struct) !void {
        var opt_count: u32 = 0;
        for (s.members) |m| {
            if (hasPresentBit(m)) {
                opt_count += 1;
            }
        }
        if (opt_count > 64) return error.TooManyOptionalMembers;
        const has_optional = opt_count > 0;

        const c_name = try self.prefixedCName(s.qualified_name);
        defer self.alloc.free(c_name);
        try self.emitTypeObjectDefs(s, c_name);

        const ext = s.annotations.extensibility;
        const appendable = (ext == .appendable or ext == .mutable);
        const mutable = (ext == .mutable);

        const has_key = structHasKeyC(s);
        try canonical.emitCStruct(self, s, c_name, c_name, false, has_key, "");

        try self.emitStructValueFns(s, c_name, false);
        try self.emitStructValueFns(s, c_name, true);
        if (viewsEnabledC(self.opts)) {
            try self.emitStructViewFns(s, c_name);
            try self.emitStructBuilderFns(s, c_name);
        }
        try cdr_skip.emitKeyValueSkip(self, s, c_name);

        if (!self.opts.c_no_free or !structHasSequenceFields(s)) try @import("sample_processing.zig").emit(self, c_name, c_name, has_key, structHasSequenceFields(s), appendable, mutable, false);

        // ── skip ─────────────────────────────────────────────────────────────

        {
            const name = try std.fmt.allocPrint(self.alloc, "{s}_skip", .{c_name});
            defer self.alloc.free(name);
            try cdr_skip.emitReadFunction(self, name, null, false, "0");
        }
        try self.writeI("int _rc;\n");
        try cdr_skip.markEmptyParams(self, s, "_r, _rc");
        if (mutable) {
            try self.writeI("_rc = zidl_cdr_skip_mutable(_r);\nreturn _rc;\n");
        } else {
            if (appendable) {
                try self.writeI("if (_r->xcdr_version == ZIDL_XCDR2) {\n");
                self.indent_depth += 1;
                try self.writeI("uint32_t _size;\n");
                try self.writeI("_rc = zidl_cdr_read_dheader(_r, &_size);\n");
                try self.writeI("if (_rc) return _rc;\n");
                try self.writeI("return zidl_cdr_skip(_r, _size);\n");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            if (s.base) |base| {
                const base_c = try self.prefixedCName(ir.typeDeclQualifiedName(base));
                defer self.alloc.free(base_c);
                try self.printI("_rc = {s}_skip(_r);\n", .{base_c});
                try self.writeI("if (_rc) return _rc;\n");
            }
            for (s.members) |m| {
                try cdr_skip.emitSkipMember(self, m);
            }
            try self.writeI("return ZIDL_CDR_OK;\n");
        }
        try self.write("}\n\n");

        // ── serialize_key ─────────────────────────────────────────────────────

        if (has_key) {
            const previous_wire_key = self.wire_key;
            self.wire_key = true;
            defer self.wire_key = previous_wire_key;

            try self.print("int {s}_serialize_key(ZidlCdrWriter *_w, const {s} *_v) {{\n", .{ c_name, c_name });
            try self.printI("return {s}_serialize_key_value(_w, _v);\n", .{c_name});
            try self.write("}\n\n");
            try self.print("int {s}_deserialize_key(ZidlCdrReader *_r, {s} *_v) {{\n", .{ c_name, c_name });
            try self.printI("return {s}_deserialize_key_value(_r, _v);\n", .{c_name});
            try self.write("}\n\n");

            try self.print("int {s}_compute_key_hash(const {s} *_v, uint8_t _hash[16]) {{\n", .{ c_name, c_name });
            // The key holder (PLAIN_CDR2 big-endian, no headers) streams
            // straight into the hash: nothing is buffered or allocated.
            try self.writeI("ZidlCdrKeyHash _h;\n");
            try self.writeI("zidl_cdr_key_hash_init(&_h);\n");
            try self.printI("int _rc = {s}_serialize_key_holder(&_h.writer, _v);\n", .{c_name});
            try self.printI("if (!_rc) zidl_cdr_key_hash_finish(&_h, {s}, _hash);\n", .{if (try canonical.forceMd5(self.alloc, s)) "true" else "false"});
            try self.writeI("return _rc;\n");
            try self.write("}\n\n");

            try self.print("int {s}_compute_key_hash_from_cdr_key_only(const uint8_t *_payload, size_t _len, uint8_t _hash[16]) {{\n", .{c_name});
            try self.writeI("ZidlCdrReader _reader;\n");
            try self.writeI("int _rc = zidl_cdr_reader_init(&_reader, _payload, _len);\n");
            try self.writeI("if (_rc) return _rc;\n");
            try self.printI("{s} _value; memset(&_value, 0, sizeof(_value));\n", .{c_name});
            try self.printI("_rc = {s}_deserialize_key_value(&_reader, &_value);\n", .{c_name});
            try self.printI("if (!_rc) _rc = {s}_compute_key_hash(&_value, _hash);\n", .{c_name});
            if (structHasSequenceFields(s)) try self.printI("{s}_free(&_value);\n", .{c_name});
            try self.writeI("return _rc;\n");
            try self.write("}\n\n");

            try self.print("int {s}_compute_key_hash_from_cdr(const uint8_t *_payload, size_t _len, uint8_t _hash[16]) {{\n", .{c_name});
            try self.writeI("ZidlCdrReader _r_data;\n");
            try self.writeI("int _rc = zidl_cdr_reader_init(&_r_data, _payload, _len);\n");
            try self.writeI("if (_rc) return _rc;\n");
            try self.printI("{s} _v_data;\n", .{c_name});
            try self.printI("memset(&_v_data, 0, sizeof({s}));\n", .{c_name});
            try self.printI("_rc = {s}_deserialize(&_r_data, &_v_data);\n", .{c_name});
            if (structHasSequenceFields(s)) {
                try self.writeI("if (_rc) { ");
                try self.print("{s}_free(&_v_data); return _rc; }}\n", .{c_name});
                try self.printI("_rc = {s}_compute_key_hash(&_v_data, _hash);\n", .{c_name});
                try self.printI("{s}_free(&_v_data);\n", .{c_name});
            } else {
                try self.writeI("if (_rc) return _rc;\n");
                try self.printI("_rc = {s}_compute_key_hash(&_v_data, _hash);\n", .{c_name});
            }
            try self.writeI("return _rc;\n");
            try self.write("}\n\n");
        }
        if (interface.supportsSelection(s)) {
            try self.emitSelectiveFnsC(s, c_name, appendable, has_optional);
        }
    }

    /// Selective-parse family for a Topic struct -- see zig.zig's
    /// `emitSelectiveFns` for the design. `_deserialize_selected` decodes the
    /// members whose bit is set in `_want` and *skips* the rest;
    /// `_deinit_selected` frees exactly the wanted heap members (mirrors
    /// `_free`, mask-gated). `_v` is zeroed first, so a plain `_free` on the
    /// result is also safe. Fallback to `_deserialize` / `_free` for a struct
    /// with a base type or > 64 members (`@mutable` never reaches here).
    fn emitSelectiveFnsC(
        self: *CdrGenerator,
        s: *const ir.Struct,
        c_name: []const u8,
        appendable: bool,
        has_optional: bool,
    ) !void {
        const fallback = !interface.usesFieldMask(s);

        // _field_index
        try self.print("bool {s}_field_index(const char *_name, size_t _name_len, uint32_t *_out_idx) {{\n", .{c_name});
        if (fallback) {
            try self.writeI("(void)_name; (void)_name_len; (void)_out_idx;\n");
        } else {
            for (s.members, 0..) |m, idx| {
                try self.printI("if (_name_len == sizeof(\"{s}\") - 1 && memcmp(_name, \"{s}\", _name_len) == 0) {{ *_out_idx = {d}u; return true; }}\n", .{ m.name, m.name, idx });
            }
        }
        try self.writeI("return false;\n");
        try self.write("}\n\n");

        // _deserialize_selected
        {
            const name = try std.fmt.allocPrint(self.alloc, "{s}_deserialize_selected", .{c_name});
            defer self.alloc.free(name);
            try cdr_skip.emitReadFunction(self, name, c_name, true, if (appendable and !fallback) "_r->xcdr_version == ZIDL_XCDR2" else "0");
        }
        if (s.members.len > 0 or s.base != null) {
            try self.printI("*_v = ({s}){{0}};\n", .{c_name});
        }
        if (fallback) {
            try self.writeI("(void)_want;\n");
            try self.printI("return {s}_deserialize(_r, _v);\n", .{c_name});
        } else {
            try self.writeI("int _rc;\n");
            _ = has_optional; // _present is a field of _v, already zeroed above
            if (appendable) {
                try self.writeI("if (_r->xcdr_version == ZIDL_XCDR2) {\n");
                self.indent_depth += 1;
                try self.writeI("size_t _body_end;\n");
                try self.writeI("_rc = zidl_cdr_read_mutable_dheader(_r, &_body_end);\n");
                try cdr_skip.readRcCheck(self);
                try cdr_skip.limitReader(self, "_body_end");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            // Without a base (or the fallback above), wire fields are the members.
            const fields = try canonical.wireFields(self.alloc, s, false);
            defer self.alloc.free(fields);
            const absent_from = canonical.absentFrom(fields);
            const defaults = appendable and anyAbsentDefault(fields[absent_from..], false);
            if (defaults) try self.writeI("size_t _absent = 0;\n");
            for (s.members, 0..) |m, idx| {
                if (appendable and idx >= absent_from) try self.emitFrameEndCheck(idx, defaults);
                try self.printI("if (_want & (1ull << {d})) {{\n", .{idx});
                self.indent_depth += 1;
                if (m.annotations.is_optional) {
                    try self.printI("_rc = {s}_optional_read_{d}(_r, _v);\n", .{ c_name, memberIdAtC(m, idx) });
                    try self.writeI("if (_rc) return _rc;\n");
                } else {
                    try self.emitReadMember(m, s, idx);
                }
                self.indent_depth -= 1;
                try self.writeI("} else {\n");
                self.indent_depth += 1;
                try cdr_skip.emitSkipMember(self, m);
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            try self.writeI("return ZIDL_CDR_OK;\n");
            if (defaults) try self.emitAbsentMembers(fields, absent_from, false, true);
        }
        try self.write("}\n\n");

        // _deinit_selected
        try self.print("void {s}_deinit_selected({s} *_v, uint64_t _want) {{\n", .{ c_name, c_name });
        if (fallback) {
            try self.writeI("(void)_want;\n");
            if (structHasSequenceFields(s)) try self.printI("{s}_free(_v);\n", .{c_name}) else try self.writeI("(void)_v;\n");
        } else {
            var any = false;
            for (s.members, 0..) |m, idx| {
                if (!memberOwnsHeap(m)) continue;
                any = true;
                try self.printI("if (_want & (1ull << {d})) {{\n", .{idx});
                self.indent_depth += 1;
                if (m.annotations.is_external) {
                    const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
                    defer self.alloc.free(lval);
                    try self.emitFreeExternal(m.type_ref, m.dimensions, lval);
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                    continue;
                }
                if (m.annotations.is_optional) {
                    const bit_idx = optBitIdxForMember(s.*, idx);
                    try self.printI("if (_v->_present & (1ULL << {d}u)) {{\n", .{bit_idx});
                    self.indent_depth += 1;
                }
                const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
                defer self.alloc.free(lval);
                if (m.dimensions.len > 0) {
                    try self.emitFreeArrayElementsGeneral(m.type_ref, lval, m.dimensions, 0);
                } else {
                    try self.emitFreeTypeRefGeneral(m.type_ref, lval, 0);
                }
                if (m.annotations.is_optional) {
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                }
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            if (!any) try self.writeI("(void)_v; (void)_want;\n");
        }
        try self.write("}\n\n");
    }

    fn emitStructAll(self: *CdrGenerator, s: *const ir.Struct) !void {
        try self.emitStructFns(s);
        try self.emitDefault(s);
        if (structHasDefault(s)) try self.emitApplyDefaults(s);
        if (structHasSequenceFields(s) and !self.opts.c_no_free) try self.emitStructFree(s);
    }

    // ── Union ─────────────────────────────────────────────────────────────────

    fn emitUnionFns(self: *CdrGenerator, u: *const ir.Union) anyerror!void {
        const c_name = try self.prefixedCName(u.qualified_name);
        defer self.alloc.free(c_name);

        const ext = u.annotations.extensibility;
        const appendable = (ext == .appendable or ext == .mutable);
        const mutable = (ext == .mutable);

        try canonical.emitCUnion(self, u, c_name, c_name, false);

        // ── serialize ────────────────────────────────────────────────────────

        try self.print("int {s}_serialize(ZidlCdrWriter *_w, const {s} *_v) {{\n", .{ c_name, c_name });
        if (mutable) {
            // @mutable union: member 0 is the discriminator, then the selected case.
            try self.writeI("int _rc;\n");
            try self.writeI("size_t _dh;\n");
            try self.writeI("_rc = zidl_cdr_begin_mutable_write(_w, &_dh);\n");
            try self.writeI("if (_rc) return _rc;\n");
            {
                const lc: u8 = lcForCTypeRef(u.discriminant, &.{}) orelse 4;
                try self.writeI("{ ZidlCdrMemberWrite _em_d;\n");
                self.indent_depth += 1;
                try self.printI("_rc = zidl_cdr_begin_member_write(_w, 0, 1, {d}, &_em_d);\n", .{lc});
                try self.writeI("if (_rc) return _rc;\n");
                try self.emitDiscWriteC(u.discriminant, "_v->_d");
                try self.writeI("_rc = zidl_cdr_end_member_write(_w, &_em_d); if (_rc) return _rc;\n");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            // Case value uses the normalized IR member identity.
            try self.printI("switch ({s}_v->_d) {{\n", .{cdr_skip.unionSwitchPromotion(u.discriminant)});
            self.indent_depth += 1;
            var has_default_m = false;
            for (u.cases, 0..) |cas, cas_idx| {
                if (isDefaultUnionCase(cas)) has_default_m = true;
                const case_member_id: u32 = cas.annotations.memberId(@intCast(cas_idx + 1));
                try self.emitUnionCaseLabelLinesC(u.discriminant, cas);
                self.indent_depth += 1;
                const access = try self.caseWriteAccess(cas);
                defer self.alloc.free(access);
                const lc: u8 = lcForCTypeRef(cas.type_ref, cas.dimensions) orelse 4;
                try self.printI("{{ ZidlCdrMemberWrite _em_c{d};\n", .{cas_idx});
                self.indent_depth += 1;
                try self.printI("_rc = zidl_cdr_begin_member_write(_w, {d}, 0, {d}, &_em_c{d});\n", .{ case_member_id, lc, cas_idx });
                try self.writeI("if (_rc) return _rc;\n");
                if (cas.dimensions.len > 0) {
                    try self.emitWriteArray(cas.type_ref, access, cas.dimensions, 0);
                } else {
                    try self.emitWriteForTypeRef(cas.type_ref, cas.name, access);
                }
                try self.printI("_rc = zidl_cdr_end_member_write(_w, &_em_c{d}); if (_rc) return _rc;\n", .{cas_idx});
                self.indent_depth -= 1;
                try self.writeI("}\n");
                try self.writeI("break;\n");
                self.indent_depth -= 1;
            }
            if (!has_default_m) {
                try self.writeI("default: break;\n");
            }
            self.indent_depth -= 1;
            try self.writeI("}\n");
            try self.writeI("_rc = zidl_cdr_end_mutable_write(_w, _dh); if (_rc) return _rc;\n");
            try self.writeI("return ZIDL_CDR_OK;\n");
            try self.write("}\n\n");
        } else {
            try self.writeI("int _rc;\n");
            if (appendable) {
                try self.writeI("size_t _dh;\n");
                try self.writeI("_rc = zidl_cdr_reserve_dheader_maybe(_w, &_dh);\n");
                try self.writeI("if (_rc) return _rc;\n");
            }
            try self.emitDiscWriteC(u.discriminant, "_v->_d");
            try self.printI("switch ({s}_v->_d) {{\n", .{cdr_skip.unionSwitchPromotion(u.discriminant)});
            self.indent_depth += 1;
            var has_default = false;
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) has_default = true;
                try self.emitUnionCaseLabelLinesC(u.discriminant, cas);
                self.indent_depth += 1;
                const access = try self.caseWriteAccess(cas);
                defer self.alloc.free(access);
                if (cas.dimensions.len > 0) {
                    try self.emitWriteArray(cas.type_ref, access, cas.dimensions, 0);
                } else {
                    try self.emitWriteForTypeRef(cas.type_ref, cas.name, access);
                }
                try self.writeI("break;\n");
                self.indent_depth -= 1;
            }
            if (!has_default) {
                try self.writeI("default:\n");
                self.indent_depth += 1;
                try self.writeI("break;\n");
                self.indent_depth -= 1;
            }
            self.indent_depth -= 1;
            try self.writeI("}\n");
            if (appendable) {
                try self.writeI("if (_dh != (size_t)-1) { _rc = zidl_cdr_patch_dheader_checked(_w, _dh); if (_rc) return _rc; }\n");
            }
            try self.writeI("return ZIDL_CDR_OK;\n");
            try self.write("}\n\n");
        }

        // ── deserialize ──────────────────────────────────────────────────────

        {
            const name = try std.fmt.allocPrint(self.alloc, "{s}_deserialize", .{c_name});
            defer self.alloc.free(name);
            try cdr_skip.emitReadFunction(self, name, c_name, false, if (mutable or appendable) "_r->xcdr_version == ZIDL_XCDR2" else "0");
        }
        if (mutable) {
            const disc_c = try self.elemCType(u.discriminant);
            defer self.alloc.free(disc_c);
            try self.writeI("int _rc; bool _seen_disc=false, _seen_value=false;\n");
            try self.printI("{s} _disc=({s})0;\n", .{ disc_c, disc_c });
            try cdr_skip.openMutableRead(self);
            try cdr_skip.openMemberLoop(self);
            try self.writeI("switch (_emh.member_id) {\ncase 0: {\nif (_seen_disc) return ZIDL_CDR_INVALID;\n");
            try self.emitDiscReadC(u.discriminant, "_disc", u.discriminant_try_construct);
            try self.writeI("_seen_disc=true;\nif (!zidl_cdr_member_read_complete(_r)) return ZIDL_CDR_INVALID;\nbreak; }\n");
            for (u.cases, 0..) |cas, idx| {
                try self.printI("case {d}: {{\n", .{cas.annotations.memberId(@intCast(idx + 1))});
                try self.printI("if (!_seen_disc || _seen_value) return ZIDL_CDR_INVALID;\nswitch ({s}_disc) {{\n", .{cdr_skip.unionSwitchPromotion(u.discriminant)});
                if (isDefaultUnionCase(cas)) {
                    for (u.cases) |other| {
                        if (isDefaultUnionCase(other)) continue;
                        try self.emitUnionCaseLabelLinesC(u.discriminant, other);
                        try self.writeI("return ZIDL_CDR_INVALID;\n");
                    }
                    try self.writeI("default: break;\n");
                } else {
                    try self.emitUnionCaseLabelLinesC(u.discriminant, cas);
                    try self.writeI("break;\ndefault: return ZIDL_CDR_INVALID;\n");
                }
                try self.writeI("}\n");
                // C output is caller-initialized and freeable even if this arm
                // fails part-way. Never change its discriminator again afterward.
                try self.writeI("memset(&_v->_u,0,sizeof(_v->_u)); _v->_d=_disc;\n");
                const lval = try self.caseReadLval(cas);
                defer self.alloc.free(lval);
                try self.emitContainedRead(cas.type_ref, cas.dimensions, cas.name, lval, cas.annotations.try_construct, .value);
                try self.writeI("_seen_value=true;\nif (!zidl_cdr_member_read_complete(_r)) return ZIDL_CDR_INVALID;\nbreak; }\n");
            }
            try self.writeI(cdr_skip.unknown_member ++ "}\n");
            self.indent_depth -= 1;
            try self.writeI("}\nif (!_seen_disc) return ZIDL_CDR_INVALID;\nif (!_seen_value) {\n");
            self.indent_depth += 1;
            try self.writeI("memset(&_v->_u,0,sizeof(_v->_u)); _v->_d=_disc;\n");
            try self.emitMissingExternalCase(u);
            self.indent_depth -= 1;
            try self.writeI("}\nreturn ZIDL_CDR_OK;\n");
            try self.write("}\n\n");
        } else {
            try self.writeI("int _rc;\n");
            if (appendable) {
                try self.writeI("if (_r->xcdr_version == ZIDL_XCDR2) {\n");
                self.indent_depth += 1;
                try self.writeI("size_t _body_end;\n");
                try self.writeI("_rc = zidl_cdr_read_mutable_dheader(_r, &_body_end);\n");
                try cdr_skip.readRcCheck(self);
                try cdr_skip.limitReader(self, "_body_end");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            try self.emitDiscReadC(u.discriminant, "_v->_d", u.discriminant_try_construct);
            try self.printI("switch ({s}_v->_d) {{\n", .{cdr_skip.unionSwitchPromotion(u.discriminant)});
            self.indent_depth += 1;
            var has_default = false;
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) has_default = true;
                try self.emitUnionCaseLabelLinesC(u.discriminant, cas);
                self.indent_depth += 1;
                const lval = try self.caseReadLval(cas);
                defer self.alloc.free(lval);
                try self.emitContainedRead(cas.type_ref, cas.dimensions, cas.name, lval, cas.annotations.try_construct, .value);
                try self.writeI("break;\n");
                self.indent_depth -= 1;
            }
            if (!has_default) {
                try self.writeI("default:\n");
                self.indent_depth += 1;
                try self.writeI("break;\n");
                self.indent_depth -= 1;
            }
            self.indent_depth -= 1;
            try self.writeI("}\n");
            try self.writeI("return ZIDL_CDR_OK;\n");
            try self.write("}\n\n");
        }

        // ── skip ─────────────────────────────────────────────────────────────

        {
            const name = try std.fmt.allocPrint(self.alloc, "{s}_skip", .{c_name});
            defer self.alloc.free(name);
            try cdr_skip.emitReadFunction(self, name, null, false, "0");
        }
        try self.writeI("int _rc;\n");
        if (mutable) {
            try self.writeI("_rc = zidl_cdr_skip_mutable(_r);\nreturn _rc;\n");
        } else {
            if (appendable) {
                try self.writeI("if (_r->xcdr_version == ZIDL_XCDR2) {\n");
                self.indent_depth += 1;
                try self.writeI("uint32_t _size;\n");
                try self.writeI("_rc = zidl_cdr_read_dheader(_r, &_size);\n");
                try self.writeI("if (_rc) return _rc;\n");
                try self.writeI("return zidl_cdr_skip(_r, _size);\n");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
            const disc_c = try self.elemCType(u.discriminant);
            defer self.alloc.free(disc_c);
            try self.printI("{s} _d;\n", .{disc_c});
            try self.emitDiscReadC(u.discriminant, "_d", u.discriminant_try_construct);
            try self.printI("switch ({s}_d) {{\n", .{cdr_skip.unionSwitchPromotion(u.discriminant)});
            self.indent_depth += 1;
            var has_default = false;
            for (u.cases) |cas| {
                if (isDefaultUnionCase(cas)) has_default = true;
                try self.emitUnionCaseLabelLinesC(u.discriminant, cas);
                self.indent_depth += 1;
                if (cas.dimensions.len > 0) {
                    try cdr_skip.emitSkipArray(self, cas.type_ref, cas.dimensions, 0);
                } else {
                    try cdr_skip.emitSkipForTypeRef(self, cas.type_ref);
                }
                try self.writeI("break;\n");
                self.indent_depth -= 1;
            }
            if (!has_default) {
                try self.writeI("default:\n");
                self.indent_depth += 1;
                try self.writeI("break;\n");
                self.indent_depth -= 1;
            }
            self.indent_depth -= 1;
            try self.writeI("}\n");
            try self.writeI("return ZIDL_CDR_OK;\n");
        }
        try self.write("}\n\n");
    }

    /// Emit CDR write statement(s) for the union discriminant.
    pub fn emitDiscWriteC(self: *CdrGenerator, disc: ir.TypeRef, access: []const u8) anyerror!void {
        switch (resolveTypeRef(disc)) {
            .base => |b| {
                const fn_name = baseCWriteFn(b);
                if (std.mem.startsWith(u8, fn_name, "//")) {
                    try self.printI("/* unsupported discriminant type write */\n", .{});
                } else {
                    try self.printI("_rc = {s}(_w, {s});\n", .{ fn_name, access });
                    try self.writeI("if (_rc) return _rc;\n");
                }
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const suffix = enumCStorageType(e.annotations);
                    const ctype = enumCTypeName(e.annotations);
                    try self.printI("_rc = zidl_cdr_write_{s}(_w, ({s}){s});\n", .{ suffix, ctype, access });
                    try self.writeI("if (_rc) return _rc;\n");
                },
                else => try self.printI("/* TODO: unsupported discriminant write */\n", .{}),
            },
            else => try self.printI("/* TODO: unsupported discriminant write */\n", .{}),
        }
    }

    /// Emit CDR read statement(s) for the union discriminant into `lval`.
    /// Under `@try_construct(USE_DEFAULT)` (`kind`), an enumerator the
    /// reader doesn't name becomes the enum's default one, whose arm then
    /// reads the writer's (XTypes 1.3 §7.3.1.2.1.12.5).
    fn emitDiscReadC(self: *CdrGenerator, disc: ir.TypeRef, lval: []const u8, kind: ir.TryConstruct) anyerror!void {
        switch (resolveTypeRef(disc)) {
            .base => |b| {
                const fn_name = baseCReadFn(b);
                const c_type = baseToCType(b);
                if (std.mem.startsWith(u8, fn_name, "//")) {
                    try self.printI("/* unsupported discriminant type read */\n", .{});
                } else {
                    // The temporary must not be named `_d`: `_skip` reads into a
                    // local `_d`, which an inner `_d` would shadow, leaving the
                    // `switch (_d)` that follows on an uninitialized value.
                    try self.printI("{{ {s} _d_raw; _rc = {s}(_r, &_d_raw); if (_rc) return _rc; {s} = ({s})_d_raw; }}\n", .{ c_type, fn_name, lval, c_type });
                }
            },
            .named => |td| switch (td) {
                .enum_ => |e| {
                    const suffix = enumCStorageType(e.annotations);
                    const ctype = enumCTypeName(e.annotations);
                    const enum_c = try self.prefixedCName(e.qualified_name);
                    defer self.alloc.free(enum_c);
                    // A reader can't construct a discriminator its enum doesn't name
                    // (XTypes 1.3 Table 18).
                    const unknown = try cdr_skip.enumUnknownCondition(self.alloc, e, "_d_raw");
                    defer self.alloc.free(unknown);
                    const on_unknown = if (kind == .use_default) blk: {
                        const def = e.defaultEnumerator() orelse &e.enumerators[0];
                        break :blk try std.fmt.allocPrint(self.alloc, "_d_raw = ({s}){s}_{s};", .{ ctype, enum_c, def.name });
                    } else try self.alloc.dupe(u8, "return ZIDL_CDR_CANNOT_CONSTRUCT;");
                    defer self.alloc.free(on_unknown);
                    try self.printI("{{ {s} _d_raw; _rc = zidl_cdr_read_{s}(_r, &_d_raw); if (_rc) return _rc; if ({s}) {s} {s} = ({s})_d_raw; }}\n", .{ ctype, suffix, unknown, on_unknown, lval, enum_c });
                },
                else => try self.printI("/* TODO: unsupported discriminant read */\n", .{}),
            },
            else => try self.printI("/* TODO: unsupported discriminant read */\n", .{}),
        }
    }

    /// Emit `case X:` / `default:` label lines for a union case.
    pub fn emitUnionCaseLabelLinesC(self: *CdrGenerator, disc: ir.TypeRef, cas: ir.UnionCase) anyerror!void {
        if (cas.labels.len == 0) {
            try self.writeI("default:\n");
            return;
        }
        for (cas.labels) |lbl| {
            switch (lbl) {
                .default => try self.writeI("default:\n"),
                .integer => |v| try self.printI("case {f}:\n", .{interface.cIntegerLiteral(v)}),
                .boolean => |b| try self.printI("case {d}:\n", .{@intFromBool(b)}),
                .enumerator => |name| switch (resolveTypeRef(disc)) {
                    .named => |td| switch (td) {
                        .enum_ => |e| {
                            const enum_c = try self.prefixedCName(e.qualified_name);
                            defer self.alloc.free(enum_c);
                            try self.printI("case {s}_{s}:\n", .{ enum_c, name });
                        },
                        else => try self.printI("case {s}:\n", .{name}),
                    },
                    else => try self.printI("case {s}:\n", .{name}),
                },
            }
        }
    }

    // ── Write helpers ─────────────────────────────────────────────────────────

    /// Emit a CDR write statement for `access` of type `tr`.
    /// `field_name` is only used for comments.
    fn emitMapDuplicate(self: *CdrGenerator, key: ir.TypeRef, a: []const u8, b: []const u8) !void {
        switch (cdr_skip.resolveAlias(key)) {
            .string => |bound| {
                if (bound == null) {
                    try self.printI("if (!strcmp({s}?{s}:\"\",{s}?{s}:\"\")) {{\n", .{ a, a, b, b });
                } else try self.printI("if (!strcmp({s},{s})) {{\n", .{ a, b });
            },
            .wstring => {
                try self.printI("{{ const uint16_t *_ka={s}, *_kb={s}; while (_ka && _kb && *_ka && *_ka==*_kb) {{ ++_ka; ++_kb; }} if ((_ka?*_ka:0)==(_kb?*_kb:0)) {{\n", .{ a, b });
            },
            else => try self.printI("if ({s} == {s}) {{\n", .{ a, b }),
        }
        try self.emitReturnRc("ZIDL_CDR_INVALID");
        try self.writeI("}\n");
        if (cdr_skip.resolveAlias(key) == .wstring) try self.writeI("}\n");
    }

    fn emitMapScanEntry(self: *CdrGenerator, tr: ir.TypeRef) anyerror!void {
        self.coll_depth += 1;
        defer self.coll_depth -= 1;
        try cdr_skip.emitSkipForTypeRef(self, tr.map.key.*);
        try cdr_skip.emitSkipForTypeRef(self, tr.map.value.*);
    }

    fn emitMapScan(self: *CdrGenerator, tr: ir.TypeRef, count: []const u8, check_bound: bool) anyerror!void {
        const m = tr.map;
        const framed = !(cdr_skip.isPrimitiveElement(m.key.*) and cdr_skip.isPrimitiveElement(m.value.*));
        // DDSXTY14-72 corrects rule (15): non-primitive XCDR2 maps
        // include a count after the DHEADER, just like sequences.
        try self.printI("_rc=zidl_cdr_read_u32(_r,&{s});\n", .{count});
        try self.emitRcCheck();
        if (m.bound) |bound| if (check_bound) {
            try self.printI("if ({s}>{d}u) {{\n", .{ count, bound });
            try self.emitReturnRc("ZIDL_CDR_CANNOT_CONSTRUCT");
            try self.writeI("}\n");
        };
        const idx = try cdr_skip.collName(self.alloc, "_map_scan", self.coll_depth);
        defer self.alloc.free(idx);
        try self.printI("for (uint32_t {s}=0; {s}<{s}; ++{s}) {{\n", .{ idx, idx, count, idx });
        try self.emitMapScanEntry(tr);
        try self.writeI("}\n");
        if (framed) {
            try self.writeI("if (_r->xcdr_version == ZIDL_XCDR2 && _r->pos != _r->data_len) {\n");
            try self.emitReturnRc("ZIDL_CDR_INVALID");
            try self.writeI("}\n");
        }
    }

    pub fn emitSkipMap(self: *CdrGenerator, tr: ir.TypeRef) anyerror!void {
        const m = tr.map;
        const framed = !(cdr_skip.isPrimitiveElement(m.key.*) and cdr_skip.isPrimitiveElement(m.value.*));
        const window = try cdr_skip.openReadWindow(self, framed);
        const count = try cdr_skip.collName(self.alloc, "_map_count", self.coll_depth);
        defer self.alloc.free(count);
        try self.printI("{{ uint32_t {s}=0;\n", .{count});
        try self.emitMapScan(tr, count, false);
        try self.writeI("}\n");
        try cdr_skip.closeReadWindow(self, window);
    }

    pub fn emitWriteForTypeRef(
        self: *CdrGenerator,
        tr: ir.TypeRef,
        field_name: []const u8,
        access: []const u8,
    ) anyerror!void {
        switch (tr) {
            .base => |b| {
                const fn_name = baseCWriteFn(b);
                if (std.mem.startsWith(u8, fn_name, "//")) {
                    try self.printI("/* unsupported type for field {s} */\n", .{field_name});
                } else {
                    try self.printI("_rc = {s}(_w, {s}{s});\n", .{ fn_name, if (b == .long_double) "&" else "", access });
                    try self.writeI("if (_rc) return _rc;\n");
                }
            },
            .string => |bound| {
                if (self.canonical_key) {
                    try self.printI("{{ size_t _key_len = 0; const char *_key_value = {s};\n", .{access});
                    self.indent_depth += 1;
                    if (bound) |n| {
                        try self.printI("while (_key_len <= {d}u && _key_value[_key_len]) _key_len++;\n", .{n});
                        try self.printI("if (_key_len > {d}u) return ZIDL_CDR_INVALID;\n", .{n});
                    } else try self.writeI("while (_key_value && _key_value[_key_len]) _key_len++;\n");
                    try self.writeI("if (_key_len >= UINT32_MAX) return ZIDL_CDR_OVERFLOW;\n");
                    try self.writeI("_rc = zidl_cdr_write_string(_w, _key_value, (uint32_t)_key_len); if (_rc) return _rc;\n");
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                } else {
                    if (bound != null) {
                        try self.printI("_rc = zidl_cdr_write_string(_w, {s}, (uint32_t)strlen({s}));\n", .{ access, access });
                    } else {
                        try self.printI("_rc = zidl_cdr_write_string(_w, {s} ? {s} : \"\", {s} ? (uint32_t)strlen({s}) : 0u);\n", .{ access, access, access, access });
                    }
                    try self.writeI("if (_rc) return _rc;\n");
                }
            },
            .wstring => |bound| {
                if (self.canonical_key) {
                    try self.printI("{{ size_t _key_len = 0; const uint16_t *_key_value = {s};\n", .{access});
                    self.indent_depth += 1;
                    if (bound) |n| {
                        try self.printI("while (_key_len <= {d}u && _key_value[_key_len]) _key_len++;\n", .{n});
                        try self.printI("if (_key_len > {d}u) return ZIDL_CDR_INVALID;\n", .{n});
                    } else try self.writeI("while (_key_value && _key_value[_key_len]) _key_len++;\n");
                    try self.writeI("if (_key_len >= UINT32_MAX) return ZIDL_CDR_OVERFLOW;\n");
                    try self.writeI("_rc = zidl_cdr_write_key_wstring(_w, _key_value, (uint32_t)_key_len); if (_rc) return _rc;\n");
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                } else {
                    if (bound != null) {
                        // Bounded wstring<N> → uint16_t[N+1]: compute length, write directly.
                        try self.printI("{{ uint32_t _wl = 0; while ({s}[_wl]) _wl++; _rc = zidl_cdr_write_wstring(_w, {s}, _wl); if (_rc) return _rc; }}\n", .{ access, access });
                    } else {
                        // Unbounded wstring → uint16_t * (may be null): null-safe length count.
                        try self.printI("{{ uint32_t _wl = 0; const uint16_t *_ws = {s}; while (_ws && _ws[_wl]) _wl++; _rc = zidl_cdr_write_wstring(_w, _ws, _wl); if (_rc) return _rc; }}\n", .{access});
                    }
                }
            },
            .sequence => |seq| {
                if (self.canonical_key) {
                    if (seq.bound) |n| try self.printI("if ({s}._length > {d}u) return ZIDL_CDR_INVALID;\n", .{ access, n });
                    try self.printI("if ({s}._length && !{s}._buffer) return ZIDL_CDR_INVALID;\n", .{ access, access });
                    if (canonical.fixedCollectionElementWidth(seq.element.*)) |width| {
                        try self.printI("if ({s}._length > (UINT32_MAX - 4u) / {d}u) return ZIDL_CDR_OVERFLOW;\n", .{ access, width });
                        try self.printI("_rc = zidl_cdr_write_u32(_w, 4u + {s}._length * {d}u);\n", .{ access, width });
                        try self.writeI("if (_rc) return _rc;\n");
                    }
                }
                // XCDR2 prefixes a collection of non-primitive elements with a
                // DHEADER (no-op for XCDR1 writers).
                const dh = try self.openCollectionDheader(!cdr_skip.isPrimitiveElement(seq.element.*) and (!self.canonical_key or canonical.fixedCollectionElementWidth(seq.element.*) == null));
                const si = try cdr_skip.collName(self.alloc, "_si", self.coll_depth);
                defer self.alloc.free(si);
                try self.printI("_rc = zidl_cdr_write_u32(_w, {s}._length);\n", .{access});
                try self.writeI("if (_rc) return _rc;\n");
                if (if (self.canonical_key) null else cdr_skip.copyBulkBase(seq.element.*)) |base| {
                    if (base == .boolean) {
                        try self.printI("_rc = zidl_cdr_write_bool_array(_w, {s}._buffer, {s}._length); if (_rc) return _rc;\n", .{ access, access });
                    } else if (base == .long_double) {
                        try self.printI("_rc = zidl_cdr_write_f128_array(_w, {s}._buffer, {s}._length); if (_rc) return _rc;\n", .{ access, access });
                    } else {
                        try self.printI("_rc = zidl_cdr_write_primitives(_w, {s}._buffer, {s}._length, {d}u); if (_rc) return _rc;\n", .{ access, access, cdr_skip.baseWireSize(base).? });
                    }
                } else {
                    try self.printI("{{ uint32_t {s}; for ({s} = 0; {s} < {s}._length; {s}++) {{\n", .{ si, si, si, access, si });
                    self.indent_depth += 1;
                    const elem_access = try std.fmt.allocPrint(self.alloc, "{s}._buffer[{s}]", .{ access, si });
                    defer self.alloc.free(elem_access);
                    self.coll_depth += 1;
                    try self.emitWriteForTypeRef(seq.element.*, field_name, elem_access);
                    self.coll_depth -= 1;
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                    try self.writeI("}\n");
                }
                try self.closeCollectionDheader(dh);
            },
            .named => |td| {
                try self.emitWriteNamed(td, field_name, access);
            },
            .fixed_pt => |fp| {
                try self.printI("_rc = zidl_cdr_write_fixed(_w, {d}, {d}, {s});\n", .{ fp.digits, fp.scale, access });
                try self.writeI("if (_rc) return _rc;\n");
            },
            .map => |m| {
                if (!mapKeySupported(m.key.*) or !mapValueSupported(m.value.*, 0)) return error.UnsupportedCMapType;
                const mi = try cdr_skip.collName(self.alloc, "_mi", self.coll_depth);
                defer self.alloc.free(mi);
                try self.printI("if ({s}._length > {s}._maximum || ({s}._length && !{s}._buffer)) return ZIDL_CDR_INVALID;\n", .{ access, access, access, access });
                if (m.bound) |bound| try self.printI("if ({s}._length > {d}u) return ZIDL_CDR_INVALID;\n", .{ access, bound });
                if (cdr_skip.resolveAlias(m.key.*) == .base and cdr_skip.resolveAlias(m.key.*).base == .boolean) try self.printI("for (uint32_t {s}=0; {s}<{s}._length; ++{s}) if ({s}._buffer[{s}].key > 1) return ZIDL_CDR_INVALID;\n", .{ mi, mi, access, mi, access, mi });
                if (cdr_skip.resolveAlias(m.value.*) == .base and cdr_skip.resolveAlias(m.value.*).base == .boolean) try self.printI("for (uint32_t {s}=0; {s}<{s}._length; ++{s}) if ({s}._buffer[{s}].value > 1) return ZIDL_CDR_INVALID;\n", .{ mi, mi, access, mi, access, mi });
                try self.printI("for (uint32_t {s}=0; {s}<{s}._length; ++{s}) for (uint32_t _mj=0; _mj<{s}; ++_mj) {{\n", .{ mi, mi, access, mi, mi });
                const a = try std.fmt.allocPrint(self.alloc, "{s}._buffer[{s}].key", .{ access, mi });
                defer self.alloc.free(a);
                const b = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_mj].key", .{access});
                defer self.alloc.free(b);
                try self.emitMapDuplicate(m.key.*, a, b);
                try self.writeI("}\n");
                const framed = !(cdr_skip.isPrimitiveElement(m.key.*) and cdr_skip.isPrimitiveElement(m.value.*));
                const dh = try self.openCollectionDheader(framed);
                try self.printI("_rc = zidl_cdr_write_u32(_w, {s}._length); if (_rc) return _rc;\n", .{access});
                try self.printI("for (uint32_t {s}=0; {s}<{s}._length; ++{s}) {{\n", .{ mi, mi, access, mi });
                self.indent_depth += 1;
                const key = try std.fmt.allocPrint(self.alloc, "{s}._buffer[{s}].key", .{ access, mi });
                defer self.alloc.free(key);
                const value = try std.fmt.allocPrint(self.alloc, "{s}._buffer[{s}].value", .{ access, mi });
                defer self.alloc.free(value);
                self.coll_depth += 1;
                try self.emitWriteForTypeRef(m.key.*, field_name, key);
                try self.emitWriteForTypeRef(m.value.*, field_name, value);
                self.coll_depth -= 1;
                self.indent_depth -= 1;
                try self.writeI("}\n");
                try self.closeCollectionDheader(dh);
            },
        }
    }

    fn emitWriteNamed(
        self: *CdrGenerator,
        td: ir.TypeDecl,
        field_name: []const u8,
        access: []const u8,
    ) anyerror!void {
        switch (td) {
            .struct_, .exception => {
                const qname = ir.typeDeclQualifiedName(td);
                const c_type = try self.prefixedCName(qname);
                defer self.alloc.free(c_type);
                try self.printI("_rc = {s}_{s}(_w, &{s});\n", .{ c_type, if (self.canonical_key) "serialize_key_holder" else if (self.wire_key and td == .struct_) "serialize_key_value" else "serialize", access });
                try self.writeI("if (_rc) return _rc;\n");
            },
            .enum_ => |e| {
                const suffix = enumCStorageType(e.annotations);
                const ctype = enumCTypeName(e.annotations);
                try self.printI("_rc = zidl_cdr_write_{s}(_w, ({s}){s});\n", .{ suffix, ctype, access });
                try self.writeI("if (_rc) return _rc;\n");
            },
            .bitmask => |bm| {
                const ctype = bitmaskStorageType(bm.annotations);
                const suffix = enumCStorageType(bm.annotations);
                try self.printI("_rc = zidl_cdr_write_{s}(_w, ({s}){s});\n", .{ suffix, ctype, access });
                try self.writeI("if (_rc) return _rc;\n");
            },
            .typedef => |t| {
                if (t.dimensions.len > 0) {
                    try self.emitWriteArray(t.type_ref, access, t.dimensions, 0);
                } else {
                    try self.emitWriteForTypeRef(t.type_ref, field_name, access);
                }
            },
            .union_ => {
                const qname = ir.typeDeclQualifiedName(td);
                const c_type = try self.prefixedCName(qname);
                defer self.alloc.free(c_type);
                try self.printI("_rc = {s}_{s}(_w, &{s});\n", .{ c_type, if (self.canonical_key) "serialize_key_holder" else if (self.wire_key and td == .struct_) "serialize_key_value" else "serialize", access });
                try self.writeI("if (_rc) return _rc;\n");
            },
            .bitset => |bs| {
                // One holder, each field at its position (`Bitset.slots`).
                const ctype = bitsetCStorageType(bs);
                try self.printI("{{ {s} _bsv = 0;\n", .{ctype});
                self.indent_depth += 1;
                const slots = try bs.slots(self.alloc);
                defer self.alloc.free(slots);
                for (slots) |slot| {
                    const fname = slot.name orelse continue;
                    const mask: u64 = if (slot.bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(slot.bits)) - 1;
                    try self.printI("_bsv |= (({s}){s}.{s} & 0x{X}u) << {d};\n", .{ ctype, access, fname, mask, slot.position });
                }
                try self.printI("_rc = zidl_cdr_write_{s}(_w, _bsv);\n", .{bitsetCStorageSuffix(bs)});
                try self.writeI("if (_rc) return _rc;\n");
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            else => {
                try self.printI("/* TODO: serialize named {s} */\n", .{field_name});
            },
        }
    }

    /// Write an IDL array (member dimensions or array typedef). XCDR flattens
    /// array typedefs used as elements into one array, so a single DHEADER
    /// covers it when the innermost element type is non-primitive.
    pub fn emitWriteArray(
        self: *CdrGenerator,
        elem_tr: ir.TypeRef,
        access: []const u8,
        dims: []const u64,
        dim_idx: usize,
    ) anyerror!void {
        if (self.canonical_key and dim_idx == 0) {
            if (try canonical.fixedArrayDelimiterSize(elem_tr, dims)) |size| {
                try self.printI("_rc = zidl_cdr_write_u32(_w, {d}u);\n", .{size});
                try self.writeI("if (_rc) return _rc;\n");
            }
        }
        const dh = try self.openCollectionDheader(dim_idx == 0 and !cdr_skip.isPrimitiveElement(cdr_skip.arrayInnermost(elem_tr)) and (!self.canonical_key or try canonical.fixedArrayDelimiterSize(elem_tr, dims) == null));
        try self.emitWriteArrayDims(elem_tr, access, dims, dim_idx);
        try self.closeCollectionDheader(dh);
    }

    fn emitWriteArrayDims(
        self: *CdrGenerator,
        elem_tr: ir.TypeRef,
        access: []const u8,
        dims: []const u64,
        dim_idx: usize,
    ) anyerror!void {
        if (dims.len == 0) {
            if (cdr_skip.arrayTypedefOf(elem_tr)) |t| return self.emitWriteArrayDims(t.type_ref, access, t.dimensions, dim_idx);
            self.coll_depth += 1;
            defer self.coll_depth -= 1;
            return self.emitWriteForTypeRef(elem_tr, "_elem", access);
        }
        if (dims.len == 1) {
            if (cdr_skip.copyBulkBase(elem_tr)) |base| {
                if (base == .boolean) {
                    try self.printI("_rc = zidl_cdr_write_bool_array(_w, {s}, {d}u); if (_rc) return _rc;\n", .{ access, dims[0] });
                } else if (base == .long_double) {
                    try self.printI("_rc = zidl_cdr_write_f128_array(_w, {s}, {d}u); if (_rc) return _rc;\n", .{ access, dims[0] });
                } else {
                    try self.printI("_rc = zidl_cdr_write_primitives(_w, {s}, {d}u, {d}u); if (_rc) return _rc;\n", .{ access, dims[0], cdr_skip.baseWireSize(base).? });
                }
                return;
            }
        }
        const var_name = try cdr_skip.arrayVar(self.alloc, "_ai", self.coll_depth, dim_idx);
        defer self.alloc.free(var_name);
        try self.printI("{{ uint32_t {s}; for ({s} = 0; {s} < {d}u; {s}++) {{\n", .{
            var_name, var_name, var_name, dims[0], var_name,
        });
        self.indent_depth += 1;
        const elem_access = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ access, var_name });
        defer self.alloc.free(elem_access);
        try self.emitWriteArrayDims(elem_tr, elem_access, dims[1..], dim_idx + 1);
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("}\n");
    }

    /// Open `{ size_t _cdh; reserve_dheader_maybe` for a collection XCDR2
    /// prefixes with a DHEADER; returns the local's name (caller passes it to
    /// closeCollectionDheader) or null when no DHEADER applies.
    fn openCollectionDheader(self: *CdrGenerator, needed: bool) !?[]u8 {
        if (!needed) return null;
        const name = try cdr_skip.collName(self.alloc, "_cdh", self.coll_depth);
        if (self.canonical_key) {
            // A key hash stream cannot be patched: count the body, write the
            // count, then the body. The last pass leaves `_w` as it was.
            try self.printI("{{ ZidlCdrWriter *const {s}_o = _w; ZidlCdrWriter {s}_c; int {s}_p;\n", .{ name, name, name });
            self.indent_depth += 1;
            try self.printI("for ({s}_p = zidl_cdr_begin_key_collection({s}_o, &{s}_c) ? 0 : 1; {s}_p < 2; {s}_p++) {{\n", .{ name, name, name, name, name });
            self.indent_depth += 1;
            try self.printI("_w = {s}_p ? {s}_o : &{s}_c;\n", .{ name, name, name });
            try self.printI("if ({s}_p) {{ _rc = zidl_cdr_write_key_collection_size(_w, &{s}_c); if (_rc) return _rc; }}\n", .{ name, name });
            return name;
        }
        try self.printI("{{ size_t {s};\n", .{name});
        self.indent_depth += 1;
        try self.writeI("_rc = zidl_cdr_reserve_dheader_maybe(_w, &");
        try self.print("{s});\n", .{name});
        try self.writeI("if (_rc) return _rc;\n");
        return name;
    }

    fn closeCollectionDheader(self: *CdrGenerator, name: ?[]u8) !void {
        const n = name orelse return;
        defer self.alloc.free(n);
        if (self.canonical_key) {
            self.indent_depth -= 1;
            try self.writeI("}\n");
            self.indent_depth -= 1;
            try self.writeI("}\n");
            return;
        }
        try self.printI("if ({s} != (size_t)-1) {{ _rc = zidl_cdr_patch_dheader_checked(_w, {s}); if (_rc) return _rc; }}\n", .{ n, n });
        self.indent_depth -= 1;
        try self.writeI("}\n");
    }

    // ── Read helpers ──────────────────────────────────────────────────────────

    /// Emit `if (_rc) return _rc;` or `if (_rc) goto <label>;` depending on
    /// whether goto_label is set.  Use everywhere an error short-circuits a read.
    fn emitRcCheck(self: *CdrGenerator) !void {
        if (self.goto_label) |label| {
            try self.printI("if (_rc) goto {s};\n", .{label});
        } else {
            try self.writeI("if (_rc) return _rc;\n");
        }
    }

    /// Emit `return <val>;` or `_rc = <val>; goto <label>;` depending on
    /// whether goto_label is set.  Use for non-_rc early exits (OVERFLOW, INVALID).
    fn emitReturnRc(self: *CdrGenerator, val: []const u8) !void {
        if (self.goto_label) |label| {
            try self.printI("_rc = {s}; goto {s};\n", .{ val, label });
        } else {
            try self.printI("return {s};\n", .{val});
        }
    }

    /// Returns true for type refs that allocate heap memory when read
    /// by emitReadMember (unbounded string, unbounded wstring, sequence).
    fn keyFieldAllocatesC(tr: ir.TypeRef) bool {
        return switch (tr) {
            .string => |b| b == null,
            .wstring => |b| b == null,
            .sequence => true,
            else => false,
        };
    }

    /// Emit a free() for a key field that was heap-allocated by emitReadMember.
    /// Arrays of heap-allocating element types (e.g. string[N]) are noted but
    /// not deep-freed — they are extremely rare as @key members.
    fn emitFreeKeyField(self: *CdrGenerator, m: ir.StructMember) anyerror!void {
        const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
        defer self.alloc.free(lval);
        if (m.dimensions.len > 0) {
            if (!keyFieldAllocatesC(m.type_ref)) return; // bounded/non-allocating element, nothing to free
            try self.emitFreeArrayElements(m.type_ref, lval, m.dimensions, 0);
            return;
        }
        switch (m.type_ref) {
            .string => |b| if (b == null) {
                try self.printI("zidl_cdr_free_str({s});\n", .{lval});
            },
            .wstring => |b| if (b == null) {
                try self.printI("zidl_cdr_free_wstr({s});\n", .{lval});
            },
            .sequence => |seq| {
                // Free individual elements before freeing the buffer.
                try self.emitFreeSeqElements(seq.element.*, lval);
                const elem_c = try self.elemCType(seq.element.*);
                defer self.alloc.free(elem_c);
                try self.printI("zidl_cdr_free({s}._buffer, {s}._maximum * sizeof({s}));\n", .{ lval, lval, elem_c });
            },
            else => {},
        }
    }

    /// Emit free loops for an array field whose element type allocates heap memory.
    /// Recursive to handle multi-dimensional arrays (e.g. string[2][3]).
    fn emitFreeArrayElements(
        self: *CdrGenerator,
        elem_tr: ir.TypeRef,
        lval: []const u8,
        dims: []const u64,
        dim_idx: usize,
    ) anyerror!void {
        const idx_var = try std.fmt.allocPrint(self.alloc, "_fai{d}", .{dim_idx});
        defer self.alloc.free(idx_var);
        try self.printI("{{ uint32_t {s}; for ({s} = 0; {s} < {d}u; {s}++) {{\n", .{
            idx_var, idx_var, idx_var, dims[0], idx_var,
        });
        self.indent_depth += 1;
        const elem_lval = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ lval, idx_var });
        defer self.alloc.free(elem_lval);
        if (dims.len > 1) {
            try self.emitFreeArrayElements(elem_tr, elem_lval, dims[1..], dim_idx + 1);
        } else {
            switch (elem_tr) {
                .string => |b| if (b == null) {
                    try self.printI("zidl_cdr_free_str({s});\n", .{elem_lval});
                },
                .wstring => |b| if (b == null) {
                    try self.printI("zidl_cdr_free_wstr({s});\n", .{elem_lval});
                },
                else => {},
            }
        }
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("}\n");
    }

    /// Emit a free loop for the elements of a sequence whose element type allocates.
    /// Nested sequences (sequence<sequence<T>>) only free the inner buffers, not
    /// elements of the inner sequences — this is sufficient for all practical key types.
    fn emitFreeSeqElements(self: *CdrGenerator, elem_tr: ir.TypeRef, seq_lval: []const u8) anyerror!void {
        if (!keyFieldAllocatesC(elem_tr)) return;
        try self.writeI("{ uint32_t _fsi;\n");
        self.indent_depth += 1;
        try self.printI("for (_fsi = 0; _fsi < {s}._length; _fsi++) {{\n", .{seq_lval});
        self.indent_depth += 1;
        switch (elem_tr) {
            .string => |b| if (b == null) {
                try self.printI("zidl_cdr_free_str({s}._buffer[_fsi]);\n", .{seq_lval});
            },
            .wstring => |b| if (b == null) {
                try self.printI("zidl_cdr_free_wstr({s}._buffer[_fsi]);\n", .{seq_lval});
            },
            .sequence => |inner_seq| {
                // Inner sequence: free its buffer (elements of elements not deep-freed).
                const inner_elem_c = try self.elemCType(inner_seq.element.*);
                defer self.alloc.free(inner_elem_c);
                try self.printI(
                    "zidl_cdr_free({s}._buffer[_fsi]._buffer, {s}._buffer[_fsi]._maximum * sizeof({s}));\n",
                    .{ seq_lval, seq_lval, inner_elem_c },
                );
            },
            else => {},
        }
        self.indent_depth -= 1;
        try self.writeI("}\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
    }

    /// Frees external member `ptr` (an lvalue of its pointer) and what its
    /// value owns, leaving it NULL.
    fn emitFreeExternal(self: *CdrGenerator, tr: ir.TypeRef, dims: []const u64, ptr: []const u8) anyerror!void {
        try self.printI("if ({s}) {{\n", .{ptr});
        self.indent_depth += 1;
        if (typeRefHasSequence(tr)) {
            const value = try std.fmt.allocPrint(self.alloc, "(*{s})", .{ptr});
            defer self.alloc.free(value);
            if (dims.len > 0) {
                try self.emitFreeArrayElementsGeneral(tr, value, dims, 0);
            } else try self.emitFreeTypeRefGeneral(tr, value, 0);
        }
        try self.printI("zidl_cdr_free({s}, sizeof *{s});\n", .{ ptr, ptr });
        try self.printI("{s} = NULL;\n", .{ptr});
        self.indent_depth -= 1;
        try self.writeI("}\n");
    }

    /// Gives external member `ptr` a zeroed value when it has none.
    fn emitAllocExternal(self: *CdrGenerator, ptr: []const u8) !void {
        try self.printI("if (!{s}) {{\n", .{ptr});
        self.indent_depth += 1;
        try self.printI("{s} = zidl_cdr_alloc(sizeof *{s});\n", .{ ptr, ptr });
        try self.printI("if (!{s}) {{\n", .{ptr});
        self.indent_depth += 1;
        try self.emitReturnRc("ZIDL_CDR_OVERFLOW");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.printI("memset({s}, 0, sizeof *{s});\n", .{ ptr, ptr });
        self.indent_depth -= 1;
        try self.writeI("}\n");
    }

    /// Reads struct member `m` of `_v` in place; an external one into its
    /// value, allocated if need be.
    fn emitReadMember(self: *CdrGenerator, m: ir.StructMember, owner: *const ir.Struct, idx: usize) anyerror!void {
        const ptr = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
        defer self.alloc.free(ptr);
        const lval = if (m.annotations.is_external) try std.fmt.allocPrint(self.alloc, "(*_v->{s})", .{m.name}) else try self.alloc.dupe(u8, ptr);
        defer self.alloc.free(lval);
        if (m.annotations.is_external) try self.emitAllocExternal(ptr);
        // A mutable optional member is marked present before it's read; a
        // fallback clears the mark, the member then being absent.
        const bit: ?u32 = if (hasPresentBit(m)) optBitIdxForMember(owner.*, idx) else null;
        try self.emitContainedRead(m.type_ref, m.dimensions, m.name, lval, m.annotations.try_construct, .{ .member = .{ .owner = owner, .m = m, .idx = idx, .bit = bit } });
    }

    /// What a value its reader can't construct is set to under
    /// `@try_construct(USE_DEFAULT)` (XTypes 1.3 Table 11): its type's
    /// default, or a member's own (`@default`, or absent if optional).
    const Fallback = union(enum) {
        value,
        member: struct { owner: *const ir.Struct, m: ir.StructMember, idx: usize, bit: ?u32 = null },
    };

    /// Reads a value as its `@try_construct` `kind` has it: TRIM cuts a
    /// string, sequence or map to its bound; USE_DEFAULT catches the
    /// ZIDL_CDR_CANNOT_CONSTRUCT of the value or of what it holds, frees
    /// what it read, sets `fallback` and skips the value's data. Other
    /// failures, and DISCARD's, fail the read.
    fn emitContainedRead(self: *CdrGenerator, tr: ir.TypeRef, dims: []const u64, field_name: []const u8, lval: []const u8, kind: ir.TryConstruct, fallback: Fallback) anyerror!void {
        switch (kind) {
            .discard, .trim => {
                self.tc_trim = kind == .trim;
                defer self.tc_trim = false;
                if (dims.len > 0) return self.emitReadArray(tr, field_name, lval, dims, 0);
                return self.emitReadForTypeRef(tr, field_name, lval);
            },
            .use_default => {},
        }
        const id = self.tc_count;
        self.tc_count += 1;
        const label = try std.fmt.allocPrint(self.alloc, "_tc_fail_{d}", .{id});
        defer self.alloc.free(label);
        try self.printI("{{ ZidlCdrReader _tc_saved_{d} = *_r;\n", .{id});
        self.indent_depth += 1;
        try self.writeI("{\n");
        self.indent_depth += 1;
        const outer = self.goto_label;
        self.goto_label = label;
        if (dims.len > 0) try self.emitReadArray(tr, field_name, lval, dims, 0) else try self.emitReadForTypeRef(tr, field_name, lval);
        self.goto_label = outer;
        self.indent_depth -= 1;
        try self.writeI("}\n");
        // The read falls through here with `_rc` 0 when it succeeds.
        try self.printI("{s}: (void)0;\n", .{label});
        try self.writeI("if (_rc == ZIDL_CDR_CANNOT_CONSTRUCT) {\n");
        self.indent_depth += 1;
        try self.printI("*_r = _tc_saved_{d};\n", .{id});
        if (typeRefHasSequence(tr)) {
            if (dims.len > 0) try self.emitFreeArrayElementsGeneral(tr, lval, dims, 0) else try self.emitFreeTypeRefGeneral(tr, lval, 0);
        }
        try self.printI("memset(&{s}, 0, sizeof({s}));\n", .{ lval, lval });
        switch (fallback) {
            .value => try self.emitNestedStructApplyDefaults(lval, tr, dims, 0),
            .member => |f| if (f.bit) |bit| {
                try self.printI("_v->_present &= ~(1ULL << {d}u);\n", .{bit});
            } else if (memberDefault(f.m)) |dv| {
                try self.emitMemberDefaultAssign(f.owner, f.m, f.idx, dv, false);
            } else try self.emitNestedStructApplyDefaults(lval, tr, dims, 0),
        }
        try self.writeI("_rc = ZIDL_CDR_OK;\n");
        if (dims.len > 0) try cdr_skip.emitSkipArray(self, tr, dims, 0) else try cdr_skip.emitSkipForTypeRef(self, tr);
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.emitRcCheck();
        self.indent_depth -= 1;
        try self.writeI("}\n");
    }

    /// How struct member `m` of `_v` is reached for writing: an external one
    /// through its pointer, after a check that a non-optional one is set
    /// (XTypes 1.3 §7.3.1.2.1.4).
    pub fn memberWriteAccess(self: *CdrGenerator, m: ir.StructMember) ![]u8 {
        if (!m.annotations.is_external) return std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
        if (!m.annotations.is_optional) {
            try self.printI("if (!_v->{s}) {{\n", .{m.name});
            self.indent_depth += 1;
            try self.emitReturnRc("ZIDL_CDR_INVALID");
            self.indent_depth -= 1;
            try self.writeI("}\n");
        }
        return std.fmt.allocPrint(self.alloc, "(*_v->{s})", .{m.name});
    }

    /// How union case `cas` of `_v` is reached for writing: an external one
    /// through its pointer, which must be set.
    fn caseWriteAccess(self: *CdrGenerator, cas: ir.UnionCase) ![]u8 {
        if (!cas.annotations.is_external) return std.fmt.allocPrint(self.alloc, "_v->_u.{s}", .{cas.name});
        try self.printI("if (!_v->_u.{s}) {{\n", .{cas.name});
        self.indent_depth += 1;
        try self.emitReturnRc("ZIDL_CDR_INVALID");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        return std.fmt.allocPrint(self.alloc, "(*_v->_u.{s})", .{cas.name});
    }

    /// Where union case `cas` of `_v` is read to: an external one into its
    /// value, allocated if need be.
    fn caseReadLval(self: *CdrGenerator, cas: ir.UnionCase) ![]u8 {
        const ptr = try std.fmt.allocPrint(self.alloc, "_v->_u.{s}", .{cas.name});
        if (!cas.annotations.is_external) return ptr;
        defer self.alloc.free(ptr);
        try self.emitAllocExternal(ptr);
        return std.fmt.allocPrint(self.alloc, "(*{s})", .{ptr});
    }

    /// A mutable union whose selected external case the data left out
    /// gives that case its zero value: it is never NULL once read.
    fn emitMissingExternalCase(self: *CdrGenerator, u: *const ir.Union) !void {
        var any = false;
        for (u.cases) |cas| any = any or cas.annotations.is_external;
        if (!any) return;
        try self.printI("switch ({s}_v->_d) {{\n", .{cdr_skip.unionSwitchPromotion(u.discriminant)});
        var has_default = false;
        // Every case is listed, so an external default case takes only the
        // discriminators no other case does.
        for (u.cases) |cas| {
            if (isDefaultUnionCase(cas)) has_default = true;
            try self.emitUnionCaseLabelLinesC(u.discriminant, cas);
            self.indent_depth += 1;
            if (cas.annotations.is_external) {
                const lval = try self.caseReadLval(cas);
                self.alloc.free(lval);
            }
            try self.writeI("break;\n");
            self.indent_depth -= 1;
        }
        if (!has_default) try self.writeI("default: break;\n");
        try self.writeI("}\n");
    }

    /// The C condition for optional member `m` (at `idx` of `owner`) being present.
    fn presentCond(self: *CdrGenerator, owner: ir.Struct, m: ir.StructMember, idx: usize) ![]u8 {
        if (m.annotations.is_external) return std.fmt.allocPrint(self.alloc, "_v->{s} != NULL", .{m.name});
        return std.fmt.allocPrint(self.alloc, "(_v->_present & (1ULL << {d}u)) != 0", .{optBitIdxForMember(owner, idx)});
    }

    /// A non-optional external member a mutable struct's data left out takes
    /// its zero value, in an allocation of its own: it is never NULL once read.
    fn emitExternalDefaultsC(self: *CdrGenerator, wire_fields: []const canonical.Field) !void {
        for (wire_fields) |field| {
            const m = field.member.*;
            if (!m.annotations.is_external or m.annotations.is_optional) continue;
            try self.openWireField(field, false, true);
            const ptr = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
            defer self.alloc.free(ptr);
            try self.emitAllocExternal(ptr);
            try self.closeWireField(field, true);
        }
    }

    fn emitReadPresentMember(self: *CdrGenerator, m: ir.StructMember, owner: *const ir.Struct, idx: usize) anyerror!void {
        const bit_idx = optBitIdxForMember(owner.*, idx);
        if (m.annotations.is_external) return self.emitReadMember(m, owner, idx);
        if (m.annotations.is_optional) {
            try self.printI("memset(&_v->{s}, 0, sizeof(_v->{s}));\n", .{ m.name, m.name });
            try self.printI("_v->_present |= (1ULL << {d}u);\n", .{bit_idx});
        }
        const lval = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
        defer self.alloc.free(lval);
        try self.emitContainedRead(m.type_ref, m.dimensions, m.name, lval, m.annotations.try_construct, .{ .member = .{ .owner = owner, .m = m, .idx = idx, .bit = if (m.annotations.is_optional) bit_idx else null } });
    }

    fn emitReadForTypeRef(
        self: *CdrGenerator,
        tr: ir.TypeRef,
        field_name: []const u8,
        lval: []const u8,
    ) anyerror!void {
        // `@try_construct(TRIM)` applies to this value, not to its elements.
        const trim = self.tc_trim;
        self.tc_trim = false;
        switch (tr) {
            .base => |b| {
                const fn_name = baseCReadFn(b);
                if (std.mem.startsWith(u8, fn_name, "//")) {
                    try self.printI("/* unsupported type for field {s} */\n", .{field_name});
                } else {
                    try self.printI("_rc = {s}(_r, &{s});\n", .{ fn_name, lval });
                    try self.emitRcCheck();
                }
            },
            .string => |bound| {
                if (bound) |n| {
                    // Bounded string → char[N+1]; zero-copy + memcpy
                    try self.writeI("{ const char *_sp; uint32_t _sl;\n");
                    self.indent_depth += 1;
                    try self.writeI("_rc = zidl_cdr_read_string_zerocopy(_r, &_sp, &_sl);\n");
                    try self.emitRcCheck();
                    if (trim) {
                        try self.printI("_sl = zidl_cdr_trim_utf8(_sp, _sl, {d}u);\n", .{n});
                    } else {
                        try self.printI("if (_sl > {d}u) {{\n", .{n});
                        self.indent_depth += 1;
                        try self.emitReturnRc("ZIDL_CDR_CANNOT_CONSTRUCT");
                        self.indent_depth -= 1;
                        try self.writeI("}\n");
                    }
                    try self.printI("memcpy({s}, _sp, _sl);\n", .{lval});
                    try self.printI("{s}[_sl] = '\\0';\n", .{lval});
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                } else {
                    // Unbounded string → char *; allocating read
                    try self.printI("_rc = zidl_cdr_read_string(_r, &{s});\n", .{lval});
                    try self.emitRcCheck();
                }
            },
            .wstring => |bound| {
                if (bound) |n| {
                    // Bounded wstring<N> → uint16_t[N+1]: alloc read, bound-check, memcpy, free.
                    // Expanded (not inlined) so emitRcCheck/emitReturnRc can emit goto when needed.
                    try self.writeI("{ uint16_t *_wp; uint32_t _wl;\n");
                    self.indent_depth += 1;
                    try self.writeI("_rc = zidl_cdr_read_wstring(_r, &_wp, &_wl);\n");
                    try self.emitRcCheck();
                    if (trim) {
                        try self.printI("_wl = zidl_cdr_trim_utf16(_wp, _wl, {d}u);\n", .{n});
                    } else {
                        try self.printI("if (_wl > {d}u) {{ zidl_cdr_free_wstr(_wp);\n", .{n});
                        self.indent_depth += 1;
                        try self.emitReturnRc("ZIDL_CDR_CANNOT_CONSTRUCT");
                        self.indent_depth -= 1;
                        try self.writeI("}\n");
                    }
                    try self.printI("memcpy({s}, _wp, _wl * sizeof(uint16_t));\n", .{lval});
                    try self.printI("{s}[_wl] = 0;\n", .{lval});
                    try self.writeI("zidl_cdr_free_wstr(_wp);\n");
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                } else {
                    // Unbounded wstring → uint16_t * (NUL-terminated, caller frees).
                    try self.writeI("{ uint32_t _wl;\n");
                    self.indent_depth += 1;
                    try self.printI("_rc = zidl_cdr_read_wstring(_r, &{s}, &_wl);\n", .{lval});
                    try self.emitRcCheck();
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                }
            },
            .sequence => |seq| {
                const seq_trim = trim and seq.bound != null;
                try cdr_skip.preflightSequence(self, tr, seq_trim);
                const window = try cdr_skip.openReadWindow(self, !cdr_skip.isPrimitiveElement(seq.element.*));
                const wire_count = try cdr_skip.collName(self.alloc, "_sl", self.coll_depth);
                defer self.alloc.free(wire_count);
                // TRIM keeps the first `bound` elements, then skips the rest.
                const sl = if (seq_trim) try cdr_skip.collName(self.alloc, "_sk", self.coll_depth) else try self.alloc.dupe(u8, wire_count);
                defer self.alloc.free(sl);
                const si = try cdr_skip.collName(self.alloc, "_si", self.coll_depth);
                defer self.alloc.free(si);
                try self.printI("{{ uint32_t {s};\n", .{wire_count});
                self.indent_depth += 1;
                try self.printI("_rc = zidl_cdr_read_u32(_r, &{s});\n", .{wire_count});
                try self.emitRcCheck();
                if (seq_trim) try self.printI("uint32_t {s} = {s} > {d}u ? {d}u : {s};\n", .{ sl, wire_count, seq.bound.?, seq.bound.?, wire_count });
                const elem_c = try self.elemCType(seq.element.*);
                defer self.alloc.free(elem_c);
                // A wire length whose byte size wraps `size_t` (32-bit
                // targets) would allocate a short buffer the element loop
                // then overruns.
                try self.printI("if ({s} != 0 && sizeof({s}) > SIZE_MAX / {s}) {{\n", .{ sl, elem_c, sl });
                self.indent_depth += 1;
                try self.emitReturnRc("ZIDL_CDR_OVERFLOW");
                self.indent_depth -= 1;
                try self.writeI("}\n");
                try self.printI("{s}._length = {s};\n", .{ lval, sl });
                try self.printI("{s}._maximum = {s};\n", .{ lval, sl });
                try self.printI("{s}._release = true;\n", .{lval});
                if (boundedStringElem(seq.element.*)) |bs| {
                    try self.printI("{s}._buffer = ({s} (*)[{d}])zidl_cdr_alloc({s} * sizeof({s}));\n", .{ lval, if (bs.wide) "uint16_t" else "char", bs.n + 1, sl, elem_c });
                } else {
                    try self.printI("{s}._buffer = ({s} *)zidl_cdr_alloc({s} * sizeof({s}));\n", .{ lval, elem_c, sl, elem_c });
                }
                try self.printI("if (!{s}._buffer && {s} > 0) {{\n", .{ lval, sl });
                self.indent_depth += 1;
                // Leave an empty sequence behind so the caller's `_free` does
                // not walk `_length` slots of a NULL buffer.
                try self.printI("{s}._length = 0;\n", .{lval});
                try self.printI("{s}._maximum = 0;\n", .{lval});
                try self.emitReturnRc("ZIDL_CDR_OVERFLOW");
                self.indent_depth -= 1;
                try self.writeI("}\n");
                // `_length` already covers every slot, so if an element fails
                // part-way the caller's `_free` walks all of them -- including
                // ones never read. Zero heap-owning elements first so those
                // slots hold NULL strings / non-releasing sequences, which the
                // free path treats as empty.
                if (typeRefHasSequence(seq.element.*)) {
                    try self.printI("if ({s}._buffer) memset({s}._buffer, 0, {s} * sizeof({s}));\n", .{ lval, lval, sl, elem_c });
                }
                if (cdr_skip.copyBulkBase(seq.element.*)) |base| {
                    if (base == .boolean) {
                        try self.printI("_rc = zidl_cdr_read_bool_array(_r, {s}._buffer, {s});\n", .{ lval, sl });
                        try self.emitRcCheck();
                    } else if (base == .long_double) {
                        try self.printI("_rc = zidl_cdr_read_f128_array(_r, {s}._buffer, {s});\n", .{ lval, sl });
                        try self.emitRcCheck();
                    } else {
                        try self.printI("_rc = zidl_cdr_read_primitives(_r, {s}._buffer, {s}, {d}u);\n", .{ lval, sl, cdr_skip.baseWireSize(base).? });
                        try self.emitRcCheck();
                    }
                    if (seq_trim) {
                        try self.printI("_rc = zidl_cdr_skip_primitives(_r, {s} - {s}, {d});\n", .{ wire_count, sl, cdr_skip.baseWireSize(base).? });
                        try self.emitRcCheck();
                    }
                } else {
                    try self.printI("{{ uint32_t {s}; for ({s} = 0; {s} < {s}; {s}++) {{\n", .{ si, si, si, sl, si });
                    self.indent_depth += 1;
                    const elem_lval = try std.fmt.allocPrint(self.alloc, "{s}._buffer[{s}]", .{ lval, si });
                    defer self.alloc.free(elem_lval);
                    self.coll_depth += 1;
                    try self.emitContainedRead(seq.element.*, &.{}, field_name, elem_lval, seq.element_try_construct, .value);
                    self.coll_depth -= 1;
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                    if (seq_trim) {
                        try self.printI("for (; {s} < {s}; {s}++) {{\n", .{ si, wire_count, si });
                        self.indent_depth += 1;
                        self.coll_depth += 1;
                        try cdr_skip.emitSkipForTypeRef(self, seq.element.*);
                        self.coll_depth -= 1;
                        self.indent_depth -= 1;
                        try self.writeI("}\n");
                    }
                    try self.writeI("}\n");
                }
                self.indent_depth -= 1;
                try self.writeI("}\n");
                try cdr_skip.closeReadWindow(self, window);
            },
            .named => |td| {
                try self.emitReadNamed(td, field_name, lval, trim);
            },
            .fixed_pt => |fp| {
                try self.printI("_rc = zidl_cdr_read_fixed(_r, {d}, {d}, &{s});\n", .{ fp.digits, fp.scale, lval });
                try self.emitRcCheck();
            },
            .map => |m| {
                if (!mapKeySupported(m.key.*) or !mapValueSupported(m.value.*, 0)) return error.UnsupportedCMapType;
                const mi = try cdr_skip.collName(self.alloc, "_mi", self.coll_depth);
                defer self.alloc.free(mi);
                const ml = try cdr_skip.collName(self.alloc, "_ml", self.coll_depth);
                defer self.alloc.free(ml);
                const name = try seqElemKeyC(self.alloc, self.opts.type_prefix, tr);
                defer self.alloc.free(name);
                const framed = !(cdr_skip.isPrimitiveElement(m.key.*) and cdr_skip.isPrimitiveElement(m.value.*));
                const window = try cdr_skip.openReadWindow(self, framed);
                try self.printI("{{ uint32_t {s}=0;\n", .{ml});
                self.indent_depth += 1;
                // Probe on a stack reader, then rewind for the allocating pass.
                const map_trim = trim and m.bound != null;
                try self.writeI("{ ZidlCdrReader _probe = *_r; ZidlCdrReader *_r = &_probe;\n");
                try self.emitMapScan(tr, ml, !map_trim);
                try self.writeI("}\n");
                try self.printI("uint32_t _count; _rc=zidl_cdr_read_u32(_r,&_count);\n", .{});
                try self.emitRcCheck();
                // TRIM keeps the first `bound` entries, then skips the rest.
                if (map_trim) try self.printI("if ({s} > {d}u) {s} = {d}u;\n", .{ ml, m.bound.?, ml, m.bound.? });
                try self.printI("size_t _map_bytes=(size_t){s} * sizeof({s}_entry);\n", .{ ml, name });
                try self.printI("if ({s} && _map_bytes / {s} != sizeof({s}_entry)) {{\n", .{ ml, ml, name });
                try self.emitReturnRc("ZIDL_CDR_OVERFLOW");
                try self.writeI("}\n");
                try self.printI("{s}._maximum = {s}; {s}._length = 0; {s}._release = true;\n", .{ lval, ml, lval, lval });
                try self.printI("{s}._buffer = {s} ? ({s}_entry *)zidl_cdr_alloc((size_t){s} * sizeof({s}_entry)) : NULL;\n", .{ lval, ml, name, ml, name });
                try self.printI("if ({s} && !{s}._buffer) {{ {s}._maximum=0;\n", .{ ml, lval, lval });
                try self.emitReturnRc("ZIDL_CDR_OVERFLOW");
                try self.writeI("}\n");
                try self.printI("if ({s}._buffer) {{ memset({s}._buffer,0,_map_bytes); }}\n{s}._length={s};\n", .{ lval, lval, lval, ml });
                try self.printI("for (uint32_t {s}=0; {s}<{s}; ++{s}) {{\n", .{ mi, mi, ml, mi });
                const key = try std.fmt.allocPrint(self.alloc, "{s}._buffer[{s}].key", .{ lval, mi });
                defer self.alloc.free(key);
                const value = try std.fmt.allocPrint(self.alloc, "{s}._buffer[{s}].value", .{ lval, mi });
                defer self.alloc.free(value);
                self.coll_depth += 1;
                // A key it can't construct fails the map whatever its own
                // @try_construct (XTypes 1.3 Table 18); a value's contains.
                try self.emitReadForTypeRef(m.key.*, field_name, key);
                try self.emitContainedRead(m.value.*, &.{}, field_name, value, m.value_try_construct, .value);
                self.coll_depth -= 1;
                try self.printI("for (uint32_t _mj=0; _mj<{s}; ++_mj) {{\n", .{mi});
                const previous_key = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_mj].key", .{lval});
                defer self.alloc.free(previous_key);
                try self.emitMapDuplicate(m.key.*, key, previous_key);
                try self.writeI("}\n");
                try self.writeI("}\n");
                if (map_trim) {
                    try self.printI("for (uint32_t {s}={s}; {s}<_count; ++{s}) {{\n", .{ mi, ml, mi, mi });
                    try self.emitMapScanEntry(tr);
                    try self.writeI("}\n");
                }
                self.indent_depth -= 1;
                try self.writeI("}\n");
                try cdr_skip.closeReadWindow(self, window);
            },
        }
    }

    fn emitReadNamed(
        self: *CdrGenerator,
        td: ir.TypeDecl,
        field_name: []const u8,
        lval: []const u8,
        trim_named: bool,
    ) anyerror!void {
        switch (td) {
            .struct_, .exception => {
                const qname = ir.typeDeclQualifiedName(td);
                const c_type = try self.prefixedCName(qname);
                defer self.alloc.free(c_type);
                try self.printI("_rc = {s}_{s}(_r, &{s});\n", .{ c_type, if (self.wire_key and td == .struct_) "deserialize_key_value" else "deserialize", lval });
                try self.emitRcCheck();
            },
            .enum_ => |e| {
                const suffix = enumCStorageType(e.annotations);
                const ctype = enumCTypeName(e.annotations);
                // Expanded (not inlined) so emitRcCheck can emit goto when needed.
                try self.printI("{{ {s} _ev;\n", .{ctype});
                self.indent_depth += 1;
                try self.printI("_rc = zidl_cdr_read_{s}(_r, &_ev);\n", .{suffix});
                try self.emitRcCheck();
                const unknown = try cdr_skip.enumUnknownCondition(self.alloc, e, "_ev");
                defer self.alloc.free(unknown);
                try self.printI("if ({s}) _rc = ZIDL_CDR_CANNOT_CONSTRUCT;\n", .{unknown});
                try self.emitRcCheck();
                try self.printI("{s} = _ev;\n", .{lval});
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            .bitmask => |bm| {
                const suffix = enumCStorageType(bm.annotations);
                try self.printI("_rc = zidl_cdr_read_{s}(_r, &{s});\n", .{ suffix, lval });
                try self.emitRcCheck();
                const mask = try cdr_skip.bitmaskMaskLiteral(self.alloc, bm);
                defer self.alloc.free(mask);
                try self.printI("{s} &= {s};\n", .{ lval, mask });
            },
            .typedef => |t| {
                if (t.dimensions.len > 0) {
                    try self.emitReadArray(t.type_ref, field_name, lval, t.dimensions, 0);
                } else {
                    self.tc_trim = trim_named;
                    try self.emitReadForTypeRef(t.type_ref, field_name, lval);
                }
            },
            .union_ => {
                const qname = ir.typeDeclQualifiedName(td);
                const c_type = try self.prefixedCName(qname);
                defer self.alloc.free(c_type);
                try self.printI("_rc = {s}_{s}(_r, &{s});\n", .{ c_type, if (self.wire_key and td == .struct_) "deserialize_key_value" else "deserialize", lval });
                try self.emitRcCheck();
            },
            .bitset => |bs| {
                try self.printI("{{ {s} _bsv;\n", .{bitsetCStorageType(bs)});
                self.indent_depth += 1;
                try self.printI("_rc = zidl_cdr_read_{s}(_r, &_bsv);\n", .{bitsetCStorageSuffix(bs)});
                try self.emitRcCheck();
                const slots = try bs.slots(self.alloc);
                defer self.alloc.free(slots);
                for (slots) |slot| {
                    const fname = slot.name orelse continue;
                    const mask: u64 = if (slot.bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(slot.bits)) - 1;
                    try self.printI("{s}.{s} = (_bsv >> {d}) & 0x{X}u;\n", .{ lval, fname, slot.position, mask });
                }
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            else => {
                try self.printI("/* TODO: deserialize named {s} */\n", .{field_name});
            },
        }
    }

    /// Read an IDL array (see `emitWriteArray`).
    fn emitReadArray(
        self: *CdrGenerator,
        elem_tr: ir.TypeRef,
        field_name: []const u8,
        lval: []const u8,
        dims: []const u64,
        dim_idx: usize,
    ) anyerror!void {
        const window = try cdr_skip.openReadWindow(self, dim_idx == 0 and !cdr_skip.isPrimitiveElement(cdr_skip.arrayInnermost(elem_tr)));
        try self.emitReadArrayDims(elem_tr, field_name, lval, dims, dim_idx);
        try cdr_skip.closeReadWindow(self, window);
    }

    fn emitReadArrayDims(
        self: *CdrGenerator,
        elem_tr: ir.TypeRef,
        field_name: []const u8,
        lval: []const u8,
        dims: []const u64,
        dim_idx: usize,
    ) anyerror!void {
        if (dims.len == 0) {
            if (cdr_skip.arrayTypedefOf(elem_tr)) |t| return self.emitReadArrayDims(t.type_ref, field_name, lval, t.dimensions, dim_idx);
            self.coll_depth += 1;
            defer self.coll_depth -= 1;
            return self.emitReadForTypeRef(elem_tr, field_name, lval);
        }
        if (dims.len == 1) {
            if (cdr_skip.copyBulkBase(elem_tr)) |base| {
                if (base == .boolean) {
                    try self.printI("_rc = zidl_cdr_read_bool_array(_r, {s}, {d}u);\n", .{ lval, dims[0] });
                    try self.emitRcCheck();
                } else if (base == .long_double) {
                    try self.printI("_rc = zidl_cdr_read_f128_array(_r, {s}, {d}u);\n", .{ lval, dims[0] });
                    try self.emitRcCheck();
                } else {
                    try self.printI("_rc = zidl_cdr_read_primitives(_r, {s}, {d}u, {d}u);\n", .{ lval, dims[0], cdr_skip.baseWireSize(base).? });
                    try self.emitRcCheck();
                }
                return;
            }
        }
        const var_name = try cdr_skip.arrayVar(self.alloc, "_ai", self.coll_depth, dim_idx);
        defer self.alloc.free(var_name);
        try self.printI("{{ uint32_t {s}; for ({s} = 0; {s} < {d}u; {s}++) {{\n", .{
            var_name, var_name, var_name, dims[0], var_name,
        });
        self.indent_depth += 1;
        const elem_lval = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ lval, var_name });
        defer self.alloc.free(elem_lval);
        try self.emitReadArrayDims(elem_tr, field_name, elem_lval, dims[1..], dim_idx + 1);
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("}\n");
    }

    pub fn prefixedCName(self: *CdrGenerator, qname: []const u8) ![]u8 {
        return interface.prefixedCNameFromQualified(self.alloc, qname, self.opts.type_prefix);
    }

    /// Emit `void <CName>_default(<CName> *_v)` which zero-initializes a whole
    /// struct, recursively applies nested struct defaults, and sets explicit
    /// @default values. Optional defaults set the corresponding presence bit.
    fn emitDefault(self: *CdrGenerator, s: *const ir.Struct) !void {
        const c_name = try self.prefixedCName(s.qualified_name);
        defer self.alloc.free(c_name);

        try self.print("void {s}_default({s} *_v) {{\n", .{ c_name, c_name });
        try self.writeI("memset(_v, 0, sizeof(*_v));\n");
        if (s.base) |base| {
            switch (base) {
                .struct_ => |bs| if (structHasDefault(bs)) {
                    const base_c = try self.prefixedCName(bs.qualified_name);
                    defer self.alloc.free(base_c);
                    try self.writeI("// Base is already zeroed by the outer memset; this applies inherited defaults.\n");
                    try self.printI("{s}_default(&_v->_base);\n", .{base_c});
                },
                else => {},
            }
        }
        for (s.members, 0..) |m, idx| {
            if (memberDefault(m)) |dv| {
                try self.emitMemberDefaultAssign(s, m, idx, dv, true);
            } else if (!m.annotations.is_optional and memberHasNestedDefault(m)) {
                const field_expr = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
                defer self.alloc.free(field_expr);
                try self.emitNestedStructDefault(field_expr, m.type_ref, m.dimensions, 0);
            }
        }
        try self.write("}\n\n");
    }

    /// Emit `int <CName>_apply_defaults(<CName> *_v)` which overlays explicit
    /// @default values on an existing object, returning `ZIDL_CDR_OVERFLOW`
    /// when a default string can't be allocated. Optional fields are only assigned
    /// when absent; non-optional fields are assigned unconditionally.
    fn emitApplyDefaults(self: *CdrGenerator, s: *const ir.Struct) !void {
        const c_name = try self.prefixedCName(s.qualified_name);
        defer self.alloc.free(c_name);

        try self.print("int {s}_apply_defaults({s} *_v) {{\n", .{ c_name, c_name });
        try self.writeI("int _rc = ZIDL_CDR_OK; (void)_rc;\n");
        if (s.base) |base| {
            switch (base) {
                .struct_ => |bs| if (structHasDefault(bs)) {
                    const base_c = try self.prefixedCName(bs.qualified_name);
                    defer self.alloc.free(base_c);
                    try self.printI("_rc = {s}_apply_defaults(&_v->_base);\n", .{base_c});
                    try self.writeI("if (_rc) return _rc;\n");
                },
                else => {},
            }
        }
        for (s.members, 0..) |m, idx| {
            if (memberDefault(m)) |dv| {
                try self.emitMemberDefaultAssign(s, m, idx, dv, false);
            } else if (memberHasNestedDefault(m)) {
                const field_expr = try std.fmt.allocPrint(self.alloc, "_v->{s}", .{m.name});
                defer self.alloc.free(field_expr);
                if (m.annotations.is_optional) {
                    const bit_idx = optBitIdxForMember(s.*, idx);
                    try self.printI("if (_v->_present & (1ULL << {d}u)) {{\n", .{bit_idx});
                    self.indent_depth += 1;
                }
                try self.emitNestedStructApplyDefaults(field_expr, m.type_ref, m.dimensions, 0);
                if (m.annotations.is_optional) {
                    self.indent_depth -= 1;
                    try self.writeI("}\n");
                }
            }
        }
        try self.writeI("return ZIDL_CDR_OK;\n");
        try self.write("}\n\n");
    }

    /// Emit `void <CName>_free(<CName> *v)` — frees every heap-owned field
    /// (unbounded string/wstring, any sequence, or a nested struct that itself
    /// needs freeing), recursing into nested structs by delegating to their own
    /// generated `_free`, not by re-walking their members inline. Only called
    /// when `structHasSequenceFields(s)` is true (see that function's doc for
    /// why "sequence" in the name is now a misnomer — it covers strings too).
    fn emitStructFree(self: *CdrGenerator, s: *const ir.Struct) !void {
        const c_name = try self.prefixedCName(s.qualified_name);
        defer self.alloc.free(c_name);

        try self.print("void {s}_free({s} *v) {{\n", .{ c_name, c_name });
        if (s.base) |base| {
            switch (base) {
                .struct_ => |bs| if (structHasSequenceFields(bs)) {
                    const base_c = try self.prefixedCName(bs.qualified_name);
                    defer self.alloc.free(base_c);
                    try self.printI("{s}_free(&v->_base);\n", .{base_c});
                },
                else => {},
            }
        }
        for (s.members, 0..) |m, idx| {
            if (m.annotations.is_external) {
                const lval = try std.fmt.allocPrint(self.alloc, "v->{s}", .{m.name});
                defer self.alloc.free(lval);
                try self.emitFreeExternal(m.type_ref, m.dimensions, lval);
                continue;
            }
            if (!typeRefHasSequence(m.type_ref)) continue;
            const needs_guard = m.annotations.is_optional;
            if (needs_guard) {
                const bit_idx = optBitIdxForMember(s.*, idx);
                try self.printI("if (v->_present & (1ULL << {d}u)) {{\n", .{bit_idx});
                self.indent_depth += 1;
            }
            const lval = try std.fmt.allocPrint(self.alloc, "v->{s}", .{m.name});
            defer self.alloc.free(lval);
            if (m.dimensions.len > 0) {
                try self.emitFreeArrayElementsGeneral(m.type_ref, lval, m.dimensions, 0);
            } else {
                try self.emitFreeTypeRefGeneral(m.type_ref, lval, 0);
            }
            if (needs_guard) {
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
        }
        try self.write("}\n\n");
    }

    /// Emit `void <CName>_free(<CName> *v)` for a union -- the union
    /// counterpart of `emitStructFree`, switching on the active discriminant
    /// (`v->_d`) and freeing whichever case's content is actually owned
    /// heap memory. Only called when `unionHasSequenceFields(u)` is true.
    /// Cases that don't own memory get no switch arm at all (an unmatched
    /// discriminant value with no case and no default is a well-defined
    /// C no-op, same as `emitStructFree` skipping non-owning members
    /// entirely rather than emitting an empty guard for them).
    fn emitUnionFree(self: *CdrGenerator, u: *const ir.Union) anyerror!void {
        const c_name = try self.prefixedCName(u.qualified_name);
        defer self.alloc.free(c_name);

        try self.print("void {s}_free({s} *v) {{\n", .{ c_name, c_name });
        try self.printI("switch ({s}v->_d) {{\n", .{cdr_skip.unionSwitchPromotion(u.discriminant)});
        self.indent_depth += 1;
        for (u.cases) |cas| {
            // Every case gets a label, owning or not: a non-owning case must
            // not be silently omitted, or its discriminant value falls
            // through to `default:` at runtime whenever the default case
            // happens to be an owning one -- e.g. a plain int case wrongly
            // running the default string case's free() on a non-pointer.
            try self.emitUnionCaseLabelLinesC(u.discriminant, cas);
            self.indent_depth += 1;
            if (cas.annotations.is_external) {
                const access = try std.fmt.allocPrint(self.alloc, "v->_u.{s}", .{cas.name});
                defer self.alloc.free(access);
                try self.emitFreeExternal(cas.type_ref, cas.dimensions, access);
            } else if (typeRefHasSequence(cas.type_ref)) {
                const access = try std.fmt.allocPrint(self.alloc, "v->_u.{s}", .{cas.name});
                defer self.alloc.free(access);
                if (cas.dimensions.len > 0) {
                    try self.emitFreeArrayElementsGeneral(cas.type_ref, access, cas.dimensions, 0);
                } else {
                    try self.emitFreeTypeRefGeneral(cas.type_ref, access, 0);
                }
            }
            try self.writeI("break;\n");
            self.indent_depth -= 1;
        }
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.write("}\n\n");
    }

    /// Emit the free logic for a single non-array field/element lvalue of type
    /// `tr`. Assumes `typeRefHasSequence(tr)` is already known true by the caller
    /// (callers only invoke this for fields worth visiting).
    ///
    /// `depth` names the loop index variable for this nesting level (shared
    /// counter across both array-dimension and sequence-element recursion, so
    /// e.g. sequence<sequence<string>> never reuses the same index name at two
    /// levels — a reused name would let the inner loop's declaration shadow the
    /// outer one inside its own bound-check expression, silently indexing the
    /// wrong element).
    fn emitFreeTypeRefGeneral(self: *CdrGenerator, tr: ir.TypeRef, lval: []const u8, depth: usize) anyerror!void {
        switch (tr) {
            .string => |b| if (b == null) {
                try self.printI("zidl_cdr_free_str({s});\n", .{lval});
            },
            .wstring => |b| if (b == null) {
                try self.printI("zidl_cdr_free_wstr({s});\n", .{lval});
            },
            .sequence => |seq| {
                // _release == false means this sequence is a non-owning view
                // over caller-owned/static/stack storage (the OMG C sequence
                // mapping's escape hatch for zero-copy borrowed data) -- must
                // not free elements or the buffer in that case, or _free()
                // corrupts memory it doesn't own.
                try self.printI("if ({s}._release) {{\n", .{lval});
                self.indent_depth += 1;
                try self.emitFreeSeqElementsGeneral(seq.element.*, lval, depth);
                const elem_c = try self.elemCType(seq.element.*);
                defer self.alloc.free(elem_c);
                try self.printI("zidl_cdr_free({s}._buffer, {s}._maximum * sizeof({s}));\n", .{ lval, lval, elem_c });
                self.indent_depth -= 1;
                try self.writeI("}\n");
            },
            .map => |m| {
                if (typeRefHasSequence(m.key.*) or typeRefHasSequence(m.value.*)) {
                    try self.printI("if ({s}._release) for (uint32_t _mf{d}=0; _mf{d}<{s}._length; ++_mf{d}) {{\n", .{ lval, depth, depth, lval, depth });
                    const key = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_mf{d}].key", .{ lval, depth });
                    defer self.alloc.free(key);
                    const value = try std.fmt.allocPrint(self.alloc, "{s}._buffer[_mf{d}].value", .{ lval, depth });
                    defer self.alloc.free(value);
                    try self.emitFreeTypeRefGeneral(m.key.*, key, depth + 1);
                    try self.emitFreeTypeRefGeneral(m.value.*, value, depth + 1);
                    try self.writeI("}\n");
                }
                try self.printI("if ({s}._release) zidl_cdr_free({s}._buffer, {s}._maximum * sizeof(*{s}._buffer));\n", .{ lval, lval, lval, lval });
                try self.printI("{s}._buffer=NULL; {s}._length={s}._maximum=0; {s}._release=false;\n", .{ lval, lval, lval, lval });
            },
            .named => |td| switch (td) {
                .typedef => |t| if (t.dimensions.len == 0) {
                    try self.emitFreeTypeRefGeneral(t.type_ref, lval, depth);
                } else {
                    try self.emitFreeArrayElementsGeneral(t.type_ref, lval, t.dimensions, depth);
                },
                .struct_ => |ns| if (structHasSequenceFields(ns)) {
                    const ns_c = try self.prefixedCName(ns.qualified_name);
                    defer self.alloc.free(ns_c);
                    try self.printI("{s}_free(&{s});\n", .{ ns_c, lval });
                },
                .union_ => |nu| if (unionHasSequenceFields(nu)) {
                    const nu_c = try self.prefixedCName(nu.qualified_name);
                    defer self.alloc.free(nu_c);
                    try self.printI("{s}_free(&{s});\n", .{ nu_c, lval });
                },
                else => {},
            },
            else => {},
        }
    }

    /// Emit free loops for an array field/element whose element type
    /// (recursively) needs freeing. Recursive to handle multi-dimensional
    /// arrays (e.g. string[2][3], Foo[4] where Foo itself owns heap fields).
    fn emitFreeArrayElementsGeneral(
        self: *CdrGenerator,
        elem_tr: ir.TypeRef,
        lval: []const u8,
        dims: []const u64,
        depth: usize,
    ) anyerror!void {
        const idx_var = try std.fmt.allocPrint(self.alloc, "_fai{d}", .{depth});
        defer self.alloc.free(idx_var);
        try self.printI("{{ uint32_t {s}; for ({s} = 0; {s} < {d}u; {s}++) {{\n", .{
            idx_var, idx_var, idx_var, dims[0], idx_var,
        });
        self.indent_depth += 1;
        const elem_lval = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ lval, idx_var });
        defer self.alloc.free(elem_lval);
        if (dims.len > 1) {
            try self.emitFreeArrayElementsGeneral(elem_tr, elem_lval, dims[1..], depth + 1);
        } else {
            try self.emitFreeTypeRefGeneral(elem_tr, elem_lval, depth + 1);
        }
        self.indent_depth -= 1;
        try self.writeI("}\n");
        try self.writeI("}\n");
    }

    /// Emit a free loop for the elements of a sequence whose element type
    /// (recursively) needs freeing, before the sequence's own buffer is freed.
    fn emitFreeSeqElementsGeneral(self: *CdrGenerator, elem_tr: ir.TypeRef, seq_lval: []const u8, depth: usize) anyerror!void {
        if (!typeRefHasSequence(elem_tr)) return;
        const idx_var = try std.fmt.allocPrint(self.alloc, "_fsi{d}", .{depth});
        defer self.alloc.free(idx_var);
        try self.printI("{{ uint32_t {s};\n", .{idx_var});
        self.indent_depth += 1;
        try self.printI("for ({s} = 0; {s} < {s}._length; {s}++) {{\n", .{ idx_var, idx_var, seq_lval, idx_var });
        self.indent_depth += 1;
        const elem_lval = try std.fmt.allocPrint(self.alloc, "{s}._buffer[{s}]", .{ seq_lval, idx_var });
        defer self.alloc.free(elem_lval);
        try self.emitFreeTypeRefGeneral(elem_tr, elem_lval, depth + 1);
        self.indent_depth -= 1;
        try self.writeI("}\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
    }

    /// An unbounded wstring member's default: its units copied into storage
    /// from the registered allocator, which zidl_cdr_free_wstr releases. As
    /// for a string default, the member is replaced only once the copy
    /// exists; an optional one is set only while absent, unless constructing.
    fn emitWideHeapDefault(self: *CdrGenerator, s: *const ir.Struct, m: ir.StructMember, idx: usize, units: []const u16, from_default_ctor: bool) !void {
        const optional = m.annotations.is_optional;
        const bit = if (optional) optBitIdxForMember(s.*, idx) else 0;
        if (optional and !from_default_ctor) {
            try self.printI("if (!(_v->_present & (1ULL << {d}u))) {{\n", .{bit});
            self.indent_depth += 1;
        }
        try self.printI("{{ static const uint16_t _w_default[] = {{", .{});
        for (units) |unit| try self.print("{d}, ", .{unit});
        try self.write("0};\n");
        self.indent_depth += 1;
        try self.printI("uint16_t *_s_{s} = (uint16_t *)zidl_cdr_alloc(sizeof _w_default);\n", .{m.name});
        try self.printI("if (_s_{s}) {{\n", .{m.name});
        self.indent_depth += 1;
        try self.printI("memcpy(_s_{s}, _w_default, sizeof _w_default);\n", .{m.name});
        if (!optional and !from_default_ctor) try self.printI("zidl_cdr_free_wstr(_v->{s});\n", .{m.name});
        try self.printI("_v->{s} = _s_{s};\n", .{ m.name, m.name });
        if (optional) try self.printI("_v->_present |= (1ULL << {d}u);\n", .{bit});
        self.indent_depth -= 1;
        try self.writeI(if (from_default_ctor) "}\n" else "} else return ZIDL_CDR_OVERFLOW;\n");
        self.indent_depth -= 1;
        try self.writeI("}\n");
        if (optional and !from_default_ctor) {
            self.indent_depth -= 1;
            try self.writeI("}\n");
        }
    }

    fn emitMemberDefaultAssign(
        self: *CdrGenerator,
        s: *const ir.Struct,
        m: ir.StructMember,
        idx: usize,
        named_dv: ir.AnnotationParamValue,
        from_default_ctor: bool,
    ) !void {
        // A default naming a constant is the constant's value (resolved when
        // building the IR): C has no scopes to find the name in, as the
        // constant is #defined with its module prefix, and a string value then
        // takes the literal's paths (copied, or checked against a bound).
        const dv = if (named_dv == .scoped_name) m.annotations.default_constant orelse named_dv else named_dv;
        const is_string = switch (dv) {
            .string => true,
            else => false,
        };
        // A wide string default, as the UTF-16 units a wstring member holds.
        const wide_units: ?[]u16 = switch (dv) {
            .wide_string => |cps| try utf16Units(self.alloc, cps),
            else => null,
        };
        defer if (wide_units) |u| self.alloc.free(u);
        if (wide_units) |units| if (boundedStringElem(m.type_ref) == null and cdr_skip.resolveAlias(m.type_ref) == .wstring) {
            return self.emitWideHeapDefault(s, m, idx, units, from_default_ctor);
        };
        if (is_string or wide_units != null) {
            if (boundedStringElem(m.type_ref)) |bound| if (bound.wide or wide_units == null) {
                if (m.annotations.is_optional and !from_default_ctor) {
                    const bit = optBitIdxForMember(s.*, idx);
                    try self.printI("if (!(_v->_present & (1ULL << {d}u))) {{\n", .{bit});
                    self.indent_depth += 1;
                }
                // Inline storage owns no allocation. Use an initializer so wide
                // strings have uint16_t units independent of host wchar_t size.
                try self.printI("{{ const {s} _default[] = {{", .{if (bound.wide) "uint16_t" else "char"});
                const text = if (wide_units == null) dv.string else "";
                var i: usize = 0;
                var units: u64 = 0;
                if (wide_units) |wu| for (wu) |unit| try self.print("{d}, ", .{unit});
                if (wide_units) |wu| units = wu.len;
                while (i < text.len) {
                    if (bound.wide) {
                        const len = try std.unicode.utf8ByteSequenceLength(text[i]);
                        const cp = try std.unicode.utf8Decode(text[i..][0..len]);
                        if (cp <= 0xffff) {
                            try self.print("{d}, ", .{cp});
                        } else {
                            try self.print("{d}, {d}, ", .{ 0xd800 + ((cp - 0x10000) >> 10), 0xdc00 + ((cp - 0x10000) & 0x3ff) });
                        }
                        units += if (cp <= 0xffff) @as(u64, 1) else 2;
                        i += len;
                    } else {
                        try self.print("(char){d}, ", .{text[i]});
                        units += 1;
                        i += 1;
                    }
                }
                if (units > bound.n) return error.DefaultStringTooLong;
                try self.print("0}}; memcpy(_v->{s}, _default, sizeof _default); }}\n", .{m.name});
                if (m.annotations.is_optional) {
                    try self.printI("_v->_present |= (1ULL << {d}u);\n", .{optBitIdxForMember(s.*, idx)});
                    if (!from_default_ctor) {
                        self.indent_depth -= 1;
                        try self.writeI("}\n");
                    }
                }
                return;
            };
        }
        const dv_str = try self.defaultValueToC(dv, m.type_ref);
        defer self.alloc.free(dv_str);

        if (m.annotations.is_optional) {
            const bit_idx = optBitIdxForMember(s.*, idx);
            if (!from_default_ctor) {
                try self.printI("if (!(_v->_present & (1ULL << {d}u))) {{\n", .{bit_idx});
                self.indent_depth += 1;
            }
            if (is_string) {
                // strdup can return NULL on OOM; only assign on success.
                try self.printI("char *_s_{s} = {s};\n", .{ m.name, dv_str });
                try self.printI("if (_s_{s}) {{\n", .{m.name});
                self.indent_depth += 1;
                try self.printI("_v->{s} = _s_{s};\n", .{ m.name, m.name });
                try self.printI("_v->_present |= (1ULL << {d}u);\n", .{bit_idx});
                self.indent_depth -= 1;
                try self.writeI(if (from_default_ctor) "}\n" else "} else return ZIDL_CDR_OVERFLOW;\n");
            } else {
                try self.printI("_v->{s} = {s};\n", .{ m.name, dv_str });
                try self.printI("_v->_present |= (1ULL << {d}u);\n", .{bit_idx});
            }
            if (!from_default_ctor) {
                self.indent_depth -= 1;
                try self.writeI("}\n");
            }
        } else if (is_string) {
            try self.printI("char *_s_{s} = {s};\n", .{ m.name, dv_str });
            try self.printI("if (_s_{s}) {{\n", .{m.name});
            self.indent_depth += 1;
            if (!from_default_ctor) {
                // Preserve the existing required string on OOM; only replace it
                // after the default string allocation succeeds.
                try self.printI("zidl_cdr_free_str(_v->{s});\n", .{m.name});
            }
            try self.printI("_v->{s} = _s_{s};\n", .{ m.name, m.name });
            self.indent_depth -= 1;
            try self.writeI(if (from_default_ctor) "}\n" else "} else return ZIDL_CDR_OVERFLOW;\n");
        } else {
            try self.printI("_v->{s} = {s};\n", .{ m.name, dv_str });
        }
    }

    fn emitNestedStructDefault(
        self: *CdrGenerator,
        field_expr: []const u8,
        tr: ir.TypeRef,
        dimensions: []const u64,
        dim_idx: usize,
    ) !void {
        try self.emitNestedStructDefaults(.full_default, field_expr, tr, dimensions, dim_idx);
    }

    fn emitNestedStructApplyDefaults(
        self: *CdrGenerator,
        field_expr: []const u8,
        tr: ir.TypeRef,
        dimensions: []const u64,
        dim_idx: usize,
    ) !void {
        try self.emitNestedStructDefaults(.apply_defaults, field_expr, tr, dimensions, dim_idx);
    }

    const NestedDefaultMode = enum {
        full_default,
        apply_defaults,
    };

    fn emitNestedStructDefaults(
        self: *CdrGenerator,
        mode: NestedDefaultMode,
        field_expr: []const u8,
        tr: ir.TypeRef,
        dimensions: []const u64,
        dim_idx: usize,
    ) !void {
        if (!typeRefHasStructDefault(tr) and !typeRefHasEnumDefault(tr)) return;
        if (dimensions.len > 0) {
            const idx_name = try std.fmt.allocPrint(self.alloc, "_di{d}", .{dim_idx});
            defer self.alloc.free(idx_name);
            try self.printI("{{ uint64_t {s}; for ({s} = 0; {s} < {d}ull; {s}++) {{\n", .{
                idx_name, idx_name, idx_name, dimensions[0], idx_name,
            });
            self.indent_depth += 1;
            const elem_expr = try std.fmt.allocPrint(self.alloc, "{s}[{s}]", .{ field_expr, idx_name });
            defer self.alloc.free(elem_expr);
            try self.emitNestedStructDefaults(mode, elem_expr, tr, dimensions[1..], dim_idx + 1);
            self.indent_depth -= 1;
            try self.writeI("}\n");
            try self.writeI("}\n");
            return;
        }
        switch (tr) {
            .named => |td| switch (td) {
                .struct_ => |nested| {
                    if (!structHasDefault(nested)) return;
                    const nested_c = try self.prefixedCName(nested.qualified_name);
                    defer self.alloc.free(nested_c);
                    switch (mode) {
                        .full_default => try self.printI("{s}_default(&{s});\n", .{ nested_c, field_expr }),
                        .apply_defaults => {
                            try self.printI("_rc = {s}_apply_defaults(&{s});\n", .{ nested_c, field_expr });
                            try self.writeI("if (_rc) return _rc;\n");
                        },
                    }
                },
                .enum_ => |e| if (enumDefaultLiteral(e)) |lit| {
                    const value = try self.defaultValueToC(.{ .scoped_name = lit }, tr);
                    defer self.alloc.free(value);
                    try self.printI("{s} = {s};\n", .{ field_expr, value });
                },
                .typedef => |t| try self.emitNestedStructDefaults(mode, field_expr, t.type_ref, t.dimensions, dim_idx),
                else => {},
            },
            else => {},
        }
    }

    /// Format an `AnnotationParamValue` as a C literal expression.
    fn defaultValueToC(self: *CdrGenerator, dv: ir.AnnotationParamValue, type_ref: ir.TypeRef) ![]u8 {
        return switch (dv) {
            .integer => |v| std.fmt.allocPrint(self.alloc, "{f}", .{interface.cIntegerLiteral(v)}),
            .long_float => |v| blk: {
                const resolved = cdr_skip.resolveAlias(type_ref);
                if (resolved == .base and resolved.base == .long_double)
                    break :blk std.fmt.allocPrint(self.alloc, "((ZidlFloat128){{{{{f}}}}})", .{interface.binary128Octets(v)});
                break :blk interface.cLongFloatDefault(self.alloc, v, resolved);
            },
            .float => |v| blk: {
                const resolved = cdr_skip.resolveAlias(type_ref);
                const suffix = if (resolved == .base and resolved.base == .float) "f" else "";
                break :blk std.fmt.allocPrint(self.alloc, "{f}{s}", .{ interface.floatLiteral(v), suffix });
            },
            .boolean => |v| self.alloc.dupe(u8, if (v) "1" else "0"),
            .character => |v| if (std.ascii.isPrint(v) and v != '\'' and v != '\\')
                std.fmt.allocPrint(self.alloc, "'{c}'", .{v})
            else
                std.fmt.allocPrint(self.alloc, "((char)0x{X:0>2})", .{v}),
            .string => |s| blk: {
                const esc = try escapeStringC(self.alloc, s);
                defer self.alloc.free(esc);
                break :blk std.fmt.allocPrint(self.alloc, "zidl_cdr_strdup(\"{s}\")", .{esc});
            },
            .wide_character => |v| std.fmt.allocPrint(self.alloc, "{d}", .{v}),
            .scoped_name => |n| self.scopedNameDefaultToC(n, type_ref),
            else => self.alloc.dupe(u8, "0"),
        };
    }

    fn scopedNameDefaultToC(self: *CdrGenerator, name: []const u8, type_ref: ir.TypeRef) ![]u8 {
        return switch (type_ref) {
            .named => |td| switch (td) {
                .enum_, .bitmask => {
                    const c_name = try self.prefixedCName(ir.typeDeclQualifiedName(td));
                    defer self.alloc.free(c_name);
                    return std.fmt.allocPrint(self.alloc, "{s}_{s}", .{ c_name, name });
                },
                .typedef => |t| if (t.dimensions.len == 0)
                    self.scopedNameDefaultToC(name, t.type_ref)
                else
                    self.alloc.dupe(u8, name),
                else => self.alloc.dupe(u8, name),
            },
            else => self.alloc.dupe(u8, name),
        };
    }

    /// Return the C type string for a sequence element (used in malloc cast).
    /// Caller owns the result.
    fn elemCType(self: *CdrGenerator, tr: ir.TypeRef) ![]u8 {
        return switch (tr) {
            .base => |b| self.alloc.dupe(u8, baseToCType(b)),
            .named => |td| self.prefixedCName(ir.typeDeclQualifiedName(td)),
            .string => |b| if (b) |n| std.fmt.allocPrint(self.alloc, "char[{d}]", .{n + 1}) else self.alloc.dupe(u8, "char *"),
            .wstring => |b| if (b) |n| std.fmt.allocPrint(self.alloc, "uint16_t[{d}]", .{n + 1}) else self.alloc.dupe(u8, "uint16_t *"),
            .map => seqElemKeyC(self.alloc, self.opts.type_prefix, tr),
            .sequence => |seq| blk: {
                const key = try seqElemKeyC(self.alloc, self.opts.type_prefix, seq.element.*);
                defer self.alloc.free(key);
                break :blk std.fmt.allocPrint(self.alloc, "{s}_seq", .{key});
            },
            else => self.alloc.dupe(u8, "void *"),
        };
    }
};

/// Map IDL base type to C CDR write function name.
fn baseCWriteFn(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "zidl_cdr_write_bool",
        .octet, .uint8 => "zidl_cdr_write_u8",
        .char => "zidl_cdr_write_char",
        .wchar => "zidl_cdr_write_u16",
        .int8 => "zidl_cdr_write_i8",
        .short, .int16 => "zidl_cdr_write_i16",
        .long, .int32 => "zidl_cdr_write_i32",
        .long_long, .int64 => "zidl_cdr_write_i64",
        .unsigned_short, .uint16 => "zidl_cdr_write_u16",
        .unsigned_long, .uint32 => "zidl_cdr_write_u32",
        .unsigned_long_long, .uint64 => "zidl_cdr_write_u64",
        .float => "zidl_cdr_write_f32",
        .double => "zidl_cdr_write_f64",
        .long_double => "zidl_cdr_write_f128",
        .any, .object, .value_base => "// unsupported",
    };
}

/// Map IDL base type to C CDR read function name.
fn baseCReadFn(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .boolean => "zidl_cdr_read_bool",
        .octet, .uint8 => "zidl_cdr_read_u8",
        .char => "zidl_cdr_read_char",
        .wchar => "zidl_cdr_read_u16",
        .int8 => "zidl_cdr_read_i8",
        .short, .int16 => "zidl_cdr_read_i16",
        .long, .int32 => "zidl_cdr_read_i32",
        .long_long, .int64 => "zidl_cdr_read_i64",
        .unsigned_short, .uint16 => "zidl_cdr_read_u16",
        .unsigned_long, .uint32 => "zidl_cdr_read_u32",
        .unsigned_long_long, .uint64 => "zidl_cdr_read_u64",
        .float => "zidl_cdr_read_f32",
        .double => "zidl_cdr_read_f64",
        .long_double => "zidl_cdr_read_f128",
        .any, .object, .value_base => "// unsupported",
    };
}

/// Map enum bit_bound to the C CDR function suffix (e.g. "u32").
fn enumCStorageType(annotations: ir.EnumAnnotations) []const u8 {
    const bound = annotations.bit_bound orelse 32;
    return if (bound <= 8) "u8" else if (bound <= 16) "u16" else if (bound <= 32) "u32" else "u64";
}

/// Map enum bit_bound to the C type name used in casts (e.g. "uint32_t").
fn enumCTypeName(annotations: ir.EnumAnnotations) []const u8 {
    const bound = annotations.bit_bound orelse 32;
    return if (bound <= 8) "uint8_t" else if (bound <= 16) "uint16_t" else if (bound <= 32) "uint32_t" else "uint64_t";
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

/// Collect all named TypeDecls from `items` recursively, in source order.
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

/// Collect named type stems that `td` directly depends on (for `#include`).
/// Results are stored in `out_set` (key = stem such as `"Foo_Bar"`; owned by caller).
fn collectHeaderDeps(
    alloc: std.mem.Allocator,
    td: ir.TypeDecl,
    my_stem: []const u8,
    out_set: *std.StringHashMapUnmanaged(void),
) !void {
    switch (td) {
        .struct_ => |s| {
            if (s.base) |b| try addNamedDep(alloc, ir.typeDeclQualifiedName(b), my_stem, out_set);
            for (s.members) |m| if (externalTag(m) == null) try collectTypeRefDeps(alloc, m.type_ref, my_stem, out_set);
        },
        .union_ => |u| {
            try collectTypeRefDeps(alloc, u.discriminant, my_stem, out_set);
            for (u.cases) |c| if (externalTag(c) == null) try collectTypeRefDeps(alloc, c.type_ref, my_stem, out_set);
        },
        .exception => |e| try collectHeaderDeps(alloc, .{ .struct_ = e.as_struct }, my_stem, out_set),
        .typedef => |t| try collectTypeRefDeps(alloc, t.type_ref, my_stem, out_set),
        .interface => |iface| {
            for (iface.bases) |b| try addNamedDep(alloc, ir.typeDeclQualifiedName(b), my_stem, out_set);
            for (iface.operations) |op| {
                if (op.return_type) |rt| try collectTypeRefDeps(alloc, rt, my_stem, out_set);
                for (op.params) |p| try collectTypeRefDeps(alloc, p.type_ref, my_stem, out_set);
            }
            for (iface.attributes) |a| try collectTypeRefDeps(alloc, a.type_ref, my_stem, out_set);
        },
        .bitset => |bs| {
            if (bs.base) |b| try addNamedDep(alloc, ir.typeDeclQualifiedName(b), my_stem, out_set);
        },
        .bitmask, .enum_, .native => {},
    }
}

/// The struct or union an external member or case points at by its tag,
/// which its header needs no include for: two types may point at each other.
/// Fails at an `@external` array whose element is a struct or union of this
/// spec defined after the member: C's `T (*)[N]` needs `T` complete, so only
/// a non-array member points at a type yet to be defined.
fn rejectIncompleteExternalArrays(alloc: std.mem.Allocator, opts: interface.Options, spec: *const ir.Spec) !void {
    var local = std.AutoHashMapUnmanaged(*const anyopaque, void).empty;
    defer local.deinit(alloc);
    try collectLocalAggregates(alloc, spec.items, &local);
    var seen = std.AutoHashMapUnmanaged(*const anyopaque, void).empty;
    defer seen.deinit(alloc);
    try checkExternalArraysIn(alloc, opts, spec.items, &local, &seen);
}

fn aggregatePtr(td: ir.TypeDecl) ?*const anyopaque {
    return switch (td) {
        .struct_ => |s| s,
        .union_ => |u| u,
        else => null,
    };
}

fn collectLocalAggregates(alloc: std.mem.Allocator, items: []const ir.ModuleItem, out: *std.AutoHashMapUnmanaged(*const anyopaque, void)) !void {
    for (items) |item| switch (item) {
        .module => |m| try collectLocalAggregates(alloc, m.items, out),
        .type_decl => |td| if (aggregatePtr(td)) |p| try out.put(alloc, p, {}),
        else => {},
    };
}

fn checkExternalArraysIn(
    alloc: std.mem.Allocator,
    opts: interface.Options,
    items: []const ir.ModuleItem,
    local: *const std.AutoHashMapUnmanaged(*const anyopaque, void),
    seen: *std.AutoHashMapUnmanaged(*const anyopaque, void),
) !void {
    for (items) |item| switch (item) {
        .module => |m| try checkExternalArraysIn(alloc, opts, m.items, local, seen),
        .type_decl => |td| {
            switch (td) {
                .struct_ => |s| for (s.members) |m| try checkExternalArray(opts, s.qualified_name, m, local, seen),
                .union_ => |u| for (u.cases) |c| try checkExternalArray(opts, u.qualified_name, c, local, seen),
                else => {},
            }
            if (aggregatePtr(td)) |p| try seen.put(alloc, p, {});
        },
        else => {},
    };
}

fn checkExternalArray(
    opts: interface.Options,
    owner: []const u8,
    m: anytype,
    local: *const std.AutoHashMapUnmanaged(*const anyopaque, void),
    seen: *const std.AutoHashMapUnmanaged(*const anyopaque, void),
) !void {
    if (!m.annotations.is_external or m.dimensions.len == 0) return;
    var tr = m.type_ref;
    while (tr == .named and tr.named == .typedef and tr.named.typedef.dimensions.len == 0) tr = tr.named.typedef.type_ref;
    if (tr != .named) return;
    const p = aggregatePtr(tr.named) orelse return;
    if (local.contains(p) and !seen.contains(p))
        return opts.unsupportedMember("C", owner, m.name, "an @external array of a struct or union defined after it is not supported yet", error.UnsupportedExternalMember);
}

fn externalTag(m: anytype) ?ir.TypeDecl {
    // A pointer to an array needs its element complete: an external array's
    // header includes its element's as an inline member's does.
    if (!m.annotations.is_external or m.dimensions.len != 0) return null;
    return switch (m.type_ref) {
        .named => |td| switch (td) {
            .struct_, .union_ => td,
            else => null,
        },
        else => null,
    };
}

/// The headers a type's `_cdr.c` needs beyond its own: those of the types its
/// external members point at by tag.
fn collectExternalSourceDeps(
    alloc: std.mem.Allocator,
    td: ir.TypeDecl,
    my_stem: []const u8,
    out_set: *std.StringHashMapUnmanaged(void),
) !void {
    switch (td) {
        .struct_ => |s| for (s.members) |m| if (externalTag(m)) |t| try addNamedDep(alloc, ir.typeDeclQualifiedName(t), my_stem, out_set),
        .union_ => |u| for (u.cases) |c| if (externalTag(c)) |t| try addNamedDep(alloc, ir.typeDeclQualifiedName(t), my_stem, out_set),
        .exception => |e| try collectExternalSourceDeps(alloc, .{ .struct_ = e.as_struct }, my_stem, out_set),
        else => {},
    }
}

fn collectTypeRefDeps(
    alloc: std.mem.Allocator,
    tr: ir.TypeRef,
    my_stem: []const u8,
    out_set: *std.StringHashMapUnmanaged(void),
) !void {
    switch (tr) {
        .named => |named_td| try addNamedDep(alloc, ir.typeDeclQualifiedName(named_td), my_stem, out_set),
        .sequence => |s| try collectTypeRefDeps(alloc, s.element.*, my_stem, out_set),
        .map => |m| {
            try collectTypeRefDeps(alloc, m.key.*, my_stem, out_set);
            try collectTypeRefDeps(alloc, m.value.*, my_stem, out_set);
        },
        else => {},
    }
}

fn addNamedDep(
    alloc: std.mem.Allocator,
    qname: []const u8,
    my_stem: []const u8,
    out_set: *std.StringHashMapUnmanaged(void),
) !void {
    const dep = try interface.cNameFromQualified(alloc, qname);
    defer alloc.free(dep);
    if (std.mem.eql(u8, dep, my_stem)) return;
    if (out_set.contains(dep)) return;
    const k = try alloc.dupe(u8, dep);
    errdefer alloc.free(k);
    try out_set.put(alloc, k, {});
}

/// Generate a single-type header into `out`.
fn generateTypeHeader(
    alloc: std.mem.Allocator,
    td: ir.TypeDecl,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    const qname = ir.typeDeclQualifiedName(td);
    const type_stem = try interface.cNameFromQualified(alloc, qname);
    defer alloc.free(type_stem);

    // Collect header dependencies.
    var deps = std.StringHashMapUnmanaged(void).empty;
    defer {
        var it = deps.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        deps.deinit(alloc);
    }
    try collectHeaderDeps(alloc, td, type_stem, &deps);

    // Include guard: use prefix + type stem.
    const prefix = opts.header_guard_prefix;
    const guard = try std.fmt.allocPrint(alloc, "{s}{s}_H", .{ prefix, type_stem });
    defer alloc.free(guard);
    for (guard) |*c| c.* = if (std.ascii.isAlphanumeric(c.*)) std.ascii.toUpper(c.*) else '_';

    var gen = Generator{
        .alloc = alloc,
        .opts = opts,
        .out = out,
        .seq_emitted = .empty,
        .scalar_typedef_emitted = .empty,
        .forward_decl_emitted = .empty,
        .enum_emitted = .empty,
        .guarded_seqs = true,
    };
    const self_c_name = try gen.prefixedCName(qname);
    defer alloc.free(self_c_name);
    gen.split_self_c_name = self_c_name;
    defer {
        var it = gen.seq_emitted.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        gen.seq_emitted.deinit(alloc);
        gen.maps.deinit(alloc);
        var it2 = gen.scalar_typedef_emitted.keyIterator();
        while (it2.next()) |k| alloc.free(k.*);
        gen.scalar_typedef_emitted.deinit(alloc);
        var itf = gen.forward_decl_emitted.keyIterator();
        while (itf.next()) |k| alloc.free(k.*);
        gen.forward_decl_emitted.deinit(alloc);
        var it3 = gen.enum_emitted.keyIterator();
        while (it3.next()) |k| alloc.free(k.*);
        gen.enum_emitted.deinit(alloc);
    }

    try gen.print("/* Generated by zidl from {s}.idl — DO NOT EDIT */\n\n", .{opts.input_stem});
    if (opts.pragma_once) {
        try gen.write("#pragma once\n\n");
    } else {
        try gen.print("#ifndef {s}\n#define {s}\n\n", .{ guard, guard });
    }
    try gen.write("#include <stdint.h>\n");
    if (opts.no_typesupport and interface.typeUsesBinary128(td)) try gen.write("#include \"zidl_cdr.h\"\n");
    try gen.write("#include <stdbool.h>\n");
    if (!opts.no_typesupport) {
        switch (td) {
            // Unions declare CDR prototypes too (`emitUnionCdrProtos`), and
            // exceptions as structs do.
            .struct_, .exception, .union_ => try gen.write("#include \"zidl_cdr.h\"\n"),
            else => if (interface.typeUsesBinary128(td)) try gen.write("#include \"zidl_cdr.h\"\n"),
        }
    }

    // Include headers for dependencies.
    var it = deps.keyIterator();
    while (it.next()) |k| {
        try gen.print("#include \"{s}.h\"\n", .{k.*});
    }
    try gen.write("\n");
    if (opts.extern_c) {
        try gen.write("#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n");
    }

    // Sequence typedefs for this type.
    try gen.scanTypeDeclForSeqs(td);

    // For entity interfaces: emit the opaque handle typedef here so that
    // the free function declarations below compile when this header is included standalone;
    // for listeners, the typedef of the callback struct `emitInterface` defines.
    // (In the single-file path these are emitted by scanItemsForEntityTypedefs and
    // scanItemsForListenerStructs.)
    if (opts.generate_interfaces) {
        switch (td) {
            .interface => |iface| {
                const c_name = try gen.prefixedCName(iface.qualified_name);
                defer alloc.free(c_name);
                if (isListenerInterface(iface)) {
                    try gen.print("typedef struct {s} {s};\n\n", .{ c_name, c_name });
                } else {
                    try gen.print("typedef struct {s}_s *{s};\n\n", .{ c_name, c_name });
                }
            },
            else => {},
        }
    }

    // Type definition (emitStruct already emits CDR prototypes when typesupport is on).
    try gen.emitTypeDecl(td);
    try gen.emitMapEntries();

    if (opts.extern_c) {
        try gen.write("\n#ifdef __cplusplus\n}\n#endif\n");
    }
    if (!opts.pragma_once) {
        try gen.print("#endif /* {s} */\n", .{guard});
    }
}

/// The UTF-16 units of a wide string's code points. A NUL is refused: a
/// wstring is NUL-terminated, and zidl_cdr_free_wstr measures it so.
fn utf16Units(alloc: std.mem.Allocator, cps: []const u32) ![]u16 {
    var out = std.ArrayList(u16).empty;
    errdefer out.deinit(alloc);
    for (cps) |cp| {
        if (cp == 0) return error.DefaultStringHasNul;
        if (cp >= 0x10000) {
            try out.append(alloc, @intCast(0xD800 + ((cp - 0x10000) >> 10)));
            try out.append(alloc, @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF)));
        } else try out.append(alloc, @intCast(cp));
    }
    return out.toOwnedSlice(alloc);
}

/// Generate a single-type CDR source file into `out`.
fn generateTypeCdrSource(
    alloc: std.mem.Allocator,
    td: ir.TypeDecl,
    opts: interface.Options,
    type_stem: []const u8,
    out: *std.ArrayList(u8),
) !void {
    var gen = CdrGenerator{ .alloc = alloc, .opts = opts, .out = out };
    try gen.print("/* Generated by zidl from {s}.idl — DO NOT EDIT */\n\n", .{opts.input_stem});
    try gen.print("#include \"{s}.h\"\n", .{type_stem});
    var external_deps: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = external_deps.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        external_deps.deinit(alloc);
    }
    try collectExternalSourceDeps(alloc, td, type_stem, &external_deps);
    const dep_names = try alloc.alloc([]const u8, external_deps.count());
    defer alloc.free(dep_names);
    var dep_it = external_deps.keyIterator();
    var n: usize = 0;
    while (dep_it.next()) |k| : (n += 1) dep_names[n] = k.*;
    std.mem.sort([]const u8, dep_names, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (dep_names) |dep| try gen.print("#include \"{s}.h\"\n", .{dep});
    try gen.write("#include \"zidl_cdr.h\"\n");
    try gen.write("#include <string.h>\n\n");
    try gen.emitTypeDecl(td);
}

/// Generate the aggregate `<stem>_all.h` that includes every per-type header.
fn generateAggregateHeader(
    alloc: std.mem.Allocator,
    type_decls: []const ir.TypeDecl,
    opts: interface.Options,
    out: *std.ArrayList(u8),
) !void {
    const prefix = opts.header_guard_prefix;
    const guard = try std.fmt.allocPrint(alloc, "{s}{s}_ALL_H", .{ prefix, opts.input_stem });
    defer alloc.free(guard);
    for (guard) |*c| c.* = if (std.ascii.isAlphanumeric(c.*)) std.ascii.toUpper(c.*) else '_';

    var gen = Generator{
        .alloc = alloc,
        .opts = opts,
        .out = out,
        .seq_emitted = .empty,
        .scalar_typedef_emitted = .empty,
        .forward_decl_emitted = .empty,
        .enum_emitted = .empty,
    };
    defer {
        var it = gen.seq_emitted.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        gen.seq_emitted.deinit(alloc);
        var it2 = gen.scalar_typedef_emitted.keyIterator();
        while (it2.next()) |k| alloc.free(k.*);
        gen.scalar_typedef_emitted.deinit(alloc);
        var itf = gen.forward_decl_emitted.keyIterator();
        while (itf.next()) |k| alloc.free(k.*);
        gen.forward_decl_emitted.deinit(alloc);
        var it3 = gen.enum_emitted.keyIterator();
        while (it3.next()) |k| alloc.free(k.*);
        gen.enum_emitted.deinit(alloc);
    }

    try gen.print("/* Generated by zidl from {s}.idl — DO NOT EDIT */\n\n", .{opts.input_stem});
    if (opts.pragma_once) {
        try gen.write("#pragma once\n\n");
    } else {
        try gen.print("#ifndef {s}\n#define {s}\n\n", .{ guard, guard });
    }
    for (type_decls) |td| {
        const qname = ir.typeDeclQualifiedName(td);
        const type_stem = try interface.cNameFromQualified(alloc, qname);
        defer alloc.free(type_stem);
        try gen.print("#include \"{s}.h\"\n", .{type_stem});
    }
    if (opts.pragma_once) {
        try gen.write("\n");
    } else {
        try gen.print("\n#endif /* {s} */\n", .{guard});
    }
}

/// Split-file mode entry point: one header+CDR pair per named type, plus aggregate.
pub fn generateSplitFiles(
    alloc: std.mem.Allocator,
    io: std.Io,
    spec: *const ir.Spec,
    opts: interface.Options,
) !void {
    if (itemsHaveMaps(spec.items) and opts.generate_interfaces) return error.UnsupportedCMapBindings;

    if (!opts.no_typesupport) try @import("codec_validation.zig").validateWithOptions(alloc, spec, .{ .reject_long_double = false });
    // Collect all named type declarations in source order.
    var type_decls = std.ArrayListUnmanaged(ir.TypeDecl).empty;
    defer type_decls.deinit(alloc);
    try collectTypeDeclsFlat(alloc, spec.items, &type_decls);

    // Generate per-type header and (for structs/exceptions) CDR source.
    for (type_decls.items) |td| {
        const qname = ir.typeDeclQualifiedName(td);
        const type_stem = try interface.cNameFromQualified(alloc, qname);
        defer alloc.free(type_stem);

        // Header.
        var h_content = std.ArrayList(u8).empty;
        defer h_content.deinit(alloc);
        try generateTypeHeader(alloc, td, opts, &h_content);
        const h_filename = try std.fmt.allocPrint(alloc, "{s}.h", .{type_stem});
        defer alloc.free(h_filename);
        try writeOutputFile(alloc, io, opts, h_filename, h_content.items);

        // CDR source: structs, exceptions and unions get serialize/deserialize
        // (+ `_free`); standalone containers get their declared `_free` unless
        // `--c-no-free`.
        if (!opts.no_typesupport) {
            const wants_cdr = switch (td) {
                .struct_, .exception, .union_ => true,
                .typedef => |t| typedefHasStandaloneFree(t) and !opts.c_no_free,
                else => false,
            };
            if (wants_cdr) {
                var c_content = std.ArrayList(u8).empty;
                defer c_content.deinit(alloc);
                try generateTypeCdrSource(alloc, td, opts, type_stem, &c_content);
                const c_filename = try std.fmt.allocPrint(alloc, "{s}_cdr.c", .{type_stem});
                defer alloc.free(c_filename);
                try writeOutputFile(alloc, io, opts, c_filename, c_content.items);
            }
        }
    }

    // Aggregate header.
    var all_content = std.ArrayList(u8).empty;
    defer all_content.deinit(alloc);
    try generateAggregateHeader(alloc, type_decls.items, opts, &all_content);
    const all_filename = try std.fmt.allocPrint(alloc, "{s}_all.h", .{opts.input_stem});
    defer alloc.free(all_filename);
    try writeOutputFile(alloc, io, opts, all_filename, all_content.items);
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;
const parser_mod = @import("../parser.zig");
const semantic_mod = @import("../semantic/root.zig");

test "c_backend: infer a header stem for a module-only import" {
    const alloc = testing.allocator;
    var spec: ir.Spec = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .items = &.{},
        .imports = &.{"SharedTypes"},
    };
    defer spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateHeader(alloc, &spec, .{ .input_stem = "consumer" }, &out);
    try testing.expect(std.mem.indexOf(u8, out.items, "#include \"sharedtypes.h\"") != null);
}

/// Parse `source`, analyse, build IR, generate C header into a returned buffer.
/// Caller must call `.deinit(testing.allocator)` on the returned ArrayList.
fn testGen(source: []const u8, stem: []const u8) !std.ArrayList(u8) {
    return testGenFullOpts(source, stem, .{});
}

fn testGenFullOpts(source: []const u8, stem: []const u8, extra: struct {
    type_prefix: []const u8 = "",
    generate_interfaces: bool = false,
    pragma_once: bool = false,
    extern_c: bool = false,
    export_macro: []const u8 = "",
    no_typesupport: bool = false,
    no_typeobject_support: bool = false,
    c_no_free: bool = false,
    generate_views: bool = false,
}) !std.ArrayList(u8) {
    const alloc = testing.allocator;

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();

    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();

    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);

    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    const opts = interface.Options{
        .input_stem = stem,
        .generate_views = extra.generate_views,
        .type_prefix = extra.type_prefix,
        .generate_interfaces = extra.generate_interfaces,
        .pragma_once = extra.pragma_once,
        .extern_c = extra.extern_c,
        .export_macro = extra.export_macro,
        .no_typesupport = extra.no_typesupport,
        .no_typeobject_support = extra.no_typeobject_support,
        .c_no_free = extra.c_no_free,
    };
    try generateHeader(alloc, &ir_spec, opts, &out);

    return out;
}

/// Return true if `haystack` contains `needle`.
fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// Build IR from `source`, call `generateTypeHeader` for the TypeDecl at `idx`.
fn testGenTypeHeader(source: []const u8, stem: []const u8, idx: usize) !std.ArrayList(u8) {
    const alloc = testing.allocator;
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var decls = std.ArrayListUnmanaged(ir.TypeDecl).empty;
    defer decls.deinit(alloc);
    try collectTypeDeclsFlat(alloc, ir_spec.items, &decls);
    const opts = interface.Options{ .input_stem = stem };
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try generateTypeHeader(alloc, decls.items[idx], opts, &out);
    return out;
}

test "c_backend split: enum gets own header with guard" {
    var out = try testGenTypeHeader("enum Color { RED, GREEN, BLUE };", "color", 0);
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "#ifndef COLOR_H"));
    try testing.expect(has(s, "#define COLOR_H"));
    try testing.expect(has(s, "typedef enum {"));
    try testing.expect(has(s, "Color_RED = 0"));
    try testing.expect(has(s, "#endif /* COLOR_H */"));
    try testing.expect(!has(s, "zidl_cdr.h"));
}

test "c_backend split: struct includes deps and has seq guard" {
    var out = try testGenTypeHeader(
        \\enum Color { RED };
        \\struct Foo { Color c; sequence<long> items; };
    , "types", 1);
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "#include \"Color.h\""));
    try testing.expect(has(s, "#ifndef INT32_T_SEQ_DEFINED"));
    try testing.expect(has(s, "#define INT32_T_SEQ_DEFINED"));
    try testing.expect(has(s, "} int32_t_seq;"));
    try testing.expect(has(s, "#endif"));
    try testing.expect(has(s, "#include \"zidl_cdr.h\""));
}

test "c_backend split: an exception's header declares its CDR functions" {
    var out = try testGenTypeHeader("exception E { long code; };", "e", 0);
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "#include \"zidl_cdr.h\""));
    try testing.expect(has(out.items, "int E_serialize(ZidlCdrWriter *_w, const E *_v);"));
}

test "c_backend split: aggregate includes all types" {
    const alloc = testing.allocator;
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    const source = "enum Color { RED }; struct Foo { long x; };";
    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var decls = std.ArrayListUnmanaged(ir.TypeDecl).empty;
    defer decls.deinit(alloc);
    try collectTypeDeclsFlat(alloc, ir_spec.items, &decls);
    const opts = interface.Options{ .input_stem = "types" };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateAggregateHeader(alloc, decls.items, opts, &out);
    const s = out.items;
    try testing.expect(has(s, "#ifndef TYPES_ALL_H"));
    try testing.expect(has(s, "#include \"Color.h\""));
    try testing.expect(has(s, "#include \"Foo.h\""));
}

test "c_backend: header guard and includes" {
    var out = try testGen("struct Dummy { long x; };", "my_types");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "ifndef MY_TYPES_H"));
    try testing.expect(has(s, "define MY_TYPES_H"));
    try testing.expect(has(s, "#include <stdint.h>"));
    try testing.expect(has(s, "#include <stdbool.h>"));
    try testing.expect(has(s, "endif"));
}

test "c_backend: header guard prefix" {
    const alloc = testing.allocator;

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init("struct X { long a; };", ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "types", .header_guard_prefix = "MYNS_" };
    try generateHeader(alloc, &ir_spec, opts, &out);
    try testing.expect(has(out.items, "ifndef MYNS_TYPES_H"));
}

test "c_backend: simple struct" {
    var out = try testGen("struct Point { long x; long y; };", "point");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "typedef struct Point_s {"));
    try testing.expect(has(s, "    int32_t x;"));
    try testing.expect(has(s, "    int32_t y;"));
    try testing.expect(has(s, "} Point;"));
}

test "c_backend: a sequence's struct element is defined before the sequence, its typedef once" {
    var out = try testGen(
        \\struct SampleInfo { long state; };
        \\typedef sequence<SampleInfo> SampleInfoSeq;
    , "sample");
    defer out.deinit(testing.allocator);
    const s = out.items;
    const defined = std.mem.indexOf(u8, s, "} SampleInfo;") orelse return error.NotFound;
    const used = std.mem.indexOf(u8, s, "SampleInfo *_buffer;") orelse return error.NotFound;
    try testing.expect(defined < used);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "typedef struct SampleInfo_s"));
}

test "c_backend: sequence-of-sequence element's typedef is forward-declared, not duplicated" {
    // Regression for a real compile error: a typedef-to-sequence element
    // (octet_seq) used as another sequence's element (octet_seq_seq) had its
    // own `typedef` line emitted only at its *normal* position (after every
    // guarded sequence-struct block, including octet_seq_seq's own, which
    // references it by name) -- a forward-reference to an undeclared type
    // name, illegal in C. See raw/loan API implementation notes.
    var out = try testGen(
        \\typedef sequence<octet> octet_seq;
        \\typedef sequence<octet_seq> octet_seq_seq;
        \\struct Holder { octet_seq_seq payloads; };
    , "nest");
    defer out.deinit(testing.allocator);
    const s = out.items;

    const early_typedef_pos = std.mem.indexOf(u8, s, "typedef uint8_t_seq octet_seq;") orelse
        return error.NotFound;
    const outer_struct_pos = std.mem.indexOf(u8, s, "octet_seq *_buffer;") orelse
        return error.NotFound;
    try testing.expect(early_typedef_pos < outer_struct_pos);

    // Exactly one occurrence of the element's typedef line -- not
    // re-emitted at its normal (now-too-late) position.
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, "typedef uint8_t_seq octet_seq;")) |i| {
        count += 1;
        pos = i + 1;
    }
    try testing.expectEqual(@as(usize, 1), count);

    // The independent `_free` declaration (unrelated to the typedef-line
    // suppression above) must still be emitted exactly once.
    try testing.expect(has(s, "void octet_seq_free(octet_seq *v);"));
}

test "c_backend: struct in module" {
    var out = try testGen(
        \\module Sensor { struct Reading { double value; }; };
    , "sensor");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "typedef struct Sensor_Reading_s {"));
    try testing.expect(has(s, "    double value;"));
    try testing.expect(has(s, "} Sensor_Reading;"));
}

test "c_backend: nested module" {
    var out = try testGen(
        \\module A { module B { struct C { long x; }; }; };
    , "nested");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "typedef struct A_B_C_s {"));
    try testing.expect(has(s, "} A_B_C;"));
}

test "c_backend: enum" {
    var out = try testGen("enum Color { RED, GREEN, BLUE };", "color");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "typedef enum {"));
    try testing.expect(has(s, "Color_RED = 0"));
    try testing.expect(has(s, "Color_GREEN = 1"));
    try testing.expect(has(s, "Color_BLUE = 2"));
    try testing.expect(has(s, "} Color;"));
}

test "c_backend: union" {
    var out = try testGen(
        \\union Var switch (long) { case 0: long i; default: string s; };
    , "var");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "typedef struct Var_s {"));
    try testing.expect(has(s, "int32_t _d;"));
    try testing.expect(has(s, "union {"));
    try testing.expect(has(s, "int32_t i;"));
    try testing.expect(has(s, "char *s;"));
    try testing.expect(has(s, "} _u;"));
    try testing.expect(has(s, "} Var;"));
}

test "c_backend: union CDR serialize/deserialize" {
    var out = try testGenCdr(
        \\union Var switch (long) { case 0: long i; default: string s; };
    , "var");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "int Var_serialize(ZidlCdrWriter *_w, const Var *_v)"));
    try testing.expect(has(s, "int Var_deserialize(ZidlCdrReader *_r, Var *_v)"));
    try testing.expect(has(s, "zidl_cdr_write_i32(_w, _v->_d)"));
    try testing.expect(has(s, "switch (_v->_d) {"));
    try testing.expect(has(s, "case 0:"));
    try testing.expect(has(s, "default:"));
}

test "c_backend: typedef scalar" {
    var out = try testGen("typedef long MyInt;", "types");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "typedef int32_t MyInt;"));
}

// ── Union ownership / _free (Greptile review, PR #38) ───────────────────────
//
// Before this fix, no union ever got a _free() at all -- typeRefHasSequence
// had no .union_ arm, so a union case's owned content was invisible to
// every ownership-tracking consumer, not just the batch-decode cleanup this
// PR originally touched.

test "c_backend: union with an owned case gets a _free prototype" {
    var out = try testGen(
        \\union Var switch (long) { case 0: long i; default: string s; };
    , "var");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "void Var_free(Var *v);"));
}

test "c_backend: union with no owning cases gets no _free at all" {
    var out = try testGen(
        \\union NoOwn switch (long) { case 0: long a; default: long b; };
    , "noown");
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "NoOwn_free"));
}

test "c_backend cdr: union _free frees only the owning case" {
    var out = try testGenCdr(
        \\union Var switch (long) { case 0: long i; default: string s; };
    , "var");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "void Var_free(Var *v) {"));
    try testing.expect(has(s, "switch (v->_d) {"));
    // The int case (0) owns nothing, but it still needs its own case label
    // with a bare break -- omitting it would let discriminant 0 fall through
    // into `default:` below and wrongly run the string case's free() on a
    // non-pointer value.
    try testing.expect(has(s, "case 0:\n            break;"));
    try testing.expect(!has(s, "case 0:\n    zidl_cdr_free"));
    // The string case (default) does free.
    try testing.expect(has(s, "default:\n"));
    try testing.expect(has(s, "zidl_cdr_free_str(v->_u.s);"));
}

test "c_backend cdr: struct embedding an owning union delegates to the union's own _free" {
    var out = try testGenCdr(
        \\union Var switch (long) { case 0: long i; default: string s; };
        \\struct Holder { @key long id; Var v; };
    , "holder");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // The union member alone must be enough to trigger Holder_free's
    // existence -- this is the actual bug: before the .union_ arm was added
    // to typeRefHasSequence, a struct whose *only* owning content was a
    // union member got no _free() generated for it at all.
    try testing.expect(has(s, "void Holder_free(Holder *v) {"));
    try testing.expect(has(s, "Var_free(&v->v);"));
}

test "c_backend cdr: struct with only a non-owning union member gets no _free" {
    var out = try testGenCdr(
        \\union NoOwn switch (long) { case 0: long a; default: long b; };
        \\struct Holder { @key long id; NoOwn v; };
    , "holder");
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "Holder_free"));
}

test "c_backend: typedef array" {
    var out = try testGen("typedef long Matrix[2][4];", "types");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "typedef int32_t Matrix[2][4];"));
}

test "c_backend: const integer" {
    var out = try testGen("const long MAX_SIZE = 100;", "consts");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "#define MAX_SIZE"));
    try testing.expect(has(s, "100"));
}

test "c_backend: const string" {
    var out = try testGen(
        \\const string GREETING = "hello";
    , "consts");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "#define GREETING \"hello\""));
}

test "c_backend: sequence member" {
    var out = try testGen("struct Foo { sequence<long> items; };", "seq");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Sequence typedef must appear before the struct.
    const seq_pos = std.mem.indexOf(u8, s, "int32_t_seq");
    const struct_pos = std.mem.indexOf(u8, s, "typedef struct Foo_s");
    try testing.expect(seq_pos != null);
    try testing.expect(struct_pos != null);
    try testing.expect(seq_pos.? < struct_pos.?);
    // Buffer element pointer.
    try testing.expect(has(s, "int32_t *_buffer;"));
    // Member uses the typedef.
    try testing.expect(has(s, "    int32_t_seq items;"));
}

test "c_backend: bitmask" {
    var out = try testGen("bitmask Flags { FLAG_A, FLAG_B, FLAG_C };", "flags");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "typedef uint32_t Flags;"));
    try testing.expect(has(s, "#define Flags_FLAG_A"));
    try testing.expect(has(s, "#define Flags_FLAG_B"));
    try testing.expect(has(s, "#define Flags_FLAG_C"));
}

test "c_backend: map type returns error" {
    // map<K,V> is not supported in the C backend — must fail loudly at codegen time.
    const alloc = testing.allocator;
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init("struct S { map<double, long> m; };", ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "map_test" };
    const result = generateHeader(alloc, &ir_spec, opts, &out);
    try testing.expectError(error.UnsupportedCMapType, result);
}

test "c_backend: map accepts long double values and rejects long double keys" {
    const alloc = testing.allocator;
    var hdr = try testGenFullOpts("struct S { map<long, long double> values; };", "wide_map", .{ .no_typesupport = true });
    defer hdr.deinit(alloc);
    try testing.expect(has(hdr.items, "#include \"zidl_cdr.h\""));
    try testing.expect(has(hdr.items, "ZidlFloat128 value;"));

    var cdr = try testGenCdr("struct S { map<long, long double> values; };", "wide_map");
    defer cdr.deinit(alloc);
    try testing.expect(has(cdr.items, "zidl_cdr_write_f128(_w, &"));
    try testing.expect(has(cdr.items, "zidl_cdr_read_f128(_r, &"));

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init("struct S { map<long double, long> m; };", ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try testing.expectError(error.UnsupportedCMapType, generateHeader(alloc, &ir_spec, .{ .input_stem = "wide_key" }, &out));
}

test "c_backend: native" {
    var out = try testGen("native Handle;", "native_test");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "typedef void *Handle;"));
}

test "c_backend: exception" {
    var out = try testGen("exception BadInput { string reason; };", "exc");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "/* IDL exception */"));
    try testing.expect(has(s, "typedef struct BadInput_s {"));
    try testing.expect(has(s, "char *reason;"));
    try testing.expect(has(s, "} BadInput;"));
}

test "c_backend: interface (no --generate-interfaces)" {
    // Without --generate-interfaces, a comment placeholder is emitted.
    var out = try testGen(
        \\interface Greeter { string greet(in string name); };
    , "iface");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "IDL interface Greeter"));
    try testing.expect(!has(s, "Greeter_Vtable"));
}

fn testGenIfaceHeader(source: []const u8, stem: []const u8) !std.ArrayList(u8) {
    const alloc = testing.allocator;
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = stem, .generate_interfaces = true };
    try generateHeader(alloc, &ir_spec, opts, &out);
    return out;
}

test "c_backend: interface opaque handle typedef emitted before free functions" {
    var out = try testGenIfaceHeader(
        \\interface Greeter { string greet(in string name); };
    , "iface");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Opaque handle typedef (OMG C PSM style; struct Greeter_s is never defined here)
    try testing.expect(has(s, "typedef struct Greeter_s *Greeter;"));
    // Free function declarations, not vtable fields
    try testing.expect(has(s, "/* IDL interface: Greeter */"));
    try testing.expect(has(s, "char *Greeter_greet(Greeter self, const char *name);"));
    // No named vtable struct, no exposed struct layout
    try testing.expect(!has(s, "Greeter_Vtable"));
    try testing.expect(!has(s, "zig_new"));
    try testing.expect(!has(s, "void *ptr"));
}

test "c_backend: A3 — in wstring parameter uses const uint16_t *" {
    var out = try testGenIfaceHeader(
        \\interface Codec { void encode(in wstring input); };
    , "codec");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "void Codec_encode(Codec self, const uint16_t *input);"));
    try testing.expect(!has(out.items, "Codec self, uint16_t *input"));
}

test "c_backend: interface readonly attribute emits getter only" {
    var out = try testGenIfaceHeader(
        \\interface Counter { readonly attribute long count; };
    , "c");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "int32_t Counter_get_count(Counter self);"));
    try testing.expect(!has(s, "Counter_set_count"));
}

test "c_backend: interface readwrite attribute emits both" {
    var out = try testGenIfaceHeader(
        \\interface Src { attribute long value; };
    , "s");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "int32_t Src_get_value(Src self);"));
    try testing.expect(has(s, "void Src_set_value(Src self, int32_t value);"));
}

test "c_backend: interface inheritance emits bidirectional entity cast declarations" {
    var out = try testGenIfaceHeader(
        \\module DDS { interface Entity { long enable(); }; };
        \\module zzdds { interface Entity : DDS::Entity { long extension(); }; };
    , "casts");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "DDS_Entity zzdds_Entity_as_DDS_Entity(zzdds_Entity child);"));
    try testing.expect(has(s, "zzdds_Entity DDS_Entity_as_zzdds_Entity(DDS_Entity base);"));
}

test "c_backend: listener inheritance emits structural cast declarations" {
    var out = try testGenIfaceHeader(
        \\module DDS { @callback interface DataReaderListener { void on_data_available(in long value); }; };
        \\module zzdds { @callback interface DataReaderListener : DDS::DataReaderListener { void on_serialized(in long value); }; };
    , "listener_casts");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "void zzdds_DataReaderListener_as_DDS_DataReaderListener(const zzdds_DataReaderListener *child, DDS_DataReaderListener *out);"));
    try testing.expect(has(s, "bool DDS_DataReaderListener_as_zzdds_DataReaderListener(const DDS_DataReaderListener *base, zzdds_DataReaderListener *out);"));
}

test "c_backend: mixed entity/listener inheritance is rejected" {
    const result = testGenIfaceHeader(
        \\@callback interface BaseListener { void on_event(in long value); };
        \\interface Child : BaseListener { long enable(); };
    , "mixed_listener_entity");
    try testing.expectError(error.MixedEntityListenerInheritance, result);
}

test "c_backend: listener interface emits callback struct not free functions" {
    var out = try testGenIfaceHeader(
        \\interface Entity { long enable(); };
        \\@callback interface EntityListener { void on_change(in Entity e); };
    , "ev");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Entity gets opaque handle typedef + free functions
    try testing.expect(has(s, "typedef struct Entity_s *Entity;"));
    try testing.expect(has(s, "int32_t Entity_enable(Entity self);"));
    // Listener gets a callback struct, not an opaque typedef + free functions
    try testing.expect(has(s, "void *listener_data;"));
    try testing.expect(has(s, "void (*on_change)(Entity e, void *listener_data);"));
    // Trailing fields, release hook then identity, after every callback.
    try testing.expect(has(s, "    void (*release_listener_data)(void *listener_data);\n    void *listener_identity;\n    void (*retain_listener_data)(void *listener_data);\n};"));
    try testing.expect(has(s, "typedef struct EntityListener EntityListener;"));
    try testing.expect(has(s, "struct EntityListener {"));
    // Listener must NOT get an opaque typedef
    try testing.expect(!has(s, "typedef struct EntityListener_s *EntityListener;"));
    try testing.expect(!has(s, "EntityListener_enable"));
}

test "c_backend: every non-listener interface gets an opaque handle, base or leaf alike" {
    var out = try testGenIfaceHeader(
        \\interface Base { long enable(); };
        \\interface Leaf : Base { long write_val(); };
    , "hyb");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Base is used by Leaf as a `base`, but the C-ABI handle shape doesn't
    // distinguish leaf/base interfaces — every entity interface is boxed
    // uniformly on the Zig side (see --zig-generate-c-api), so the C header
    // stays a single opaque pointer regardless of inheritance.
    try testing.expect(has(s, "typedef struct Base_s *Base;"));
    try testing.expect(!has(s, "typedef struct { void *ptr; const void *vtable; } Base;"));
    try testing.expect(has(s, "typedef struct Leaf_s *Leaf;"));
}

test "c_backend: listener callback struct references entity types declared above" {
    // Listener struct uses Entity opaque handle in callback param — the pre-scan
    // ensures entity typedefs appear before listener structs regardless of IDL order.
    var out = try testGenIfaceHeader(
        \\@callback interface DataListener { void on_data(in long value); };
        \\interface Writer { long write(in long x); };
    , "dl");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Writer opaque handle typedef comes before the listener struct (pre-scan pass 1)
    const writer_pos = std.mem.indexOf(u8, s, "typedef struct Writer_s *Writer;") orelse return error.NotFound;
    const listener_pos = std.mem.indexOf(u8, s, "struct DataListener {") orelse return error.NotFound;
    try testing.expect(writer_pos < listener_pos);
}

test "c_backend: a listener callback's typedef'd parameters are declared above its struct, once" {
    var out = try testGenIfaceHeader(
        \\module Q {
        \\  enum E { A, B };
        \\  typedef E ET;
        \\  struct S { long v; };
        \\  typedef S SA;
        \\  typedef SA SAA;
        \\  typedef sequence<long> LS;
        \\  @callback interface L { void on(in ET t1, in SAA s, in LS items); };
        \\};
    , "alias_params");
    defer out.deinit(testing.allocator);
    const s = out.items;
    const listener_pos = std.mem.indexOf(u8, s, "struct Q_L {") orelse return error.NotFound;
    // Forward-declared ahead of the types; defined after them.
    const forward_pos = std.mem.indexOf(u8, s, "typedef struct Q_L Q_L;") orelse return error.NotFound;
    try testing.expect(forward_pos < (std.mem.indexOf(u8, s, "typedef Q_E Q_ET;") orelse return error.NotFound));
    for ([_][]const u8{ "typedef Q_E Q_ET;", "typedef Q_S Q_SA;", "typedef Q_SA Q_SAA;", "typedef int32_t_seq Q_LS;" }) |decl| {
        const at = std.mem.indexOf(u8, s, decl) orelse return error.NotFound;
        try testing.expect(at < listener_pos);
        // Written once: C99 rejects a repeated typedef.
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, decl));
    }
}

test "c_backend: all primitives in struct" {
    var out = try testGen(
        \\struct Prims {
        \\  short a; long b; long long c;
        \\  unsigned short d; unsigned long e; unsigned long long f;
        \\  float g; double h;
        \\  char i; boolean j; octet k;
        \\  int8 l; uint8 m; int16 n; int32 o; int64 p;
        \\  uint16 q; uint32 r; uint64 s;
        \\};
    , "prims");
    defer out.deinit(testing.allocator);
    const content = out.items;
    try testing.expect(has(content, "int16_t a;"));
    try testing.expect(has(content, "int32_t b;"));
    try testing.expect(has(content, "int64_t c;"));
    try testing.expect(has(content, "uint16_t d;"));
    try testing.expect(has(content, "uint32_t e;"));
    try testing.expect(has(content, "uint64_t f;"));
    try testing.expect(has(content, "float g;"));
    try testing.expect(has(content, "double h;"));
    try testing.expect(has(content, "char i;"));
    try testing.expect(has(content, "bool j;"));
    try testing.expect(has(content, "uint8_t k;"));
    try testing.expect(has(content, "int8_t l;"));
    try testing.expect(has(content, "uint8_t m;"));
    try testing.expect(has(content, "int16_t n;"));
    try testing.expect(has(content, "int32_t o;"));
    try testing.expect(has(content, "int64_t p;"));
    try testing.expect(has(content, "uint16_t q;"));
    try testing.expect(has(content, "uint32_t r;"));
    try testing.expect(has(content, "uint64_t s;"));
}

test "c_backend: bounded string → char array" {
    var out = try testGen("struct Msg { string<64> name; };", "bstr");
    defer out.deinit(testing.allocator);
    // Bounded string<64> must produce a fixed char array with room for NUL.
    try testing.expect(has(out.items, "char name[65];"));
    // Must NOT emit a char pointer for bounded strings.
    try testing.expect(!has(out.items, "char *name;"));
}

test "c_backend: bounded wstring → uint16_t array" {
    var out = try testGen("struct Msg { wstring<32> label; };", "bwstr");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "uint16_t label[33];"));
}

test "c_backend: unbounded string → char pointer" {
    var out = try testGen("struct Msg { string name; };", "ubstr");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "char *name;"));
}

// ── wstring CDR tests ─────────────────────────────────────────────────────────

test "c_backend cdr: bounded wstring write uses zidl_cdr_write_wstring" {
    var src = try testGenCdr("struct S { wstring<16> ws; };", "s");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "zidl_cdr_write_wstring"));
    // Bounded: length computed via while loop on the array.
    try testing.expect(has(src.items, "while ("));
    // Must NOT be a null-guard (bounded fields are arrays, never null).
    try testing.expect(!has(src.items, "_ws &&"));
}

test "c_backend cdr: unbounded wstring write uses null-safe loop" {
    var src = try testGenCdr("struct S { wstring ws; };", "s");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "zidl_cdr_write_wstring"));
    // Unbounded: uses _ws pointer with null guard.
    try testing.expect(has(src.items, "_ws &&"));
}

test "c_backend cdr: bounded wstring read uses memcpy and bound check" {
    var src = try testGenCdr("struct S { wstring<16> ws; };", "s");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "zidl_cdr_read_wstring"));
    // Bound check with the correct bound (16).
    try testing.expect(has(src.items, "16u"));
    try testing.expect(has(src.items, "memcpy"));
    try testing.expect(has(src.items, "zidl_cdr_free_wstr(_wp)"));
}

test "c_backend cdr: unbounded wstring read uses zidl_cdr_read_wstring" {
    var src = try testGenCdr("struct S { wstring ws; };", "s");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "zidl_cdr_read_wstring"));
    // Unbounded: assigns directly into the field pointer, no memcpy.
    try testing.expect(!has(src.items, "memcpy(_v->ws"));
}

// ── CDR generation tests ──────────────────────────────────────────────────────

/// Parse `source`, build IR, generate CDR source into a returned buffer.
/// Caller must call `.deinit(testing.allocator)` on the returned ArrayList.
fn testGenCdr(source: []const u8, stem: []const u8) !std.ArrayList(u8) {
    return testGenCdrOpts(source, stem, .{});
}

fn testGenCdrOpts(source: []const u8, stem: []const u8, opts_extra: struct {
    no_typesupport: bool = false,
    no_typeobject_support: bool = false,
    type_prefix: []const u8 = "",
    c_no_free: bool = false,
    generate_views: bool = false,
}) !std.ArrayList(u8) {
    const alloc = testing.allocator;

    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();

    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();

    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);

    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    const opts = interface.Options{
        .input_stem = stem,
        .generate_views = opts_extra.generate_views,
        .no_typesupport = opts_extra.no_typesupport,
        .no_typeobject_support = opts_extra.no_typeobject_support,
        .type_prefix = opts_extra.type_prefix,
        .c_no_free = opts_extra.c_no_free,
    };
    try generateCdrSource(alloc, &ir_spec, opts, &out);

    return out;
}

test "c_backend: TypeInformation and TypeObject arrays come with the type support" {
    const alloc = testing.allocator;
    const src = "module M { struct Inner { long v; }; struct T { @key long id; Inner part; }; struct F { fixed<5,2> amount; }; };";
    const md = try xtypes.testMetadata(alloc, src, "M::T");
    defer md.deinit(alloc);

    var h = try testGenFullOpts(src, "t", .{ .export_macro = "EXP" });
    defer h.deinit(alloc);
    var c = try testGenCdr(src, "t");
    defer c.deinit(alloc);
    inline for (.{ "type_information", "type_objects" }, .{ md.type_information, md.type_objects }) |name, bytes| {
        const decl = try std.fmt.allocPrint(alloc, "EXP extern const uint8_t M_T_" ++ name ++ "[{d}];\n", .{bytes.len});
        defer alloc.free(decl);
        try testing.expect(has(h.items, decl));
        const lines = try interface.hexByteLines(alloc, bytes, "    ");
        defer alloc.free(lines);
        const def = try std.fmt.allocPrint(alloc, "const uint8_t M_T_" ++ name ++ "[{d}] = {{\n{s}}};\n", .{ bytes.len, lines });
        defer alloc.free(def);
        try testing.expect(has(c.items, def));
    }
    try testing.expect(has(h.items, "M_Inner_type_objects["));
    // XTypes 1.3 cannot describe fixed: no arrays, only the CLI's warning.
    try testing.expect(!has(h.items, "M_F_type_"));
    try testing.expect(!has(c.items, "M_F_type_"));

    var no_ts = try testGenFullOpts(src, "t", .{ .no_typesupport = true });
    defer no_ts.deinit(alloc);
    try testing.expect(!has(no_ts.items, "_type_information"));
    var no_to = try testGenFullOpts(src, "t", .{ .no_typeobject_support = true });
    defer no_to.deinit(alloc);
    try testing.expect(!has(no_to.items, "_type_information"));
    var no_to_c = try testGenCdrOpts(src, "t", .{ .no_typeobject_support = true });
    defer no_to_c.deinit(alloc);
    try testing.expect(!has(no_to_c.items, "_type_information"));

    // The header and the source agree on prefixed names.
    var ph = try testGenFullOpts(src, "t", .{ .type_prefix = "P_" });
    defer ph.deinit(alloc);
    var pc = try testGenCdrOpts(src, "t", .{ .type_prefix = "P_" });
    defer pc.deinit(alloc);
    try testing.expect(has(ph.items, "extern const uint8_t P_M_T_type_objects["));
    try testing.expect(has(pc.items, "const uint8_t P_M_T_type_objects["));
}

const view_idl =
    \\struct Inner { long id; };
    \\@final struct Frame {
    \\    string name;
    \\    string<8> tag;
    \\    sequence<octet> data;
    \\    sequence<long, 5> bounded;
    \\    long grid[2][3];
    \\    sequence<boolean> flags;
    \\    Inner nested;
    \\};
;

test "c_backend views: --generate-views declares a view type, its decoder and its free" {
    var h = try testGenFullOpts(view_idl, "v", .{ .generate_views = true });
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "typedef struct FrameView_s {"));
    try testing.expect(has(s, "    const char *name;\n"));
    try testing.expect(has(s, "    const char *tag;\n"));
    try testing.expect(has(s, "    ZidlCdrPrimitivesView data;\n"));
    try testing.expect(has(s, "    ZidlCdrPrimitivesView bounded;\n"));
    try testing.expect(has(s, "    ZidlCdrPrimitivesView grid;\n"));
    // Bool bytes must be checked, so a bool sequence stays owned.
    try testing.expect(has(s, "    bool_seq flags;\n"));
    try testing.expect(has(s, "    InnerView nested;\n"));
    try testing.expect(has(s, "int Frame_deserialize_view(ZidlCdrReader *_r, FrameView *_v);"));
    try testing.expect(has(s, "void FrameView_free(FrameView *v);"));

    var plain = try testGenFullOpts(view_idl, "v", .{});
    defer plain.deinit(testing.allocator);
    try testing.expect(!has(plain.items, "FrameView"));
    // A view's owned members rely on the generated _free functions.
    var no_free = try testGenFullOpts(view_idl, "v", .{ .generate_views = true, .c_no_free = true });
    defer no_free.deinit(testing.allocator);
    try testing.expect(!has(no_free.items, "FrameView"));
}

test "c_backend views: the decoder reads views, zero-copy strings and nested views" {
    var c_src = try testGenCdrOpts(view_idl, "v", .{ .generate_views = true });
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "_rc = zidl_cdr_read_string_zerocopy(_r, &_v->name, &_vl);"));
    try testing.expect(has(s, "if (_vl > 8u) {"));
    try testing.expect(has(s, "_rc = zidl_cdr_read_sequence_count(_r, 1u, 0u, &_vn);"));
    try testing.expect(has(s, "_rc = zidl_cdr_read_primitives_view(_r, _vn, 1u, &_v->data);"));
    try testing.expect(has(s, "_rc = zidl_cdr_read_sequence_count(_r, 4u, 5u, &_vn);"));
    // A two-dimensional array is one view of all its elements.
    try testing.expect(has(s, "_rc = zidl_cdr_read_primitives_view(_r, 6u, 4u, &_v->grid);"));
    try testing.expect(has(s, "_rc = Inner_deserialize_view(_r, &_v->nested);"));
    // The entry zeroes the view and frees it on failure.
    try testing.expect(has(s, "int Frame_deserialize_view(ZidlCdrReader *_r, FrameView *_v) {\n    memset(_v, 0, sizeof *_v);\n    int _rc = Frame_deserialize_view_frame(_r, _v);\n    if (_rc) FrameView_free(_v);"));
    // Free releases the owned bool sequence and the nested view only.
    try testing.expect(has(s, "void FrameView_free(FrameView *v) {"));
    try testing.expect(has(s, "InnerView_free(&v->nested);"));
}

/// The generated function starting at `header`, through its closing brace.
fn generatedFn(s: []const u8, header: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, s, header) orelse return "";
    const end = std.mem.indexOfPos(u8, s, start, "\n}\n") orelse return s[start..];
    return s[start .. end + 3];
}

const view_framing_idl =
    \\struct Inner { long id; };
    \\@final struct B { string id; };
    \\@final struct D : B { sequence<octet> px; };
    \\@appendable struct A {
    \\    string name;
    \\    @optional sequence<long> extra;
    \\    boolean flags[3];
    \\    string names[2];
    \\};
    \\@mutable struct M {
    \\    string name;
    \\    @optional long count;
    \\    Inner nested;
    \\};
;

test "c_backend views: a base type's view, optionals and owned arrays are declared" {
    var h = try testGenFullOpts(view_framing_idl, "v", .{ .generate_views = true });
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "typedef struct DView_s {\n    BView _base;\n    ZidlCdrPrimitivesView px;\n} DView;"));
    try testing.expect(has(s, "typedef struct AView_s {\n    uint64_t _present;\n    const char *name;\n    ZidlCdrPrimitivesView extra;\n    bool flags[3];\n    char *names[2];\n} AView;"));
}

test "c_backend views: an appendable view reads its window, optionals and owned arrays" {
    var c_src = try testGenCdrOpts(view_framing_idl, "v", .{ .generate_views = true });
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    const optional = generatedFn(s, "static int A_optional_read_view_value_1(ZidlCdrReader *_r, AView *_v) {");
    try testing.expect(has(optional, "_v->_present |= (1ULL << 0u);"));
    try testing.expect(has(optional, "_rc = zidl_cdr_read_primitives_view(_r, _vn, 4u, &_v->extra);"));
    try testing.expect(has(generatedFn(s, "static int A_optional_read_view_1(ZidlCdrReader *_r, AView *_v) {"), "if (_present) _rc = A_optional_read_view_value_1(_r, _v);"));
    const frame = generatedFn(s, "static int A_deserialize_view_frame_bounded_impl(ZidlCdrReader *_r, AView *_v) {");
    try testing.expect(has(frame, "_rc = zidl_cdr_read_mutable_dheader(_r, &_body_end);"));
    try testing.expect(has(frame, "_rc = A_optional_read_view_1(_r, _v);"));
    // Owned arrays: bool bytes are checked, strings in an array are owned.
    try testing.expect(has(frame, "_rc = zidl_cdr_read_bool_array(_r, _v->flags, 3u);"));
    try testing.expect(has(frame, "_rc = zidl_cdr_read_string(_r, &_v->names[_ai0]);"));
    try testing.expect(has(generatedFn(s, "void AView_free(AView *v) {"), "zidl_cdr_free_str(v->names[_fai0]);"));
}

test "c_backend views: a mutable view dispatches on member id" {
    var c_src = try testGenCdrOpts(view_framing_idl, "v", .{ .generate_views = true });
    defer c_src.deinit(testing.allocator);
    const frame = generatedFn(c_src.items, "static int M_deserialize_view_frame_bounded_impl(ZidlCdrReader *_r, MView *_v) {");
    try testing.expect(has(frame, "_rc = zidl_cdr_begin_mutable_read(_r, &_em_end);"));
    try testing.expect(has(frame, "switch (_emh.member_id) {"));
    try testing.expect(has(frame, "_rc = zidl_cdr_read_string_zerocopy(_r, &_v->name, &_vl);"));
    try testing.expect(has(frame, "_v->_present |= (1ULL << 0u);\n                _rc = zidl_cdr_read_i32(_r, &_v->count);"));
    try testing.expect(has(frame, "_rc = Inner_deserialize_view(_r, &_v->nested);"));
    try testing.expect(has(frame, "if (_emh.must_understand) return ZIDL_CDR_INVALID;"));
}

test "c_backend views: a derived view reads and frees its base through the base's view" {
    var c_src = try testGenCdrOpts(view_framing_idl, "v", .{ .generate_views = true });
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    const frame = generatedFn(s, "static int D_deserialize_view_frame_bounded_impl(ZidlCdrReader *_r, DView *_v) {");
    try testing.expect(has(frame, "BView *_base_value = &_v->_base;"));
    try testing.expect(has(frame, "_rc = zidl_cdr_read_string_zerocopy(_r, &_v->id, &_vl);"));
    try testing.expect(has(generatedFn(s, "void DView_free(DView *v) {"), "BView_free(&v->_base);"));
}

const builder_idl =
    \\struct Inner { long id; sequence<float> w; };
    \\@final struct Frame {
    \\    @key long id;
    \\    @key string name;
    \\    string<8> tag;
    \\    sequence<octet> data;
    \\    sequence<long, 5> bounded;
    \\    long grid[2][3];
    \\    sequence<boolean> flags;
    \\    Inner nested;
    \\    @optional sequence<double> extra;
    \\};
    \\@final struct Keyless { sequence<octet> data; };
    \\@final struct D : Frame { sequence<octet> px; };
    \\@mutable struct M { @optional sequence<short> extra; };
;

test "c_backend builders: --generate-views declares a builder that mirrors the view" {
    var h = try testGenFullOpts(builder_idl, "b", .{ .generate_views = true });
    defer h.deinit(testing.allocator);
    const s = h.items;
    // Keys as declared; reservations, borrowed strings and nested builders
    // where the view has views; owned members as declared.
    try testing.expect(has(s, "typedef struct FrameBuilder_s {\n    uint64_t _present;\n    int32_t id;\n    char *name;\n    const char *tag;\n    ZidlCdrReservation data;\n    ZidlCdrReservation bounded;\n    ZidlCdrReservation grid;\n    bool_seq flags;\n    InnerBuilder nested;\n    ZidlCdrReservation extra;\n} FrameBuilder;"));
    try testing.expect(has(s, "typedef struct DBuilder_s {\n    FrameBuilder _base;\n    ZidlCdrReservation px;\n} DBuilder;"));
    try testing.expect(has(s, "int Frame_serialize_builder(ZidlCdrWriter *_w, FrameBuilder *_v);"));
    try testing.expect(has(s, "int Frame_commit_builder(ZidlCdrWriter *_w, FrameBuilder *_v);"));
    try testing.expect(has(s, "int FrameBuilder_serialize_key_holder(ZidlCdrWriter *_w, const FrameBuilder *_v);"));
    // A keyless struct's key holder would be the whole struct.
    try testing.expect(!has(s, "KeylessBuilder_serialize_key_holder"));
    var plain = try testGenFullOpts(builder_idl, "b", .{});
    defer plain.deinit(testing.allocator);
    try testing.expect(!has(plain.items, "Builder"));
}

test "c_backend builders: serialize reserves, borrows and nests; commit visits each reservation" {
    var c_src = try testGenCdrOpts(builder_idl, "b", .{ .generate_views = true });
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    const ser = generatedFn(s, "int Frame_serialize_builder(ZidlCdrWriter *_w, FrameBuilder *_v) {");
    try testing.expect(has(ser, "_rc = zidl_cdr_write_i32(_w, _v->id);"));
    try testing.expect(has(ser, "if (_bl > 8u) return ZIDL_CDR_INVALID;"));
    try testing.expect(has(ser, "_rc = zidl_cdr_write_u32(_w, (uint32_t)_v->data.count);"));
    try testing.expect(has(ser, "_rc = zidl_cdr_reserve_primitives(_w, _v->data.count, 1u, &_v->data);"));
    try testing.expect(has(ser, "if (_v->bounded.count > 5u) return ZIDL_CDR_INVALID;"));
    try testing.expect(has(ser, "_rc = zidl_cdr_reserve_primitives(_w, 6u, 4u, &_v->grid);"));
    try testing.expect(has(ser, "_rc = zidl_cdr_write_bool_array(_w, _v->flags._buffer, _v->flags._length);"));
    try testing.expect(has(ser, "_rc = Inner_serialize_builder(_w, &_v->nested);"));
    try testing.expect(has(ser, "_rc = Frame_optional_write_8_builder(_w, _v);"));
    // An absent optional reserves nothing, and its reservation is zeroed.
    try testing.expect(has(generatedFn(s, "static int Frame_optional_write_8_builder(ZidlCdrWriter *_w, FrameBuilder *_v) {"), "if (!_present) memset(&_v->extra, 0, sizeof _v->extra);"));
    try testing.expect(has(generatedFn(s, "int M_serialize_builder(ZidlCdrWriter *_w, MBuilder *_v) {"), "} else memset(&_v->extra, 0, sizeof _v->extra);"));
    const commit = generatedFn(s, "int Frame_commit_builder(ZidlCdrWriter *_w, FrameBuilder *_v) {");
    try testing.expect(has(commit, "_rc = zidl_cdr_commit_primitives(_w, &_v->data);"));
    try testing.expect(has(commit, "_rc = Inner_commit_builder(_w, &_v->nested);"));
    try testing.expect(has(commit, "if (_v->_present & (1ULL << 0u)) _rc = zidl_cdr_commit_primitives(_w, &_v->extra);"));
    try testing.expect(!has(commit, "_v->flags"));
    // A derived builder reaches its base through the base's builder.
    try testing.expect(has(generatedFn(s, "int D_serialize_builder(ZidlCdrWriter *_w, DBuilder *_v) {"), "FrameBuilder *_base_value = &_v->_base;"));
    try testing.expect(has(generatedFn(s, "int D_commit_builder(ZidlCdrWriter *_w, DBuilder *_v) {"), "_rc = Frame_commit_builder(_w, &_v->_base);"));
    try testing.expect(has(generatedFn(s, "int DBuilder_serialize_key_holder(ZidlCdrWriter *_w, const DBuilder *_v) {"), "_rc = zidl_cdr_write_i32(_w, _v->_base.id);"));
}

test "c_backend cdr: header includes zidl_cdr.h when typesupport enabled" {
    var h = try testGen("struct Dummy { long x; };", "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "#include \"zidl_cdr.h\""));
}

test "c_backend cdr: header omits zidl_cdr.h when no_typesupport" {
    const alloc = testing.allocator;
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init("struct Dummy { long x; };", ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    const opts = interface.Options{ .input_stem = "t", .no_typesupport = true };
    try generateHeader(alloc, &ir_spec, opts, &out);
    try testing.expect(!has(out.items, "zidl_cdr.h"));
}

test "c_backend cdr: header emits CDR prototypes after struct" {
    var h = try testGen("struct Pt { long x; long y; };", "pt");
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "#define Pt_has_key 0"));
    try testing.expect(has(s, "int Pt_serialize(ZidlCdrWriter *_w, const Pt *_v);"));
    try testing.expect(has(s, "int Pt_deserialize(ZidlCdrReader *_r, Pt *_v);"));
    try testing.expect(!has(s, "Pt_serialize_key(")); // no @key members
}

test "c_backend cdr: header emits serialize_key proto when @key present" {
    var h = try testGen("struct Msg { @key long id; string name; };", "msg");
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "#define Msg_has_key 1"));
    try testing.expect(has(s, "int Msg_serialize_key(ZidlCdrWriter *_w, const Msg *_v);"));
}

// ── _w_condition family / batch take_instance / register_instance_w_timestamp ──

test "c_backend cdr: source file banner and includes" {
    var c_src = try testGenCdr("struct Pt { long x; };", "pt");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "#include \"pt.h\""));
    try testing.expect(has(s, "#include \"zidl_cdr.h\""));
    try testing.expect(has(s, "#include <string.h>"));
    // Generated code only ever calls zidl_cdr_alloc/_free/_strdup (declared in
    // zidl_cdr.h, already included above) — never a bare libc allocation
    // function — so <stdlib.h> is not needed and would be actively
    // unwelcome on the freestanding/embedded toolchains this allocator work
    // targets.
    try testing.expect(!has(s, "#include <stdlib.h>"));
}

test "c_backend cdr: serialize @final struct primitives" {
    var c_src = try testGenCdr("struct Pt { long x; long y; };", "pt");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    // @final → no DHEADER
    try testing.expect(!has(s, "reserve_dheader_maybe"));
    try testing.expect(has(s, "Pt_serialize(ZidlCdrWriter *_w, const Pt *_v)"));
    try testing.expect(has(s, "zidl_cdr_write_i32(_w, _v->x)"));
    try testing.expect(has(s, "zidl_cdr_write_i32(_w, _v->y)"));
    try testing.expect(has(s, "Pt_deserialize(ZidlCdrReader *_r, Pt *_v)"));
    try testing.expect(has(s, "zidl_cdr_read_i32(_r, &_v->x)"));
    try testing.expect(has(s, "zidl_cdr_read_i32(_r, &_v->y)"));
}

test "c_backend cdr: serialize @appendable struct has DHEADER" {
    var c_src = try testGenCdr("@appendable struct App { long val; };", "app");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "zidl_cdr_reserve_dheader_maybe"));
    try testing.expect(has(s, "zidl_cdr_patch_dheader_checked"));
    try testing.expect(has(s, "zidl_cdr_reader_limit"));
}

test "c_backend cdr: serialize @key member emits serialize_key" {
    var c_src = try testGenCdr("struct Key { @key long id; string name; };", "key");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "Key_serialize_key(ZidlCdrWriter *_w, const Key *_v)"));
    // Only the @key member should appear in serialize_key
    try testing.expect(has(s, "zidl_cdr_write_i32(_w, _v->id)"));
}

test "c_backend cdr: key-only hash delegates decoding and cleans partially initialized values" {
    const cases = [_]struct { idl: []const u8, cleanup: bool }{
        .{ .idl = "@final struct Msg { @key string tag; long value; };", .cleanup = true },
        .{ .idl = "@final struct Msg { @key sequence<long> ids; long value; };", .cleanup = true },
        .{ .idl = "@final struct Msg { @key sequence<string> tags; long value; };", .cleanup = true },
        .{ .idl = "@final struct Msg { @key string name[3]; long value; };", .cleanup = true },
        .{ .idl = "@final struct Msg { @key long id; string name; };", .cleanup = true },
        .{ .idl = "@final struct Msg { @key long id; long value; };", .cleanup = false },
    };
    for (cases) |case| {
        var c_src = try testGenCdr(case.idl, "msg");
        defer c_src.deinit(testing.allocator);
        const source = c_src.items;
        const begin = std.mem.indexOf(u8, source, "int Msg_compute_key_hash_from_cdr_key_only(").?;
        const end = std.mem.indexOfPos(u8, source, begin, "int Msg_compute_key_hash_from_cdr(").?;
        const body = source[begin..end];
        try testing.expect(has(body, "memset(&_value, 0, sizeof(_value))"));
        try testing.expect(has(body, "_rc = Msg_deserialize_key_value(&_reader, &_value);"));
        try testing.expect(has(body, "if (!_rc) _rc = Msg_compute_key_hash(&_value, _hash);"));
        try testing.expectEqual(case.cleanup, has(body, "Msg_free(&_value);"));
        try testing.expect(has(body, "return _rc;"));
    }
}

test "c_backend cdr: compute_key_hash_from_cdr (unsuffixed) uses full deserialize, not the key-only decoder" {
    // Non-leading @key: label precedes id.
    // The key-only decoder would misread this from a full payload; the
    // unsuffixed one must decode the whole sample instead.
    var c_src = try testGenCdr("@appendable struct Msg { string label; @key long id; };", "msg");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "int Msg_compute_key_hash_from_cdr(const uint8_t *_payload, size_t _len, uint8_t _hash[16]) {"));
    try testing.expect(has(s, "Msg_deserialize(&_r_data, &_v_data)"));
    try testing.expect(has(s, "Msg_compute_key_hash(&_v_data, _hash)"));
    try testing.expect(has(s, "Msg_free(&_v_data)"));
    // Must not fall back to the key-only decoder for the full-payload path.
    const from_cdr = std.mem.indexOf(u8, s, "int Msg_compute_key_hash_from_cdr(").?;
    const from_cdr_end = std.mem.indexOfPos(u8, s, from_cdr, "\n}\n").?;
    try testing.expect(!has(s[from_cdr..from_cdr_end], "Msg_deserialize_key"));
}

test "c_backend cdr: compute_key_hash_from_cdr frees the full decode on failure, not just key fields" {
    var c_src = try testGenCdr("@appendable struct Msg { @key string tag; sequence<long> nums; };", "msg");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    const from_cdr = std.mem.indexOf(u8, s, "int Msg_compute_key_hash_from_cdr(").?;
    const from_cdr_end = std.mem.indexOfPos(u8, s, from_cdr, "\n}\n").?;
    const body = s[from_cdr..from_cdr_end];
    // Msg_free (the whole-struct free) must run on both the error path and
    // the success path -- Msg_deserialize does not self-clean, and _v_data
    // starts zeroed so a partial decode is always safe to free.
    try testing.expect(has(body, "if (_rc) { Msg_free(&_v_data); return _rc; }"));
    try testing.expect(has(body, "_rc = Msg_compute_key_hash(&_v_data, _hash);"));
    try testing.expect(has(body, "Msg_free(&_v_data);"));
}

test "c_backend cdr: compute_key_hash_from_cdr skips the free call when nothing needs freeing" {
    var c_src = try testGenCdr("@final struct Msg { @key long id; double value; };", "msg");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    const from_cdr = std.mem.indexOf(u8, s, "int Msg_compute_key_hash_from_cdr(").?;
    const from_cdr_end = std.mem.indexOfPos(u8, s, from_cdr, "\n}\n").?;
    try testing.expect(!has(s[from_cdr..from_cdr_end], "Msg_free"));
}

test "c_backend cdr: @final struct with non-leading key has no _Static_assert (guard removed)" {
    // The removed guard used to hard-block this IDL shape at compile time.
    // Now legal: compute_key_hash_from_cdr_key_only's key-only contract is
    // unambiguous regardless of @key position (serialize_key never emits
    // non-key bytes), and a full-payload caller has its own correctly-skipping
    // function (compute_key_hash_from_cdr) to reach for instead.
    var c_src = try testGenCdr("@final struct Msg { string label; @key long id; };", "msg");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(!has(s, "_Static_assert"));
    try testing.expect(has(s, "zidl_cdr_read_i32(_r, &_v->id)"));
}

test "c_backend cdr: serialize unbounded string" {
    var c_src = try testGenCdr("struct Msg { string name; };", "msg");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "zidl_cdr_write_string"));
    try testing.expect(has(s, "zidl_cdr_read_string(_r, &_v->name)"));
}

test "c_backend cdr: serialize bounded string" {
    var c_src = try testGenCdr("struct Msg { string<31> label; };", "msg");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "zidl_cdr_write_string"));
    try testing.expect(has(s, "zidl_cdr_read_string_zerocopy"));
}

test "c_backend cdr: serialize sequence member" {
    var c_src = try testGenCdr("struct List { sequence<long> items; };", "list");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "zidl_cdr_write_u32(_w, _v->items._length)"));
    try testing.expect(has(s, "zidl_cdr_read_u32(_r, &_sl)"));
    try testing.expect(has(s, "zidl_cdr_alloc"));
}

test "c_backend cdr: serialize enum member" {
    var c_src = try testGenCdr("enum Color { RED, GREEN }; struct Pixel { Color c; };", "px");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "zidl_cdr_write_u32(_w, (uint32_t)_v->c)"));
    try testing.expect(has(s, "zidl_cdr_read_u32"));
}

test "c_backend cdr: serialize nested struct" {
    var c_src = try testGenCdr("struct Inner { long v; }; struct Outer { Inner inner; };", "nest");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "Inner_serialize(_w, &_v->inner)"));
    try testing.expect(has(s, "Inner_deserialize(_r, &_v->inner)"));
}

test "c_backend cdr: serialize array field" {
    var c_src = try testGenCdr("struct Arr { long v[3]; };", "arr");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "zidl_cdr_write_primitives(_w, _v->v, 3u, 4u)"));
    try testing.expect(has(s, "zidl_cdr_read_primitives(_r, _v->v, 3u, 4u)"));
}

test "c_backend cdr: all primitives in struct" {
    var c_src = try testGenCdr(
        \\struct All {
        \\  boolean b; octet oc; char ch; wchar wc;
        \\  short s; long l; long long ll;
        \\  unsigned short us; unsigned long ul; unsigned long long ull;
        \\  float f; double d;
        \\};
    , "all");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "zidl_cdr_write_bool"));
    try testing.expect(has(s, "zidl_cdr_write_u8"));
    try testing.expect(has(s, "zidl_cdr_write_char"));
    try testing.expect(has(s, "zidl_cdr_write_u16(_w, _v->wc)"));
    try testing.expect(has(s, "zidl_cdr_write_i16"));
    try testing.expect(has(s, "zidl_cdr_write_i32"));
    try testing.expect(has(s, "zidl_cdr_write_i64"));
    try testing.expect(has(s, "zidl_cdr_write_u16(_w, _v->us)"));
    try testing.expect(has(s, "zidl_cdr_write_u32"));
    try testing.expect(has(s, "zidl_cdr_write_u64"));
    try testing.expect(has(s, "zidl_cdr_write_f32"));
    try testing.expect(has(s, "zidl_cdr_write_f64"));
}

test "c_backend type_prefix: struct typedef and forward decl use prefix" {
    var h = try testGenFullOpts("struct Foo { long x; };", "t", .{ .type_prefix = "DDS_" });
    defer h.deinit(testing.allocator);
    // C backend uses tag "Foo_s" to avoid the struct-tag/typedef name collision.
    try testing.expect(has(h.items, "typedef struct DDS_Foo_s {"));
    try testing.expect(has(h.items, "} DDS_Foo;"));
    try testing.expect(!has(h.items, "typedef struct Foo_s {"));
}

test "c_backend type_prefix: serialize proto in header uses prefix" {
    var h = try testGenFullOpts("struct Foo { long x; };", "t", .{ .type_prefix = "DDS_" });
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "DDS_Foo_serialize("));
    try testing.expect(has(h.items, "DDS_Foo_deserialize("));
}

test "c_backend type_prefix: module-qualified name flattened with prefix" {
    var h = try testGenFullOpts("module M { struct S { long x; }; };", "t", .{ .type_prefix = "DDS_" });
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "typedef struct DDS_M_S_s {"));
    try testing.expect(has(h.items, "} DDS_M_S;"));
}

test "c_backend type_prefix: CDR source function name uses prefix" {
    var src = try testGenCdrOpts("struct Foo { long x; };", "t", .{ .type_prefix = "DDS_" });
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "DDS_Foo_serialize("));
    try testing.expect(has(src.items, "DDS_Foo_deserialize("));
}

test "c_backend pragma_once: replaces ifndef/define/endif guard" {
    var h = try testGenFullOpts("struct Foo { long x; };", "foo", .{ .pragma_once = true });
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "#pragma once"));
    try testing.expect(!has(s, "#ifndef"));
    try testing.expect(!has(s, "#define FOO_H"));
    try testing.expect(!has(s, "#endif"));
}

test "c_backend extern_c: wraps content in extern C brackets" {
    var h = try testGenFullOpts("struct Foo { long x; };", "foo", .{ .extern_c = true });
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "#ifdef __cplusplus"));
    try testing.expect(has(s, "extern \"C\" {"));
    try testing.expect(has(s, "typedef struct Foo_s {"));
    // closing bracket appears after the type
    const open_pos = std.mem.indexOf(u8, s, "extern \"C\" {").?;
    const close_pos = std.mem.indexOf(u8, s, "#ifdef __cplusplus\n}\n#endif").?;
    try testing.expect(close_pos > open_pos);
}

test "c_backend export_macro: prepended to CDR function declarations in header" {
    var h = try testGenFullOpts("struct Foo { long x; };", "foo", .{ .export_macro = "MY_EXPORT" });
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "MY_EXPORT int Foo_serialize("));
    try testing.expect(has(s, "MY_EXPORT int Foo_deserialize("));
    try testing.expect(has(s, "MY_EXPORT int Foo_skip("));
}

test "c_backend export_macro: not emitted when empty (default)" {
    var h = try testGenFullOpts("struct Foo { long x; };", "foo", .{});
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "int Foo_serialize("));
    try testing.expect(!has(s, " int Foo_serialize(")); // no leading space from empty macro
}

test "c_backend pragma_once split: per-type header uses pragma once" {
    const alloc = testing.allocator;
    var ast_arena = std.heap.ArenaAllocator.init(alloc);
    defer ast_arena.deinit();
    var p = parser_mod.Parser.init("struct Foo { long x; };", ast_arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try generateTypeHeader(alloc, ir_spec.items[0].type_decl, interface.Options{
        .input_stem = "foo",
        .pragma_once = true,
    }, &out);
    const s = out.items;
    try testing.expect(has(s, "#pragma once"));
    try testing.expect(!has(s, "#ifndef"));
    try testing.expect(!has(s, "#endif"));
}

test "c_backend cdr: fixed<5,2> serialize/deserialize" {
    var c_src = try testGenCdr("struct S { fixed<5,2> price; };", "fp");
    defer c_src.deinit(testing.allocator);
    const s = c_src.items;
    try testing.expect(has(s, "zidl_cdr_write_fixed(_w, 5, 2, _v->price)"));
    try testing.expect(has(s, "zidl_cdr_read_fixed(_r, 5, 2, &_v->price)"));
}

test "c_backend: fixed<5,2> field type is double" {
    var h = try testGenTypeHeader("struct S { fixed<5,2> price; };", "fp", 0);
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "double price;"));
}

test "c_backend: union with typedef discriminant CDR" {
    var out = try testGenCdr(
        \\typedef long MyDisc;
        \\union Var switch (MyDisc) { case 0: long i; case 1: double d; };
    , "var");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Typedef resolves to long → zidl_cdr_write_i32 / zidl_cdr_read_i32
    try testing.expect(has(s, "zidl_cdr_write_i32"));
    try testing.expect(has(s, "zidl_cdr_read_i32"));
    try testing.expect(!has(s, "TODO"));
}

test "c_backend: union with enum typedef discriminant CDR" {
    var out = try testGenCdr(
        \\enum Kind { A, B };
        \\typedef Kind KindAlias;
        \\union Var switch (KindAlias) { case A: long i; case B: double d; };
    , "var");
    defer out.deinit(testing.allocator);
    const s = out.items;
    // Enum typedef resolves to Kind → zidl_cdr_write_u32
    try testing.expect(has(s, "zidl_cdr_write_u32"));
    try testing.expect(has(s, "zidl_cdr_read_u32"));
    // Case labels use the C enum constant prefix
    try testing.expect(has(s, "case Kind_A:"));
    try testing.expect(has(s, "case Kind_B:"));
    try testing.expect(!has(s, "TODO"));
}

test "c_backend cdr: decoding rejects unknown enumerators and keeps named bitmask bits" {
    var out = try testGenCdr(
        \\enum Dense { D0, D1 };
        \\@bit_bound(8) bitmask Perm { READ, WRITE };
        \\struct S { Dense d; sequence<Dense> ds; Perm p; };
        \\union U switch (Dense) { case D0: long x; };
    , "s");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "if (_ev > 1u) _rc = ZIDL_CDR_CANNOT_CONSTRUCT;"));
    try testing.expect(has(s, "&= 0x3ull;"));
    try testing.expect(has(s, "if (_rc) return _rc; if (_d_raw > 1u) return ZIDL_CDR_CANNOT_CONSTRUCT;"));
}

test "c_backend: @verbatim language=c before-declaration on struct" {
    var out = try testGen(
        \\@verbatim(language="c", placement="before-declaration", text="/* c only */")
        \\struct Foo { long x; };
    , "foo");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "/* c only */"));
    const before_pos = std.mem.indexOf(u8, s, "/* c only */").?;
    const struct_pos = std.mem.indexOf(u8, s, "typedef struct Foo_s").?;
    try testing.expect(before_pos < struct_pos);
}

test "c_backend: @verbatim language=* wildcard emitted in C output" {
    var out = try testGen(
        \\@verbatim(language="*", placement="before-declaration", text="/* all */")
        \\struct Foo { long x; };
    , "foo");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "/* all */"));
}

test "c_backend: @verbatim language=cpp not emitted in C output" {
    var out = try testGen(
        \\@verbatim(language="cpp", placement="before-declaration", text="/* cpp only */")
        \\struct Foo { long x; };
    , "foo");
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "/* cpp only */"));
}

test "c_backend: @optional field emits _present bitmask and macros" {
    var h = try testGen(
        \\@mutable struct Cfg {
        \\    @id(3) @optional unsigned short port_base;
        \\    long always_present;
        \\};
    , "cfg");
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "uint64_t _present;"));
    try testing.expect(has(s, "uint16_t port_base;"));
    try testing.expect(has(s, "int32_t always_present;"));
    try testing.expect(has(s, "Cfg_has_port_base(p)"));
    try testing.expect(has(s, "(1ULL << 0u)"));
    try testing.expect(has(s, "Cfg_set_port_base(p, v)"));
    try testing.expect(!has(s, "TODO"));
}

test "c_backend: @optional array member emits _has_ but no _set_ macro" {
    var h = try testGen(
        \\struct Cfg {
        \\    @optional long values[2];
        \\    @optional string<8> name;
        \\    @optional long scalar;
        \\};
    , "cfg");
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "Cfg_has_values(p)"));
    try testing.expect(!has(s, "Cfg_set_values(p, v)"));
    try testing.expect(has(s, "Cfg_has_name(p)"));
    try testing.expect(!has(s, "Cfg_set_name(p, v)"));
    try testing.expect(has(s, "Cfg_has_scalar(p)"));
    try testing.expect(has(s, "Cfg_set_scalar(p, v)"));
}

test "c_backend: struct without @optional has no _present field" {
    var h = try testGen("struct Plain { long x; long y; };", "p");
    defer h.deinit(testing.allocator);
    try testing.expect(!has(h.items, "_present"));
}

test "c_backend cdr: @mutable @optional serialize checks _present" {
    var src = try testGenCdr(
        \\@mutable struct Cfg {
        \\    @id(3) @optional unsigned short port_base;
        \\};
    , "cfg");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "_v->_present & (1ULL << 0u)"));
    try testing.expect(!has(s, "TODO"));
}

test "c_backend cdr: @mutable @optional deserialize sets _present" {
    var src = try testGenCdr(
        \\@mutable struct Cfg {
        \\    @id(3) @optional unsigned short port_base;
        \\};
    , "cfg");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "_v->_present |= (1ULL << 0u)"));
    try testing.expect(!has(s, "TODO"));
}

test "c_backend cdr: @final @optional serialize scopes versioned framing" {
    var src = try testGenCdr(
        \\struct Cfg {
        \\    @id(1) @optional unsigned short port_base;
        \\};
    , "cfg");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "zidl_cdr_begin_optional_write(_w, 1, 0, _present, &_scope)"));
    try testing.expect(has(s, "_v->_present & (1ULL << 0u)"));
    try testing.expect(!has(s, "TODO"));
}

test "c_backend cdr: @final @optional deserialize scopes versioned framing" {
    var src = try testGenCdr(
        \\struct Cfg {
        \\    @id(1) @optional unsigned short port_base;
        \\};
    , "cfg");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "ZidlCdrOptionalRead _scope; bool _present;"));
    try testing.expect(has(s, "zidl_cdr_begin_optional_read(_r, 1, &_scope, &_present)"));
    try testing.expect(has(s, "_v->_present |= (1ULL << 0u)"));
    try testing.expect(!has(s, "int8_t _ip_"));
    try testing.expect(!has(s, "TODO"));
}

test "c_backend cdr: @mutable @optional deserialize clears _present first" {
    var src = try testGenCdr(
        \\@mutable struct Cfg {
        \\    @id(3) @optional unsigned short port_base;
        \\};
    , "cfg");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "_v->_present = 0;"));
}

test "c_backend cdr: @final @optional deserialize clears _present first" {
    var src = try testGenCdr(
        \\struct Cfg {
        \\    @optional unsigned short port_base;
        \\};
    , "cfg");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "_v->_present = 0;"));
}

test "c_backend cdr: struct without @optional has no _present clear in deserialize" {
    var src = try testGenCdr("struct Plain { long x; long y; };", "p");
    defer src.deinit(testing.allocator);
    try testing.expect(!has(src.items, "_present = 0"));
}

test "c_backend cdr: @default on non-optional member emits full default helper" {
    var h = try testGen("struct Cfg { @default(42) long x; };", "cfg");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "void Cfg_default(Cfg *_v);"));

    var src = try testGenCdr("struct Cfg { @default(42) long x; };", "cfg");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "void Cfg_default(Cfg *_v)"));
    try testing.expect(has(src.items, "memset(_v, 0, sizeof(*_v));"));
    try testing.expect(has(src.items, "_v->x = 42;"));
}

test "c_backend cdr: default helper initializes nested struct defaults" {
    var src = try testGenCdr(
        \\struct Inner { @default(7) long x; };
        \\struct Outer { Inner inner; };
    , "nest");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "void Outer_default(Outer *_v)"));
    try testing.expect(has(src.items, "Inner_default(&_v->inner);"));
}

test "c_backend cdr: default helper initializes nested struct array defaults" {
    var src = try testGenCdr(
        \\struct Inner { @default(7) long x; };
        \\struct Outer { Inner inner[3]; };
    , "nest_array");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "void Outer_default(Outer *_v)"));
    try testing.expect(has(s, "{ uint64_t _di0; for (_di0 = 0; _di0 < 3ull; _di0++) {"));
    try testing.expect(has(s, "Inner_default(&_v->inner[_di0]);"));
}

test "c_backend cdr: default helper initializes typedef array nested struct defaults" {
    var src = try testGenCdr(
        \\struct Inner { @default(7) long x; };
        \\typedef Inner InnerArray[2];
        \\struct Outer { InnerArray inner; };
    , "typedef_array_default");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "void Outer_default(Outer *_v)"));
    try testing.expect(has(s, "{ uint64_t _di0; for (_di0 = 0; _di0 < 2ull; _di0++) {"));
    try testing.expect(has(s, "Inner_default(&_v->inner[_di0]);"));
}

test "c_backend cdr: apply_defaults recurses into nested struct defaults" {
    const idl =
        \\struct Inner { @default(7) long x; };
        \\struct Outer { Inner inner; };
    ;
    var h = try testGen(idl, "nested_apply");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "int Outer_apply_defaults(Outer *_v);"));

    var src = try testGenCdr(idl, "nested_apply");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "int Outer_apply_defaults(Outer *_v)"));
    try testing.expect(has(s, "Inner_apply_defaults(&_v->inner);"));
}

test "c_backend cdr: apply_defaults recurses into present optional nested struct defaults" {
    const idl =
        \\struct Inner { @optional @default(7) long x; };
        \\struct Outer { @optional Inner inner; };
    ;
    var src = try testGenCdr(idl, "optional_nested_apply");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "int Outer_apply_defaults(Outer *_v)"));
    try testing.expect(has(s, "if (_v->_present & (1ULL << 0u)) {"));
    try testing.expect(has(s, "Inner_apply_defaults(&_v->inner);"));
}

test "c_backend cdr: apply_defaults recurses into nested struct array defaults" {
    var src = try testGenCdr(
        \\struct Inner { @default(7) long x; };
        \\struct Outer { Inner inner[2]; };
    , "nested_array_apply");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "{ uint64_t _di0; for (_di0 = 0; _di0 < 2ull; _di0++) {"));
    try testing.expect(has(s, "Inner_apply_defaults(&_v->inner[_di0]);"));
}

test "c_backend cdr: apply_defaults propagates inherited base defaults" {
    const idl =
        \\struct Base { @optional @default(7) long x; };
        \\struct Derived : Base { long y; };
    ;
    var h = try testGen(idl, "inherit_defaults");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "int Derived_apply_defaults(Derived *_v);"));

    var src = try testGenCdr(idl, "inherit_defaults");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "int Derived_apply_defaults(Derived *_v)"));
    try testing.expect(has(s, "Base_apply_defaults(&_v->_base);"));
}

test "c_backend cdr: @default emits apply_defaults prototype and implementation" {
    const idl =
        \\@mutable struct UdpConfig {
        \\    @id(3) @optional @default(7400) unsigned short port_base;
        \\    @id(6) @optional @default("239.255.0.1") string multicast_group_v4;
        \\};
    ;
    var h = try testGen(idl, "udp");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "int UdpConfig_apply_defaults(UdpConfig *_v);"));
    try testing.expect(!has(h.items, "TODO"));

    var src = try testGenCdr(idl, "udp");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "int UdpConfig_apply_defaults(UdpConfig *_v)"));
    try testing.expect(has(s, "_v->port_base = 7400;"));
    try testing.expect(has(s, "char *_s_multicast_group_v4 = zidl_cdr_strdup(\"239.255.0.1\");"));
    try testing.expect(has(s, "_v->multicast_group_v4 = _s_multicast_group_v4;"));
    try testing.expect(!has(s, "TODO"));
}

test "c_backend: >64 @optional members returns TooManyOptionalMembers" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "struct Big {\n");
    for (0..65) |i| {
        const line = try std.fmt.allocPrint(testing.allocator, "    @optional long m{d};\n", .{i});
        defer testing.allocator.free(line);
        try buf.appendSlice(testing.allocator, line);
    }
    try buf.appendSlice(testing.allocator, "};\n");
    const result = testGen(buf.items, "big");
    try testing.expectError(error.TooManyOptionalMembers, result);
    const cdr_result = testGenCdr(buf.items, "big");
    try testing.expectError(error.TooManyOptionalMembers, cdr_result);
}

test "c_backend cdr: @default char in apply_defaults" {
    const idl =
        \\struct Cfg {
        \\    @optional @default('A') char c;
        \\};
    ;
    var src = try testGenCdr(idl, "cfg");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "_v->c = 'A';"));
}

test "c_backend cdr: @default scoped_name in apply_defaults" {
    const idl =
        \\const long MY_MAX = 100;
        \\struct Cfg {
        \\    @optional @default(MY_MAX) long limit;
        \\};
    ;
    var src = try testGenCdr(idl, "cfg");
    defer src.deinit(testing.allocator);
    // C has no scopes to find a constant's name in: the default is its value.
    try testing.expect(has(src.items, "_v->limit = 100;"));
}

test "c_backend cdr: @default enum scoped_name emits prefixed enumerator" {
    var src = try testGenCdr(
        \\enum Kind { FIRST, SECOND };
        \\struct Cfg { @default(SECOND) Kind kind; };
    , "cfg");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "_v->kind = Kind_SECOND;"));
}

test "c_backend cdr: non-optional string apply_defaults replaces only after strdup succeeds" {
    var src = try testGenCdr(
        \\struct Cfg { @default("default-url") string url; };
    , "cfg");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "char *_s_url = zidl_cdr_strdup(\"default-url\");"));
    try testing.expect(has(src.items, "if (_s_url) {"));
    try testing.expect(has(src.items, "zidl_cdr_free_str(_v->url);"));
    try testing.expect(has(src.items, "_v->url = _s_url;"));
}

test "c_backend: default comments mention string allocation only when relevant" {
    var plain = try testGen("struct Point { long x; long y; };", "point");
    defer plain.deinit(testing.allocator);
    try testing.expect(!has(plain.items, "release any owned fields"));
    try testing.expect(!has(plain.items, "String defaults are applied only when strdup succeeds"));
    try testing.expect(!has(plain.items, "must be heap-allocated"));

    var owned_string = try testGen("struct Frame { string topic; };", "frame");
    defer owned_string.deinit(testing.allocator);
    try testing.expect(has(owned_string.items, "release any owned fields"));
    try testing.expect(!has(owned_string.items, "String defaults are applied only when strdup succeeds"));
    try testing.expect(!has(owned_string.items, "must be heap-allocated"));

    var string_default = try testGen("struct Cfg { @default(\"default-url\") string url; };", "cfg");
    defer string_default.deinit(testing.allocator);
    try testing.expect(has(string_default.items, "release any owned fields"));
    try testing.expect(has(string_default.items, "String defaults are applied only when strdup succeeds"));
    try testing.expect(has(string_default.items, "Non-NULL string fields overwritten by this function must be heap-allocated"));
}

test "c_backend cdr: non-optional string default ctor assigns only after strdup succeeds" {
    var src = try testGenCdr(
        \\struct Cfg { @default("default-url") string url; };
    , "cfg");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "void Cfg_default(Cfg *_v) {"));
    try testing.expect(has(src.items, "char *_s_url = zidl_cdr_strdup(\"default-url\");"));
    try testing.expect(has(src.items, "if (_s_url) {"));
    try testing.expect(has(src.items, "_v->url = _s_url;"));
    try testing.expect(!has(src.items, "_v->url = strdup(\"default-url\");"));
}

test "c_backend cdr: @default string with non-ASCII uses octal escape" {
    const idl =
        \\struct Cfg {
        \\    @optional @default("\001") string s;
        \\};
    ;
    var src = try testGenCdr(idl, "cfg");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "zidl_cdr_strdup(\"\\001\")"));
}

test "c_backend: struct with sequence field gets _free declaration" {
    const idl =
        \\struct Policy { sequence<octet> value; };
    ;
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "void Policy_free(Policy *v);"));
}

test "c_backend: struct with only primitives/bounded string has no _free declaration" {
    const idl =
        \\struct Simple { long x; string<16> name; };
    ;
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(!has(h.items, "_free"));
}

test "c_backend: struct with only an unbounded string field gets _free declared and defined" {
    const idl =
        \\struct Simple { long x; string name; };
    ;
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "void Simple_free(Simple *v);"));
    var src = try testGenCdr(idl, "t");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "void Simple_free(Simple *v) {"));
    try testing.expect(has(src.items, "zidl_cdr_free_str(v->name);"));
}

test "c_backend: struct with only a bounded sequence field gets _free declared and defined" {
    const idl =
        \\struct Simple { long x; sequence<long, 4> items; };
    ;
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "void Simple_free(Simple *v);"));
    var src = try testGenCdr(idl, "t");
    defer src.deinit(testing.allocator);
    try testing.expect(has(src.items, "void Simple_free(Simple *v) {"));
    try testing.expect(has(src.items, "zidl_cdr_free(v->items._buffer, v->items._maximum * sizeof(int32_t));"));
}

test "c_backend: generated sequence free checks _release before freeing (non-owning views must not be freed)" {
    const idl =
        \\struct Simple { sequence<long> items; };
    ;
    var src = try testGenCdr(idl, "t");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "if (v->items._release) {"));
    try testing.expect(has(s, "zidl_cdr_free(v->items._buffer, v->items._maximum * sizeof(int32_t));"));
}

test "c_backend: nested sequence free uses distinct index variables per level (no shadowing)" {
    const idl =
        \\struct Simple { sequence<sequence<string>> items; };
    ;
    var src = try testGenCdr(idl, "t");
    defer src.deinit(testing.allocator);
    const s = src.items;
    // Outer loop over items, inner loop over items._buffer[_fsi0] -- must use a
    // *different* index name, or the inner declaration shadows the outer one
    // inside its own bound-check expression (v->items._buffer[_fsiN]._length),
    // silently reading the wrong element's length.
    try testing.expect(has(s, "uint32_t _fsi0;"));
    try testing.expect(has(s, "uint32_t _fsi1;"));
    try testing.expect(has(s, "for (_fsi0 = 0; _fsi0 < v->items._length; _fsi0++)"));
    try testing.expect(has(s, "for (_fsi1 = 0; _fsi1 < v->items._buffer[_fsi0]._length; _fsi1++)"));
    try testing.expect(has(s, "zidl_cdr_free_str(v->items._buffer[_fsi0]._buffer[_fsi1]);"));
}

test "c_backend: array typedef of unbounded strings gets _free declared with element loop" {
    const idl =
        \\typedef string NameList[4];
        \\struct Simple { NameList names; };
    ;
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "void Simple_free(Simple *v);"));
    var src = try testGenCdr(idl, "t");
    defer src.deinit(testing.allocator);
    const s = src.items;
    try testing.expect(has(s, "void Simple_free(Simple *v) {"));
    try testing.expect(has(s, "for (_fai0 = 0; _fai0 < 4u; _fai0++)"));
    try testing.expect(has(s, "zidl_cdr_free_str(v->names[_fai0]);"));
}

test "c_backend: nested struct with sequence field gets _free on outer struct" {
    const idl =
        \\struct Inner { sequence<long> vals; };
        \\struct Outer { Inner nested; long id; };
    ;
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "void Inner_free(Inner *v);"));
    try testing.expect(has(h.items, "void Outer_free(Outer *v);"));
}

test "c_backend: sequence typedef gets _free declaration" {
    const idl =
        \\typedef sequence<string> StringSeq;
    ;
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "void StringSeq_free(StringSeq *v);"));
}

test "c_backend: --c-no-free still declares struct _free prototype (function still exists externally), but suppresses the typedef prototype and the struct's own body" {
    const idl =
        \\struct Msg { sequence<long> ids; };
        \\typedef sequence<string> StringSeq;
    ;
    var h = try testGenFullOpts(idl, "t", .{ .c_no_free = true });
    defer h.deinit(testing.allocator);
    // Struct _free is a real function (just defined elsewhere under
    // --c-no-free), so the declaration must remain visible.
    try testing.expect(has(h.items, "void Msg_free(Msg *v);"));
    try testing.expect(!has(h.items, "StringSeq_free"));
    // Nothing else about the struct's declaration should change.
    try testing.expect(has(h.items, "int Msg_serialize(ZidlCdrWriter *_w, const Msg *_v);"));
}

test "c_backend: --c-no-free suppresses _free body, other CDR functions unaffected" {
    const idl = "struct Msg { sequence<long> ids; };";
    var s = try testGenCdrOpts(idl, "t", .{ .c_no_free = true });
    defer s.deinit(testing.allocator);
    try testing.expect(!has(s.items, "void Msg_free(Msg *v) {"));
    try testing.expect(has(s.items, "int Msg_serialize(ZidlCdrWriter *_w, const Msg *_v) {"));
    try testing.expect(has(s.items, "int Msg_deserialize(ZidlCdrReader *_r, Msg *_v) {"));
}

test "c_backend: --c-no-free is false by default (regression guard)" {
    const idl = "struct Msg { sequence<long> ids; };";
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "void Msg_free(Msg *v);"));
}

test "c_backend: sequence typedef _free respects export macro" {
    const idl =
        \\typedef sequence<octet> OctetSeq;
    ;
    var h = try testGenFullOpts(idl, "t", .{ .export_macro = "MYLIB_EXPORT" });
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "MYLIB_EXPORT void OctetSeq_free(OctetSeq *v);"));
}

test "c_backend: @default prototype absent when no_typesupport" {
    const idl =
        \\struct Cfg {
        \\    @optional @default(42) long val;
        \\};
    ;
    var h = try testGenFullOpts(idl, "cfg", .{ .no_typesupport = true });
    defer h.deinit(testing.allocator);
    try testing.expect(!has(h.items, "apply_defaults"));
}

test "c_backend: a sequence first used by a constructor or static is declared before it" {
    var out = try testGenFullOpts(
        \\@standalone interface F { @static void put(in sequence<long> xs); @constructor F make(in sequence<short> ys); @destructor void close(); };
        \\struct S { sequence<long> xs; sequence<short> ys; };
    , "st", .{ .generate_interfaces = true });
    defer out.deinit(testing.allocator);
    const h = out.items;
    inline for (.{ .{ "} int32_t_seq;", "F_put(" }, .{ "} int16_t_seq;", "F_make(" } }) |pair| {
        const declared = std.mem.indexOf(u8, h, pair[0]) orelse return error.NotFound;
        const used = std.mem.indexOf(u8, h, pair[1]) orelse return error.NotFound;
        try testing.expect(declared < used);
    }
}

test "c_backend: union and alias sequence elements are declared before their _seq struct" {
    var out = try testGen(
        \\struct Point { long x; };
        \\typedef Point PointAlias;
        \\typedef PointAlias PointAlias2;
        \\union Choice switch (long) { case 0: long i; case 1: string s; };
        \\typedef string Label;
        \\struct H { sequence<Choice> c; sequence<PointAlias2> p; sequence<Label> l; };
    , "t");
    defer out.deinit(testing.allocator);
    const h = out.items;
    const before = struct {
        fn f(s: []const u8, a: []const u8, b: []const u8) bool {
            const ia = std.mem.indexOf(u8, s, a) orelse return false;
            const ib = std.mem.indexOf(u8, s, b) orelse return false;
            return ia < ib;
        }
    }.f;
    try testing.expect(before(h, "} Choice;", "Choice *_buffer;"));
    try testing.expect(before(h, "typedef struct Point_s {", "typedef Point PointAlias;"));
    try testing.expect(before(h, "typedef Point PointAlias;", "typedef PointAlias PointAlias2;"));
    try testing.expect(before(h, "typedef PointAlias PointAlias2;", "PointAlias2 *_buffer;"));
    try testing.expect(before(h, "typedef char *Label;", "Label *_buffer;"));
    // Defined before its sequence, so never forward-declared, and each alias
    // is emitted once.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, h, "typedef struct Choice_s"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, h, "typedef PointAlias PointAlias2;"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, h, "typedef char *Label;"));
}

test "c_backend cdr: unbounded sequence typedef _free is defined unless --c-no-free" {
    const idl =
        \\struct Named { string label; };
        \\typedef sequence<Named> NamedSeq;
    ;
    var s = try testGenCdr(idl, "t");
    defer s.deinit(testing.allocator);
    try testing.expect(has(s.items, "void NamedSeq_free(NamedSeq *v) {"));
    try testing.expect(has(s.items, "Named_free(&(*v)._buffer[_fsi0]);"));

    var nf = try testGenCdrOpts(idl, "t", .{ .c_no_free = true });
    defer nf.deinit(testing.allocator);
    try testing.expect(!has(nf.items, "NamedSeq_free"));
}

test "c_backend cdr: sequence decode guards size, empties on OOM, zeroes heap-owning elements" {
    var s = try testGenCdr(
        \\struct Named { string label; };
        \\struct H { sequence<Named> named; sequence<long> nums; };
    , "t");
    defer s.deinit(testing.allocator);
    const c = s.items;
    try testing.expect(has(c, "if (_sl != 0 && sizeof(Named) > SIZE_MAX / _sl) {"));
    try testing.expect(has(c, "if (_sl != 0 && sizeof(int32_t) > SIZE_MAX / _sl) {"));
    try testing.expect(has(c, "_v->named._length = 0;"));
    try testing.expect(has(c, "if (_v->named._buffer) memset(_v->named._buffer, 0, _sl * sizeof(Named));"));
    // POD elements need no zeroing.
    try testing.expect(!has(c, "memset(_v->nums._buffer"));
}

test "c_backend cdr: union _skip reads the discriminant without shadowing _d" {
    var s = try testGenCdr(
        \\union Choice switch (long) { case 0: long i; case 1: string s; };
    , "t");
    defer s.deinit(testing.allocator);
    try testing.expect(has(s.items, "int32_t _d_raw; _rc = zidl_cdr_read_i32(_r, &_d_raw);"));
    try testing.expect(!has(s.items, "{ int32_t _d; _rc"));
}

test "c_backend cdr: @optional member is marked present over zeroed storage before it is read" {
    var s = try testGenCdr(
        \\struct Named { string label; };
        \\struct O { @optional sequence<Named> maybe; };
    , "t");
    defer s.deinit(testing.allocator);
    const c = s.items;
    const zero = std.mem.indexOf(u8, c, "memset(&_v->maybe, 0, sizeof(_v->maybe));") orelse return error.TestUnexpectedResult;
    const mark = std.mem.indexOfPos(u8, c, zero, "_v->_present |= (1ULL << 0u);") orelse return error.TestUnexpectedResult;
    const read = std.mem.indexOfPos(u8, c, mark, "_rc = zidl_cdr_read_u32(_r, &_sl);") orelse return error.TestUnexpectedResult;
    try testing.expect(zero < mark and mark < read);
}

test "c_backend split: sequence elements come from dependency headers, not re-declared" {
    const idl =
        \\struct Named { string label; };
        \\union Choice switch (long) { case 0: long i; case 1: string s; };
        \\typedef string Label;
        \\struct H { sequence<Named> n; sequence<Choice> c; sequence<Label> l; };
    ;
    var out = try testGenTypeHeader(idl, "t", 3);
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "#include \"Named.h\""));
    try testing.expect(has(s, "#include \"Choice.h\""));
    try testing.expect(has(s, "#include \"Label.h\""));
    // Re-declaring any of these duplicates a typedef, which C99 rejects.
    try testing.expect(!has(s, "typedef struct Named_s Named;"));
    try testing.expect(!has(s, "typedef struct Choice_s Choice;"));
    try testing.expect(!has(s, "typedef char *Label;"));
}

test "c_backend split: a self-referencing sequence still forward-declares its own type" {
    var out = try testGenTypeHeader(
        \\struct Node { long v; sequence<Node> kids; };
    , "t", 0);
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "typedef struct Node_s Node;"));
    try testing.expect(has(out.items, "struct Node_s {"));
}

test "c_backend split: bounded binary128 sequence and scalar headers declare their dependencies" {
    const idl =
        \\typedef long double Scalar;
        \\typedef sequence<Scalar, 2> Values;
    ;
    var scalar = try testGenTypeHeader(idl, "t", 0);
    defer scalar.deinit(testing.allocator);
    try testing.expect(has(scalar.items, "#include \"zidl_cdr.h\""));
    var seq = try testGenTypeHeader(idl, "t", 1);
    defer seq.deinit(testing.allocator);
    try testing.expect(has(seq.items, "#include \"Scalar.h\""));
    try testing.expect(has(seq.items, "void Values_free(Values *v);"));
}

test "c_backend split: union header includes zidl_cdr.h for its CDR prototypes" {
    var out = try testGenTypeHeader(
        \\union Choice switch (long) { case 0: long i; case 1: string s; };
    , "t", 0);
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "#include \"zidl_cdr.h\""));
    try testing.expect(has(out.items, "int Choice_serialize(ZidlCdrWriter *_w, const Choice *_v);"));
}

test "c_backend: sequences of bounded strings are inline; nested sequences named by element" {
    const idl =
        \\typedef long Triple[3];
        \\struct S { sequence<string<5> > s; sequence<wstring<3> > w; sequence<sequence<string> > n; Triple ta[2]; };
    ;
    var h = try testGen(idl, "t");
    defer h.deinit(testing.allocator);
    try testing.expect(has(h.items, "char (*_buffer)[6];"));
    try testing.expect(has(h.items, "uint16_t (*_buffer)[4];"));
    try testing.expect(has(h.items, "} string5_seq;"));
    try testing.expect(has(h.items, "} wstring3_seq;"));
    try testing.expect(has(h.items, "string_seq_seq n;"));
    var c = try testGenCdr(idl, "t");
    defer c.deinit(testing.allocator);
    try testing.expect(has(c.items, "_v->s._buffer = (char (*)[6])zidl_cdr_alloc(_sl * sizeof(char[6]));"));
    try testing.expect(has(c.items, "(uint16_t (*)[4])zidl_cdr_alloc(_sl * sizeof(uint16_t[4]))"));
    try testing.expect(has(c.items, "(string_seq *)zidl_cdr_alloc(_sl * sizeof(string_seq))"));
}

test "c_backend cdr: bounded defaults reject storage overflow through aliases" {
    try testing.expectError(error.DefaultStringTooLong, testGenCdr(
        \\typedef string<2> Text;
        \\struct Sample { @default("abc") Text value; };
    , "defaults"));
    try testing.expectError(error.DefaultStringTooLong, testGenCdr(
        \\typedef wstring<1> Text;
        \\struct Sample { @default("😀") Text value; };
    , "defaults"));
}

test "native codecs reject dynamic and opaque fields before output" {
    const backends = @import("root.zig");
    const sources = [_][]const u8{
        "struct S { any value; };",
        "typedef any Dynamic; struct S { sequence<Dynamic> values; };",
        "native Handle; struct S { Handle value; };",
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var parser = parser_mod.Parser.init(source, arena.allocator());
        const ast_spec = try parser.parseSpecification();
        var analyzer = try semantic_mod.Analyzer.init(testing.allocator);
        defer analyzer.deinit();
        try analyzer.analyze(&ast_spec);
        var spec = try ir.build(testing.allocator, &ast_spec, analyzer.global_scope, &.{});
        defer spec.deinit();
        inline for (.{ generateHeader, generateCdrSource, backends.cpp.generateHeader, backends.cpp.generateCdrSource, backends.zig.generateFile }) |generate| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            const expected = if (std.mem.startsWith(u8, source, "native")) error.UnsupportedOpaqueCdrValue else error.UnsupportedDynamicCdrValue;
            try testing.expectError(expected, generate(testing.allocator, &spec, .{ .input_stem = "unsupported" }, &out));
            try testing.expectEqual(@as(usize, 0), out.items.len);
        }
    }
    var declarations = try testGenFullOpts("native Handle; struct S { any value; Handle handle; };", "opaque", .{ .no_typesupport = true });
    defer declarations.deinit(testing.allocator);
    try testing.expect(has(declarations.items, "void *value;"));
}

test "c_backend: @standalone constructors are declared with an allocator overload" {
    var out = try testGenFullOpts(
        \\module M {
        \\    const long OK = 0;
        \\    @success_result(OK) typedef long Code;
        \\    struct Cfg { long n; };
        \\    @standalone interface Thing {
        \\        @constructor Thing create();
        \\        @constructor Thing create_from(in Cfg c, in long n);
        \\        @destructor Code destroy();
        \\        @finalizer void release();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "#include \"zidl_allocator.h\""));
    try testing.expect(has(s, "/* Constructors return NULL on failure. Destroy the object with M_Thing_destroy. */"));
    try testing.expect(has(s, "M_Thing M_Thing_create(void);"));
    try testing.expect(has(s, "M_Thing M_Thing_create_with_allocator(const ZidlAllocator *allocator);"));
    try testing.expect(has(s, "M_Thing M_Thing_create_from(const M_Cfg *c, int32_t n);"));
    try testing.expect(has(s, "M_Thing M_Thing_create_from_with_allocator(const ZidlAllocator *allocator, const M_Cfg *c, int32_t n);"));
    // The destructor and finalizer are ordinary instance operations.
    try testing.expect(has(s, "M_Code M_Thing_destroy(M_Thing self);"));
    try testing.expect(has(s, "void M_Thing_release(M_Thing self);"));
    try testing.expect(!has(s, "M_Thing_create(M_Thing self"));
}

test "c_backend: a header without constructors does not include zidl_allocator.h" {
    var out = try testGenFullOpts("interface Plain { long poke(); };", "t", .{ .generate_interfaces = true });
    defer out.deinit(testing.allocator);
    try testing.expect(!has(out.items, "zidl_allocator.h"));
}

test "c_backend: @static operations are declared with no receiver" {
    var out = try testGenFullOpts(
        \\module M {
        \\    struct Cfg { long n; };
        \\    interface Thing {
        \\        @static Thing get_instance();
        \\        @static long count_with(in Thing t, in Cfg c, in long n);
        \\        @static void reset();
        \\    };
        \\};
    , "t", .{ .generate_interfaces = true });
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "M_Thing M_Thing_get_instance(void);\n"));
    try testing.expect(has(s, "int32_t M_Thing_count_with(M_Thing t, const M_Cfg *c, int32_t n);\n"));
    try testing.expect(has(s, "void M_Thing_reset(void);\n"));
    // Nothing to own, so nothing pulls in the allocator header.
    try testing.expect(!has(s, "#include \"zidl_allocator.h\""));
}

test "c_backend: a @default naming a constant takes its value, found from the struct's scope outward" {
    var out = try testGenCdr(
        \\const long OUTER = 9;
        \\module M {
        \\  const long MAXV = 5; const string NAME = "nm";
        \\  module N { struct T { @default(MAXV) long n; @default(NAME) string s; @default(NAME) string<4> b; @default(OUTER) long o; }; };
        \\};
    , "m");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "_v->n = 5;"));
    try testing.expect(has(s, "char *_s_s = zidl_cdr_strdup(\"nm\");"));
    try testing.expect(has(s, "{ const char _default[] = {(char)110, (char)109, 0}; memcpy(_v->b, _default, sizeof _default); }"));
    try testing.expect(has(s, "_v->o = 9;"));
    try testing.expect(!has(s, "MAXV;"));
}

test "c_backend: a qualified @default reference finds the constant it names" {
    var out = try testGenCdr(
        \\const long X = 1;
        \\module M { const long X = 2; module Other { const long Y = 3; };
        \\  struct T { @default(::X) long outer; @default(X) long inner; @default(Other::Y) long sibling; }; };
    , "m");
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "_v->outer = 1;"));
    try testing.expect(has(s, "_v->inner = 2;"));
    try testing.expect(has(s, "_v->sibling = 3;"));
}

test "c_backend: a wide character @default, literal or a constant's, is its code" {
    var out = try testGenCdr(
        \\module M { const wchar W = L'a'; struct T { @default(W) wchar named; @default(L'b') wchar lit; }; };
    , "m");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "_v->named = 97;"));
    try testing.expect(has(out.items, "_v->lit = 98;"));
}

test "c_backend: a wide string @default, literal or a constant's, copies its UTF-16 units" {
    var out = try testGenCdr(
        "module M { const wstring W = L\"hi\"; struct T { @default(W) wstring named; @default(L\"a\u{1F600}\") wstring lit; @default(W) wstring<4> bounded; @optional @default(L\"o\") wstring opt; }; };",
        "m",
    );
    defer out.deinit(testing.allocator);
    const s = out.items;
    try testing.expect(has(s, "{ static const uint16_t _w_default[] = {104, 105, 0};"));
    try testing.expect(has(s, "{ static const uint16_t _w_default[] = {97, 55357, 56832, 0};"));
    try testing.expect(has(s, "uint16_t *_s_named = (uint16_t *)zidl_cdr_alloc(sizeof _w_default);"));
    try testing.expect(has(s, "memcpy(_s_named, _w_default, sizeof _w_default);"));
    try testing.expect(has(s, "zidl_cdr_free_wstr(_v->named);"));
    try testing.expect(has(s, "{ const uint16_t _default[] = {104, 105, 0}; memcpy(_v->bounded, _default, sizeof _default); }"));
    try testing.expect(!has(s, "_v->named = 0;"));
}

test "c_backend: a wide string default's UTF-16 units, and their allocation failure" {
    const units = try utf16Units(testing.allocator, &.{ 'a', 0x1F600 });
    defer testing.allocator.free(units);
    try testing.expectEqualSlices(u16, &.{ 'a', 0xD83D, 0xDE00 }, units);
    try testing.expectError(error.DefaultStringHasNul, utf16Units(testing.allocator, &.{ 'a', 0 }));
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            alloc.free(try utf16Units(alloc, &.{ 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i' }));
        }
    }.run, .{});
}

test "c_backend: a wide string @default too long for its bound is refused" {
    try testing.expectError(error.DefaultStringTooLong, testGenCdr("struct T { @default(L\"abc\") wstring<2> w; };", "t"));
}

test "c_backend: a constant default too long for its bounded string is refused" {
    try testing.expectError(error.DefaultStringTooLong, testGenCdr(
        \\module M { const string NAME = "toolong"; struct T { @default(NAME) string<3> b; }; };
    , "m"));
}

test "c_backend: an empty struct or exception has a placeholder member, as C requires one" {
    var out = try testGen("struct E { }; struct D : E { }; exception X { };", "e");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "typedef struct E_s {\n    uint8_t _zidl_empty;\n} E;"));
    try testing.expect(has(out.items, "typedef struct X_s {\n    uint8_t _zidl_empty;\n} X;"));
    // A derived struct holds its base, so needs none.
    try testing.expect(has(out.items, "typedef struct D_s {\n    E _base;\n} D;"));
}

test "c_backend: an empty struct's view and builder, and a bitset with no named field, have a placeholder member" {
    var out = try testGenFullOpts("struct E { }; bitset B { }; bitset P { bitfield<3>; };", "e", .{ .generate_views = true });
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "typedef struct EView_s {\n    uint8_t _zidl_empty;\n} EView;"));
    try testing.expect(has(out.items, "typedef struct EBuilder_s {\n    uint8_t _zidl_empty;\n} EBuilder;"));
    try testing.expect(has(out.items, "typedef struct B_s {\n    uint8_t _zidl_empty;\n} B;"));
    try testing.expect(has(out.items, "typedef struct P_s {\n    uint8_t _zidl_empty;\n} P;"));
}

test "c_backend: empty struct deserialize_selected omits invalid zero compound literal" {
    var out = try testGenCdr("struct Empty {};", "empty");
    defer out.deinit(testing.allocator);
    try testing.expect(has(out.items, "Empty_deserialize_selected"));
    try testing.expect(!has(out.items, "*_v = (Empty){0};"));
}

test "c_backend: an @external member is a pointer, NULL when absent, by tag for a struct or union" {
    const source =
        \\struct Leaf { long v; };
        \\struct Holder { @external Leaf one; @external @optional Leaf maybe; @external long arr[2]; @external string<8> name; @optional long n; };
        \\struct List { long v; @external @optional List next; };
        \\union Pick switch (long) { case 1: @external Leaf big; default: long small; };
    ;
    var h = try testGen(source, "ext_t");
    defer h.deinit(testing.allocator);
    const s = h.items;
    try testing.expect(has(s, "    struct Leaf_s *one;\n"));
    try testing.expect(has(s, "    struct Leaf_s *maybe;\n"));
    try testing.expect(has(s, "    int32_t (*arr)[2];\n"));
    try testing.expect(has(s, "    char (*name)[9];\n"));
    try testing.expect(has(s, "    struct List_s *next;\n"));
    try testing.expect(has(s, "        struct Leaf_s *big;\n"));
    // Only the inline optional takes a `_present` bit.
    try testing.expect(has(s, "#define Holder_has_n(p)   ((p)->_present & (1ULL << 0u))"));
    try testing.expect(!has(s, "Holder_has_maybe"));

    var c = try testGenCdr(source, "ext_t");
    defer c.deinit(testing.allocator);
    const src = c.items;
    // Unset and not optional: nothing to encode.
    try testing.expect(has(src, "if (!_v->one) {\n        return ZIDL_CDR_INVALID;"));
    try testing.expect(has(src, "bool _present = _v->maybe != NULL;"));
    try testing.expect(has(src, "_v->one = zidl_cdr_alloc(sizeof *_v->one);"));
    try testing.expect(has(src, "zidl_cdr_free(v->one, sizeof *v->one);"));
    try testing.expect(has(src, "zidl_cdr_free(v->_u.big, sizeof *v->_u.big);"));
}

test "c_backend: views and builders reject an @external member" {
    var diag_buf: [256]u8 = undefined;
    var diag: std.Io.Writer = .fixed(&diag_buf);
    const alloc = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var p = parser_mod.Parser.init("struct Leaf { long v; }; struct Holder { @external Leaf one; };", arena.allocator());
    const spec = try p.parseSpecification();
    var az = try semantic_mod.Analyzer.init(alloc);
    defer az.deinit();
    try az.analyze(&spec);
    var ir_spec = try ir.build(alloc, &spec, az.global_scope, &.{});
    defer ir_spec.deinit();
    const be = try CBackend.create(alloc);
    const backend = be.backend();
    defer backend.deinit();
    try testing.expectError(error.UnsupportedExternalMember, backend.generate(&ir_spec, .{ .input_stem = "ext_t", .generate_views = true, .diagnostic = &diag }));
    try testing.expectEqualStrings("C: Holder.one: views and builders (--generate-views) do not support @external members yet.", diag.buffered());

    diag = .fixed(&diag_buf);
    var dp = parser_mod.Parser.init("struct Holder { @external @default(3) long n; };", arena.allocator());
    const dspec = try dp.parseSpecification();
    var daz = try semantic_mod.Analyzer.init(alloc);
    defer daz.deinit();
    try daz.analyze(&dspec);
    var dir_spec = try ir.build(alloc, &dspec, daz.global_scope, &.{});
    defer dir_spec.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    try testing.expectError(error.UnsupportedExternalMember, generateHeader(alloc, &dir_spec, .{ .input_stem = "ext_t", .diagnostic = &diag }, &out));
    try testing.expectEqualStrings("C: Holder.n: an @external member takes no @default.", diag.buffered());

    diag = .fixed(&diag_buf);
    var up = parser_mod.Parser.init("union Holder switch (long) { case 1: @external @default(3) long n; case 2: short s; };", arena.allocator());
    const uspec = try up.parseSpecification();
    var uaz = try semantic_mod.Analyzer.init(alloc);
    defer uaz.deinit();
    try uaz.analyze(&uspec);
    var uir_spec = try ir.build(alloc, &uspec, uaz.global_scope, &.{});
    defer uir_spec.deinit();
    var uout = std.ArrayList(u8).empty;
    defer uout.deinit(alloc);
    try testing.expectError(error.UnsupportedExternalMember, generateHeader(alloc, &uir_spec, .{ .input_stem = "ext_t", .diagnostic = &diag }, &uout));
    try testing.expectEqualStrings("C: Holder.n: an @external case takes no @default.", diag.buffered());
}

test "c_backend: skipping a bitset reads its whole holder: every name, the base's too" {
    // Five bits twice is ten; four over a six-bit base is ten too.
    var cdr = try testGenCdrOpts(
        \\bitset Two { bitfield<5> x y; };
        \\bitset Base { bitfield<6> p; };
        \\bitset Derived : Base { bitfield<4> q; };
        \\struct S { Two first; Derived second; octet tail; };
    , "skip_bits", .{ .generate_views = true });
    defer cdr.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, cdr.items, "uint16_t _tmp; _rc = zidl_cdr_read_u16(_r, &_tmp);") != null);
    try testing.expect(std.mem.indexOf(u8, cdr.items, "uint8_t _tmp; _rc = zidl_cdr_read_u8(_r, &_tmp);") != null);
    var u16_reads: usize = 0;
    var it = std.mem.splitScalar(u8, cdr.items, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "uint16_t _tmp; _rc = zidl_cdr_read_u16(_r, &_tmp);") != null) u16_reads += 1;
    }
    // Each skip path skips both bitsets as two bytes.
    try testing.expect(u16_reads >= 2 and u16_reads % 2 == 0);
}
