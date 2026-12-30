//! JSON wire protocol (v1) between `zidl` and external `zidl-gen-<name>` plugins.
//!
//! Request (stdin):
//!   - `protocol_version`: integer (`1`)
//!   - `zidl_version`: string
//!   - `language`: target backend id (`"c"`, `"cpp"`, `"java"`, `"python"`, `"rust"`, `"zig"`)
//!   - `input_stem`, `input_path`: source IDL metadata
//!   - `options`: relevant code-generation options
//!   - `plugin_options`: key/value map from `--plugin-opt <name>:<k>[=<v>]`
//!   - `core_files`: relative paths of files emitted by the core backend
//!   - `spec`: resolved IDL IR (`imports`, `import_files`, `import_stems`, `items`, `type_table`)
//!
//! Response (stdout):
//!   - `protocol_version`: integer (`1`)
//!   - `error`: optional string (non-null fails the invocation)
//!   - `diagnostics`: optional array of `{ severity, message }`
//!   - `files`: array of `{ path, content }` relative to `-o <dir>`

const std = @import("std");
const ast = @import("../ast.zig");
const ir = @import("../ir/root.zig");
const backend = @import("../backend/interface.zig");
const scope_types = @import("../semantic/scope.zig");
const xtypes = @import("../xtypes/root.zig");

pub const protocol_version: u32 = 1;

pub const PluginOption = struct {
    key: []const u8,
    value: []const u8,
};

pub const RequestContext = struct {
    zidl_version: []const u8,
    language: []const u8,
    input_stem: []const u8,
    input_path: []const u8,
    options: backend.Options,
    plugin_options: []const PluginOption = &.{},
    core_files: []const []const u8 = &.{},
    spec: *const ir.Spec,
};

pub const Diagnostic = struct {
    severity: []const u8,
    message: []const u8,
};

pub const GeneratedFile = struct {
    path: []const u8,
    content: []const u8,
};

pub const ParsedResponse = struct {
    arena: std.heap.ArenaAllocator,
    protocol_version: u32,
    error_message: ?[]const u8,
    diagnostics: []const Diagnostic,
    files: []const GeneratedFile,

    pub fn deinit(self: *ParsedResponse) void {
        self.arena.deinit();
    }
};

pub const ProtocolError = error{
    InvalidJson,
    UnsupportedProtocolVersion,
    InvalidResponseSchema,
    UnsafeOutputPath,
    DuplicateOutputPath,
};

// ── Request serialization ─────────────────────────────────────────────────────

/// Serialize a `RequestContext` to UTF-8 JSON owned by `alloc`.
pub fn serializeRequest(alloc: std.mem.Allocator, ctx: RequestContext) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();

    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();

    try jw.objectField("protocol_version");
    try jw.write(protocol_version);

    try jw.objectField("zidl_version");
    try jw.write(ctx.zidl_version);

    try jw.objectField("language");
    try jw.write(ctx.language);

    try jw.objectField("input_stem");
    try jw.write(ctx.input_stem);

    try jw.objectField("input_path");
    try jw.write(ctx.input_path);

    try jw.objectField("options");
    try writeOptions(&jw, ctx.options);

    try jw.objectField("plugin_options");
    try jw.beginObject();
    for (ctx.plugin_options) |po| {
        try jw.objectField(po.key);
        try jw.write(po.value);
    }
    try jw.endObject();

    try jw.objectField("core_files");
    try jw.beginArray();
    for (ctx.core_files) |cf| try jw.write(cf);
    try jw.endArray();

    try jw.objectField("spec");
    var metadata_cache: std.AutoHashMapUnmanaged(*const ir.Struct, bool) = .empty;
    defer metadata_cache.deinit(alloc);
    var registry = xtypes.Registry.init(alloc);
    defer registry.deinit();
    var interfaces: std.StringHashMapUnmanaged(void) = .empty;
    defer interfaces.deinit(alloc);
    try writeSpec(.{
        .alloc = alloc,
        .language = ctx.language,
        .no_typesupport = ctx.options.no_typesupport,
        // Outside Zig the constants come with the type support.
        .no_typeobject_support = ctx.options.no_typeobject_support or
            ctx.options.profile == .xrce or
            (ctx.options.no_typesupport and !std.mem.eql(u8, ctx.language, "zig")),
        .metadata_cache = &metadata_cache,
        .registry = &registry,
        .interfaces = &interfaces,
    }, &jw, ctx.spec);

    try jw.endObject();
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

fn writeOptions(jw: *std.json.Stringify, opts: backend.Options) !void {
    try jw.beginObject();
    try fieldStr(jw, "profile", @tagName(opts.profile));
    try fieldStr(jw, "default_extensibility", @tagName(opts.default_extensibility));
    try fieldBool(jw, "split_files", opts.split_files);
    try fieldBool(jw, "no_typesupport", opts.no_typesupport);
    try fieldBool(jw, "no_typeobject_support", opts.no_typeobject_support);
    try fieldBool(jw, "generate_interfaces", opts.generate_interfaces);
    try fieldBool(jw, "generate_views", opts.generate_views);
    try fieldStr(jw, "type_prefix", opts.type_prefix);
    try fieldStr(jw, "export_macro", opts.export_macro);
    try fieldStr(jw, "header_guard_prefix", opts.header_guard_prefix);
    try fieldBool(jw, "pragma_once", opts.pragma_once);
    try fieldBool(jw, "extern_c", opts.extern_c);
    try fieldStr(jw, "cpp_namespace", opts.cpp_namespace);
    try fieldBool(jw, "cpp_pmr_containers", opts.cpp_pmr_containers);
    try fieldStr(jw, "java_package", opts.java_package);
    try jw.objectField("java_import_packages");
    try writeStrSlice(jw, opts.java_import_packages);
    try fieldStr(jw, "python_package", opts.python_package);
    try jw.objectField("python_import_packages");
    try writeStrSlice(jw, opts.python_import_packages);
    try fieldStr(jw, "rust_module", opts.rust_module);
    try jw.objectField("rust_import_modules");
    try writeStrSlice(jw, opts.rust_import_modules);
    try fieldBool(jw, "zig_idiomatic_enums", opts.zig_idiomatic_enums);
    try jw.endObject();
}

