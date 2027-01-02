//! IR builder — converts a parsed + analysed IDL AST into the IR in types.zig.
//!
//! ## Two-pass algorithm
//!
//! Pass 1 (`registerTypes`): walk the analyzer's scope tree and allocate empty
//! skeleton IR nodes for every type/module declaration.  All skeletons go into
//! `Builder.type_map` (keyed by lowercase-qualified name) so that pass 2 can
//! resolve forward references freely.
//!
//! Pass 2 (`buildDefinitions`): walk the AST in source order, fill each
//! skeleton with its real members / annotations / etc., and assemble the module
//! item lists (merging re-opened modules).
//!
//! ## Memory
//!
//! Everything lives in `ir.Spec.arena`.  The builder's internal maps also use
//! that arena so they are freed for free when the caller calls `deinit()`.

const std = @import("std");
const ast = @import("../ast.zig");
const scope_mod = @import("../semantic/scope.zig");
const error_mod = @import("../semantic/error.zig");
const const_eval = @import("../semantic/const_eval.zig");
const ir = @import("types.zig");

const Scope = scope_mod.Scope;

// ── Public entry point ────────────────────────────────────────────────────────

/// Build an IR Spec from a parsed specification and the global scope produced
/// by semantic analysis.
///
/// `backing_alloc` backs `Spec.arena`; all returned data is owned by the Spec.
/// Call `spec.deinit()` to free everything.
///
/// `imports` is the list of top-level module names that were brought in via
/// `import "file.idl";` declarations.  Pass `&.{}` when there are none.
///
/// The caller must ensure semantic analysis produced no errors.
pub fn build(
    backing_alloc: std.mem.Allocator,
    ast_spec: *const ast.Specification,
    global_scope: *const Scope,
    imports: []const []const u8,
) anyerror!ir.Spec {
    return buildImpl(backing_alloc, ast_spec, global_scope, imports, &.{}, &.{}, false);
}

/// An imported file's own AST + scope, needed to fill in the *real* member
/// lists (operations, attributes, ...) of types it declares.  Without this,
/// an imported symbol only gets the empty Pass-1 skeleton registered by
/// `registerTypes` — fine for plain type references, but wrong for anything
/// that needs to walk into a cross-module base's members (e.g. flattening a
/// `@callback interface Derived : SomeImportedListener`).
pub const ImportedUnit = struct {
    ast_spec: *const ast.Specification,
    scope: *const Scope,
    stem: []const u8 = "",
};

/// Like `build`, but additionally fills in the real IR content (not just
/// empty skeletons) for symbols declared in `imported_units`.  Use this when
/// the caller needs to look through an imported type's members — e.g. a
/// `@callback interface` inheriting cross-module.
///
/// `import_stems`, if non-empty, is parallel to `imports`: the file stem that
/// actually declared each imported module (see `ir.Spec.import_stems`).
/// Pass `&.{}` if the caller doesn't track this (it becomes `Spec.import_stems
/// = &.{}`, same as `build()`).
///
/// `fill_entity_bases`, when true, skips the usual reset (see
/// `resetNonCallbackInterfaces`'s doc below) that otherwise leaves a
/// cross-module *entity* interface base with only an empty Pass-1 skeleton
/// (no real `.operations`/`.attributes`) — pass true only for a backend that
/// actually needs a cross-module entity base's real member list (currently:
/// the Java backend, which flattens inherited ops/attrs into `*Impl.java`
/// via each generator's own `collectMembers`, the same mechanism `@callback`
/// interfaces already relied on this fill for, and the C++ backend, whose
/// concrete `*Impl` forwards every inherited operation to the C ABI). Defaults
/// to false, preserving the reset for every other backend — see the reset's
/// own doc comment for why they can't currently handle real content here.
pub fn buildWithImportedUnits(
    backing_alloc: std.mem.Allocator,
    ast_spec: *const ast.Specification,
    global_scope: *const Scope,
    imports: []const []const u8,
    imported_units: []const ImportedUnit,
    import_stems: []const []const u8,
    fill_entity_bases: bool,
) anyerror!ir.Spec {
    return buildImpl(backing_alloc, ast_spec, global_scope, imports, imported_units, import_stems, fill_entity_bases);
}

fn buildImpl(
    backing_alloc: std.mem.Allocator,
    ast_spec: *const ast.Specification,
    global_scope: *const Scope,
    imports: []const []const u8,
    imported_units: []const ImportedUnit,
    import_stems: []const []const u8,
    fill_entity_bases: bool,
) anyerror!ir.Spec {
    var spec_arena = std.heap.ArenaAllocator.init(backing_alloc);
    errdefer spec_arena.deinit();
    const alloc = spec_arena.allocator();

    var b = Builder{
        .alloc = alloc,
        .global_scope = global_scope,
        .type_map = .empty,
        .module_entries = .empty,
    };

    // Pass 1 — register skeleton IR nodes from the scope tree.
    try b.registerTypes(global_scope, "", false);

    // Pass 2 — fill imported units' own skeletons from their own AST first
    // (their content never becomes part of the output item tree — but this
    // mutates the same skeleton nodes Pass 1 registered in `type_map`, so any
    // later cross-module base reference sees the real members instead of an
    // empty stub). Uses `fillFromImportedAst`, NOT `buildDefinitions` — the
    // latter's `.module` handling goes through `handleModule`, which
    // permanently sets the *shared* `module_entries[...].in_parent = true` as
    // a side effect. If the main file ever re-opens the same module
    // namespace as an import (e.g. both declare `module DDS { ... }`), that
    // would cause the main file's own Pass 2 to skip re-adding the module
    // marker to the real output tree, silently dropping its content.
    // `fillFromImportedAst` fills type skeletons in place without touching
    // `module_entries` bookkeeping at all.
    for (imported_units) |iu| {
        try b.fillFromImportedAst(iu.ast_spec.definitions, "", iu.scope);

        // Deliberately undo the fill for non-`@callback` (entity) interfaces:
        // only `@callback` interface flattening (`collectInterfaceMembers` in
        // the backends) needs a cross-module base's real `.operations` — entity
        // interfaces use per-backend mechanisms that were never designed
        // around cross-module bases having real content (native Zig vtable
        // flattening requires every concrete impl's hand-written vtable
        // literal to grow to match; the C++ backend's native-handle-owner
        // resolution assumes at most one candidate per base chain). Filling
        // those in as a side effect of this fix would silently change what
        // those backends require without anyone asking for it. Interfaces
        // declared directly in the main file are unaffected — this only
        // touches nodes built from `iu`'s own AST, before the main file's own
        // Pass 2 runs.
        if (!fill_entity_bases) b.resetNonCallbackInterfaces(iu.scope, "");
    }

    var imported_ifaces: std.ArrayListUnmanaged(*const ir.Interface) = .empty;
    for (imported_units) |iu| try b.collectImportedInterfaces(iu.scope, "", &imported_ifaces);

    // Pass 2 — fill the main file's own skeletons from its AST in source order.
    var top_items: std.ArrayListUnmanaged(ir.ModuleItem) = .empty;
    try b.buildDefinitions(ast_spec.definitions, &top_items, "", global_scope);

    // Finalise all module item lists.
    try b.finalizeModuleItems();
    try b.normalizeMemberIds();

    // Dupe the imports list into the spec arena.
    var import_names: std.ArrayListUnmanaged([]const u8) = .empty;
    for (imports) |name| {
        try import_names.append(alloc, try alloc.dupe(u8, name));
    }
    var import_stems_owned: std.ArrayListUnmanaged([]const u8) = .empty;
    for (import_stems) |stem| {
        try import_stems_owned.append(alloc, try alloc.dupe(u8, stem));
    }

    var import_files: std.ArrayListUnmanaged([]const u8) = .empty;
    var seen_files: std.StringHashMapUnmanaged(void) = .empty;
    for (imported_units) |unit| {
        if (unit.stem.len == 0 or (try seen_files.getOrPut(alloc, unit.stem)).found_existing) continue;
        try import_files.append(alloc, try alloc.dupe(u8, unit.stem));
    }

    return .{
        .arena = spec_arena,
        .items = try top_items.toOwnedSlice(alloc),
        .warnings = try b.warnings.toOwnedSlice(alloc),
        .imports = try import_names.toOwnedSlice(alloc),
        .import_files = try import_files.toOwnedSlice(alloc),
        .import_stems = try import_stems_owned.toOwnedSlice(alloc),
        .imported_interfaces = try imported_ifaces.toOwnedSlice(alloc),
    };
}

// ── Internal types ────────────────────────────────────────────────────────────

const ModuleEntry = struct {
    module: *ir.Module,
    items: std.ArrayListUnmanaged(ir.ModuleItem),
    /// True once the module pointer has been appended to its parent's items.
    in_parent: bool,
};

// ── Builder struct with all methods ──────────────────────────────────────────

const Builder = struct {
    alloc: std.mem.Allocator,
    global_scope: *const Scope,
    /// Lowercase qualified name → TypeDecl.  Populated in pass 1.
    type_map: std.StringHashMapUnmanaged(ir.TypeDecl),
    /// Lowercase qualified name → ModuleEntry.  Populated in pass 1.
    module_entries: std.StringHashMapUnmanaged(ModuleEntry),
    /// Non-fatal warnings accumulated during pass 2.  Surfaced on `ir.Spec`.
    warnings: std.ArrayListUnmanaged([]const u8) = .empty,

    // ── Pass 1: register skeleton IR nodes ───────────────────────────────────

    /// Register skeleton IR nodes from `scope` into `type_map` and
    /// `module_entries`.  `is_imported_ctx` is true when we are recursing inside
    /// a scope that was preloaded from an imported file.  Imported modules DO
    /// get a `module_entries` slot (needed so `buildDefinitions`'s `handleModule`
    /// can find it when `buildWithImportedUnits` fills that module's real
    /// members from its own AST), but their marker is never appended to the
    /// *main* file's output item tree unless the main file's own AST actually
    /// re-opens that module — so they still aren't code-generated as top-level
    /// output. Their child types ARE always registered in `type_map` so that
    /// cross-references resolve.
    fn registerTypes(self: *Builder, scope: *const Scope, qpath: []const u8, is_imported_ctx: bool) anyerror!void {
        var it = scope.symbols.iterator();
        while (it.next()) |entry| {
            const sym = entry.value_ptr.*;
            const is_imported = is_imported_ctx or sym.is_imported;
            switch (sym.tag) {
                .module => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    {
                        const lkey = try toLower(self.alloc, qname);
                        if (!self.module_entries.contains(lkey)) {
                            const mod = try self.alloc.create(ir.Module);
                            mod.* = .{
                                .name = try self.alloc.dupe(u8, sym.name),
                                .qualified_name = qname,
                                .span = sym.span,
                                .items = &.{},
                                .raw = &.{},
                            };
                            try self.module_entries.put(self.alloc, lkey, .{
                                .module = mod,
                                .items = .empty,
                                .in_parent = false,
                            });
                        }
                    }
                    // Always recurse: imported types need to be in type_map for
                    // cross-reference resolution even though we don't emit them.
                    if (sym.scope) |child| try self.registerTypes(child, qname, is_imported);
                },
                .struct_def => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Struct);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .base = null, .members = &.{}, .annotations = .{} };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .struct_ = node });
                },
                .union_def => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Union);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .discriminant = .{ .base = .long }, .cases = &.{}, .annotations = .{} };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .union_ = node });
                },
                .enum_dcl => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Enum);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .enumerators = &.{}, .annotations = .{}, .is_imported = is_imported };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .enum_ = node });
                },
                .typedef_dcl => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Typedef);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .type_ref = .{ .base = .long }, .dimensions = &.{}, .raw = &.{} };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .typedef = node });
                },
                .native_dcl => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Native);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .raw = &.{} };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .native = node });
                },
                .except_dcl => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Exception);
                    const view = try self.alloc.create(ir.Struct);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .members = &.{}, .raw = &.{}, .as_struct = view };
                    view.* = .{ .name = node.name, .qualified_name = qname, .span = sym.span, .members = &.{}, .annotations = .{ .is_nested = true }, .exception = true };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .exception = node });
                },
                .bitset_dcl => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Bitset);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .base = null, .fields = &.{}, .raw = &.{} };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .bitset = node });
                },
                .bitmask_dcl => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Bitmask);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .bits = &.{}, .annotations = .{} };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .bitmask = node });
                },
                .interface_def => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    const node = try self.alloc.create(ir.Interface);
                    node.* = .{ .name = try self.alloc.dupe(u8, sym.name), .qualified_name = qname, .span = sym.span, .bases = &.{}, .operations = &.{}, .attributes = &.{}, .type_decls = &.{}, .consts = &.{}, .raw = &.{} };
                    try self.type_map.put(self.alloc, try toLower(self.alloc, qname), .{ .interface = node });
                    // Recurse so nested types inside the interface get registered.
                    if (sym.scope) |iface_scope| try self.registerTypes(iface_scope, qname, is_imported);
                },
                // Skipped: forward decls, enumerator, const_dcl, operations,
                //          attributes, CCM, valuetype, component, home, …
                else => {},
            }
        }
    }

    /// Undo `buildDefinitions`'s fill for every non-`@callback` interface
    /// reachable from `scope` (called only on an imported unit's own scope,
    /// after that unit's fill pass — see `buildImpl`), *except* `.bases` and
    /// `.raw`. Only `@callback` interface flattening needs a cross-module
    /// base's real operations — filling those in for entity interfaces would
    /// grow hand-written Zig vtable literals and flattened member lists that
    /// nothing asked for, so `.operations`/`.attributes`/`.type_decls`/
    /// `.consts` are reset back to the empty Pass-1 skeleton here, same as
    /// before.
    ///
    /// `.bases` is deliberately spared: it's pure structural inheritance
    /// info, not member content, and per-backend logic that walks a chain of
    /// *direct* bases to answer structural questions — most notably the C++
    /// backend's `nativeHandleBase`, which decides whether a base interface
    /// is a genuine base-less "leaf" entity (as opposed to one that itself
    /// has a further base, just not one visible without this fill) — needs
    /// the *real* answer, not an empty stub. Before this fix, every
    /// cross-module entity base looked base-less regardless of its real IDL
    /// declaration, e.g. `DDS::DomainParticipant : Entity` (`dcps.idl`)
    /// appeared to `zzdds.idl`'s generation pass as if it had no base at
    /// all, which made the C++ backend incorrectly treat it as a leaf and
    /// emit `override` on a `native_handle()` its real base chain never
    /// declares — a real compile failure in any zzdds.idl-derived C++
    /// binding, confirmed independent of any other change. Since
    /// `.operations` still resets to empty for every interface in the chain
    /// (this function recurses into `sym.scope` regardless), nothing new
    /// becomes flattenable via the now-visible `.bases` — a base with real
    /// `.bases` but always-empty `.operations` contributes no new members to
    /// walk, only the extra structural hop `nativeHandleBase` needs.
    ///
    /// `.raw` is spared for the identical reason, added later
    /// (binding-design-review Phase 2, 2026-08-12): interface-level
    /// annotations like `@shared_c_abi_box` are classification metadata
    /// about the interface, not flattenable member content, and
    /// `zig.zig`'s `hasSharedCAbiBox` needs the *real* answer for a
    /// cross-module base the same way `nativeHandleBase` needs real
    /// `.bases` — e.g. `ZZDDS::DataReader : DDS::DataReader` (`zzdds.idl`)
    /// needs to see that `DDS::DataReader` (`dcps.idl`) is really annotated
    /// to nest its own `CAbiViews` correctly; before this fix it always
    /// looked unannotated across the module boundary, silently degrading
    /// `ZZDDS.DataReader.CAbiViews` to a root (un-nested) shape with no
    /// error — confirmed by inspecting real generated output, not just
    /// reasoned about. `@callback`'s own reset (`isCallbackInterface` is
    /// checked *before* this function is ever called for a given interface,
    /// gating whether it's reached at all — see the call site) is
    /// unaffected: nothing here changes which interfaces get callback
    /// treatment, only what a *non*-callback interface's own `.raw` reads
    /// back as.
    /// Appends every interface declared in the imported `scope` (recursing
    /// into modules and nested interface scopes), deduplicated by node.
    fn collectImportedInterfaces(
        self: *Builder,
        scope: *const Scope,
        qpath: []const u8,
        out: *std.ArrayListUnmanaged(*const ir.Interface),
    ) anyerror!void {
        var it = scope.symbols.iterator();
        while (it.next()) |entry| {
            const sym = entry.value_ptr.*;
            switch (sym.tag) {
                .module => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    if (sym.scope) |child| try self.collectImportedInterfaces(child, qname, out);
                },
                .interface_def => {
                    const qname = try qualifyName(self.alloc, qpath, sym.name);
                    if (self.lookupByQname(qname)) |td| {
                        const iface: *const ir.Interface = td.interface;
                        for (out.items) |existing| {
                            if (existing == iface) break;
                        } else try out.append(self.alloc, iface);
                    } else |_| {}
                    if (sym.scope) |iface_scope| try self.collectImportedInterfaces(iface_scope, qname, out);
                },
                else => {},
            }
        }
    }

    fn resetNonCallbackInterfaces(self: *Builder, scope: *const Scope, qpath: []const u8) void {
        var it = scope.symbols.iterator();
        while (it.next()) |entry| {
            const sym = entry.value_ptr.*;
            switch (sym.tag) {
                .module => {
                    const qname = qualifyName(self.alloc, qpath, sym.name) catch continue;
                    if (sym.scope) |child| self.resetNonCallbackInterfaces(child, qname);
                },
                .interface_def => {
                    const qname = qualifyName(self.alloc, qpath, sym.name) catch continue;
                    if (self.lookupByQname(qname)) |td| {
                        const iface = td.interface;
                        if (!ir.isCallbackInterface(iface)) {
                            // Reset to the Pass-1 skeleton shape for every
                            // field `collectInterfaceMembers`-style flattening
                            // reads — except `.bases` and `.raw` (kept real;
                            // see doc comment above).
                            iface.operations = &.{};
                            iface.constructors = &.{};
                            iface.statics = &.{};
                            iface.attributes = &.{};
                            iface.type_decls = &.{};
                            iface.consts = &.{};
                        }
                    } else |_| {}
                    if (sym.scope) |iface_scope| self.resetNonCallbackInterfaces(iface_scope, qname);
                },
                else => {},
            }
        }
    }

    // ── Pass 2: fill skeletons from AST ──────────────────────────────────────

    fn buildDefinitions(
        self: *Builder,
        definitions: []const ast.Definition,
        out_items: *std.ArrayListUnmanaged(ir.ModuleItem),
        module_qpath: []const u8,
        scope: *const Scope,
    ) anyerror!void {
        for (definitions) |*def| {
            try self.buildDefinition(def, out_items, module_qpath, scope);
        }
    }

    fn buildDefinition(
        self: *Builder,
        def: *const ast.Definition,
        out_items: *std.ArrayListUnmanaged(ir.ModuleItem),
        module_qpath: []const u8,
        scope: *const Scope,
    ) anyerror!void {
        switch (def.kind) {
            .module => |*m| try self.handleModule(m, def.annotations, out_items, module_qpath, scope),
            .const_dcl => |*c| {
                const ic = try self.buildConst(c, def.annotations, module_qpath, scope);
                try out_items.append(self.alloc, .{ .const_ = ic });
            },
            .type_dcl => |*t| {
                var td_list: std.ArrayListUnmanaged(ir.TypeDecl) = .empty;
                try self.buildTypeDcl(t, def.annotations, module_qpath, scope, &td_list);
                for (td_list.items) |td| {
                    try out_items.append(self.alloc, .{ .type_decl = td });
                }
            },
            .except_dcl => |*e| {
                const ie = try self.buildExcept(e, def.annotations, module_qpath, scope);
                try out_items.append(self.alloc, .{ .type_decl = .{ .exception = ie } });
            },
            .interface_dcl => |*i| switch (i.*) {
                .def => |*idef| {
                    const ii = try self.buildInterface(idef, def.annotations, module_qpath, scope);
                    try out_items.append(self.alloc, .{ .type_decl = .{ .interface = ii } });
                },
                .forward => {},
            },
            // import_dcl is handled by the driver (main.zig) before IR building:
            // the imported scope is preloaded into the analyzer, and the imported
            // module names are passed to build() as the `imports` argument.  There
            // is nothing left to do here.
            .import_dcl => {},
            // Unimplemented IDL4 constructs: value_dcl, component_dcl, home_dcl,
            // event_dcl, porttype_dcl, connector_dcl, template_module_dcl/inst,
            // annotation_dcl, type_id_dcl, type_prefix_dcl.
            // Emit a warning so users know these are silently dropped.
            else => |kind| {
                const msg = try std.fmt.allocPrint(
                    self.alloc,
                    "warning: unsupported IDL4 construct '{s}' at line {d} ignored " ++
                        "(not yet implemented; no output generated for this declaration)",
                    .{ @tagName(kind), def.span.start.line },
                );
                try self.warnings.append(self.alloc, msg);
            },
        }
    }

    // ── Imported-unit fill pass ───────────────────────────────────────────────

    /// Like `buildDefinitions`, but used only to fill an imported unit's own
    /// type skeletons in place (see `buildWithImportedUnits`). Deliberately
    /// does NOT go through `handleModule`/`buildDefinition`: those append to
    /// an `out_items` list and mutate the *shared* `module_entries[...].in_parent`
    /// flag, which must reflect only the real output tree being assembled
    /// from the main file's own AST. If an imported file and the main file
    /// both declare the same module (e.g. `module DDS { ... }` reopened in
    /// both), running that bookkeeping here would mark the module as
    /// "already in parent" before the main file's Pass 2 ever runs — causing
    /// the main file's own re-opening to be silently skipped, dropping its
    /// content from the output. This function only recurses to reach nested
    /// type declarations and fill them via the existing per-type builders,
    /// which mutate the shared `type_map` skeleton directly regardless of
    /// what (if anything) collects their return value.
    fn fillFromImportedAst(
        self: *Builder,
        definitions: []const ast.Definition,
        module_qpath: []const u8,
        scope: *const Scope,
    ) anyerror!void {
        for (definitions) |*def| {
            switch (def.kind) {
                .module => |*m| {
                    const qname = try qualifyName(self.alloc, module_qpath, m.name);
                    const key = try toLower(self.alloc, qname);
                    const module = self.module_entries.getPtr(key) orelse return error.UnregisteredModule;
                    try self.recordModuleAnnotations(module.module, def.annotations);
                    var nbuf: [256]u8 = undefined;
                    if (m.name.len > nbuf.len) return error.NameTooLong;
                    const lname = lowerInto(nbuf[0..m.name.len], m.name);
                    const sym = scope.lookupLocal(lname) orelse return error.MissingModuleScope;
                    const child_scope = sym.scope orelse return error.NotAScope;
                    try self.fillFromImportedAst(m.definitions, qname, child_scope);
                },
                .const_dcl => |*c| _ = try self.buildConst(c, def.annotations, module_qpath, scope),
                .type_dcl => |*t| {
                    var td_list: std.ArrayListUnmanaged(ir.TypeDecl) = .empty;
                    try self.buildTypeDcl(t, def.annotations, module_qpath, scope, &td_list);
                },
                .except_dcl => |*e| _ = try self.buildExcept(e, def.annotations, module_qpath, scope),
                .interface_dcl => |*i| switch (i.*) {
                    .def => |*idef| _ = try self.buildInterface(idef, def.annotations, module_qpath, scope),
                    .forward => {},
                },
                // import_dcl / unsupported constructs: nothing to fill; the
                // main pass over the primary file already warns about the
                // latter if it also encounters them directly.
                else => {},
            }
        }
    }

    // ── Module handling ───────────────────────────────────────────────────────

    fn handleModule(
        self: *Builder,
        m: *const ast.ModuleDcl,
        annotations: []const ast.AnnotationAppl,
        out_items: *std.ArrayListUnmanaged(ir.ModuleItem),
        parent_qpath: []const u8,
        parent_scope: *const Scope,
    ) anyerror!void {
        const qname = try qualifyName(self.alloc, parent_qpath, m.name);

        var lbuf: [512]u8 = undefined;
        if (qname.len > lbuf.len) return error.NameTooLong;
        const lkey = lowerInto(lbuf[0..qname.len], qname);

        const entry_ptr = self.module_entries.getPtr(lkey) orelse return error.UnregisteredModule;

        // Preserve annotations from every opening. Consumers must be able to
        // reject unsupported inherited module semantics rather than lose them.
        try self.recordModuleAnnotations(entry_ptr.module, annotations);

        // Add to parent items only on the first opening.
        if (!entry_ptr.in_parent) {
            try out_items.append(self.alloc, .{ .module = entry_ptr.module });
            entry_ptr.in_parent = true;
        }

        // Find the child scope.
        var nbuf: [256]u8 = undefined;
        if (m.name.len > nbuf.len) return error.NameTooLong;
        const lname = lowerInto(nbuf[0..m.name.len], m.name);
        const sym = parent_scope.lookupLocal(lname) orelse return error.MissingModuleScope;
        const child_scope = sym.scope orelse return error.NotAScope;

        try self.buildDefinitions(m.definitions, &entry_ptr.items, qname, child_scope);
    }

    // ── Type declarations ─────────────────────────────────────────────────────

    fn buildTypeDcl(
        self: *Builder,
        t: *const ast.TypeDcl,
        annotations: []const ast.AnnotationAppl,
        module_qpath: []const u8,
        scope: *const Scope,
        out: *std.ArrayListUnmanaged(ir.TypeDecl),
    ) anyerror!void {
        switch (t.*) {
            .typedef => |*td| {
                const type_ref = try self.resolveTypeRef(&td.declarator.type_spec, module_qpath, scope);
                // An alias carries @min/@max/@range/@unit like a member does.
                const raw = try self.extractRawEvaluated(annotations, scope);
                try self.resolveResultAnnotations(raw, annotations, scope);
                for (td.declarator.declarators, 0..) |*decl, i| {
                    const name = declaratorName(decl);
                    const qname = try qualifyName(self.alloc, module_qpath, name);
                    const entry = try self.lookupByQname(qname);
                    const p = entry.typedef;
                    p.type_ref = if (i == 0) type_ref else try self.cloneTypeRef(type_ref);
                    p.dimensions = try self.extractDimensions(decl, scope);
                    p.raw = raw;
                    try out.append(self.alloc, entry);
                }
            },
            .native => |*n| {
                const qname = try qualifyName(self.alloc, module_qpath, n.name);
                const entry = try self.lookupByQname(qname);
                entry.native.raw = try self.extractRaw(annotations);
                try out.append(self.alloc, entry);
            },
            .struct_dcl => |*sd| switch (sd.*) {
                .forward => {},
                .def => |*sdef| {
                    const qname = try qualifyName(self.alloc, module_qpath, sdef.name);
                    const entry = try self.lookupByQname(qname);
                    const p = entry.struct_;
                    if (sdef.base) |*base_sn| {
                        p.base = self.lookupTypeDecl(base_sn, module_qpath);
                    }
                    p.members = try self.buildStructMembers(sdef.members, module_qpath, scope);
                    p.annotations = try self.interpretTypeAnnotations(annotations);
                    try out.append(self.alloc, entry);
                },
            },
            .union_dcl => |*ud| switch (ud.*) {
                .forward => {},
                .def => |*udef| {
                    const qname = try qualifyName(self.alloc, module_qpath, udef.name);
                    const entry = try self.lookupByQname(qname);
                    const p = entry.union_;
                    p.discriminant = try self.resolveSwitchTypeRef(&udef.switch_type, module_qpath);
                    p.discriminant_try_construct = try discriminantTryConstruct(udef.switch_annotations);
                    var discriminator = p.discriminant;
                    while (discriminator == .named and discriminator.named == .typedef) {
                        discriminator = discriminator.named.typedef.type_ref;
                    }
                    const base = if (discriminator == .base) discriminator.base else null;
                    p.cases = try self.buildUnionCases(udef.cases, module_qpath, scope, base);
                    p.annotations = try self.interpretTypeAnnotations(annotations);
                    try out.append(self.alloc, entry);
                },
            },
            .enum_dcl => |*ed| {
                const qname = try qualifyName(self.alloc, module_qpath, ed.name);
                const entry = try self.lookupByQname(qname);
                const p = entry.enum_;
                var enumerators: std.ArrayListUnmanaged(ir.Enumerator) = .empty;
                for (ed.enumerators, 0..) |*e, i| {
                    try enumerators.append(self.alloc, .{
                        .name = try self.alloc.dupe(u8, e.name),
                        .span = e.span,
                        .value = @intCast(i),
                        .has_explicit_value = false,
                        .raw = try self.extractRaw(e.annotations),
                    });
                }
                p.enumerators = try enumerators.toOwnedSlice(self.alloc);
                p.annotations = try self.interpretEnumAnnotations(annotations, scope);
                try out.append(self.alloc, entry);
            },
            .bitset_dcl => |*bsd| {
                const qname = try qualifyName(self.alloc, module_qpath, bsd.name);
                const entry = try self.lookupByQname(qname);
                const p = entry.bitset;
                if (bsd.base) |*base_sn| {
                    p.base = self.lookupTypeDecl(base_sn, module_qpath);
                }
                p.fields = try self.buildBitsetFields(bsd.bitfields, scope);
                p.raw = try self.extractRaw(annotations);
                try out.append(self.alloc, entry);
            },
            .bitmask_dcl => |*bmd| {
                const qname = try qualifyName(self.alloc, module_qpath, bmd.name);
                const entry = try self.lookupByQname(qname);
                const p = entry.bitmask;
                var bits: std.ArrayListUnmanaged(ir.BitmaskBit) = .empty;
                // The analyzer has checked each position fits and is unique.
                var next: u64 = 0;
                for (bmd.values) |*v| {
                    const pos = if (v.position()) |a|
                        try self.evalConstAsU64(ast.annotationValue(a) orelse return error.InvalidBitPosition, scope)
                    else
                        next;
                    try bits.append(self.alloc, .{
                        .name = try self.alloc.dupe(u8, v.name),
                        .span = v.span,
                        .position = std.math.cast(u16, pos) orelse return error.InvalidBitPosition,
                    });
                    next = pos + 1;
                }
                p.bits = try bits.toOwnedSlice(self.alloc);
                p.annotations = try self.interpretEnumAnnotations(annotations, scope);
                try out.append(self.alloc, entry);
            },
        }
    }

    fn buildExcept(
        self: *Builder,
        e: *const ast.ExceptDcl,
        annotations: []const ast.AnnotationAppl,
        module_qpath: []const u8,
        scope: *const Scope,
    ) anyerror!*ir.Exception {
        const qname = try qualifyName(self.alloc, module_qpath, e.name);
        const entry = try self.lookupByQname(qname);
        const p = entry.exception;
        p.members = try self.buildStructMembers(e.members, module_qpath, scope);
        p.raw = try self.extractRaw(annotations);
        // Final and no topic type, whatever the annotations say. Its own
        // copy of the members gets IDs as a final struct's do (XCDR1 writes
        // an optional member's), while the exception keeps what it declared.
        const ta = try self.interpretTypeAnnotations(annotations);
        p.as_struct.members = try self.alloc.dupe(ir.StructMember, p.members);
        p.as_struct.annotations = .{ .autoid = ta.autoid, .is_nested = true, .raw = p.raw };
        return p;
    }

    fn buildConst(
        self: *Builder,
        c: *const ast.ConstDcl,
        annotations: []const ast.AnnotationAppl,
        module_qpath: []const u8,
        scope: *const Scope,
    ) anyerror!*ir.Const {
        var nbuf: [256]u8 = undefined;
        if (c.name.len > nbuf.len) return error.NameTooLong;
        const lname = lowerInto(nbuf[0..c.name.len], c.name);
        const sym = scope.lookupLocal(lname) orelse return error.MissingConst;
        const cval = sym.const_value orelse return error.MissingConstValue;

        const node = try self.alloc.create(ir.Const);
        node.* = .{
            .name = try self.alloc.dupe(u8, c.name),
            .qualified_name = try qualifyName(self.alloc, module_qpath, c.name),
            .span = c.span,
            .type_ref = try self.resolveTypeRef(&c.const_type, module_qpath, scope),
            .value = try self.copyConstValue(cval),
            .raw = try self.extractRaw(annotations),
        };
        return node;
    }

    // ── Interface ─────────────────────────────────────────────────────────────

    fn buildInterface(
        self: *Builder,
        idef: *const ast.InterfaceDef,
        annotations: []const ast.AnnotationAppl,
        module_qpath: []const u8,
        parent_scope: *const Scope,
    ) anyerror!*ir.Interface {
        const iface_qpath = try qualifyName(self.alloc, module_qpath, idef.name);
        const entry = try self.lookupByQname(iface_qpath);
        const p = entry.interface;

        var nbuf: [256]u8 = undefined;
        if (idef.name.len > nbuf.len) return error.NameTooLong;
        const lname = lowerInto(nbuf[0..idef.name.len], idef.name);
        const sym = parent_scope.lookupLocal(lname) orelse return error.MissingInterfaceScope;
        const iface_scope = sym.scope orelse return error.NotAScope;

        var bases: std.ArrayListUnmanaged(ir.TypeDecl) = .empty;
        if (idef.inheritance) |*inh| {
            for (inh.bases) |*sn| {
                const base_td = self.lookupTypeDecl(sn, module_qpath) orelse return error.UnresolvedBase;
                try bases.append(self.alloc, base_td);
            }
        }

        var operations: std.ArrayListUnmanaged(ir.Operation) = .empty;
        var attributes: std.ArrayListUnmanaged(ir.Attribute) = .empty;
        var type_decls: std.ArrayListUnmanaged(ir.TypeDecl) = .empty;
        var consts: std.ArrayListUnmanaged(ir.Const) = .empty;

        for (idef.body.exports) |*exp| {
            switch (exp.*) {
                .op => |*op| try operations.append(self.alloc, try self.buildOperation(op, iface_qpath, iface_scope)),
                .op_oneway => |*op| try operations.append(self.alloc, try self.buildOnewayOp(op, iface_qpath, iface_scope)),
                .attr => |*a| try self.buildAttr(a, iface_qpath, iface_scope, &attributes),
                .readonly_attr => |*ra| try self.buildReadonlyAttr(ra, iface_qpath, iface_scope, &attributes),
                .type_dcl => |*t| try self.buildTypeDcl(t, &.{}, iface_qpath, iface_scope, &type_decls),
                .except_dcl => |*e| {
                    const ie = try self.buildExcept(e, &.{}, iface_qpath, iface_scope);
                    try type_decls.append(self.alloc, .{ .exception = ie });
                },
                .const_dcl => |*c| {
                    const ic = try self.buildConst(c, &.{}, iface_qpath, iface_scope);
                    try consts.append(self.alloc, ic.*);
                },
                else => {}, // type_id, type_prefix, import — skip
            }
        }

        p.bases = try bases.toOwnedSlice(self.alloc);
        p.attributes = try attributes.toOwnedSlice(self.alloc);
        p.type_decls = try type_decls.toOwnedSlice(self.alloc);
        p.consts = try consts.toOwnedSlice(self.alloc);
        p.raw = try self.extractRaw(annotations);

        var constructors: std.ArrayListUnmanaged(ir.Operation) = .empty;
        var statics: std.ArrayListUnmanaged(ir.Operation) = .empty;
        var instance_ops: std.ArrayListUnmanaged(ir.Operation) = .empty;
        for (operations.items) |op| {
            if (ir.isConstructorOp(&op))
                try constructors.append(self.alloc, op)
            else if (ir.isStaticOp(&op))
                try statics.append(self.alloc, op)
            else
                try instance_ops.append(self.alloc, op);
        }
        p.operations = try instance_ops.toOwnedSlice(self.alloc);
        p.constructors = try constructors.toOwnedSlice(self.alloc);
        p.statics = try statics.toOwnedSlice(self.alloc);
        try validateConstruction(p);
        try validateStatics(p);
        return p;
    }

    /// Checks the `@static` operations of `iface`: see
    /// docs/design/static-operations.md.
    fn validateStatics(iface: *const ir.Interface) !void {
        if (iface.statics.len > 0 and ir.isCallbackInterface(iface)) return error.StaticOnCallbackInterface;
        for (iface.statics, 0..) |*op, i| {
            if (op.is_oneway) return error.OnewayStatic;
            if (isDestructorOrFinalizer(op)) return error.StaticAlsoDestructor;
            for (op.params) |prm| {
                if (prm.mode != .in_) return error.StaticParamNotIn;
                if (isInterfaceSequence(prm.type_ref)) return error.UnsupportedStaticParam;
            }
            if (op.return_type) |rt| {
                if (!isStaticResultType(rt)) return error.UnsupportedStaticResult;
            }
            // The C functions `{C}_{name}` would collide.
            for (iface.statics[0..i]) |*prev| {
                if (std.mem.eql(u8, prev.name, op.name)) return error.DuplicateStatic;
            }
            for (iface.constructors) |*ctor| {
                if (std.mem.eql(u8, ctor.name, op.name)) return error.StaticNameCollision;
            }
            if (interfaceHasMember(iface, op.name)) return error.StaticNameCollision;
        }
    }

    /// A `@static`'s result: an interface, which is borrowed, or a value
    /// every binding passes as is (a primitive or an enum, through any
    /// typedef). Anything else would need an owner to free it.
    fn isStaticResultType(tr: ir.TypeRef) bool {
        var t = tr;
        while (true) switch (t) {
            .base => return true,
            .named => |td| switch (td) {
                .typedef => |tdef| {
                    if (tdef.dimensions.len != 0) return false;
                    t = tdef.type_ref;
                },
                .interface, .enum_ => return true,
                else => return false,
            },
            else => return false,
        };
    }

    fn isInterfaceSequence(tr: ir.TypeRef) bool {
        var t = tr;
        while (true) switch (t) {
            .named => |td| switch (td) {
                .typedef => |tdef| t = tdef.type_ref,
                else => return false,
            },
            .sequence => |s| {
                var e = s.element.*;
                while (e == .named and e.named == .typedef) e = e.named.typedef.type_ref;
                return e == .named and e.named == .interface;
            },
            else => return false,
        };
    }

    /// True when `iface` or a base has an operation or attribute accessor
    /// named `name`.
    fn interfaceHasMember(iface: *const ir.Interface, name: []const u8) bool {
        for (iface.operations) |*op| {
            if (std.mem.eql(u8, op.name, name)) return true;
        }
        for (iface.attributes) |*attr| {
            if (std.mem.startsWith(u8, name, "get_") and std.mem.eql(u8, name[4..], attr.name)) return true;
            if (std.mem.startsWith(u8, name, "set_") and std.mem.eql(u8, name[4..], attr.name)) return true;
        }
        for (iface.bases) |base| {
            if (base == .interface and interfaceHasMember(base.interface, name)) return true;
        }
        return false;
    }

    /// Checks the `@standalone` construction annotations of `iface`: see
    /// docs/design/standalone-construction.md.
    fn validateConstruction(iface: *const ir.Interface) !void {
        const standalone = ir.isStandaloneInterface(iface);
        for (iface.constructors) |*op| {
            if (!standalone) return error.ConstructorOutsideStandaloneInterface;
            if (op.is_oneway) return error.OnewayConstructor;
            const returns_self = if (op.return_type) |rt| switch (rt) {
                .named => |td| switch (td) {
                    .interface => |ri| std.mem.eql(u8, ri.qualified_name, iface.qualified_name),
                    else => false,
                },
                else => false,
            } else false;
            if (!returns_self) return error.ConstructorMustReturnItsInterface;
            for (op.params) |prm| {
                if (prm.mode != .in_) return error.ConstructorParamNotIn;
            }
            if (isDestructorOrFinalizer(op)) return error.ConstructorAlsoDestructor;
            if (ir.isStaticOp(op)) return error.ConstructorAlsoStatic;
        }
        var destructors: usize = 0;
        var finalizers: usize = 0;
        for (iface.operations) |*op| {
            const is_d = ir.isDestructorOp(op);
            const is_f = ir.isFinalizerOp(op);
            if (!is_d and !is_f) continue;
            if (!standalone) return error.DestructorOutsideStandaloneInterface;
            if (is_d and is_f) return error.DestructorAlsoFinalizer;
            if (op.params.len != 0) return error.DestructorTakesParams;
            if (is_d) {
                destructors += 1;
                if (op.return_type) |rt| {
                    if (ir.successResult(rt) == null) return error.DestructorResultNeedsSuccessResult;
                }
            } else {
                finalizers += 1;
                if (op.return_type != null) return error.FinalizerMustReturnVoid;
            }
        }
        if (destructors > 1) return error.MultipleDestructors;
        if (finalizers > 1) return error.MultipleFinalizers;
        if (iface.constructors.len > 0 and destructors == 0) return error.ConstructorWithoutDestructor;
        if (finalizers > 0 and destructors == 0) return error.FinalizerWithoutDestructor;
    }

    fn isDestructorOrFinalizer(op: *const ir.Operation) bool {
        return ir.isDestructorOp(op) or ir.isFinalizerOp(op);
    }

    /// An operation's parameter, result or attribute type: a typedef of a
    /// bounded string or wide string passes as that string, as the anonymous
    /// `string<N>` does. Only a member holds one inline.
    fn interfaceValueType(tr: ir.TypeRef) ir.TypeRef {
        var t = tr;
        while (t == .named and t.named == .typedef and t.named.typedef.dimensions.len == 0) t = t.named.typedef.type_ref;
        return switch (t) {
            .string, .wstring => |bound| if (bound != null) t else tr,
            else => tr,
        };
    }

    fn buildOperation(
        self: *Builder,
        op: *const ast.OpDcl,
        iface_qpath: []const u8,
        scope: *const Scope,
    ) anyerror!ir.Operation {
        const return_type: ?ir.TypeRef = if (op.is_void)
            null
        else
            interfaceValueType(try self.resolveTypeRef(&op.return_type, iface_qpath, scope));

        var params: std.ArrayListUnmanaged(ir.Parameter) = .empty;
        for (op.params, 0..) |*p, idx| {
            const pname = if (p.name) |n|
                try self.alloc.dupe(u8, n)
            else
                try std.fmt.allocPrint(self.alloc, "p{d}", .{idx});
            try params.append(self.alloc, .{
                .name = pname,
                .span = p.span,
                .mode = switch (p.direction) {
                    .in => .in_,
                    .out => .out,
                    .inout => .inout,
                },
                .type_ref = interfaceValueType(try self.resolveTypeRef(&p.type_spec, iface_qpath, scope)),
                .raw = try self.extractRaw(p.annotations),
            });
        }

        return .{
            .name = try self.alloc.dupe(u8, op.name),
            .span = op.span,
            .is_oneway = false,
            .return_type = return_type,
            .params = try params.toOwnedSlice(self.alloc),
            .raises = try self.resolveRaises(op.raises, iface_qpath),
            .raw = try self.extractRaw(op.annotations),
        };
    }

    fn buildOnewayOp(
        self: *Builder,
        op: *const ast.OpOneWayDcl,
        iface_qpath: []const u8,
        scope: *const Scope,
    ) anyerror!ir.Operation {
        var params: std.ArrayListUnmanaged(ir.Parameter) = .empty;
        for (op.params, 0..) |*p, idx| {
            const pname = if (p.name) |n|
                try self.alloc.dupe(u8, n)
            else
                try std.fmt.allocPrint(self.alloc, "p{d}", .{idx});
            try params.append(self.alloc, .{
                .name = pname,
                .span = p.span,
                .mode = .in_,
                .type_ref = interfaceValueType(try self.resolveTypeRef(&p.type_spec, iface_qpath, scope)),
                .raw = try self.extractRaw(p.annotations),
            });
        }

        return .{
            .name = try self.alloc.dupe(u8, op.name),
            .span = op.span,
            .is_oneway = true,
            .return_type = null,
            .params = try params.toOwnedSlice(self.alloc),
            .raises = &.{},
            .raw = try self.extractRaw(op.annotations),
        };
    }

    fn buildAttr(
        self: *Builder,
        a: *const ast.AttrDcl,
        iface_qpath: []const u8,
        scope: *const Scope,
        out: *std.ArrayListUnmanaged(ir.Attribute),
    ) anyerror!void {
        const type_ref = interfaceValueType(try self.resolveTypeRef(&a.type_spec, iface_qpath, scope));
        const raw = try self.extractRaw(a.annotations);
        switch (a.declarator) {
            .with_raises => |*wr| try out.append(self.alloc, .{
                .name = try self.alloc.dupe(u8, wr.name),
                .span = a.span,
                .readonly = false,
                .type_ref = type_ref,
                .raw = raw,
            }),
            .names => |names| {
                for (names) |n| {
                    try out.append(self.alloc, .{
                        .name = try self.alloc.dupe(u8, n.name),
                        .span = a.span,
                        .readonly = false,
                        .type_ref = type_ref,
                        .raw = raw,
                    });
                }
            },
        }
    }

    fn buildReadonlyAttr(
        self: *Builder,
        ra: *const ast.ReadonlyAttrDcl,
        iface_qpath: []const u8,
        scope: *const Scope,
        out: *std.ArrayListUnmanaged(ir.Attribute),
    ) anyerror!void {
        const type_ref = interfaceValueType(try self.resolveTypeRef(&ra.type_spec, iface_qpath, scope));
        const raw = try self.extractRaw(ra.annotations);
        switch (ra.declarator) {
            .with_raises => |*wr| try out.append(self.alloc, .{
                .name = try self.alloc.dupe(u8, wr.name),
                .span = ra.span,
                .readonly = true,
                .type_ref = type_ref,
                .raw = raw,
            }),
            .names => |names| {
                for (names) |n| {
                    try out.append(self.alloc, .{
                        .name = try self.alloc.dupe(u8, n.name),
                        .span = ra.span,
                        .readonly = true,
                        .type_ref = type_ref,
                        .raw = raw,
                    });
                }
            },
        }
    }

    // ── Member / case building ────────────────────────────────────────────────

    fn buildStructMembers(
        self: *Builder,
        members: []const ast.Member,
        module_qpath: []const u8,
        scope: *const Scope,
    ) anyerror![]const ir.StructMember {
        var list: std.ArrayListUnmanaged(ir.StructMember) = .empty;
        for (members) |*m| {
            const raw_ref = try self.resolveTypeRef(&m.type_spec, module_qpath, scope);
            const type_ref = self.applyBoundAnnotations(raw_ref, m.annotations);
            const member_anns = try self.interpretMemberAnnotations(m.annotations, scope, type_ref);
            // Only a string, sequence or map can be trimmed, not an array of them.
            if (member_anns.try_construct == .trim) for (m.declarators) |*decl| {
                if (decl.* != .simple) return error.TryConstructTrimUnsupported;
            };
            // @pl_repeated is only valid on sequence types.
            if (member_anns.is_pl_repeated) {
                switch (type_ref) {
                    .sequence => {}, // OK
                    else => return error.PlRepeatedOnNonSequence,
                }
            }
            for (m.declarators, 0..) |*decl, i| {
                try list.append(self.alloc, .{
                    .name = try self.alloc.dupe(u8, declaratorName(decl)),
                    .span = m.span,
                    .type_ref = if (i == 0) type_ref else try self.cloneTypeRef(type_ref),
                    .dimensions = try self.extractDimensions(decl, scope),
                    .annotations = member_anns,
                });
            }
        }
        return list.toOwnedSlice(self.alloc);
    }

    fn buildUnionCases(
        self: *Builder,
        cases: []const ast.UnionCase,
        module_qpath: []const u8,
        scope: *const Scope,
        base: ?ast.BaseTypeSpec,
    ) anyerror![]const ir.UnionCase {
        var list: std.ArrayListUnmanaged(ir.UnionCase) = .empty;
        for (cases) |*uc| {
            var labels: std.ArrayListUnmanaged(ir.UnionLabel) = .empty;
            for (uc.labels) |*lbl| {
                try labels.append(self.alloc, try self.buildUnionLabel(lbl, scope, base));
            }
            const raw_case_ref = try self.resolveTypeRef(&uc.type_spec, module_qpath, scope);
            const case_anns = try self.interpretMemberAnnotations(uc.annotations, scope, raw_case_ref);
            if (case_anns.try_construct == .trim and uc.declarator != .simple) return error.TryConstructTrimUnsupported;
            try list.append(self.alloc, .{
                .labels = try labels.toOwnedSlice(self.alloc),
                .name = try self.alloc.dupe(u8, declaratorName(&uc.declarator)),
                .span = uc.span,
                .type_ref = self.applyBoundAnnotations(raw_case_ref, uc.annotations),
                .dimensions = try self.extractDimensions(&uc.declarator, scope),
                .annotations = case_anns,
            });
        }
        return list.toOwnedSlice(self.alloc);
    }

    fn buildUnionLabel(
        self: *Builder,
        lbl: *const ast.CaseLabel,
        scope: *const Scope,
        base: ?ast.BaseTypeSpec,
    ) anyerror!ir.UnionLabel {
        switch (lbl.*) {
            .default => return .{ .default = {} },
            .value => |expr| {
                // Preserve enumerator names so backends can emit the symbolic form.
                const maybe_enum_name: ?[]const u8 = blk: {
                    switch (expr.*) {
                        .scoped_name => |*sn| {
                            if (self.resolveScopedNameInScope(sn, scope)) |sym| {
                                if (sym.tag == .enumerator) break :blk simpleName(sn.parts);
                            }
                        },
                        else => {},
                    }
                    break :blk null;
                };
                if (maybe_enum_name) |name| {
                    return .{ .enumerator = try self.alloc.dupe(u8, name) };
                }
                var tmp: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
                const cv = try const_eval.evaluateForType(expr, scope, self.alloc, &tmp, base);
                return switch (cv) {
                    .integer => |v| if (base == .boolean) .{ .boolean = v != 0 } else .{ .integer = v },
                    .character => |v| .{ .integer = v },
                    .wide_character => |v| .{ .integer = v },
                    .boolean => |v| .{ .boolean = v },
                    .enumerator => |name| .{ .enumerator = try self.alloc.dupe(u8, name) },
                    else => error.InvalidLabelType,
                };
            },
        }
    }

    fn buildBitsetFields(
        self: *Builder,
        bitfields: []const ast.Bitfield,
        scope: *const Scope,
    ) anyerror![]const ir.BitsetField {
        var list: std.ArrayListUnmanaged(ir.BitsetField) = .empty;
        for (bitfields) |*bf| {
            const bits_u64 = try self.evalConstAsU64(bf.spec.bits, scope);
            if (bits_u64 > 64) return error.BitfieldTooLarge;
            var names: std.ArrayListUnmanaged([]const u8) = .empty;
            for (bf.names) |n| {
                try names.append(self.alloc, try self.alloc.dupe(u8, n.name));
            }
            try list.append(self.alloc, .{
                .names = try names.toOwnedSlice(self.alloc),
                .bits = @intCast(bits_u64),
                .type_ref = if (bf.spec.destination) |dt| ir.TypeRef{ .base = dt } else null,
                .span = bf.span,
            });
        }
        return list.toOwnedSlice(self.alloc);
    }

    // ── Type reference resolution ─────────────────────────────────────────────

    fn resolveTypeRef(
        self: *Builder,
        ts: *const ast.TypeSpec,
        module_qpath: []const u8,
        scope: *const Scope,
    ) anyerror!ir.TypeRef {
        switch (ts.*) {
            .base => |b| return .{ .base = b },
            .scoped_name => |*sn| {
                const td = self.lookupTypeDecl(sn, module_qpath) orelse return error.UnresolvedType;
                return .{ .named = td };
            },
            .template => |*tt| switch (tt.*) {
                .sequence => |*st| {
                    const elem = try self.alloc.create(ir.TypeRef);
                    elem.* = try self.resolveTypeRef(st.element_type, module_qpath, scope);
                    const bound: ?u64 = if (st.bound) |b| try self.evalConstAsU64(b, scope) else null;
                    return .{ .sequence = .{
                        .element = elem,
                        .bound = bound,
                        .element_try_construct = try elementTryConstruct(st.element_annotations, elem.*),
                    } };
                },
                .string => |*st| {
                    const bound: ?u64 = if (st.bound) |b| try self.evalConstAsU64(b, scope) else null;
                    return .{ .string = bound };
                },
                .wide_string => |*st| {
                    const bound: ?u64 = if (st.bound) |b| try self.evalConstAsU64(b, scope) else null;
                    return .{ .wstring = bound };
                },
                .fixed_pt => |*fp| {
                    const d = try self.evalConstAsU64(fp.digits, scope);
                    const s = try self.evalConstAsU64(fp.scale, scope);
                    if (d > 255 or s > 255) return error.FixedPtOutOfRange;
                    return .{ .fixed_pt = .{ .digits = @intCast(d), .scale = @intCast(s) } };
                },
                .map => |*mt| {
                    const k = try self.alloc.create(ir.TypeRef);
                    k.* = try self.resolveTypeRef(mt.key_type, module_qpath, scope);
                    const v = try self.alloc.create(ir.TypeRef);
                    v.* = try self.resolveTypeRef(mt.value_type, module_qpath, scope);
                    const bound: ?u64 = if (mt.bound) |b| try self.evalConstAsU64(b, scope) else null;
                    return .{ .map = .{
                        .key = k,
                        .value = v,
                        .bound = bound,
                        .key_try_construct = try elementTryConstruct(mt.key_annotations, k.*),
                        .value_try_construct = try elementTryConstruct(mt.value_annotations, v.*),
                    } };
                },
            },
        }
    }

    fn resolveSwitchTypeRef(
        self: *Builder,
        st: *const ast.SwitchTypeSpec,
        module_qpath: []const u8,
    ) anyerror!ir.TypeRef {
        return switch (st.*) {
            .base => |b| .{ .base = b },
            .scoped_name => |*sn| blk: {
                const td = self.lookupTypeDecl(sn, module_qpath) orelse return error.UnresolvedType;
                break :blk .{ .named = td };
            },
        };
    }

    /// Look up an `ast.ScopedName` → `ir.TypeDecl` using the builder's type_map.
    ///
    /// For relative names, peels module path components right-to-left to simulate
    /// IDL's §7.5.2 scope-chain search order.
    fn lookupTypeDecl(self: *const Builder, sn: *const ast.ScopedName, module_qpath: []const u8) ?ir.TypeDecl {
        var buf: [512]u8 = undefined;
        if (sn.absolute) {
            const key = buildLowerKey(&buf, "", sn.parts) catch return null;
            return self.type_map.get(key);
        }
        var path = module_qpath;
        while (true) {
            const key = buildLowerKey(&buf, path, sn.parts) catch return null;
            if (self.type_map.get(key)) |td| return td;
            if (path.len == 0) break;
            if (std.mem.lastIndexOf(u8, path, "::")) |idx| {
                path = path[0..idx];
            } else {
                path = "";
            }
        }
        return null;
    }

    /// Walk the scope chain to resolve a scoped name, returning the Symbol found.
    fn resolveScopedNameInScope(self: *const Builder, sn: *const ast.ScopedName, scope: *const Scope) ?scope_mod.Symbol {
        var cur: *const Scope = if (sn.absolute) self.global_scope else scope;
        for (sn.parts, 0..) |part, idx| {
            var buf: [256]u8 = undefined;
            if (part.len > buf.len) return null;
            const lpart = lowerInto(buf[0..part.len], part);
            const sym = if (idx == 0 and !sn.absolute)
                cur.lookupChain(lpart)
            else
                cur.lookupLocal(lpart);
            const found = sym orelse return null;
            if (idx == sn.parts.len - 1) return found;
            cur = found.scope orelse return null;
        }
        return null;
    }

    fn resolveRaises(
        self: *Builder,
        raises: ?ast.RaisesExpr,
        module_qpath: []const u8,
    ) anyerror![]const ir.TypeDecl {
        if (raises == null) return &.{};
        var list: std.ArrayListUnmanaged(ir.TypeDecl) = .empty;
        for (raises.?.exceptions) |*sn| {
            const td = self.lookupTypeDecl(sn, module_qpath) orelse return error.UnresolvedException;
            try list.append(self.alloc, td);
        }
        return list.toOwnedSlice(self.alloc);
    }

    // ── Annotation interpretation (hybrid approach) ───────────────────────────
    //
    // Well-known OMG annotations with universal DDS semantics are pre-interpreted
    // into typed IR fields.  Everything else is preserved as RawAnnotation for
    // backends to inspect as they see fit.

    fn interpretTypeAnnotations(self: *Builder, annotations: []const ast.AnnotationAppl) !ir.TypeAnnotations {
        var result = ir.TypeAnnotations{};
        var raw: std.ArrayListUnmanaged(ir.RawAnnotation) = .empty;
        for (annotations) |*a| {
            const name = simpleName(a.name.parts);
            if (std.ascii.eqlIgnoreCase(name, "autoid")) {
                if (result.autoid != null) return error.DuplicateAutoIdAnnotation;
                result.autoid = try parseAutoId(&a.params);
                try raw.append(self.alloc, .{ .name = try self.alloc.dupe(u8, name), .span = a.span, .params = try extractAnnotationParams(self.alloc, &a.params) });
            } else if (std.ascii.eqlIgnoreCase(name, "topic")) {
                result.is_topic = true;
            } else if (std.ascii.eqlIgnoreCase(name, "nested")) {
                result.is_nested = true;
            } else if (std.ascii.eqlIgnoreCase(name, "pl_retain_unknown")) {
                result.pl_retain_unknown = true;
            } else if (std.ascii.eqlIgnoreCase(name, "final")) {
                result.extensibility = .final;
            } else if (std.ascii.eqlIgnoreCase(name, "appendable")) {
                result.extensibility = .appendable;
            } else if (std.ascii.eqlIgnoreCase(name, "mutable")) {
                result.extensibility = .mutable;
            } else if (std.ascii.eqlIgnoreCase(name, "extensibility")) {
                if (parseExtensibilityParam(&a.params)) |ext| result.extensibility = ext;
            } else {
                try raw.append(self.alloc, .{
                    .name = try self.alloc.dupe(u8, name),
                    .span = a.span,
                    .params = try extractAnnotationParams(self.alloc, &a.params),
                });
            }
        }
        result.raw = try raw.toOwnedSlice(self.alloc);
        return result;
    }

    /// Apply `@bound(N)` and `@max(N)` annotations to a type ref, returning the
    /// (possibly modified) type ref.  These annotations are the annotation-based
    /// equivalents of the inline bound syntax (`sequence<T, N>`, `string<N>`).
    ///
    /// Rules (per IDL4 §8.3.2 and DDS-XTYPES):
    ///   - `@bound(N)` on a `sequence<T>` member → set bound to N (if not already set)
    ///   - `@max(N)` on a `string` or `wstring` member → set bound to N (if not already set)
    ///
    /// Inline syntax takes precedence: if the TypeRef already has a bound from
    /// `sequence<T, N>` / `string<N>` syntax, the annotation is ignored.
    fn applyBoundAnnotations(
        _: *Builder,
        type_ref: ir.TypeRef,
        annotations: []const ast.AnnotationAppl,
    ) ir.TypeRef {
        var result = type_ref;
        for (annotations) |*a| {
            const name = simpleName(a.name.parts);
            if (std.ascii.eqlIgnoreCase(name, "bound")) {
                if (result == .sequence and result.sequence.bound == null) {
                    if (extractU64Param(&a.params)) |n| {
                        result.sequence.bound = n;
                    }
                }
            } else if (std.ascii.eqlIgnoreCase(name, "max")) {
                switch (result) {
                    .string => |existing| if (existing == null) {
                        if (extractU64Param(&a.params)) |n| result = .{ .string = n };
                    },
                    .wstring => |existing| if (existing == null) {
                        if (extractU64Param(&a.params)) |n| result = .{ .wstring = n };
                    },
                    else => {},
                }
            }
        }
        return result;
    }

    /// The value of a `@default` that names a constant, looked up from
    /// `scope` as IDL resolves names; null when it names anything else.
    fn resolveDefaultConstant(self: *Builder, params: *const ast.AnnotationApplParams, scope: *const Scope) !?ir.AnnotationParamValue {
        const expr: *const ast.ConstExpr = switch (params.*) {
            .none => return null,
            .positional => |*e| e,
            .named => |named| blk: {
                for (named) |*p| {
                    if (std.ascii.eqlIgnoreCase(p.name, "value")) break :blk &p.value;
                }
                return null;
            },
        };
        if (expr.* != .scoped_name) return null;
        var diagnostics: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
        // Anything but a constant (an enumerator, say) is not one to resolve.
        const value = const_eval.evaluate(expr, scope, self.alloc, &diagnostics) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else null;
        return try self.constParam(value);
    }

    fn constParam(self: *Builder, value: scope_mod.ConstValue) !ir.AnnotationParamValue {
        return switch (value) {
            .enumerator => |name| .{ .scoped_name = try self.alloc.dupe(u8, name) },
            .integer => |v| .{ .integer = v },
            .float => |v| .{ .float = v },
            .long_float => |v| .{ .long_float = v },
            .fixed_pt => |v| .{ .fixed_pt = try self.alloc.dupe(u8, v) },
            .boolean => |v| .{ .boolean = v },
            .character => |v| .{ .character = v },
            .wide_character => |v| .{ .wide_character = v },
            .string => |v| .{ .string = try self.alloc.dupe(u8, v) },
            .wide_string => |v| .{ .wide_string = try self.alloc.dupe(u32, v) },
        };
    }

    fn interpretMemberAnnotations(self: *Builder, annotations: []const ast.AnnotationAppl, scope: *const Scope, type_ref: ir.TypeRef) !ir.MemberAnnotations {
        var result = ir.MemberAnnotations{};
        var raw: std.ArrayListUnmanaged(ir.RawAnnotation) = .empty;
        for (annotations) |*a| {
            const name = simpleName(a.name.parts);
            if (std.ascii.eqlIgnoreCase(name, "key")) {
                result.is_key = try self.boolAnnotation(&a.params, scope);
            } else if (std.ascii.eqlIgnoreCase(name, "optional")) {
                result.is_optional = try self.boolAnnotation(&a.params, scope);
            } else if (std.ascii.eqlIgnoreCase(name, "external")) {
                result.is_external = try self.boolAnnotation(&a.params, scope);
            } else if (std.ascii.eqlIgnoreCase(name, "must_understand")) {
                result.must_understand = try self.boolAnnotation(&a.params, scope);
            } else if (std.ascii.eqlIgnoreCase(name, "id")) {
                if (result.id != null) return error.DuplicateMemberIdAnnotation;
                const expr = try annotationValueExpr(&a.params);
                const value = self.evalConstAsU64(expr, scope) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return error.InvalidMemberId,
                };
                if (value > std.math.maxInt(u32)) return error.InvalidMemberId;
                result.id = @intCast(value);
            } else if (std.ascii.eqlIgnoreCase(name, "hashid")) {
                if (result.hash_id != null) return error.DuplicateHashIdAnnotation;
                if (a.params == .none) {
                    result.hash_id = "";
                } else {
                    const expr = try annotationValueExpr(&a.params);
                    var diagnostics: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
                    const value = try const_eval.evaluate(expr, scope, self.alloc, &diagnostics);
                    result.hash_id = switch (value) {
                        .string => |text| try self.alloc.dupe(u8, text),
                        else => return error.InvalidHashId,
                    };
                }
                try raw.append(self.alloc, .{ .name = try self.alloc.dupe(u8, name), .span = a.span, .params = try extractAnnotationParams(self.alloc, &a.params) });
            } else if (std.ascii.eqlIgnoreCase(name, "try_construct")) {
                result.try_construct = try tryConstructParam(&a.params);
                // Kept raw too, as plugins have always seen it.
                try raw.append(self.alloc, .{ .name = try self.alloc.dupe(u8, name), .span = a.span, .params = try extractAnnotationParams(self.alloc, &a.params) });
            } else if (std.ascii.eqlIgnoreCase(name, "pl_repeated")) {
                result.is_pl_repeated = true;
            } else if (std.ascii.eqlIgnoreCase(name, "default")) {
                result.default_value = try extractDefaultParam(self.alloc, &a.params, scope, type_ref);
                result.default_constant = try self.resolveDefaultConstant(&a.params, scope);
                if (ir.resolveAlias(type_ref) == .base and ir.resolveAlias(type_ref).base == .long_double) {
                    result.default_value = widenBinary128Default(result.default_value);
                    result.default_constant = widenBinary128Default(result.default_constant);
                }
                if (result.default_constant) |value| {
                    if (value == .long_float) result.default_value = value;
                }
            } else if (std.ascii.eqlIgnoreCase(name, "bound") or
                (std.ascii.eqlIgnoreCase(name, "max") and (type_ref == .string or type_ref == .wstring)))
            {
                // Pre-interpreted via applyBoundAnnotations; consumed here so
                // backends do not see @bound/@max in the raw annotation list.
                // On any other type @max is the range maximum and stays raw.
            } else {
                try raw.append(self.alloc, .{
                    .name = try self.alloc.dupe(u8, name),
                    .span = a.span,
                    .params = if (isValueAnnotation(name)) try self.evaluatedParams(&a.params, scope) else try extractAnnotationParams(self.alloc, &a.params),
                });
            }
        }
        if (result.id != null and result.hash_id != null) return error.ConflictingMemberIdAnnotations;
        // XTypes 1.3 7.2.2.4.4.4.8: key members shall never be optional.
        if (result.is_key and result.is_optional) return error.OptionalKeyMember;
        if (result.try_construct == .trim and !trimmable(type_ref)) return error.TryConstructTrimUnsupported;
        result.raw = try raw.toOwnedSlice(self.alloc);
        return result;
    }

    /// A copy of `tr` with its own nested element, key and value TypeRefs, so
    /// each declarator of `sequence<sequence<T>> a, b;` is a distinct anonymous
    /// type position (XTypes identifies anonymous types by position).
    fn cloneTypeRef(self: *Builder, tr: ir.TypeRef) std.mem.Allocator.Error!ir.TypeRef {
        return switch (tr) {
            .sequence => |sq| blk: {
                var copy = sq;
                copy.element = try self.cloneTypeRefPtr(sq.element);
                break :blk .{ .sequence = copy };
            },
            .map => |m| blk: {
                var copy = m;
                copy.key = try self.cloneTypeRefPtr(m.key);
                copy.value = try self.cloneTypeRefPtr(m.value);
                break :blk .{ .map = copy };
            },
            .base, .named, .string, .wstring, .fixed_pt => tr,
        };
    }

    fn cloneTypeRefPtr(self: *Builder, tr: *const ir.TypeRef) std.mem.Allocator.Error!*const ir.TypeRef {
        const p = try self.alloc.create(ir.TypeRef);
        p.* = try self.cloneTypeRef(tr.*);
        return p;
    }

    /// The parameters of `@min` / `@max` / `@range` / `@unit` with constant
    /// expressions evaluated (`@range(min=-1.5, max=LIMIT)`), so TypeObjects
    /// carry their values; anything that does not evaluate stays as written.
    fn evaluatedParams(self: *Builder, params: *const ast.AnnotationApplParams, scope: *const Scope) ![]const ir.AnnotationParam {
        switch (params.*) {
            .none => return &.{},
            .positional => |*e| {
                const val = try self.evaluatedParam(e, scope) orelse return &.{};
                const result = try self.alloc.alloc(ir.AnnotationParam, 1);
                result[0] = .{ .name = null, .value = val };
                return result;
            },
            .named => |named_params| {
                var list: std.ArrayListUnmanaged(ir.AnnotationParam) = .empty;
                for (named_params) |*np| {
                    const val = try self.evaluatedParam(&np.value, scope) orelse continue;
                    try list.append(self.alloc, .{ .name = try self.alloc.dupe(u8, np.name), .value = val });
                }
                return list.toOwnedSlice(self.alloc);
            },
        }
    }

    fn evaluatedParam(self: *Builder, expr: *const ast.ConstExpr, scope: *const Scope) !?ir.AnnotationParamValue {
        if (expr.* != .literal) {
            var diagnostics: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
            if (const_eval.evaluate(expr, scope, self.alloc, &diagnostics)) |value| {
                return try self.constParam(value);
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        return extractAnnotationParamValue(self.alloc, expr);
    }

    /// A boolean annotation's value: TRUE when it has none, as `@key`.
    fn boolAnnotation(self: *Builder, params: *const ast.AnnotationApplParams, scope: *const Scope) !bool {
        if (params.* == .none) return true;
        const expr = try annotationValueExpr(params);
        var tmp: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
        const cv = const_eval.evaluate(expr, scope, self.alloc, &tmp) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidAnnotationValue;
        return switch (cv) {
            .boolean => |b| b,
            else => error.InvalidAnnotationValue,
        };
    }

    /// A `@bit_bound`'s value: any constant expression, as for `@position`.
    /// Null when it is missing or not a positive `unsigned short`; the
    /// analyzer reports a bitmask's.
    fn bitBound(self: *Builder, a: *const ast.AnnotationAppl, scope: *const Scope) !?u16 {
        const expr = ast.annotationValue(a) orelse return null;
        var tmp: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
        const value = const_eval.evaluate(expr, scope, self.alloc, &tmp) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else null;
        if (value != .integer or value.integer < 1) return null;
        return std.math.cast(u16, value.integer);
    }

    fn interpretEnumAnnotations(self: *Builder, annotations: []const ast.AnnotationAppl, scope: *const Scope) !ir.EnumAnnotations {
        var result = ir.EnumAnnotations{};
        var raw: std.ArrayListUnmanaged(ir.RawAnnotation) = .empty;
        for (annotations) |*a| {
            const name = simpleName(a.name.parts);
            if (std.ascii.eqlIgnoreCase(name, "bit_bound")) {
                result.bit_bound = try self.bitBound(a, scope);
            } else if (std.ascii.eqlIgnoreCase(name, "final")) {
                result.extensibility = .final;
            } else if (std.ascii.eqlIgnoreCase(name, "appendable")) {
                result.extensibility = .appendable;
            } else if (std.ascii.eqlIgnoreCase(name, "mutable")) {
                result.extensibility = .mutable;
            } else if (std.ascii.eqlIgnoreCase(name, "extensibility")) {
                if (parseExtensibilityParam(&a.params)) |ext| result.extensibility = ext;
            } else {
                try raw.append(self.alloc, .{
                    .name = try self.alloc.dupe(u8, name),
                    .span = a.span,
                    .params = try extractAnnotationParams(self.alloc, &a.params),
                });
            }
        }
        result.raw = try raw.toOwnedSlice(self.alloc);
        return result;
    }

    /// Convert ALL annotations to raw (for types that have no pre-interpreted fields:
    /// typedef, native, exception, const, operation, parameter, attribute, bitset).
    /// `@retired_result(expr)` and `@success_result(expr)` on a typedef:
    /// evaluates `expr` in the typedef's own scope, so a scoped or imported
    /// constant names exactly the constant IDL scoping rules give it, and
    /// stores the result as the annotation's integer parameter
    /// (`ir.retiredResult` and `ir.successResult` read it). A non-integer
    /// value is an error.
    fn resolveResultAnnotations(
        self: *Builder,
        raw: []const ir.RawAnnotation,
        annotations: []const ast.AnnotationAppl,
        scope: *const Scope,
    ) !void {
        for (raw, annotations) |*r, *a| {
            const invalid: anyerror = if (std.mem.eql(u8, r.name, "retired_result"))
                error.InvalidRetiredResult
            else if (std.mem.eql(u8, r.name, "success_result"))
                error.InvalidSuccessResult
            else
                continue;
            const expr: *const ast.ConstExpr = switch (a.params) {
                .positional => |*e| e,
                else => return invalid,
            };
            var tmp: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
            const cv = try const_eval.evaluate(expr, scope, self.alloc, &tmp);
            const v = switch (cv) {
                .integer => |i| i,
                else => return invalid,
            };
            const params = try self.alloc.alloc(ir.AnnotationParam, 1);
            params[0] = .{ .name = null, .value = .{ .integer = v } };
            @constCast(r).params = params;
        }
    }

    /// `extractRaw` with the value annotations' constant expressions evaluated.
    fn extractRawEvaluated(self: *Builder, annotations: []const ast.AnnotationAppl, scope: *const Scope) ![]const ir.RawAnnotation {
        if (annotations.len == 0) return &.{};
        var list: std.ArrayListUnmanaged(ir.RawAnnotation) = .empty;
        for (annotations) |*a| {
            const name = simpleName(a.name.parts);
            try list.append(self.alloc, .{
                .name = try self.alloc.dupe(u8, name),
                .span = a.span,
                .params = if (isValueAnnotation(name)) try self.evaluatedParams(&a.params, scope) else try extractAnnotationParams(self.alloc, &a.params),
            });
        }
        return list.toOwnedSlice(self.alloc);
    }

    fn extractRaw(self: *Builder, annotations: []const ast.AnnotationAppl) ![]const ir.RawAnnotation {
        if (annotations.len == 0) return &.{};
        var list: std.ArrayListUnmanaged(ir.RawAnnotation) = .empty;
        for (annotations) |*a| {
            try list.append(self.alloc, .{
                .name = try self.alloc.dupe(u8, simpleName(a.name.parts)),
                .span = a.span,
                .params = try extractAnnotationParams(self.alloc, &a.params),
            });
        }
        return list.toOwnedSlice(self.alloc);
    }

    // ── Finalisation ──────────────────────────────────────────────────────────

    fn recordModuleAnnotations(self: *Builder, module: *ir.Module, annotations: []const ast.AnnotationAppl) !void {
        var seen_autoid = false;
        for (annotations) |*a| {
            if (!std.ascii.eqlIgnoreCase(simpleName(a.name.parts), "autoid")) continue;
            if (seen_autoid) return error.DuplicateAutoIdAnnotation;
            seen_autoid = true;
            const mode = try parseAutoId(&a.params);
            if (module.autoid) |existing| {
                if (mode != existing) return error.ConflictingModuleAutoId;
            }
            module.autoid = mode;
        }
        const raw = try self.extractRaw(annotations);
        if (raw.len != 0) module.raw = try std.mem.concat(self.alloc, ir.RawAnnotation, &.{ module.raw, raw });
    }

    fn normalizeMemberIds(self: *Builder) !void {
        var resolver = @import("member_ids.zig").Resolver{ .alloc = self.alloc };
        defer resolver.deinit();
        var modules = self.module_entries.iterator();
        while (modules.next()) |entry| if (entry.value_ptr.module.autoid) |mode| {
            try resolver.module_modes.put(self.alloc, entry.key_ptr.*, mode);
        };
        var types = self.type_map.valueIterator();
        while (types.next()) |td| switch (td.*) {
            .struct_ => |s| try resolver.structure(s),
            .exception => |e| try resolver.structure(e.as_struct),
            .union_ => |u| try resolver.unionType(u),
            else => {},
        };
    }

    fn finalizeModuleItems(self: *Builder) !void {
        var it = self.module_entries.iterator();
        while (it.next()) |entry| {
            const me = entry.value_ptr;
            me.module.items = try me.items.toOwnedSlice(self.alloc);
        }
    }

    // ── Utility helpers ───────────────────────────────────────────────────────

    /// Look up the `ir.TypeDecl` for `qname` in `type_map`.
    fn lookupByQname(self: *const Builder, qname: []const u8) anyerror!ir.TypeDecl {
        var buf: [512]u8 = undefined;
        if (qname.len > buf.len) return error.NameTooLong;
        const lkey = lowerInto(buf[0..qname.len], qname);
        return self.type_map.get(lkey) orelse error.UnregisteredType;
    }

    fn extractDimensions(self: *Builder, decl: *const ast.Declarator, scope: *const Scope) ![]const u64 {
        switch (decl.*) {
            .simple => return &.{},
            .array => |*a| {
                var dims: std.ArrayListUnmanaged(u64) = .empty;
                for (a.sizes) |*s| {
                    try dims.append(self.alloc, try self.evalConstAsU64(s.size, scope));
                }
                return dims.toOwnedSlice(self.alloc);
            },
        }
    }

    fn evalConstAsU64(self: *Builder, expr: *const ast.ConstExpr, scope: *const Scope) !u64 {
        var tmp: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
        const cv = try const_eval.evaluate(expr, scope, self.alloc, &tmp);
        return switch (cv) {
            .integer => |v| if (v < 0) error.NegativeSize else std.math.cast(u64, v) orelse error.SizeOverflow,
            else => error.NotAnInteger,
        };
    }

    fn copyConstValue(self: *Builder, cv: scope_mod.ConstValue) !scope_mod.ConstValue {
        return switch (cv) {
            .enumerator => |name| .{ .enumerator = try self.alloc.dupe(u8, name) },
            .fixed_pt => |s| .{ .fixed_pt = try self.alloc.dupe(u8, s) },
            .string => |s| .{ .string = try self.alloc.dupe(u8, s) },
            .wide_string => |s| .{ .wide_string = try self.alloc.dupe(u32, s) },
            else => cv,
        };
    }
};

// ── Pure helper functions (no `self`) ─────────────────────────────────────────

fn qualifyName(alloc: std.mem.Allocator, parent: []const u8, child: []const u8) ![]const u8 {
    if (parent.len == 0) return alloc.dupe(u8, child);
    return std.fmt.allocPrint(alloc, "{s}::{s}", .{ parent, child });
}

fn toLower(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    const buf = try alloc.alloc(u8, s.len);
    for (s, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf;
}

/// Lowercase `s` into `dst[0..s.len]`.  Caller ensures dst is large enough.
fn lowerInto(dst: []u8, s: []const u8) []u8 {
    std.debug.assert(dst.len >= s.len);
    for (s, 0..) |c, i| dst[i] = std.ascii.toLower(c);
    return dst[0..s.len];
}

/// Build lowercase key `"prefix::parts[0]::…"` into `buf`.
fn buildLowerKey(buf: []u8, prefix: []const u8, parts: []const []const u8) ![]const u8 {
    var pos: usize = 0;
    if (prefix.len > 0) {
        if (pos + prefix.len > buf.len) return error.BufferTooSmall;
        for (prefix, 0..) |c, i| buf[pos + i] = std.ascii.toLower(c);
        pos += prefix.len;
        if (pos + 2 > buf.len) return error.BufferTooSmall;
        buf[pos] = ':';
        buf[pos + 1] = ':';
        pos += 2;
    }
    for (parts, 0..) |part, pi| {
        if (pi > 0) {
            if (pos + 2 > buf.len) return error.BufferTooSmall;
            buf[pos] = ':';
            buf[pos + 1] = ':';
            pos += 2;
        }
        if (pos + part.len > buf.len) return error.BufferTooSmall;
        for (part, 0..) |c, i| buf[pos + i] = std.ascii.toLower(c);
        pos += part.len;
    }
    return buf[0..pos];
}

fn simpleName(parts: []const []const u8) []const u8 {
    return if (parts.len > 0) parts[parts.len - 1] else "";
}

fn declaratorName(d: *const ast.Declarator) []const u8 {
    return switch (d.*) {
        .simple => |s| s.name,
        .array => |a| a.name,
    };
}

/// The kind a `@try_construct` names; the bare form is USE_DEFAULT, the
/// annotation's default (XTypes 1.3 §7.3.1.2.1.12).
fn tryConstructParam(params: *const ast.AnnotationApplParams) !ir.TryConstruct {
    const expr: *const ast.ConstExpr = switch (params.*) {
        .none => return .use_default,
        .positional => |*e| e,
        .named => |named| blk: {
            for (named) |*p| {
                if (std.ascii.eqlIgnoreCase(p.name, "value")) break :blk &p.value;
            }
            return .use_default;
        },
    };
    const text = switch (expr.*) {
        .scoped_name => |*sn| simpleName(sn.parts),
        .literal => |*lit| switch (lit.value) {
            .string => |s| s,
            else => return error.InvalidTryConstruct,
        },
        else => return error.InvalidTryConstruct,
    };
    if (std.ascii.eqlIgnoreCase(text, "DISCARD")) return .discard;
    if (std.ascii.eqlIgnoreCase(text, "USE_DEFAULT")) return .use_default;
    if (std.ascii.eqlIgnoreCase(text, "TRIM")) return .trim;
    return error.InvalidTryConstruct;
}

/// TRIM applies only to strings, sequences and maps (Table 11); elsewhere
/// it is unspecified, so zidl rejects it.
fn trimmable(tr: ir.TypeRef) bool {
    return switch (ir.resolveAlias(tr)) {
        .string, .wstring, .sequence, .map => true,
        else => false,
    };
}

/// The `@try_construct` of a sequence element or a map key or value, the
/// only annotation these take.
fn elementTryConstruct(annotations: []const ast.AnnotationAppl, element: ir.TypeRef) !ir.TryConstruct {
    var kind: ir.TryConstruct = .discard;
    for (annotations) |*a| {
        if (!std.ascii.eqlIgnoreCase(simpleName(a.name.parts), "try_construct")) return error.UnsupportedElementAnnotation;
        kind = try tryConstructParam(&a.params);
    }
    if (kind == .trim and !trimmable(element)) return error.TryConstructTrimUnsupported;
    return kind;
}

/// The `@try_construct` of a union discriminator. A key discriminator
/// (`switch (@key E)`) is not supported yet.
fn discriminantTryConstruct(annotations: []const ast.AnnotationAppl) !ir.TryConstruct {
    var kind: ir.TryConstruct = .discard;
    for (annotations) |*a| {
        const name = simpleName(a.name.parts);
        if (std.ascii.eqlIgnoreCase(name, "key")) return error.UnsupportedKeyDiscriminator;
        if (!std.ascii.eqlIgnoreCase(name, "try_construct")) return error.UnsupportedDiscriminatorAnnotation;
        kind = try tryConstructParam(&a.params);
    }
    // A discriminator is an integer or enum, which can't be trimmed.
    if (kind == .trim) return error.TryConstructTrimUnsupported;
    return kind;
}

fn parseExtensibilityParam(params: *const ast.AnnotationApplParams) ?ir.Extensibility {
    const expr: *const ast.ConstExpr = switch (params.*) {
        .none => return null,
        .positional => |*e| e,
        .named => |named| blk: {
            for (named) |*p| {
                if (std.ascii.eqlIgnoreCase(p.name, "value")) break :blk &p.value;
            }
            return null;
        },
    };
    switch (expr.*) {
        .scoped_name => |*sn| {
            const last = simpleName(sn.parts);
            if (std.ascii.eqlIgnoreCase(last, "FINAL")) return .final;
            if (std.ascii.eqlIgnoreCase(last, "APPENDABLE")) return .appendable;
            if (std.ascii.eqlIgnoreCase(last, "MUTABLE")) return .mutable;
        },
        .literal => |*lit| switch (lit.value) {
            .string => |s| {
                if (std.ascii.eqlIgnoreCase(s, "FINAL")) return .final;
                if (std.ascii.eqlIgnoreCase(s, "APPENDABLE")) return .appendable;
                if (std.ascii.eqlIgnoreCase(s, "MUTABLE")) return .mutable;
            },
            else => {},
        },
        else => {},
    }
    return null;
}

fn annotationValueExpr(params: *const ast.AnnotationApplParams) !*const ast.ConstExpr {
    return switch (params.*) {
        .none => error.MissingAnnotationValue,
        .positional => |*expr| expr,
        .named => |named| if (named.len == 1 and std.ascii.eqlIgnoreCase(named[0].name, "value")) &named[0].value else error.InvalidAnnotationValue,
    };
}

fn parseAutoId(params: *const ast.AnnotationApplParams) !ir.AutoId {
    if (params.* == .none) return .hash; // IDL 4.2 @autoid's member default.
    const expr = try annotationValueExpr(params);
    const name = switch (expr.*) {
        .scoped_name => |sn| simpleName(sn.parts),
        else => return error.InvalidAutoId,
    };
    if (std.ascii.eqlIgnoreCase(name, "HASH")) return .hash;
    if (std.ascii.eqlIgnoreCase(name, "SEQUENTIAL")) return .sequential;
    return error.InvalidAutoId;
}

fn extractU64Param(params: *const ast.AnnotationApplParams) ?u64 {
    const expr: *const ast.ConstExpr = switch (params.*) {
        .none => return null,
        .positional => |*e| e,
        .named => |named| blk: {
            for (named) |*p| {
                if (std.ascii.eqlIgnoreCase(p.name, "value")) break :blk &p.value;
            }
            return null;
        },
    };
    switch (expr.*) {
        .literal => |*lit| switch (lit.value) {
            .integer => |v| {
                if (v > 0) return std.math.cast(u64, v);
            },
            else => {},
        },
        else => {},
    }
    return null;
}

/// Extract the value from a `@default(V)` annotation parameter.
/// Accepts both positional (`@default(7400)`) and named (`@default(value=7400)`) forms.
fn extractDefaultParam(
    alloc: std.mem.Allocator,
    params: *const ast.AnnotationApplParams,
    scope: *const Scope,
    type_ref: ir.TypeRef,
) !?ir.AnnotationParamValue {
    const expr: *const ast.ConstExpr = switch (params.*) {
        .none => return null,
        .positional => |*e| e,
        .named => |named| blk: {
            for (named) |*p| {
                if (std.ascii.eqlIgnoreCase(p.name, "value")) break :blk &p.value;
            }
            return null;
        },
    };
    const resolved = ir.resolveAlias(type_ref);
    if (resolved == .base and resolved.base == .long_double and isFloatingLiteral(expr)) {
        var diagnostics: std.ArrayListUnmanaged(error_mod.Diagnostic) = .empty;
        const value = try const_eval.evaluateForType(expr, scope, alloc, &diagnostics, .long_double);
        return .{ .long_float = value.long_float };
    }
    return extractAnnotationParamValue(alloc, expr);
}

fn widenBinary128Default(value: ?ir.AnnotationParamValue) ?ir.AnnotationParamValue {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| .{ .long_float = @floatFromInt(i) },
        .float => |f| .{ .long_float = f },
        else => v,
    };
}

fn isFloatingLiteral(expr: *const ast.ConstExpr) bool {
    return switch (expr.*) {
        .literal => |lit| lit.value == .floating_pt,
        .unary => |unary| unary.op != .bitwise_not and isFloatingLiteral(unary.operand),
        else => false,
    };
}

/// Extract a single annotation parameter value from an AST const expression.
/// Returns null for complex expressions (arithmetic, etc.) that can't be
/// represented directly — those are uncommon in annotation params.
fn extractAnnotationParamValue(
    alloc: std.mem.Allocator,
    expr: *const ast.ConstExpr,
) !?ir.AnnotationParamValue {
    return switch (expr.*) {
        .literal => |lit| switch (lit.value) {
            .integer => |v| .{ .integer = v },
            .floating_pt => |v| .{ .float = std.fmt.parseFloat(f64, v) catch return null },
            .fixed_pt => |v| .{ .fixed_pt = try alloc.dupe(u8, v) },
            .character => |v| .{ .character = v },
            .wide_character => |v| .{ .wide_character = v },
            .boolean => |v| .{ .boolean = v },
            .string => |v| .{ .string = try alloc.dupe(u8, v) },
            .wide_string => |v| .{ .wide_string = try alloc.dupe(u32, v) },
        },
        .unary => |unary| blk: {
            if (unary.op != .negate or unary.operand.* != .literal) break :blk null;
            const literal = unary.operand.literal.value;
            if (literal != .integer or literal.integer > -@as(i128, std.math.minInt(i64))) break :blk null;
            break :blk .{ .integer = -literal.integer };
        },
        .scoped_name => |sn| .{ .scoped_name = try alloc.dupe(u8, simpleName(sn.parts)) },
        else => null,
    };
}

/// Built-in annotations whose parameters are values a TypeObject records.
fn isValueAnnotation(name: []const u8) bool {
    inline for (.{ "min", "max", "range", "unit" }) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return true;
    }
    return false;
}