/// What writing a type declaration needs beyond the declaration.
const DeclContext = struct {
    alloc: std.mem.Allocator,
    language: []const u8,
    no_typesupport: bool,
    /// Whether the core backend leaves out TypeObject constants.
    no_typeobject_support: bool,
    /// `has_type_metadata` of each struct written: a struct is written in
    /// `items` and again in `type_table`, and building its metadata to learn
    /// it is not cheap.
    metadata_cache: *std.AutoHashMapUnmanaged(*const ir.Struct, bool),
    /// Shared, so each type is described once, not once per struct using it.
    registry: *xtypes.Registry,
    /// Qualified names of the interfaces in the type table or imported,
    /// filled by `writeSpec` before any struct is written.
    interfaces: *std.StringHashMapUnmanaged(void),

    fn insideInterface(dc: DeclContext, s: *const ir.Struct) bool {
        // Backends disagree on whether a struct declared inside an interface
        // gets helpers, and some don't generate it at all. No module shares
        // an interface's qualified name (the analyzer rejects it), so a prefix
        // match means the struct is nested in that interface.
        if (std.mem.lastIndexOf(u8, s.qualified_name, "::")) |i| {
            return dc.interfaces.contains(s.qualified_name[0..i]);
        }
        return false;
    }

    fn hasFieldMask(dc: DeclContext, s: *const ir.Struct) bool {
        if (dc.no_typesupport or dc.insideInterface(s) or !backend.supportsSelection(s) or !backend.usesFieldMask(s)) return false;
        // usesFieldMask excludes inheritance, so these are all the fields.
        if (std.mem.eql(u8, dc.language, "python")) {
            for (s.members) |m| if (backend.shadowsPythonSelection(m.name)) return false;
        }
        return true;
    }

    fn hasTypeMetadata(dc: DeclContext, s: *const ir.Struct) !bool {
        if (dc.no_typeobject_support or dc.insideInterface(s)) return false;
        if (dc.metadata_cache.get(s)) |known| return known;
        const has = try dc.registry.describes(s);
        try dc.metadata_cache.put(dc.alloc, s, has);
        return has;
    }
};

fn writeSpec(dc: DeclContext, jw: *std.json.Stringify, spec: *const ir.Spec) !void {
    const alloc = dc.alloc;
    var table: std.StringArrayHashMapUnmanaged(ir.TypeDecl) = .empty;
    defer table.deinit(alloc);
    try collectTypeTableFromItems(alloc, &table, spec.items);
    for (table.values()) |td| if (td == .interface) try dc.interfaces.put(alloc, td.interface.qualified_name, {});
    // Their nested types aren't kept, but a member can still name one.
    for (spec.imported_interfaces) |iface| try dc.interfaces.put(alloc, iface.qualified_name, {});

    try jw.beginObject();
    try jw.objectField("imports");
    try writeStrSlice(jw, spec.imports);
    try jw.objectField("import_files");
    try writeStrSlice(jw, spec.import_files);
    try jw.objectField("import_stems");
    try writeStrSlice(jw, spec.import_stems);

    try jw.objectField("items");
    try writeModuleItems(dc, jw, spec.items);

    try jw.objectField("type_table");
    try jw.beginObject();
    for (table.keys(), table.values()) |qname, td| {
        try jw.objectField(qname);
        try writeTypeDecl(dc, jw, td);
    }
    try jw.endObject();

    try jw.endObject();
}

fn collectTypeTableFromItems(
    alloc: std.mem.Allocator,
    table: *std.StringArrayHashMapUnmanaged(ir.TypeDecl),
    items: []const ir.ModuleItem,
) !void {
    for (items) |item| {
        switch (item) {
            .module => |m| try collectTypeTableFromItems(alloc, table, m.items),
            .type_decl => |td| try collectTypeTableFromDecl(alloc, table, td),
            .const_ => |c| try collectTypeTableFromTypeRef(alloc, table, c.type_ref),
        }
    }
}

fn collectTypeTableFromDecl(
    alloc: std.mem.Allocator,
    table: *std.StringArrayHashMapUnmanaged(ir.TypeDecl),
    td: ir.TypeDecl,
) anyerror!void {
    const qname = ir.typeDeclQualifiedName(td);
    const gop = try table.getOrPut(alloc, qname);
    if (gop.found_existing) return;
    gop.value_ptr.* = td;

    switch (td) {
        .struct_ => |s| {
            if (s.base) |b| try collectTypeTableFromDecl(alloc, table, b);
            for (s.members) |m| try collectTypeTableFromTypeRef(alloc, table, m.type_ref);
        },
        .union_ => |u| {
            try collectTypeTableFromTypeRef(alloc, table, u.discriminant);
            for (u.cases) |c| try collectTypeTableFromTypeRef(alloc, table, c.type_ref);
        },
        .typedef => |t| try collectTypeTableFromTypeRef(alloc, table, t.type_ref),
        .bitset => |bs| {
            if (bs.base) |b| try collectTypeTableFromDecl(alloc, table, b);
            for (bs.fields) |f| {
                if (f.type_ref) |tr| try collectTypeTableFromTypeRef(alloc, table, tr);
            }
        },
        .exception => |e| {
            for (e.members) |m| try collectTypeTableFromTypeRef(alloc, table, m.type_ref);
        },
        .interface => |iface| {
            for (iface.bases) |b| try collectTypeTableFromDecl(alloc, table, b);
            for (iface.operations) |op| try collectTypeTableFromOp(alloc, table, op);
            for (iface.constructors) |op| try collectTypeTableFromOp(alloc, table, op);
            for (iface.statics) |op| try collectTypeTableFromOp(alloc, table, op);
            for (iface.attributes) |a| try collectTypeTableFromTypeRef(alloc, table, a.type_ref);
            for (iface.type_decls) |ntd| try collectTypeTableFromDecl(alloc, table, ntd);
            for (iface.consts) |c| try collectTypeTableFromTypeRef(alloc, table, c.type_ref);
        },
        .enum_, .bitmask, .native => {},
    }
}

fn collectTypeTableFromOp(
    alloc: std.mem.Allocator,
    table: *std.StringArrayHashMapUnmanaged(ir.TypeDecl),
    op: ir.Operation,
) anyerror!void {
    if (op.return_type) |rt| try collectTypeTableFromTypeRef(alloc, table, rt);
    for (op.params) |p| try collectTypeTableFromTypeRef(alloc, table, p.type_ref);
    for (op.raises) |r| try collectTypeTableFromDecl(alloc, table, r);
}

fn collectTypeTableFromTypeRef(
    alloc: std.mem.Allocator,
    table: *std.StringArrayHashMapUnmanaged(ir.TypeDecl),
    tr: ir.TypeRef,
) anyerror!void {
    switch (tr) {
        .named => |td| try collectTypeTableFromDecl(alloc, table, td),
        .sequence => |seq| try collectTypeTableFromTypeRef(alloc, table, seq.element.*),
        .map => |m| {
            try collectTypeTableFromTypeRef(alloc, table, m.key.*);
            try collectTypeTableFromTypeRef(alloc, table, m.value.*);
        },
        .base, .string, .wstring, .fixed_pt => {},
    }
}