/// Convert `ast.AnnotationApplParams` into `[]const ir.AnnotationParam`.
fn extractAnnotationParams(
    alloc: std.mem.Allocator,
    params: *const ast.AnnotationApplParams,
) ![]const ir.AnnotationParam {
    switch (params.*) {
        .none => return &.{},
        .positional => |*e| {
            const val = try extractAnnotationParamValue(alloc, e) orelse return &.{};
            const result = try alloc.alloc(ir.AnnotationParam, 1);
            result[0] = .{ .name = null, .value = val };
            return result;
        },
        .named => |named_params| {
            var list: std.ArrayListUnmanaged(ir.AnnotationParam) = .empty;
            for (named_params) |*np| {
                const val = try extractAnnotationParamValue(alloc, &np.value) orelse continue;
                try list.append(alloc, .{
                    .name = try alloc.dupe(u8, np.name),
                    .value = val,
                });
            }
            return list.toOwnedSlice(alloc);
        },
    }
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;
const parser_mod = @import("../parser.zig");
const semantic_mod = @import("../semantic/root.zig");

test "builder: @try_construct on members, elements, keys, values and discriminators" {
    var spec = try testBuild(
        \\enum E { A, B };
        \\struct S {
        \\    @try_construct long a;
        \\    @try_construct(TRIM) string<4> s;
        \\    sequence<@try_construct(TRIM) string<4>, 10> seq;
        \\    map<@try_construct(DISCARD) string, @try_construct(USE_DEFAULT) E> m;
        \\    long plain;
        \\};
        \\union U switch (@try_construct E) { case A: @try_construct(TRIM) sequence<long, 2> v; };
    );
    defer spec.deinit();
    const members = spec.items[1].type_decl.struct_.members;
    try testing.expectEqual(ir.TryConstruct.use_default, members[0].annotations.try_construct);
    try testing.expectEqual(ir.TryConstruct.trim, members[1].annotations.try_construct);
    try testing.expectEqual(ir.TryConstruct.trim, members[2].type_ref.sequence.element_try_construct);
    try testing.expectEqual(ir.TryConstruct.discard, members[3].type_ref.map.key_try_construct);
    try testing.expectEqual(ir.TryConstruct.use_default, members[3].type_ref.map.value_try_construct);
    try testing.expectEqual(ir.TryConstruct.discard, members[4].annotations.try_construct);
    const u = spec.items[2].type_decl.union_;
    try testing.expectEqual(ir.TryConstruct.use_default, u.discriminant_try_construct);
    try testing.expectEqual(ir.TryConstruct.trim, u.cases[0].annotations.try_construct);
}

test "builder: @try_construct(TRIM) only on strings, sequences and maps; other placements rejected" {
    try testing.expectError(error.TryConstructTrimUnsupported, testBuild("struct S { @try_construct(TRIM) long a; };"));
    try testing.expectError(error.TryConstructTrimUnsupported, testBuild("struct S { @try_construct(TRIM) string<4> a[2]; };"));
    try testing.expectError(error.TryConstructTrimUnsupported, testBuild("struct S { sequence<@try_construct(TRIM) long> a; };"));
    try testing.expectError(error.TryConstructTrimUnsupported, testBuild("enum E { A }; union U switch (@try_construct(TRIM) E) { case A: long x; };"));
    try testing.expectError(error.InvalidTryConstruct, testBuild("struct S { @try_construct(KEEP) long a; };"));
    try testing.expectError(error.UnsupportedElementAnnotation, testBuild("struct S { sequence<@key long> a; };"));
    try testing.expectError(error.UnsupportedKeyDiscriminator, testBuild("union U switch (@key long) { case 1: long x; };"));
    try testing.expectError(error.UnsupportedDiscriminatorAnnotation, testBuild("union U switch (@optional long) { case 1: long x; };"));
    // A typedef of a string can be trimmed.
    var spec = try testBuild("typedef string<4> S4; struct S { @try_construct(TRIM) S4 a; };");
    spec.deinit();
}

/// Parse `source`, run semantic analysis, build and return the IR Spec.
fn testBuild(source: []const u8) !ir.Spec {
    var ast_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer ast_arena.deinit();

    var p = parser_mod.Parser.init(source, ast_arena.allocator());
    const spec = try p.parseSpecification();

    var az = try semantic_mod.Analyzer.init(testing.allocator);
    defer az.deinit();
    try az.analyze(&spec);

    return build(testing.allocator, &spec, az.global_scope, &.{});
}

/// Like `testBuild`, but `derived_source` gets `base_source` preloaded as an
/// imported scope first — mirrors main.zig's real `import "file.idl";`
/// pipeline (two independent Analyzers, the importer's scope preloaded with
/// the imported one's symbols) rather than two modules in one source string.
/// Uses `buildWithImportedUnits` so cross-module base members are filled in,
/// not left as empty Pass-1 skeletons.
fn testBuildWithImport(base_source: []const u8, derived_source: []const u8) !ir.Spec {
    var base_ast_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer base_ast_arena.deinit();
    var base_p = parser_mod.Parser.init(base_source, base_ast_arena.allocator());
    const base_spec = try base_p.parseSpecification();

    var base_az = try semantic_mod.Analyzer.init(testing.allocator);
    defer base_az.deinit();
    try base_az.analyze(&base_spec);

    var derived_ast_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer derived_ast_arena.deinit();
    var derived_p = parser_mod.Parser.init(derived_source, derived_ast_arena.allocator());
    const derived_spec = try derived_p.parseSpecification();

    var derived_az = try semantic_mod.Analyzer.init(testing.allocator);
    defer derived_az.deinit();
    try derived_az.preloadScope(base_az.global_scope);
    try derived_az.analyze(&derived_spec);

    return buildWithImportedUnits(
        testing.allocator,
        &derived_spec,
        derived_az.global_scope,
        &.{},
        &.{.{ .ast_spec = &base_spec, .scope = base_az.global_scope }},
        &.{},
        false,
    );
}

fn findTypedef(items: []const ir.ModuleItem, name: []const u8) ?ir.TypeRef {
    for (items) |item| switch (item) {
        .type_decl => |td| switch (td) {
            .typedef => |t| if (std.mem.eql(u8, t.name, name)) return .{ .named = .{ .typedef = t } },
            else => {},
        },
        .module => |m| if (findTypedef(m.items, name)) |tr| return tr,
        .const_ => {},
    };
    return null;
}

test "builder: @retired_result resolves its constant by IDL scoping, through typedefs" {
    var ir_spec = try testBuild(
        \\module B { const long DELETED = 7; };
        \\module A {
        \\    const long DELETED = 9;
        \\    @retired_result(DELETED) typedef long Code;
        \\    typedef Code Alias;
        \\    @retired_result(B::DELETED) typedef long Other;
        \\    @retired_result(4) typedef long Literal;
        \\    typedef long Plain;
        \\};
    );
    defer ir_spec.deinit();
    // An unqualified name is A's own constant; a scoped one is exactly the
    // constant it names.
    try testing.expectEqual(@as(?i64, 9), ir.retiredResult(findTypedef(ir_spec.items, "Code").?));
    try testing.expectEqual(@as(?i64, 9), ir.retiredResult(findTypedef(ir_spec.items, "Alias").?));
    try testing.expectEqual(@as(?i64, 7), ir.retiredResult(findTypedef(ir_spec.items, "Other").?));
    try testing.expectEqual(@as(?i64, 4), ir.retiredResult(findTypedef(ir_spec.items, "Literal").?));
    try testing.expectEqual(@as(?i64, null), ir.retiredResult(findTypedef(ir_spec.items, "Plain").?));
    try testing.expectEqual(@as(?i64, null), ir.retiredResult(.{ .base = .long }));
}

test "builder: @success_result resolves its constant like @retired_result" {
    var ir_spec = try testBuild(
        \\module A {
        \\    const long OK = 0;
        \\    const long DELETED = 9;
        \\    @retired_result(DELETED) @success_result(OK) typedef long Code;
        \\    typedef Code Alias;
        \\    @success_result(1) typedef long Literal;
        \\    @retired_result(DELETED) typedef long RetiredOnly;
        \\};
    );
    defer ir_spec.deinit();
    try testing.expectEqual(@as(?i64, 0), ir.successResult(findTypedef(ir_spec.items, "Code").?));
    try testing.expectEqual(@as(?i64, 9), ir.retiredResult(findTypedef(ir_spec.items, "Code").?));
    try testing.expectEqual(@as(?i64, 0), ir.successResult(findTypedef(ir_spec.items, "Alias").?));
    try testing.expectEqual(@as(?i64, 1), ir.successResult(findTypedef(ir_spec.items, "Literal").?));
    try testing.expectEqual(@as(?i64, null), ir.successResult(findTypedef(ir_spec.items, "RetiredOnly").?));
    try testing.expectEqual(@as(?i64, null), ir.successResult(.{ .base = .long }));
}

test "builder: @retired_result on an imported typedef keeps its value" {
    var ir_spec = try testBuildWithImport(
        \\module Base {
        \\    @retired_result(DELETED) typedef long Code;
        \\    const Code DELETED = 9;
        \\};
    ,
        \\module Ext { interface Thing { Base::Code reset(); }; };
    );
    defer ir_spec.deinit();
    // Reached as backends reach it: through the operation's return type.
    const ext = for (ir_spec.items) |item| switch (item) {
        .module => |m| if (std.mem.eql(u8, m.name, "Ext")) break m,
        else => {},
    } else return error.TestUnexpectedResult;
    const thing = ext.items[0].type_decl.interface;
    try testing.expectEqual(@as(?i64, 9), ir.retiredResult(thing.operations[0].return_type.?));
}

test "builder: simple struct" {
    var ir_spec = try testBuild(
        \\struct Point { long x; long y; };
    );
    defer ir_spec.deinit();

    try testing.expectEqual(@as(usize, 1), ir_spec.items.len);
    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expectEqualStrings("Point", s.name);
    try testing.expectEqualStrings("Point", s.qualified_name);
    try testing.expectEqual(@as(usize, 2), s.members.len);
    try testing.expectEqualStrings("x", s.members[0].name);
    try testing.expectEqual(ir.TypeRef{ .base = .long }, s.members[0].type_ref);
    try testing.expectEqualStrings("y", s.members[1].name);
}

test "builder: struct inside module" {
    var ir_spec = try testBuild(
        \\module Sensors { struct Reading { double value; }; };
    );
    defer ir_spec.deinit();

    try testing.expectEqual(@as(usize, 1), ir_spec.items.len);
    const mod = ir_spec.items[0].module;
    try testing.expectEqualStrings("Sensors", mod.name);
    try testing.expectEqual(@as(usize, 1), mod.items.len);
    const s = mod.items[0].type_decl.struct_;
    try testing.expectEqualStrings("Reading", s.name);
    try testing.expectEqualStrings("Sensors::Reading", s.qualified_name);
}

test "builder: module re-opening" {
    var ir_spec = try testBuild(
        \\module M { struct A { long x; }; };
        \\module M { struct B { long y; }; };
    );
    defer ir_spec.deinit();

    // Module M appears exactly once at top level.
    try testing.expectEqual(@as(usize, 1), ir_spec.items.len);
    const mod = ir_spec.items[0].module;
    try testing.expectEqualStrings("M", mod.name);
    // Both structs are in M, in source order.
    try testing.expectEqual(@as(usize, 2), mod.items.len);
    try testing.expectEqualStrings("A", mod.items[0].type_decl.struct_.name);
    try testing.expectEqualStrings("B", mod.items[1].type_decl.struct_.name);
}

test "builder: typedef" {
    var ir_spec = try testBuild(
        \\typedef long MyLong;
    );
    defer ir_spec.deinit();

    try testing.expectEqual(@as(usize, 1), ir_spec.items.len);
    const td = ir_spec.items[0].type_decl.typedef;
    try testing.expectEqualStrings("MyLong", td.name);
    try testing.expectEqual(ir.TypeRef{ .base = .long }, td.type_ref);
    try testing.expectEqual(@as(usize, 0), td.dimensions.len);
}

test "builder: typedef array" {
    var ir_spec = try testBuild(
        \\typedef long Matrix[4][4];
    );
    defer ir_spec.deinit();

    const td = ir_spec.items[0].type_decl.typedef;
    try testing.expectEqualStrings("Matrix", td.name);
    try testing.expectEqual(@as(usize, 2), td.dimensions.len);
    try testing.expectEqual(@as(u64, 4), td.dimensions[0]);
    try testing.expectEqual(@as(u64, 4), td.dimensions[1]);
}

test "builder: enum" {
    var ir_spec = try testBuild(
        \\enum Color { RED, GREEN, BLUE };
    );
    defer ir_spec.deinit();

    const e = ir_spec.items[0].type_decl.enum_;
    try testing.expectEqualStrings("Color", e.name);
    try testing.expectEqual(@as(usize, 3), e.enumerators.len);
    try testing.expectEqualStrings("RED", e.enumerators[0].name);
    try testing.expectEqual(@as(u64, 0), e.enumerators[0].value);
    try testing.expectEqualStrings("GREEN", e.enumerators[1].name);
    try testing.expectEqual(@as(u64, 1), e.enumerators[1].value);
    try testing.expectEqualStrings("BLUE", e.enumerators[2].name);
    try testing.expectEqual(@as(u64, 2), e.enumerators[2].value);
}

test "builder: @key member annotation" {
    var ir_spec = try testBuild(
        \\struct Msg { @key long id; string<64> payload; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expect(s.members[0].annotations.is_key);
    try testing.expect(!s.members[1].annotations.is_key);
}

test "builder: @key and @must_understand take their boolean value; a key is must-understand on the wire" {
    var ir_spec = try testBuild(
        \\const boolean ON = TRUE;
        \\struct Msg { @key(TRUE) long a; @key(FALSE) long b; @key(ON) long c; @must_understand(FALSE) long d; @must_understand long e; long f; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[1].type_decl.struct_;
    const want = [_][2]bool{ .{ true, true }, .{ false, false }, .{ true, true }, .{ false, false }, .{ false, true }, .{ false, false } };
    for (s.members, want) |m, w| {
        try testing.expectEqual(w[0], m.annotations.is_key);
        try testing.expectEqual(w[1], m.annotations.wireMustUnderstand());
    }
    try testing.expect(!s.members[0].annotations.must_understand);
}

test "builder: @appendable type annotation" {
    var ir_spec = try testBuild(
        \\@appendable struct Foo { long x; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expectEqual(ir.Extensibility.appendable, s.annotations.extensibility);
}

test "builder: @pl_retain_unknown type annotation" {
    var ir_spec = try testBuild(
        \\@mutable @pl_retain_unknown struct Foo { @id(1) long x; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expect(s.annotations.pl_retain_unknown);
    try testing.expectEqual(ir.Extensibility.mutable, s.annotations.extensibility);

    var plain = try testBuild(
        \\@mutable struct Bar { @id(1) long x; };
    );
    defer plain.deinit();
    try testing.expect(!plain.items[0].type_decl.struct_.annotations.pl_retain_unknown);
}

test "builder: sequence member" {
    var ir_spec = try testBuild(
        \\struct Bag { sequence<long> items; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    const seq = s.members[0].type_ref.sequence;
    try testing.expectEqual(ir.TypeRef{ .base = .long }, seq.element.*);
    try testing.expectEqual(@as(?u64, null), seq.bound);
}

test "builder: cross-module type reference" {
    var ir_spec = try testBuild(
        \\module A { struct X { long v; }; };
        \\module B { typedef A::X MyX; };
    );
    defer ir_spec.deinit();

    try testing.expectEqual(@as(usize, 2), ir_spec.items.len);
    const mod_b = ir_spec.items[1].module;
    try testing.expectEqualStrings("B", mod_b.name);
    const tdef = mod_b.items[0].type_decl.typedef;
    const named = tdef.type_ref.named;
    try testing.expectEqualStrings("X", ir.typeDeclName(named));
}

test "builder: const declaration" {
    var ir_spec = try testBuild(
        \\const long MAX = 100;
    );
    defer ir_spec.deinit();

    try testing.expectEqual(@as(usize, 1), ir_spec.items.len);
    const c = ir_spec.items[0].const_;
    try testing.expectEqualStrings("MAX", c.name);
    try testing.expectEqual(scope_mod.ConstValue{ .integer = 100 }, c.value);
}

test "builder: interface with operation" {
    var ir_spec = try testBuild(
        \\interface Greeter { string greet(in string name); };
    );
    defer ir_spec.deinit();

    const iface = ir_spec.items[0].type_decl.interface;
    try testing.expectEqualStrings("Greeter", iface.name);
    try testing.expectEqual(@as(usize, 1), iface.operations.len);
    const op = iface.operations[0];
    try testing.expectEqualStrings("greet", op.name);
    try testing.expect(!op.is_oneway);
    try testing.expectEqual(@as(usize, 1), op.params.len);
    try testing.expectEqualStrings("name", op.params[0].name);
    try testing.expectEqual(ir.ParamMode.in_, op.params[0].mode);
}

test "builder: cross-module @callback interface inheritance fills base members" {
    // Regression test: an imported file's own AST/scope is only used to
    // register empty Pass-1 skeletons by default (`build`/plain `import
    // module_names` list) — `collectInterfaceMembers`-style flattening (used
    // for @callback interfaces) needs the base's *real* operations, which
    // only `buildWithImportedUnits` fills in. Without the fill pass, `base`
    // below resolves but its `.operations` stays empty, silently dropping
    // `on_a` from the flattened derived interface.
    var ir_spec = try testBuildWithImport(
        \\module Base { @callback interface Listener { void on_a(in long x); }; };
    ,
        \\module Derived { @callback interface Ex : Base::Listener { void on_b(in long y); }; };
    );
    defer ir_spec.deinit();

    const mod = ir_spec.items[0].module;
    const iface = mod.items[0].type_decl.interface;
    try testing.expectEqualStrings("Ex", iface.name);
    try testing.expectEqual(@as(usize, 1), iface.bases.len);
    const base_iface = iface.bases[0].interface;
    try testing.expectEqualStrings("Listener", base_iface.name);
    try testing.expectEqual(@as(usize, 1), base_iface.operations.len);
    try testing.expectEqualStrings("on_a", base_iface.operations[0].name);
    try testing.expectEqual(@as(usize, 1), iface.operations.len);
    try testing.expectEqualStrings("on_b", iface.operations[0].name);
}

test "builder: main file re-opening an imported module's namespace keeps its own content" {
    // Regression test: the imported-unit fill pass must not mark the shared
    // `module_entries[...].in_parent` as true (which `handleModule` does as
    // a side effect of the normal build path) — otherwise, when the main
    // file re-opens the SAME module namespace as an import (both declare
    // `module Base { ... }` here), the main file's own Pass 2 would find
    // `in_parent` already true and skip re-adding the module marker to the
    // output tree, silently dropping everything the main file itself put in
    // that module.
    var ir_spec = try testBuildWithImport(
        \\module Base { @callback interface Listener { void on_a(in long x); }; };
    ,
        \\module Base { const long MAIN_ONLY = 42; };
    );
    defer ir_spec.deinit();

    try testing.expectEqual(@as(usize, 1), ir_spec.items.len);
    const mod = ir_spec.items[0].module;
    try testing.expectEqualStrings("Base", mod.name);
    try testing.expectEqual(@as(usize, 1), mod.items.len);
    const c = mod.items[0].const_;
    try testing.expectEqualStrings("MAIN_ONLY", c.name);
}

test "builder: union with default case" {
    var ir_spec = try testBuild(
        \\union Var switch (long) { case 0: long i; default: string s; };
    );
    defer ir_spec.deinit();

    const u = ir_spec.items[0].type_decl.union_;
    try testing.expectEqualStrings("Var", u.name);
    try testing.expectEqual(ir.TypeRef{ .base = .long }, u.discriminant);
    try testing.expectEqual(@as(usize, 2), u.cases.len);
    try testing.expectEqualStrings("i", u.cases[0].name);
    try testing.expectEqualStrings("s", u.cases[1].name);
    try testing.expectEqual(ir.UnionLabel{ .default = {} }, u.cases[1].labels[0]);
}

test "builder: exception" {
    var ir_spec = try testBuild(
        \\exception BadInput { string reason; };
    );
    defer ir_spec.deinit();

    const ex = ir_spec.items[0].type_decl.exception;
    try testing.expectEqualStrings("BadInput", ex.name);
    try testing.expectEqual(@as(usize, 1), ex.members.len);
    try testing.expectEqualStrings("reason", ex.members[0].name);
}

test "builder: an exception's struct view is final, no topic, and numbers its members as a struct's" {
    var ir_spec = try testBuild(
        \\@mutable @topic exception E { @id(7) @optional long a; @optional long b; };
        \\@autoid(HASH) exception H { long x; };
    );
    defer ir_spec.deinit();
    const e = ir_spec.items[0].type_decl.exception;
    const view = e.as_struct;
    try testing.expect(view.exception and view.annotations.is_nested and !view.annotations.is_topic);
    try testing.expectEqual(ir.Extensibility.final, view.annotations.extensibility);
    try testing.expectEqual(@as(?u32, 7), view.members[0].annotations.resolved_id);
    try testing.expectEqual(@as(?u32, 8), view.members[1].annotations.resolved_id);
    const hashed = ir_spec.items[1].type_decl.exception.as_struct;
    try testing.expectEqual(@as(?u32, @import("member_ids.zig").hashId("x")), hashed.members[0].annotations.resolved_id);
    // The exception keeps what its IDL says.
    try testing.expectEqual(@as(?u32, null), e.members[0].annotations.resolved_id);
    // Its members are encoded as a struct's, so their IDs are XTypes ones.
    try testing.expectError(error.InvalidMemberId, testBuild("exception E { @id(0xffffffff) long x; };"));
    try testing.expectError(error.DuplicateMemberId, testBuild("exception E { @id(1) long a; @id(1) long b; };"));
}

test "builder: @bound annotation on sequence member" {
    var ir_spec = try testBuild(
        \\struct Msg { @bound(16) sequence<long> items; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    const seq = s.members[0].type_ref.sequence;
    try testing.expectEqual(ir.TypeRef{ .base = .long }, seq.element.*);
    try testing.expectEqual(@as(?u64, 16), seq.bound);
    // @bound must not appear in raw annotations.
    try testing.expectEqual(@as(usize, 0), s.members[0].annotations.raw.len);
}

test "builder: @bound annotation does not override inline bound" {
    var ir_spec = try testBuild(
        \\struct Msg { @bound(99) sequence<long, 8> items; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    // Inline bound (8) wins over @bound(99).
    try testing.expectEqual(@as(?u64, 8), s.members[0].type_ref.sequence.bound);
}

test "builder: @max annotation on string member" {
    var ir_spec = try testBuild(
        \\struct Msg { @max(64) string name; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expectEqual(@as(?u64, 64), s.members[0].type_ref.string);
    // @max must not appear in raw annotations.
    try testing.expectEqual(@as(usize, 0), s.members[0].annotations.raw.len);
}

test "builder: @max annotation does not override inline bound" {
    var ir_spec = try testBuild(
        \\struct Msg { @max(99) string<32> name; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    // Inline bound (32) wins over @max(99).
    try testing.expectEqual(@as(?u64, 32), s.members[0].type_ref.string);
}

test "builder: DDS corpus (no errors)" {
    var ir_spec = try testBuild(@embedFile("../test_idl/valid/dds_dcps_types.idl"));
    defer ir_spec.deinit();
    // The DDS type system should produce at least one module.
    try testing.expect(ir_spec.items.len > 0);
}

test "builder: an annotation after the case labels applies to the case" {
    // IDL 4.2 7.4.15.4.2: annotations prefix the element they annotate, so
    // `case 2: @id(7) string b;` puts @id on the case member.
    var ir_spec = try testBuild(
        \\@mutable union U switch (long) { case 1: long a; case 2: @id(7) string b; };
    );
    defer ir_spec.deinit();
    const u = ir_spec.items[0].type_decl.union_;
    try testing.expectEqual(@as(?u32, null), u.cases[0].annotations.id);
    try testing.expectEqual(@as(?u32, 7), u.cases[1].annotations.id);
}

test "builder: @max bounds strings but stays a range maximum elsewhere" {
    var ir_spec = try testBuild(
        \\struct S { @max(10) double d; @max(8) string s; };
    );
    defer ir_spec.deinit();
    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expectEqual(@as(usize, 1), s.members[0].annotations.raw.len);
    try testing.expectEqualStrings("max", s.members[0].annotations.raw[0].name);
    try testing.expectEqual(@as(?u64, 8), s.members[1].type_ref.string);
}

test "builder: the effective @autoid mode is recorded on structs and unions" {
    var ir_spec = try testBuild(
        \\@autoid(HASH) module M {
        \\  struct S { long a; };
        \\  @autoid(SEQUENTIAL) union U switch (long) { case 1: long a; };
        \\};
    );
    defer ir_spec.deinit();
    const items = ir_spec.items[0].module.items;
    try testing.expect(items[0].type_decl.struct_.annotations.autoid.? == .hash);
    try testing.expect(items[1].type_decl.union_.annotations.autoid.? == .sequential);
}

test "builder: raw annotation string param preserved" {
    // @verbatim(language="cpp") should appear in raw annotations with its
    // parameter captured so backends can filter by language.
    var ir_spec = try testBuild(
        \\@verbatim(language="cpp")
        \\struct Foo { long x; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expectEqual(@as(usize, 1), s.annotations.raw.len);
    const raw = s.annotations.raw[0];
    try testing.expectEqualStrings("verbatim", raw.name);
    try testing.expectEqual(@as(usize, 1), raw.params.len);
    try testing.expectEqualStrings("language", raw.params[0].name.?);
    try testing.expectEqualStrings("cpp", raw.params[0].value.string);
}

test "builder: raw annotation integer param preserved" {
    // @unit and similar annotations with integer params should be preserved.
    var ir_spec = try testBuild(
        \\@unit("Hz")
        \\struct Signal { long freq; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expectEqual(@as(usize, 1), s.annotations.raw.len);
    const raw = s.annotations.raw[0];
    try testing.expectEqualStrings("unit", raw.name);
    try testing.expectEqual(@as(usize, 1), raw.params.len);
    try testing.expectEqualStrings("Hz", raw.params[0].value.string);
}

test "builder: raw annotation positional param preserved" {
    // @priority(42) — positional integer param; name should be null.
    // Uses a non-keyword vendor annotation name to avoid keyword tokenization.
    var ir_spec = try testBuild(
        \\struct Cfg { @priority(42) long level; };
    );
    defer ir_spec.deinit();

    const s = ir_spec.items[0].type_decl.struct_;
    const m = s.members[0];
    try testing.expectEqual(@as(usize, 1), m.annotations.raw.len);
    const raw = m.annotations.raw[0];
    try testing.expectEqualStrings("priority", raw.name);
    try testing.expectEqual(@as(usize, 1), raw.params.len);
    try testing.expect(raw.params[0].name == null);
    try testing.expectEqual(@as(i64, 42), raw.params[0].value.integer);
}

test "builder: unknown construct emits warning" {
    // IDL valuetype is not yet implemented; the builder should emit a warning
    // instead of silently dropping it.
    var ir_spec = try testBuild(
        \\valuetype Counter { public long count; };
    );
    defer ir_spec.deinit();

    // No IR items produced for the dropped construct.
    try testing.expectEqual(@as(usize, 0), ir_spec.items.len);
    // But a warning is emitted.
    try testing.expectEqual(@as(usize, 1), ir_spec.warnings.len);
    try testing.expect(std.mem.indexOf(u8, ir_spec.warnings[0], "value_dcl") != null);
}

test "builder: @pl_repeated on sequence member is accepted" {
    var ir_spec = try testBuild(
        \\struct S { @pl_repeated sequence<long> items; };
    );
    defer ir_spec.deinit();
    const s = ir_spec.items[0].type_decl.struct_;
    try testing.expect(s.members[0].annotations.is_pl_repeated);
}

test "builder: @pl_repeated on non-sequence member is rejected" {
    try testing.expectError(
        error.PlRepeatedOnNonSequence,
        testBuild("struct S { @pl_repeated long x; };"),
    );
}

test "builder: @pl_repeated on string member is rejected" {
    try testing.expectError(
        error.PlRepeatedOnNonSequence,
        testBuild("struct S { @pl_repeated string name; };"),
    );
}

test "builder: @pl_retain_unknown does not reserve the 'unknown_params' member name" {
    // The name clash is a Zig-backend + --zig-pl-cdr concern (that is where the
    // field is emitted), so the IR builder accepts this; the Zig backend
    // rejects it. See src/backend/zig.zig.
    var ir_spec = try testBuild("@mutable @pl_retain_unknown struct S { @id(1) long unknown_params; };");
    defer ir_spec.deinit();
    try testing.expect(ir_spec.items[0].type_decl.struct_.annotations.pl_retain_unknown);
}

test "builder: @default positional integer is stored in default_value" {
    var ir_spec = try testBuild(
        \\struct Cfg { @default(7400) unsigned short base_port; };
    );
    defer ir_spec.deinit();
    const m = ir_spec.items[0].type_decl.struct_.members[0];
    try testing.expect(m.annotations.default_value != null);
    try testing.expectEqual(@as(i64, 7400), m.annotations.default_value.?.integer);
}

test "builder: @default named form (value=N) is stored in default_value" {
    var ir_spec = try testBuild(
        \\struct Cfg { @default(value=42) long x; };
    );
    defer ir_spec.deinit();
    const m = ir_spec.items[0].type_decl.struct_.members[0];
    try testing.expect(m.annotations.default_value != null);
    try testing.expectEqual(@as(i64, 42), m.annotations.default_value.?.integer);
}

test "builder: @default naming a constant resolves it as IDL scoping does" {
    var spec = try testBuild(
        \\const long X = 1;
        \\module M { const long X = 2;
        \\  module Other { const string S = "other"; };
        \\  struct T { @default(X) long inner; @default(::X) long outer; @default(Other::S) string sibling; };
        \\};
        \\enum Color { RED, GREEN };
        \\struct U { @default(GREEN) Color c; @default(7) long lit; };
    );
    defer spec.deinit();
    const t = spec.items[1].module.items[2].type_decl.struct_;
    try testing.expectEqual(@as(i64, 2), t.members[0].annotations.default_constant.?.integer);
    try testing.expectEqual(@as(i64, 1), t.members[1].annotations.default_constant.?.integer);
    try testing.expectEqualStrings("other", t.members[2].annotations.default_constant.?.string);
    try testing.expectEqualStrings("X", t.members[1].annotations.default_value.?.scoped_name);
    // An enumerator, and a literal, are not constants.
    const u = spec.items[3].type_decl.struct_;
    try testing.expect(u.members[0].annotations.default_constant == null);
    try testing.expect(u.members[1].annotations.default_constant == null);
}

test "builder: @default with no parameter leaves default_value null" {
    var ir_spec = try testBuild(
        \\struct Cfg { @default() long x; };
    );
    defer ir_spec.deinit();
    const m = ir_spec.items[0].type_decl.struct_.members[0];
    try testing.expect(m.annotations.default_value == null);
}

test "builder: @default named form with unknown key leaves default_value null" {
    var ir_spec = try testBuild(
        \\struct Cfg { @default(foo=42) long x; };
    );
    defer ir_spec.deinit();
    const m = ir_spec.items[0].type_decl.struct_.members[0];
    try testing.expect(m.annotations.default_value == null);
}

test "builder: enum and bitmask extensibility annotations" {
    var ir_spec = try testBuild(
        \\enum Plain { A };
        \\@final enum F { A };
        \\@appendable enum App { A };
        \\@mutable bitmask Mut { B0 };
        \\@extensibility(APPENDABLE) enum Ext { A };
    );
    defer ir_spec.deinit();
    try testing.expectEqual(ir.Extensibility.final, ir_spec.items[0].type_decl.enum_.annotations.extensibility);
    try testing.expectEqual(ir.Extensibility.final, ir_spec.items[1].type_decl.enum_.annotations.extensibility);
    try testing.expectEqual(ir.Extensibility.appendable, ir_spec.items[2].type_decl.enum_.annotations.extensibility);
    try testing.expectEqual(ir.Extensibility.mutable, ir_spec.items[3].type_decl.bitmask.annotations.extensibility);
    try testing.expectEqual(ir.Extensibility.appendable, ir_spec.items[4].type_decl.enum_.annotations.extensibility);
}

fn memberIdTestType(items: []const ir.ModuleItem, name: []const u8) ?ir.TypeDecl {
    for (items) |item| switch (item) {
        .type_decl => |td| if (std.mem.eql(u8, ir.typeDeclName(td), name)) return td,
        .module => |m| if (memberIdTestType(m.items, name)) |td| return td,
        else => {},
    };
    return null;
}

test "builder: member IDs continue after explicit expressions and last inherited ID" {
    var spec = try testBuild(
        \\const long START = 10;
        \\struct Parent { @id(value=START + 1) long first; long second; @id(3) long last; };
        \\struct Empty : Parent {};
        \\struct Child : Empty { long a, b; };
    );
    defer spec.deinit();
    const parent = memberIdTestType(spec.items, "Parent").?.struct_;
    const child = memberIdTestType(spec.items, "Child").?.struct_;
    for (parent.members, [_]u32{ 11, 12, 3 }) |m, id| try testing.expectEqual(id, m.annotations.resolved_id.?);
    for (child.members, [_]u32{ 4, 5 }) |m, id| try testing.expectEqual(id, m.annotations.resolved_id.?);
    try testing.expectEqual(@as(?u32, null), parent.members[1].annotations.id);
}

test "builder: normative HASH IDs, hashid aliases and default autoid argument" {
    var spec = try testBuild(
        \\const string ALIAS = "shapesize";
        \\@autoid struct Hashed {
        \\ long color;
        \\ @hashid(ALIAS) long size;
        \\ @id(7) long explicit_value;
        \\ @hashid("") long other;
        \\};
        \\struct Sequential { @hashid long color; long next; };
    );
    defer spec.deinit();
    const hashed = memberIdTestType(spec.items, "Hashed").?.struct_;
    try testing.expectEqual(@as(u32, 0x0fa5dd70), hashed.members[0].annotations.resolved_id.?);
    try testing.expectEqual(@as(u32, 0x047790da), hashed.members[1].annotations.resolved_id.?);
    try testing.expectEqual(@as(u32, 7), hashed.members[2].annotations.resolved_id.?);
    try testing.expectEqual(@import("member_ids.zig").hashId("other"), hashed.members[3].annotations.resolved_id.?);
    const seq = memberIdTestType(spec.items, "Sequential").?.struct_;
    try testing.expectEqual(@as(u32, 0x0fa5dd71), seq.members[1].annotations.resolved_id.?);
}

test "builder: module HASH inheritance, nested and type overrides, reopened module" {
    var spec = try testBuild(
        \\@autoid(HASH) module M {
        \\ struct A { long color; };
        \\ module N { struct B { long color; }; };
        \\ @autoid(SEQUENTIAL) module S { struct C { long color; }; };
        \\ @autoid(value=SEQUENTIAL) struct D { long color; };
        \\};
        \\module M { struct E { long color; }; };
    );
    defer spec.deinit();
    for ([_][]const u8{ "A", "B", "E" }) |name| try testing.expectEqual(@as(u32, 0x0fa5dd70), memberIdTestType(spec.items, name).?.struct_.members[0].annotations.resolved_id.?);
    for ([_][]const u8{ "C", "D" }) |name| try testing.expectEqual(@as(u32, 0), memberIdTestType(spec.items, name).?.struct_.members[0].annotations.resolved_id.?);
}

test "builder: imported module modes and base IDs are normalized before derived types" {
    var spec = try testBuildWithImport(
        "@autoid(HASH) module M { struct Parent { @id(20) long first; @id(7) long last; }; };",
        "module N { struct Child : M::Parent { long next; }; }; module M { struct Added { long color; }; };",
    );
    defer spec.deinit();
    try testing.expectEqual(@as(u32, 8), memberIdTestType(spec.items, "Child").?.struct_.members[0].annotations.resolved_id.?);
    try testing.expectEqual(@as(u32, 0x0fa5dd70), memberIdTestType(spec.items, "Added").?.struct_.members[0].annotations.resolved_id.?);
}

test "builder: union cases and default receive sequential IDs after explicit ID" {
    var spec = try testBuild("@mutable union U switch(long) { @id(10) case 0: long first; case 1: long second; default: long other; };");
    defer spec.deinit();
    const u = memberIdTestType(spec.items, "U").?.union_;
    for (u.cases, [_]u32{ 10, 11, 12 }) |cas, id| try testing.expectEqual(id, cas.annotations.resolved_id.?);
}

test "builder: invalid, duplicate, reserved and overflowing member IDs are rejected" {
    try testing.expectError(error.InvalidMemberId, testBuild("struct S { @id(0x10000000) long a; };"));
    try testing.expectError(error.DuplicateMemberId, testBuild("struct S { @id(2) long a; @id(2) long b; };"));
    try testing.expectError(error.DuplicateMemberId, testBuild("struct B { long a; }; struct D : B { @id(0) long b; };"));
    try testing.expectError(error.DuplicateMemberId, testBuild("struct S { @hashid(\"x\") long a; @hashid(\"x\") long b; };"));
    try testing.expectError(error.ConflictingMemberIdAnnotations, testBuild("struct S { @id(1) @hashid long a; };"));
    try testing.expectError(error.DuplicateMemberIdAnnotation, testBuild("struct S { @id(1) @id(2) long a; };"));
    try testing.expectError(error.OptionalKeyMember, testBuild("struct S { @key @optional long a; };"));
    var not_optional = try testBuild("struct S { @key @optional(FALSE) long a; };");
    defer not_optional.deinit();
    try testing.expect(!not_optional.items[0].type_decl.struct_.members[0].annotations.is_optional);
    try testing.expectError(error.InvalidAnnotationValue, testBuild("struct S { @key(3) long a; };"));
    try testing.expectError(error.InvalidAnnotationValue, testBuild("struct S { @must_understand(UNDEFINED) long a; };"));
    try testing.expectError(error.InvalidMemberId, testBuild("struct S { @id(-1) long a; };"));
    try testing.expectError(error.ReservedMemberId, testBuild("struct S { @id(0x0fffc000) long a; };"));
    try testing.expectError(error.MemberIdOverflow, testBuild("struct S { @id(0x0fffbfff) long a; long b; };"));
    try testing.expectError(error.MissingAnnotationValue, testBuild("struct S { @id long a; };"));
    try testing.expectError(error.InvalidHashId, testBuild("struct S { @hashid(123) long a; };"));
    try testing.expectError(error.InvalidAutoId, testBuild("@autoid(OTHER) struct S { long a; };"));
    try testing.expectError(error.DuplicateAutoIdAnnotation, testBuild("@autoid @autoid module M {};"));
    try testing.expectError(error.DuplicateMemberId, testBuild("struct S { @id(0x0fa5dd70) long a; @hashid(\"color\") long b; };"));
    try testing.expectError(error.ConflictingModuleAutoId, testBuild("@autoid(HASH) module M {}; @autoid(SEQUENTIAL) module M {};"));
    try testing.expectError(error.DuplicateMemberId, testBuild("union U switch(long) { @id(0) case 1: long a; };"));
}

fn findInterface(items: []const ir.ModuleItem, name: []const u8) ?*const ir.Interface {
    for (items) |item| switch (item) {
        .type_decl => |td| switch (td) {
            .interface => |i| if (std.mem.eql(u8, i.name, name)) return i,
            else => {},
        },
        .module => |m| if (findInterface(m.items, name)) |i| return i,
        .const_ => {},
    };
    return null;
}

const construction_prelude =
    \\module A {
    \\    const long OK = 0;
    \\    @success_result(OK) typedef long Code;
    \\    struct Cfg { long n; };
;

test "builder: @constructor operations move out of the instance operations" {
    var ir_spec = try testBuild(construction_prelude ++
        \\    @standalone interface Thing {
        \\        @constructor Thing create();
        \\        @constructor Thing create_from(in Cfg c, in long n);
        \\        @destructor Code destroy();
        \\        @finalizer void release();
        \\        Code poke();
        \\    };
        \\    interface Plain { Code poke(); };
        \\};
    );
    defer ir_spec.deinit();
    const thing = findInterface(ir_spec.items, "Thing").?;
    try testing.expectEqual(@as(usize, 2), thing.constructors.len);
    try testing.expectEqualStrings("create", thing.constructors[0].name);
    try testing.expectEqualStrings("create_from", thing.constructors[1].name);
    try testing.expectEqual(@as(usize, 3), thing.operations.len);
    for (thing.operations) |*op| try testing.expect(!ir.isConstructorOp(op));
    try testing.expectEqualStrings("destroy", ir.destructorOp(thing).?.name);
    try testing.expectEqualStrings("release", ir.fallbackReleaseOp(thing).?.name);
    const plain = findInterface(ir_spec.items, "Plain").?;
    try testing.expectEqual(@as(usize, 0), plain.constructors.len);
    try testing.expect(ir.fallbackReleaseOp(plain) == null);
}

test "builder: without a @finalizer the @destructor is the fallback release" {
    var ir_spec = try testBuild(construction_prelude ++
        \\    @standalone interface Thing {
        \\        @constructor Thing create();
        \\        @destructor void destroy();
        \\    };
        \\};
    );
    defer ir_spec.deinit();
    const thing = findInterface(ir_spec.items, "Thing").?;
    try testing.expectEqualStrings("destroy", ir.fallbackReleaseOp(thing).?.name);
}

test "builder: construction annotations are checked" {
    const Case = struct { err: anyerror, body: []const u8 };
    const cases = [_]Case{
        .{ .err = error.ConstructorOutsideStandaloneInterface, .body = "interface Thing { @constructor Thing create(); @destructor Code destroy(); };" },
        .{ .err = error.ConstructorMustReturnItsInterface, .body = "@standalone interface Thing { @constructor Code create(); @destructor Code destroy(); };" },
        .{ .err = error.ConstructorMustReturnItsInterface, .body = "@standalone interface Thing { @constructor void create(); @destructor Code destroy(); };" },
        .{ .err = error.ConstructorParamNotIn, .body = "@standalone interface Thing { @constructor Thing create(inout Cfg c); @destructor Code destroy(); };" },
        .{ .err = error.ConstructorAlsoDestructor, .body = "@standalone interface Thing { @constructor @destructor Thing create(); };" },
        .{ .err = error.ConstructorWithoutDestructor, .body = "@standalone interface Thing { @constructor Thing create(); };" },
        .{ .err = error.DestructorOutsideStandaloneInterface, .body = "interface Thing { @destructor Code destroy(); };" },
        .{ .err = error.DestructorAlsoFinalizer, .body = "@standalone interface Thing { @constructor Thing create(); @destructor @finalizer void destroy(); };" },
        .{ .err = error.DestructorTakesParams, .body = "@standalone interface Thing { @constructor Thing create(); @destructor Code destroy(in long how); };" },
        .{ .err = error.DestructorResultNeedsSuccessResult, .body = "@standalone interface Thing { @constructor Thing create(); @destructor long destroy(); };" },
        .{ .err = error.FinalizerMustReturnVoid, .body = "@standalone interface Thing { @constructor Thing create(); @destructor Code destroy(); @finalizer Code release(); };" },
        .{ .err = error.MultipleDestructors, .body = "@standalone interface Thing { @constructor Thing create(); @destructor Code destroy(); @destructor Code close_it(); };" },
        .{ .err = error.MultipleFinalizers, .body = "@standalone interface Thing { @constructor Thing create(); @destructor Code destroy(); @finalizer void a(); @finalizer void b(); };" },
        .{ .err = error.FinalizerWithoutDestructor, .body = "@standalone interface Thing { @finalizer void release(); };" },
    };
    inline for (cases) |c| {
        try testing.expectError(c.err, testBuild(construction_prelude ++ c.body ++ "};"));
    }
}

test "builder: @static operations move out of the instance operations" {
    var ir_spec = try testBuild(construction_prelude ++
        \\    enum Mode { ON, OFF };
        \\    interface Thing {
        \\        @static Thing get_instance();
        \\        @static Code delete_instance();
        \\        @static Mode mode_of(in Thing t, in Cfg c, in string s);
        \\        @static void reset();
        \\        Code poke();
        \\    };
        \\};
    );
    defer ir_spec.deinit();
    const thing = findInterface(ir_spec.items, "Thing").?;
    try testing.expectEqual(@as(usize, 4), thing.statics.len);
    try testing.expectEqualStrings("get_instance", thing.statics[0].name);
    try testing.expectEqualStrings("reset", thing.statics[3].name);
    try testing.expectEqual(@as(usize, 1), thing.operations.len);
    try testing.expectEqual(@as(usize, 0), thing.constructors.len);
}

test "builder: @static operations are checked" {
    const Case = struct { err: anyerror, body: []const u8 };
    const cases = [_]Case{
        .{ .err = error.OnewayStatic, .body = "interface Thing { @static oneway void ping(); };" },
        .{ .err = error.StaticParamNotIn, .body = "interface Thing { @static Code get(out long n); };" },
        .{ .err = error.UnsupportedStaticParam, .body = "interface Thing; typedef sequence<Thing> ThingSeq; interface Thing { @static Code all(in ThingSeq s); };" },
        .{ .err = error.UnsupportedStaticResult, .body = "interface Thing { @static Cfg config(); };" },
        .{ .err = error.UnsupportedStaticResult, .body = "interface Thing { @static string name(); };" },
        .{ .err = error.StaticAlsoDestructor, .body = "@standalone interface Thing { @constructor Thing create(); @destructor Code destroy(); @static @finalizer void release(); };" },
        .{ .err = error.ConstructorAlsoStatic, .body = "@standalone interface Thing { @constructor @static Thing create(); @destructor Code destroy(); };" },
        .{ .err = error.DuplicateStatic, .body = "interface Thing { @static Code reset(); @static Code reset(in long n); };" },
        .{ .err = error.StaticNameCollision, .body = "interface Thing { @static Code poke(); Code poke(); };" },
        .{ .err = error.StaticNameCollision, .body = "interface Base { Code poke(); }; interface Thing : Base { @static Code poke(); };" },
        .{ .err = error.StaticNameCollision, .body = "interface Thing { attribute long level; @static long get_level(); };" },
        .{ .err = error.StaticNameCollision, .body = "@standalone interface Thing { @constructor Thing create(); @destructor Code destroy(); @static Thing create(); };" },
        .{ .err = error.StaticOnCallbackInterface, .body = "@callback interface Thing { @static void reset(); };" },
    };
    inline for (cases) |c| {
        try testing.expectError(c.err, testBuild(construction_prelude ++ c.body ++ "};"));
    }
}