fn writeModuleItems(dc: DeclContext, jw: *std.json.Stringify, items: []const ir.ModuleItem) anyerror!void {
    try jw.beginArray();
    for (items) |item| {
        switch (item) {
            .module => |m| {
                try jw.beginObject();
                try fieldStr(jw, "kind", "module");
                try fieldStr(jw, "name", m.name);
                try fieldStr(jw, "qualified_name", m.qualified_name);
                try fieldBool(jw, "is_imported", m.is_imported);
                try jw.objectField("autoid");
                if (m.autoid) |ai| try jw.write(@tagName(ai)) else try jw.write(null);
                try jw.objectField("raw_annotations");
                try writeRawAnnotations(jw, m.raw);
                try jw.objectField("items");
                try writeModuleItems(dc, jw, m.items);
                try jw.endObject();
            },
            .type_decl => |td| try writeTypeDecl(dc, jw, td),
            .const_ => |c| try writeConst(jw, c),
        }
    }
    try jw.endArray();
}

fn writeTypeDecl(dc: DeclContext, jw: *std.json.Stringify, td: ir.TypeDecl) anyerror!void {
    try jw.beginObject();
    switch (td) {
        .struct_ => |s| {
            try fieldStr(jw, "kind", "struct");
            try fieldStr(jw, "name", s.name);
            try fieldStr(jw, "qualified_name", s.qualified_name);
            try jw.objectField("base");
            if (s.base) |b| try jw.write(ir.typeDeclQualifiedName(b)) else try jw.write(null);
            try fieldBool(jw, "has_key", structHasKey(s));
            try fieldBool(jw, "has_field_mask", dc.hasFieldMask(s));
            // Whether the core backend emits the struct's TypeInformation and
            // TypeObjects, for a wrapper to register with its type support.
            try fieldBool(jw, "has_type_metadata", try dc.hasTypeMetadata(s));
            try jw.objectField("annotations");
            try writeTypeAnnotations(jw, s.annotations);
            try jw.objectField("members");
            try jw.beginArray();
            for (s.members, 0..) |m, idx| try writeStructMember(jw, m, @intCast(idx));
            try jw.endArray();
        },
        .union_ => |u| {
            try fieldStr(jw, "kind", "union");
            try fieldStr(jw, "name", u.name);
            try fieldStr(jw, "qualified_name", u.qualified_name);
            try jw.objectField("discriminant");
            try writeTypeRef(jw, u.discriminant);
            try jw.objectField("resolved_discriminant");
            try writeTypeRef(jw, ir.resolveAlias(u.discriminant));
            try fieldStr(jw, "discriminant_try_construct", @tagName(u.discriminant_try_construct));
            try jw.objectField("annotations");
            try writeTypeAnnotations(jw, u.annotations);
            try jw.objectField("cases");
            try jw.beginArray();
            for (u.cases, 0..) |c, idx| {
                try jw.beginObject();
                try fieldStr(jw, "name", c.name);
                try jw.objectField("type");
                try writeTypeRef(jw, c.type_ref);
                try jw.objectField("resolved_type");
                try writeTypeRef(jw, ir.resolveAlias(c.type_ref));
                try jw.objectField("dimensions");
                try writeU64Slice(jw, c.dimensions);
                try jw.objectField("labels");
                try jw.beginArray();
                for (c.labels) |lbl| try writeUnionLabel(jw, lbl);
                try jw.endArray();
                try jw.objectField("annotations");
                try writeMemberAnnotations(jw, c.annotations, @intCast(idx + 1));
                try jw.endObject();
            }
            try jw.endArray();
        },
        .enum_ => |e| {
            try fieldStr(jw, "kind", "enum");
            try fieldStr(jw, "name", e.name);
            try fieldStr(jw, "qualified_name", e.qualified_name);
            try fieldBool(jw, "is_imported", e.is_imported);
            try jw.objectField("annotations");
            try writeEnumAnnotations(jw, e.annotations);
            try jw.objectField("enumerators");
            try jw.beginArray();
            for (e.enumerators) |en| {
                try jw.beginObject();
                try fieldStr(jw, "name", en.name);
                try jw.objectField("value");
                try jw.write(en.value);
                try fieldBool(jw, "has_explicit_value", en.has_explicit_value);
                try jw.objectField("raw_annotations");
                try writeRawAnnotations(jw, en.raw);
                try jw.endObject();
            }
            try jw.endArray();
        },
        .typedef => |t| {
            try fieldStr(jw, "kind", "typedef");
            try fieldStr(jw, "name", t.name);
            try fieldStr(jw, "qualified_name", t.qualified_name);
            try jw.objectField("type");
            try writeTypeRef(jw, t.type_ref);
            try jw.objectField("resolved_type");
            try writeTypeRef(jw, ir.resolveAlias(t.type_ref));
            try jw.objectField("dimensions");
            try writeU64Slice(jw, t.dimensions);
            try jw.objectField("raw_annotations");
            try writeRawAnnotations(jw, t.raw);
        },
        .bitmask => |bm| {
            try fieldStr(jw, "kind", "bitmask");
            try fieldStr(jw, "name", bm.name);
            try fieldStr(jw, "qualified_name", bm.qualified_name);
            try jw.objectField("annotations");
            try writeEnumAnnotations(jw, bm.annotations);
            try jw.objectField("bits");
            try jw.beginArray();
            for (bm.bits) |b| try jw.write(b.name);
            try jw.endArray();
            // Parallel to `bits`: each bit's position (IDL 4.2 §7.4.13.4.3.3).
            try jw.objectField("bit_positions");
            try jw.beginArray();
            for (bm.bits) |b| try jw.write(b.position);
            try jw.endArray();
        },
        .bitset => |bs| {
            try fieldStr(jw, "kind", "bitset");
            try fieldStr(jw, "name", bs.name);
            try fieldStr(jw, "qualified_name", bs.qualified_name);
            try jw.objectField("base");
            if (bs.base) |b| try jw.write(ir.typeDeclQualifiedName(b)) else try jw.write(null);
            try jw.objectField("raw_annotations");
            try writeRawAnnotations(jw, bs.raw);
        },
        .exception => |ex| {
            try fieldStr(jw, "kind", "exception");
            try fieldStr(jw, "name", ex.name);
            try fieldStr(jw, "qualified_name", ex.qualified_name);
            try jw.objectField("members");
            try jw.beginArray();
            for (ex.members, 0..) |m, idx| try writeStructMember(jw, m, @intCast(idx));
            try jw.endArray();
            try jw.objectField("raw_annotations");
            try writeRawAnnotations(jw, ex.raw);
        },
        .native => |n| {
            try fieldStr(jw, "kind", "native");
            try fieldStr(jw, "name", n.name);
            try fieldStr(jw, "qualified_name", n.qualified_name);
            try jw.objectField("raw_annotations");
            try writeRawAnnotations(jw, n.raw);
        },
        .interface => |iface| {
            try fieldStr(jw, "kind", "interface");
            try fieldStr(jw, "name", iface.name);
            try fieldStr(jw, "qualified_name", iface.qualified_name);
            try jw.objectField("bases");
            try jw.beginArray();
            for (iface.bases) |b| try jw.write(ir.typeDeclQualifiedName(b));
            try jw.endArray();
            try jw.objectField("operations");
            try writeOperations(jw, iface.operations);
            try jw.objectField("constructors");
            try writeOperations(jw, iface.constructors);
            try jw.objectField("statics");
            try writeOperations(jw, iface.statics);
            try jw.objectField("attributes");
            try jw.beginArray();
            for (iface.attributes) |a| {
                try jw.beginObject();
                try fieldStr(jw, "name", a.name);
                try fieldBool(jw, "readonly", a.readonly);
                try jw.objectField("type");
                try writeTypeRef(jw, a.type_ref);
                try jw.objectField("raw_annotations");
                try writeRawAnnotations(jw, a.raw);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.objectField("raw_annotations");
            try writeRawAnnotations(jw, iface.raw);
        },
    }
    try jw.endObject();
}

fn writeOperations(jw: *std.json.Stringify, ops: []const ir.Operation) anyerror!void {
    try jw.beginArray();
    for (ops) |op| {
        try jw.beginObject();
        try fieldStr(jw, "name", op.name);
        try fieldBool(jw, "is_oneway", op.is_oneway);
        try jw.objectField("return_type");
        if (op.return_type) |rt| try writeTypeRef(jw, rt) else try jw.write(null);
        try jw.objectField("params");
        try jw.beginArray();
        for (op.params) |p| {
            try jw.beginObject();
            try fieldStr(jw, "name", p.name);
            try fieldStr(jw, "mode", switch (p.mode) {
                .in_ => "in",
                .out => "out",
                .inout => "inout",
            });
            try jw.objectField("type");
            try writeTypeRef(jw, p.type_ref);
            try jw.objectField("raw_annotations");
            try writeRawAnnotations(jw, p.raw);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.objectField("raw_annotations");
        try writeRawAnnotations(jw, op.raw);
        try jw.endObject();
    }
    try jw.endArray();
}

fn writeStructMember(jw: *std.json.Stringify, m: ir.StructMember, idx: u32) anyerror!void {
    try jw.beginObject();
    try fieldStr(jw, "name", m.name);
    try jw.objectField("type");
    try writeTypeRef(jw, m.type_ref);
    try jw.objectField("resolved_type");
    try writeTypeRef(jw, ir.resolveAlias(m.type_ref));
    try jw.objectField("dimensions");
    try writeU64Slice(jw, m.dimensions);
    try jw.objectField("annotations");
    try writeMemberAnnotations(jw, m.annotations, idx);
    try jw.endObject();
}

fn writeTypeRef(jw: *std.json.Stringify, tr: ir.TypeRef) anyerror!void {
    try jw.beginObject();
    switch (tr) {
        .base => |b| {
            try fieldStr(jw, "kind", "base");
            try fieldStr(jw, "name", baseTypeName(b));
        },
        .named => |td| {
            try fieldStr(jw, "kind", "named");
            try fieldStr(jw, "decl_kind", declKindName(td));
            try fieldStr(jw, "qualified_name", ir.typeDeclQualifiedName(td));
        },
        .sequence => |seq| {
            try fieldStr(jw, "kind", "sequence");
            try jw.objectField("element");
            try writeTypeRef(jw, seq.element.*);
            try fieldStr(jw, "element_try_construct", @tagName(seq.element_try_construct));
            try jw.objectField("bound");
            if (seq.bound) |b| try jw.write(b) else try jw.write(null);
        },
        .string => |bound| {
            try fieldStr(jw, "kind", "string");
            try jw.objectField("bound");
            if (bound) |b| try jw.write(b) else try jw.write(null);
        },
        .wstring => |bound| {
            try fieldStr(jw, "kind", "wstring");
            try jw.objectField("bound");
            if (bound) |b| try jw.write(b) else try jw.write(null);
        },
        .fixed_pt => |fp| {
            try fieldStr(jw, "kind", "fixed");
            try jw.objectField("digits");
            try jw.write(fp.digits);
            try jw.objectField("scale");
            try jw.write(fp.scale);
        },
        .map => |mp| {
            try fieldStr(jw, "kind", "map");
            try jw.objectField("key");
            try writeTypeRef(jw, mp.key.*);
            try jw.objectField("value");
            try writeTypeRef(jw, mp.value.*);
            try fieldStr(jw, "key_try_construct", @tagName(mp.key_try_construct));
            try fieldStr(jw, "value_try_construct", @tagName(mp.value_try_construct));
            try jw.objectField("bound");
            if (mp.bound) |b| try jw.write(b) else try jw.write(null);
        },
    }
    try jw.endObject();
}

fn writeConst(jw: *std.json.Stringify, c: *const ir.Const) anyerror!void {
    try jw.beginObject();
    try fieldStr(jw, "kind", "const");
    try fieldStr(jw, "name", c.name);
    try fieldStr(jw, "qualified_name", c.qualified_name);
    try jw.objectField("type");
    try writeTypeRef(jw, c.type_ref);
    try jw.objectField("value");
    try writeConstValue(jw, c.value);
    try jw.objectField("raw_annotations");
    try writeRawAnnotations(jw, c.raw);
    try jw.endObject();
}

fn writeConstValue(jw: *std.json.Stringify, val: scope_types.ConstValue) !void {
    try jw.beginObject();
    switch (val) {
        .integer => |v| {
            try fieldStr(jw, "kind", "integer");
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
            try fieldStr(jw, "value", s);
        },
        .float => |v| {
            try fieldStr(jw, "kind", "float");
            try jw.objectField("value");
            try jw.write(v);
        },
        .long_float => |v| {
            try fieldStr(jw, "kind", "long_float");
            var buf: [96]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{e}", .{v}) catch unreachable;
            try fieldStr(jw, "value", s);
        },
        .fixed_pt => |s| {
            try fieldStr(jw, "kind", "fixed");
            try fieldStr(jw, "value", s);
        },
        .boolean => |b| {
            try fieldStr(jw, "kind", "boolean");
            try fieldBool(jw, "value", b);
        },
        .character => |ch| {
            try fieldStr(jw, "kind", "char");
            try jw.objectField("value");
            try jw.write(ch);
        },
        .wide_character => |wch| {
            try fieldStr(jw, "kind", "wchar");
            try jw.objectField("value");
            try jw.write(wch);
        },
        .string => |s| {
            try fieldStr(jw, "kind", "string");
            try fieldStr(jw, "value", s);
        },
        .wide_string => |ws| {
            try fieldStr(jw, "kind", "wstring");
            try jw.objectField("value");
            try jw.beginArray();
            for (ws) |cp| try jw.write(cp);
            try jw.endArray();
        },
        .enumerator => |en| {
            try fieldStr(jw, "kind", "enumerator");
            try fieldStr(jw, "value", en);
        },
    }
    try jw.endObject();
}

fn writeUnionLabel(jw: *std.json.Stringify, lbl: ir.UnionLabel) !void {
    try jw.beginObject();
    switch (lbl) {
        .integer => |v| {
            try fieldStr(jw, "kind", "integer");
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
            try fieldStr(jw, "value", s);
        },
        .boolean => |b| {
            try fieldStr(jw, "kind", "boolean");
            try fieldBool(jw, "value", b);
        },
        .enumerator => |en| {
            try fieldStr(jw, "kind", "enumerator");
            try fieldStr(jw, "value", en);
        },
        .default => {
            try fieldStr(jw, "kind", "default");
        },
    }
    try jw.endObject();
}

fn writeTypeAnnotations(jw: *std.json.Stringify, ann: ir.TypeAnnotations) !void {
    try jw.beginObject();
    try fieldStr(jw, "extensibility", @tagName(ann.extensibility));
    try jw.objectField("autoid");
    if (ann.autoid) |ai| try jw.write(@tagName(ai)) else try jw.write(null);
    try fieldBool(jw, "is_topic", ann.is_topic);
    try fieldBool(jw, "is_nested", ann.is_nested);
    try jw.objectField("raw");
    try writeRawAnnotations(jw, ann.raw);
    try jw.endObject();
}

fn writeMemberAnnotations(jw: *std.json.Stringify, ann: ir.MemberAnnotations, fallback_id: u32) !void {
    try jw.beginObject();
    try fieldBool(jw, "is_key", ann.is_key);
    try fieldBool(jw, "is_optional", ann.is_optional);
    try fieldBool(jw, "is_external", ann.is_external);
    try jw.objectField("member_id");
    try jw.write(ann.memberId(fallback_id));
    try fieldBool(jw, "must_understand", ann.must_understand);
    try fieldStr(jw, "try_construct", @tagName(ann.try_construct));
    try jw.objectField("raw");
    try writeRawAnnotations(jw, ann.raw);
    try jw.endObject();
}

fn writeEnumAnnotations(jw: *std.json.Stringify, ann: ir.EnumAnnotations) !void {
    try jw.beginObject();
    try fieldStr(jw, "extensibility", @tagName(ann.extensibility));
    try jw.objectField("bit_bound");
    if (ann.bit_bound) |bb| try jw.write(bb) else try jw.write(null);
    try jw.objectField("raw");
    try writeRawAnnotations(jw, ann.raw);
    try jw.endObject();
}

fn writeRawAnnotations(jw: *std.json.Stringify, raw: []const ir.RawAnnotation) !void {
    try jw.beginArray();
    for (raw) |r| {
        try jw.beginObject();
        try fieldStr(jw, "name", r.name);
        try jw.objectField("params");
        try jw.beginArray();
        for (r.params) |p| {
            try jw.beginObject();
            try jw.objectField("name");
            if (p.name) |n| try jw.write(n) else try jw.write(null);
            try jw.objectField("value");
            try writeAnnotationParamValue(jw, p.value);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    }
    try jw.endArray();
}

fn writeAnnotationParamValue(jw: *std.json.Stringify, val: ir.AnnotationParamValue) !void {
    try jw.beginObject();
    switch (val) {
        .integer => |v| {
            try fieldStr(jw, "kind", "integer");
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
            try fieldStr(jw, "value", s);
        },
        .float => |v| {
            try fieldStr(jw, "kind", "float");
            try jw.objectField("value");
            try jw.write(v);
        },
        .long_float => |v| {
            try fieldStr(jw, "kind", "long_float");
            var buf: [96]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{e}", .{v}) catch unreachable;
            try fieldStr(jw, "value", s);
        },
        .fixed_pt => |s| {
            try fieldStr(jw, "kind", "fixed");
            try fieldStr(jw, "value", s);
        },
        .boolean => |b| {
            try fieldStr(jw, "kind", "boolean");
            try fieldBool(jw, "value", b);
        },
        .character => |ch| {
            try fieldStr(jw, "kind", "char");
            try jw.objectField("value");
            try jw.write(ch);
        },
        .wide_character => |wch| {
            try fieldStr(jw, "kind", "wchar");
            try jw.objectField("value");
            try jw.write(wch);
        },
        .string => |s| {
            try fieldStr(jw, "kind", "string");
            try fieldStr(jw, "value", s);
        },
        .wide_string => |ws| {
            try fieldStr(jw, "kind", "wstring");
            try jw.objectField("value");
            try jw.beginArray();
            for (ws) |cp| try jw.write(cp);
            try jw.endArray();
        },
        .scoped_name => |s| {
            try fieldStr(jw, "kind", "scoped_name");
            try fieldStr(jw, "value", s);
        },
    }
    try jw.endObject();
}

fn structHasKey(s: *const ir.Struct) bool {
    if (s.base) |b| {
        if (b == .struct_ and structHasKey(b.struct_)) return true;
    }
    for (s.members) |m| {
        if (m.annotations.is_key) return true;
    }
    return false;
}

fn baseTypeName(b: ast.BaseTypeSpec) []const u8 {
    return switch (b) {
        .float => "float",
        .double => "double",
        .long_double => "long_double",
        .short => "int16",
        .long => "int32",
        .long_long => "int64",
        .unsigned_short => "uint16",
        .unsigned_long => "uint32",
        .unsigned_long_long => "uint64",
        .int8 => "int8",
        .uint8 => "uint8",
        .int16 => "int16",
        .uint16 => "uint16",
        .int32 => "int32",
        .uint32 => "uint32",
        .int64 => "int64",
        .uint64 => "uint64",
        .char => "char",
        .wchar => "wchar",
        .boolean => "boolean",
        .octet => "octet",
        .any => "any",
        .object => "object",
        .value_base => "value_base",
    };
}

fn declKindName(td: ir.TypeDecl) []const u8 {
    return switch (td) {
        .struct_ => "struct",
        .union_ => "union",
        .enum_ => "enum",
        .typedef => "typedef",
        .bitset => "bitset",
        .bitmask => "bitmask",
        .exception => "exception",
        .native => "native",
        .interface => "interface",
    };
}

fn fieldStr(jw: *std.json.Stringify, key: []const u8, val: []const u8) !void {
    try jw.objectField(key);
    try jw.write(val);
}

fn fieldBool(jw: *std.json.Stringify, key: []const u8, val: bool) !void {
    try jw.objectField(key);
    try jw.write(val);
}

fn writeStrSlice(jw: *std.json.Stringify, slice: []const []const u8) !void {
    try jw.beginArray();
    for (slice) |s| try jw.write(s);
    try jw.endArray();
}

fn writeU64Slice(jw: *std.json.Stringify, slice: []const u64) !void {
    try jw.beginArray();
    for (slice) |n| try jw.write(n);
    try jw.endArray();
}

// ── Response parsing & validation ─────────────────────────────────────────────

const WireDiagnostic = struct {
    severity: []const u8 = "warning",
    message: []const u8,
};

const WireFile = struct {
    path: []const u8,
    content: []const u8,
};

const WireResponse = struct {
    protocol_version: u32,
    @"error": ?[]const u8 = null,
    diagnostics: []const WireDiagnostic = &.{},
    files: []const WireFile = &.{},
};

/// Parse and validate a plugin's JSON stdout payload.
pub fn parseResponse(alloc: std.mem.Allocator, json_bytes: []const u8) !ParsedResponse {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const aa = arena.allocator();

    const parsed = std.json.parseFromSliceLeaky(WireResponse, aa, json_bytes, .{
        .ignore_unknown_fields = true,
    }) catch return ProtocolError.InvalidJson;

    if (parsed.protocol_version != protocol_version) {
        return ProtocolError.UnsupportedProtocolVersion;
    }

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var files = try aa.alloc(GeneratedFile, parsed.files.len);
    for (parsed.files, 0..) |f, i| {
        try validateRelativeOutputPath(f.path);
        const gop = try seen.getOrPut(aa, f.path);
        if (gop.found_existing) return ProtocolError.DuplicateOutputPath;
        files[i] = .{ .path = f.path, .content = f.content };
    }

    var diags = try aa.alloc(Diagnostic, parsed.diagnostics.len);
    for (parsed.diagnostics, 0..) |d, i| {
        diags[i] = .{ .severity = d.severity, .message = d.message };
    }

    return .{
        .arena = arena,
        .protocol_version = parsed.protocol_version,
        .error_message = parsed.@"error",
        .diagnostics = diags,
        .files = files,
    };
}

/// Ensure a plugin-returned output path is strictly relative to `-o <dir>`,
/// using forward slashes, with no `..` traversal, drive prefixes, or NULs.
pub fn validateRelativeOutputPath(path: []const u8) ProtocolError!void {
    if (path.len == 0) return ProtocolError.UnsafeOutputPath;
    if (path[0] == '/' or path[0] == '\\') return ProtocolError.UnsafeOutputPath;
    if (path.len >= 2 and path[1] == ':') return ProtocolError.UnsafeOutputPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return ProtocolError.UnsafeOutputPath;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return ProtocolError.UnsafeOutputPath;

    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return ProtocolError.UnsafeOutputPath;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return ProtocolError.UnsafeOutputPath;
        }
    }
}

/// Infer the primary relative filenames emitted by a core backend in
/// single-file mode so plugins know which core header/module to include.
pub fn inferCoreFiles(
    alloc: std.mem.Allocator,
    language: []const u8,
    stem: []const u8,
    opts: backend.Options,
) ![]const []const u8 {
    if (opts.split_files) return &.{};
    if (std.mem.eql(u8, language, "c")) {
        const h = try std.fmt.allocPrint(alloc, "{s}.h", .{stem});
        if (opts.no_typesupport) return try alloc.dupe([]const u8, &.{h});
        const c = try std.fmt.allocPrint(alloc, "{s}_cdr.c", .{stem});
        return try alloc.dupe([]const u8, &.{ h, c });
    }
    if (std.mem.eql(u8, language, "cpp")) {
        const hpp = try std.fmt.allocPrint(alloc, "{s}.hpp", .{stem});
        if (opts.no_typesupport) return try alloc.dupe([]const u8, &.{hpp});
        const cpp = try std.fmt.allocPrint(alloc, "{s}_cdr.cpp", .{stem});
        return try alloc.dupe([]const u8, &.{ hpp, cpp });
    }
    if (std.mem.eql(u8, language, "zig")) {
        return try alloc.dupe([]const u8, &.{try std.fmt.allocPrint(alloc, "{s}.zig", .{stem})});
    }
    if (std.mem.eql(u8, language, "python")) {
        return try alloc.dupe([]const u8, &.{try std.fmt.allocPrint(alloc, "{s}.py", .{stem})});
    }
    if (std.mem.eql(u8, language, "rust")) {
        return try alloc.dupe([]const u8, &.{try std.fmt.allocPrint(alloc, "{s}.rs", .{stem})});
    }
    return &.{};
}

// ── Unit tests ────────────────────────────────────────────────────────────────

test "validateRelativeOutputPath accepts safe paths and rejects traversal" {
    try validateRelativeOutputPath("foo_zzdds.h");
    try validateRelativeOutputPath("io/zzdds/FooTypeSupport.java");

    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath(""));
    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath("/etc/passwd"));
    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath("C:foo.h"));
    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath("../escape.h"));
    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath("a/../b.h"));
    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath("a/./b.h"));
    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath("a\\b.h"));
    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath("a//b.h"));
    try std.testing.expectError(ProtocolError.UnsafeOutputPath, validateRelativeOutputPath("a/"));
}

test "parseResponse parses valid response and rejects bad version or duplicates" {
    const ok_json =
        \\{"protocol_version":1,"error":null,"diagnostics":[{"severity":"warning","message":"hi"}],"files":[{"path":"a_zzdds.h","content":"// ok\n"}]}
    ;
    var resp = try parseResponse(std.testing.allocator, ok_json);
    defer resp.deinit();
    try std.testing.expectEqual(@as(u32, 1), resp.protocol_version);
    try std.testing.expect(resp.error_message == null);
    try std.testing.expectEqual(@as(usize, 1), resp.diagnostics.len);
    try std.testing.expectEqualStrings("hi", resp.diagnostics[0].message);
    try std.testing.expectEqual(@as(usize, 1), resp.files.len);
    try std.testing.expectEqualStrings("a_zzdds.h", resp.files[0].path);

    try std.testing.expectError(
        ProtocolError.UnsupportedProtocolVersion,
        parseResponse(std.testing.allocator, "{\"protocol_version\":99}"),
    );
    try std.testing.expectError(
        ProtocolError.DuplicateOutputPath,
        parseResponse(std.testing.allocator, "{\"protocol_version\":1,\"files\":[{\"path\":\"x.h\",\"content\":\"1\"},{\"path\":\"x.h\",\"content\":\"2\"}]}"),
    );
    try std.testing.expectError(
        ProtocolError.UnsafeOutputPath,
        parseResponse(std.testing.allocator, "{\"protocol_version\":1,\"files\":[{\"path\":\"../x.h\",\"content\":\"1\"}]}"),
    );
    try std.testing.expectError(
        ProtocolError.InvalidJson,
        parseResponse(std.testing.allocator, "{not json"),
    );
}

test "serializeRequest carries @try_construct on members, elements, keys, values and discriminators" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    const parser_mod = @import("../parser.zig");
    const semantic_mod = @import("../semantic/root.zig");
    var p = parser_mod.Parser.init(
        \\enum E { A, B };
        \\struct S { @try_construct(TRIM) string<4> s; sequence<@try_construct string<4>> q; map<@try_construct(TRIM) string<2>, long> m; };
        \\union U switch (@try_construct E) { case A: long x; };
    , aa);
    var ast_spec = try p.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(aa);
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();
    const json_bytes = try serializeRequest(alloc, .{
        .zidl_version = "0.0.0",
        .language = "c",
        .input_stem = "s",
        .input_path = "s.idl",
        .options = .{ .input_stem = "s" },
        .plugin_options = &.{},
        .core_files = &.{},
        .spec = &ir_spec,
    });
    defer alloc.free(json_bytes);
    inline for (.{
        "\"try_construct\":\"trim\"",
        "\"element_try_construct\":\"use_default\"",
        "\"key_try_construct\":\"trim\"",
        "\"value_try_construct\":\"discard\"",
        "\"discriminant_try_construct\":\"use_default\"",
        "\"name\":\"try_construct\"",
    }) |needle| try std.testing.expect(std.mem.indexOf(u8, json_bytes, needle) != null);
}

test "serializeRequest encodes full IR constructs and inferCoreFiles covers all languages" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    const parser_mod = @import("../parser.zig");
    const semantic_mod = @import("../semantic/root.zig");
    const src =
        \\@appendable struct GlobalSample { long id; };
        \\module Demo {
        \\  typedef unsigned long long U64;
        \\  typedef long Matrix[2][3];
        \\  native Handle;
        \\  @bit_bound(8)
        \\  enum Color { @value(1) RED, GREEN };
        \\  @bit_bound(16)
        \\  bitmask Flags { F_A, F_B };
        \\  bitset Bits { bitfield<3> low; bitfield<1> flag; };
        \\  const long C_INT = 42;
        \\  const double C_FLT = 1.5;
        \\  const long double C_LD = 1.25;
        \\  const boolean C_BOOL = TRUE;
        \\  const char C_CH = 'A';
        \\  const wchar C_WCH = L'Z';
        \\  const string C_STR = "hi";
        \\  @final struct Collision { long field_index; };
        \\  @mutable struct MutableSample { long id; };
        \\  @nested struct NestedSample { long id; };
        \\  const wstring C_WSTR = L"yo";
        \\  const Color C_ENUM = RED;
        \\  typedef fixed<10, 2> Price;
        \\  const Price C_FIX = 12.34d;
        \\  exception Boom { long code; string reason; };
        \\  @custom(a=1, name="x", flag=TRUE, flt=1.5, ch='a', wch=L'b', ws=L"w", sc=RED)
        \\  struct Base {
        \\    @key long id;
        \\  };
        \\  @topic
        \\  struct Reading : Base {
        \\    U64 ts;
        \\    float f32v;
        \\    double f64v;
        \\    long double val;
        \\    octet b8;
        \\    int8 i8v;
        \\    short i16v;
        \\    unsigned short u16v;
        \\    unsigned long u32v;
        \\    long long i64v;
        \\    char ch;
        \\    wchar wch;
        \\    boolean ok;
        \\    string<32> s32;
        \\    wstring<16> ws16;
        \\    sequence<long, 8> seq;
        \\    map<string, long, 4> mp;
        \\    fixed<10, 2> fx;
        \\    Color hue;
        \\    Flags mask;
        \\    Bits bits;
        \\    Matrix mat;
        \\  };
        \\  union Choice switch (Color) {
        \\    case RED: long r;
        \\    default: string other;
        \\  };
        \\  union BoolChoice switch (boolean) {
        \\    case TRUE: long t;
        \\    case FALSE: long f;
        \\  };
        \\  union IntChoice switch (long) {
        \\    case 1: long one;
        \\    default: long rest;
        \\  };
        \\  @standalone
        \\  interface Service {
        \\    readonly attribute long version;
        \\    @constructor
        \\    Service make(in long seed);
        \\    @destructor
        \\    void destroy();
        \\    @static
        \\    long ping();
        \\    oneway void notify(in string msg);
        \\    long compute(in long a, inout long b, out long c) raises (Boom);
        \\    struct Arg { long x; };
        \\    long take(in Arg a);
        \\  };
        \\};
    ;
    var p = parser_mod.Parser.init(src, aa);
    var ast_spec = try p.parseSpecification();
    var analyzer = try semantic_mod.Analyzer.init(aa);
    try analyzer.analyze(&ast_spec);
    var ir_spec = try ir.build(alloc, &ast_spec, analyzer.global_scope, &.{});
    defer ir_spec.deinit();

    const json_bytes = try serializeRequest(alloc, .{
        .zidl_version = "0.5.5",
        .language = "cpp",
        .input_stem = "reading",
        .input_path = "idl/reading.idl",
        .options = .{ .input_stem = "reading", .cpp_namespace = "app" },
        .plugin_options = &.{.{ .key = "views", .value = "true" }},
        .core_files = &.{ "reading.hpp", "reading.cpp" },
        .spec = &ir_spec,
    });
    defer alloc.free(json_bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), root.get("protocol_version").?.integer);
    try std.testing.expectEqualStrings("cpp", root.get("language").?.string);
    try std.testing.expectEqualStrings("true", root.get("plugin_options").?.object.get("views").?.string);
    const type_table = root.get("spec").?.object.get("type_table").?.object;
    const first = root.get("spec").?.object.get("items").?.array.items[0].object;
    try std.testing.expectEqualStrings("GlobalSample", first.get("name").?.string);
    try std.testing.expect(first.get("has_field_mask").?.bool);
    try std.testing.expect(type_table.get("GlobalSample").?.object.get("has_field_mask").?.bool);
    try std.testing.expect(type_table.get("Demo::Reading") != null);
    try std.testing.expect(type_table.get("Demo::U64") != null);
    try std.testing.expect(type_table.get("Demo::Choice") != null);
    try std.testing.expect(type_table.get("Demo::Service") != null);
    try std.testing.expect(type_table.get("Demo::Boom") != null);
    try std.testing.expect(type_table.get("Demo::Handle") != null);
    try std.testing.expect(type_table.get("Demo::Bits") != null);
    // A struct says whether the core backend emits its TypeObject constants.
    try std.testing.expect(type_table.get("Demo::Base").?.object.get("has_type_metadata").?.bool);
    // XTypes 1.3 has no fixed-point type.
    try std.testing.expect(!type_table.get("Demo::Reading").?.object.get("has_type_metadata").?.bool);
    // Not every backend generates a struct declared inside an interface.
    try std.testing.expect(!type_table.get("Demo::Service::Arg").?.object.get("has_type_metadata").?.bool);
    const no_to_bytes = try serializeRequest(alloc, .{
        .zidl_version = "0.5.5",
        .language = "cpp",
        .input_stem = "reading",
        .input_path = "idl/reading.idl",
        .options = .{ .input_stem = "reading", .no_typesupport = true },
        .spec = &ir_spec,
    });
    defer alloc.free(no_to_bytes);
    var no_to = try std.json.parseFromSlice(std.json.Value, alloc, no_to_bytes, .{});
    defer no_to.deinit();
    const no_to_table = no_to.value.object.get("spec").?.object.get("type_table").?.object;
    // Outside Zig, without the type support there are no constants either.
    try std.testing.expect(!no_to_table.get("Demo::Base").?.object.get("has_type_metadata").?.bool);
    // Zig emits them without it; nobody does with --no-typeobject-support.
    inline for (.{ .{ "zig", false, true }, .{ "zig", true, false }, .{ "c", true, false } }) |case| {
        const bytes = try serializeRequest(alloc, .{
            .zidl_version = "0.5.5",
            .language = case[0],
            .input_stem = "reading",
            .input_path = "idl/reading.idl",
            .options = .{ .input_stem = "reading", .no_typesupport = !case[1], .no_typeobject_support = case[1] },
            .spec = &ir_spec,
        });
        defer alloc.free(bytes);
        var req = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer req.deinit();
        const tt = req.value.object.get("spec").?.object.get("type_table").?.object;
        try std.testing.expectEqual(case[2], tt.get("Demo::Base").?.object.get("has_type_metadata").?.bool);
    }

    for ([_][]const u8{ "rust", "python", "zig", "java", "c", "cpp" }) |lang| {
        const bytes = try serializeRequest(alloc, .{
            .zidl_version = "dev",
            .language = lang,
            .input_stem = "reading",
            .input_path = "idl/reading.idl",
            .options = .{ .input_stem = "reading", .no_typeobject_support = true },
            .spec = &ir_spec,
        });
        defer alloc.free(bytes);
        var req = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer req.deinit();
        const tt = req.value.object.get("spec").?.object.get("type_table").?.object;
        try std.testing.expect(tt.get("Demo::Base").?.object.get("has_field_mask").?.bool);
        try std.testing.expectEqual(!std.mem.eql(u8, lang, "python"), tt.get("Demo::Collision").?.object.get("has_field_mask").?.bool);
        for ([_][]const u8{ "Demo::Reading", "Demo::Service::Arg", "Demo::MutableSample", "Demo::NestedSample" }) |name| {
            try std.testing.expect(!tt.get(name).?.object.get("has_field_mask").?.bool);
        }
    }
    try std.testing.expect(!no_to_table.get("Demo::Base").?.object.get("has_field_mask").?.bool);

    // XRCE profile also suppresses TypeObject metadata even when called directly.
    {
        const bytes = try serializeRequest(alloc, .{
            .zidl_version = "0.5.5",
            .language = "zig",
            .input_stem = "reading",
            .input_path = "idl/reading.idl",
            .options = .{ .input_stem = "reading", .profile = .xrce },
            .spec = &ir_spec,
        });
        defer alloc.free(bytes);
        var req = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer req.deinit();
        const tt = req.value.object.get("spec").?.object.get("type_table").?.object;
        try std.testing.expect(!tt.get("Demo::Base").?.object.get("has_type_metadata").?.bool);
    }

    // inferCoreFiles coverage across all backends + flags
    const c_full = try inferCoreFiles(aa, "c", "foo", .{ .input_stem = "foo" });
    try std.testing.expectEqual(@as(usize, 2), c_full.len);
    try std.testing.expectEqualStrings("foo_cdr.c", c_full[1]);
    const c_nots = try inferCoreFiles(aa, "c", "foo", .{ .input_stem = "foo", .no_typesupport = true });
    try std.testing.expectEqual(@as(usize, 1), c_nots.len);
    const cpp_full = try inferCoreFiles(aa, "cpp", "foo", .{ .input_stem = "foo" });
    try std.testing.expectEqual(@as(usize, 2), cpp_full.len);
    try std.testing.expectEqualStrings("foo_cdr.cpp", cpp_full[1]);
    const cpp_nots = try inferCoreFiles(aa, "cpp", "foo", .{ .input_stem = "foo", .no_typesupport = true });
    try std.testing.expectEqual(@as(usize, 1), cpp_nots.len);
    const zig_f = try inferCoreFiles(aa, "zig", "foo", .{ .input_stem = "foo" });
    try std.testing.expectEqualStrings("foo.zig", zig_f[0]);
    const py_f = try inferCoreFiles(aa, "python", "foo", .{ .input_stem = "foo" });
    try std.testing.expectEqualStrings("foo.py", py_f[0]);
    const rs_f = try inferCoreFiles(aa, "rust", "foo", .{ .input_stem = "foo" });
    try std.testing.expectEqualStrings("foo.rs", rs_f[0]);
    const java_f = try inferCoreFiles(aa, "java", "foo", .{ .input_stem = "foo" });
    try std.testing.expectEqual(@as(usize, 0), java_f.len);
    const split_f = try inferCoreFiles(aa, "c", "foo", .{ .input_stem = "foo", .split_files = true });
    try std.testing.expectEqual(@as(usize, 0), split_f.len);
}
