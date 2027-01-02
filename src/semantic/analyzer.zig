//! IDL 4.2 semantic analysis pass.
//!
//! ## What this pass does
//!
//! 1. Builds a scope tree from the AST (one Scope per scope-forming construct).
//! 2. Checks scoping rules from §7.5.2:
//!    - one definition per scope (duplicate detection)
//!    - module re-opening (second `module M {}` extends the first)
//!    - self-reference prohibition (scope name may not be redefined inside itself)
//!    - enumerator introduction into the enclosing scope (not into the enum's scope)
//! 3. Checks potential-scope rules from §7.5.3 for non-module scopes.
//! 4. Resolves scoped-name references (type specs, inheritance, const expressions).
//! 5. Evaluates constant expressions.
//!
//! ## Usage
//!
//! ```zig
//! var analyzer = try Analyzer.init(allocator);
//! defer analyzer.deinit();
//! try analyzer.analyze(&specification);
//! // inspect analyzer.diagnostics and analyzer.global_scope
//! ```

const std = @import("std");
const ast = @import("../ast.zig");
const scope_mod = @import("scope.zig");
const error_mod = @import("error.zig");
const const_eval = @import("const_eval.zig");

const Scope = scope_mod.Scope;
const ScopeKind = scope_mod.ScopeKind;
const Discriminant = scope_mod.Discriminant;
const Symbol = scope_mod.Symbol;
const SymbolTag = scope_mod.SymbolTag;
const ConstValue = scope_mod.ConstValue;
const ConstType = scope_mod.ConstType;
const Diagnostic = error_mod.Diagnostic;
const DiagnosticKind = error_mod.DiagnosticKind;

// ============================================================================
// Analyzer
// ============================================================================

pub const Analyzer = struct {
    /// Owns all scopes, lowercase key strings, and diagnostic messages.
    arena: std.heap.ArenaAllocator,
    diagnostics: std.ArrayListUnmanaged(Diagnostic),
    global_scope: *Scope,
    /// Current scope stack. Last element is the innermost (current) scope.
    scope_stack: std.ArrayListUnmanaged(*Scope),
    /// The bits each bitset analyzed so far takes, a base's included.
    pub fn init(allocator: std.mem.Allocator) !Analyzer {
        var arena = std.heap.ArenaAllocator.init(allocator);
        const alloc = arena.allocator();
        const global = try alloc.create(Scope);
        global.* = Scope.init(.global, "", null);
        var stack = std.ArrayListUnmanaged(*Scope).empty;
        try stack.append(alloc, global);
        return .{
            .arena = arena,
            .diagnostics = .empty,
            .global_scope = global,
            .scope_stack = stack,
        };
    }

    pub fn deinit(self: *Analyzer) void {
        self.arena.deinit();
    }

    /// Run semantic analysis on a parsed specification.
    pub fn analyze(self: *Analyzer, spec: *const ast.Specification) !void {
        for (spec.definitions) |*def| {
            try self.analyzeDefinition(def);
        }
    }

    // ---- scope stack --------------------------------------------------------

    fn currentScope(self: *Analyzer) *Scope {
        return self.scope_stack.items[self.scope_stack.items.len - 1];
    }

    fn pushScope(self: *Analyzer, s: *Scope) !void {
        try self.scope_stack.append(self.arena.allocator(), s);
    }

    fn popScope(self: *Analyzer) void {
        _ = self.scope_stack.pop();
    }

    // ---- diagnostics --------------------------------------------------------

    fn addDiag(
        self: *Analyzer,
        kind: DiagnosticKind,
        span: ast.Span,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const msg = try std.fmt.allocPrint(self.arena.allocator(), fmt, args);
        try self.diagnostics.append(self.arena.allocator(), Diagnostic{
            .kind = kind,
            .severity = .err,
            .span = span,
            .message = msg,
        });
    }

    // ---- identifier helpers -------------------------------------------------

    /// Allocate a lowercase copy of `name` in the arena.
    fn toLower(self: *Analyzer, name: []const u8) ![]u8 {
        const alloc = self.arena.allocator();
        const lower = try alloc.alloc(u8, name.len);
        for (name, 0..) |c, i| lower[i] = std.ascii.toLower(c);
        return lower;
    }

    // ---- symbol definition --------------------------------------------------

    /// Define a symbol in `scope`.
    ///
    /// Handles:
    ///   - duplicate detection
    ///   - module re-opening (returns the existing module scope)
    ///   - self-reference prohibition
    ///   - potential scope violation (§7.5.3)
    ///
    /// Returns the scope that should be pushed for scope-forming symbols.
    /// For module re-opening this is the *existing* module scope.
    /// For new scope-forming symbols it is `child_scope`.
    /// For non-scope symbols it is null.
    fn defineSymbol(
        self: *Analyzer,
        scope: *Scope,
        tag: SymbolTag,
        name: []const u8,
        span: ast.Span,
        child_scope: ?*Scope,
    ) !?*Scope {
        const alloc = self.arena.allocator();
        const lower = try self.toLower(name);

        // ---- duplicate / re-opening / forward-declaration checks -----------
        if (scope.symbols.get(lower)) |existing| {
            // Module re-opening: second `module M {}` in the same scope.
            if (tag == .module and existing.tag == .module) {
                scope.symbols.getPtr(lower).?.is_imported = false;
                return existing.scope; // caller reuses the existing scope
            }

            // Forward declaration replaced by a full definition: update the
            // existing symbol in-place and return the new scope.
            if (isForwardOf(existing.tag, tag)) {
                try scope.symbols.put(alloc, lower, Symbol{
                    .tag = tag,
                    .name = name,
                    .span = span,
                    .scope = child_scope,
                    .const_value = null,
                });
                return child_scope;
            }

            // Repeated forward declaration: silently ignore the duplicate.
            if (isForwardOf(tag, tag)) { // same-kind forward → forward is OK
                return existing.scope;
            }

            try self.addDiag(
                .duplicate_definition,
                span,
                "'{s}' is already defined in this scope (first defined at line {}:{})",
                .{ name, existing.span.start.line, existing.span.start.column },
            );
            return null;
        }

        // ---- self-reference check (§7.5.2 rule 4) ---------------------------
        if (!scope.isModuleScope() and scope.kind != .operation_params) {
            if (std.ascii.eqlIgnoreCase(name, scope.name)) {
                try self.addDiag(
                    .self_reference,
                    span,
                    "'{s}' conflicts with the name of its enclosing scope",
                    .{name},
                );
                // Don't abort — still define it so analysis can continue.
            }
        }

        // ---- potential scope check (§7.5.3) ---------------------------------
        if (!scope.isModuleScope()) {
            if (scope.potential.get(lower)) |intro_span| {
                try self.addDiag(
                    .potential_scope_violation,
                    span,
                    "'{s}' cannot be redefined here; it was introduced at line {}:{} (§7.5.3)",
                    .{ name, intro_span.start.line, intro_span.start.column },
                );
            }
        }

        // ---- insert ---------------------------------------------------------
        try scope.symbols.put(alloc, lower, Symbol{
            .tag = tag,
            .name = name,
            .span = span,
            .scope = child_scope,
            .const_value = null,
        });
        return child_scope;
    }

    /// Create a new scope, define its owning symbol, and return the scope.
    /// On module re-opening, returns the existing module scope instead.
    fn openScope(
        self: *Analyzer,
        parent: *Scope,
        kind: ScopeKind,
        tag: SymbolTag,
        name: []const u8,
        span: ast.Span,
    ) !*Scope {
        const alloc = self.arena.allocator();
        const child = try alloc.create(Scope);
        child.* = Scope.init(kind, name, parent);
        const effective = try self.defineSymbol(parent, tag, name, span, child);
        return effective orelse child; // re-opening returns existing; new returns child
    }

    // ---- name resolution ----------------------------------------------------

    /// Resolve a ScopedName to a Symbol, emitting a diagnostic on failure.
    /// Returns null if resolution fails.
    fn resolveScopedName(self: *Analyzer, sn: *const ast.ScopedName) !?Symbol {
        // Start scope: absolute → global, relative → walk up from current.
        var sc: *const Scope = if (sn.absolute) self.global_scope else self.currentScope();

        for (sn.parts, 0..) |part, idx| {
            var buf: [256]u8 = undefined;
            if (part.len > buf.len) {
                try self.addDiag(.undeclared_identifier, sn.span, "identifier too long", .{});
                return null;
            }
            const lower = lowerSlice(part, &buf);
            const is_first = idx == 0;
            const is_last = idx == sn.parts.len - 1;

            const sym_opt: ?Symbol = if (is_first and !sn.absolute)
                sc.lookupChain(lower)
            else
                sc.lookupLocal(lower);

            const sym = sym_opt orelse {
                try self.addDiag(
                    .undeclared_identifier,
                    sn.span,
                    "'{s}' is not declared",
                    .{part},
                );
                return null;
            };

            // Potential-scope introduction (§7.5.3): when a relative name's
            // first component resolves from an outer scope, mark it as
            // introduced in every non-module scope between the current scope
            // and the one that actually defines it.  This prevents any of
            // those intermediate scopes from later redefining the same name.
            if (is_first and !sn.absolute) {
                var walk: ?*Scope = self.currentScope();
                while (walk) |w| {
                    if (w.lookupLocal(lower) != null) break; // reached the defining scope
                    if (!w.isModuleScope()) {
                        try self.introduceIntoScope(w, part, sn.span);
                    }
                    walk = w.parent;
                }
            }

            // Case consistency check.
            if (!std.mem.eql(u8, sym.name, part)) {
                try self.addDiag(
                    .case_inconsistency,
                    sn.span,
                    "'{s}' should be '{s}' (case must match the declaration at line {}:{})",
                    .{ part, sym.name, sym.span.start.line, sym.span.start.column },
                );
            }

            if (is_last) {
                return sym;
            } else {
                // Intermediate component must be a scope.
                sc = sym.scope orelse {
                    try self.addDiag(
                        .not_a_scope,
                        sn.span,
                        "'{s}' is not a scope",
                        .{part},
                    );
                    return null;
                };
            }
        }
        return null;
    }

    /// Resolve a TypeSpec (any scoped_name inside it). Reports errors.
    fn resolveTypeSpec(self: *Analyzer, ts: *const ast.TypeSpec) anyerror!void {
        switch (ts.*) {
            .base => {}, // built-in, nothing to resolve
            .scoped_name => |*sn| _ = try self.resolveNamedType(sn),
            .template => |*tmpl| try self.resolveTemplateTypeSpec(tmpl),
        }
    }

    /// Resolves a name used as a type. An exception is no type: its name may
    /// appear only in a raises expression (IDL 4.2 §7.4.3.4.2).
    fn resolveNamedType(self: *Analyzer, sn: *const ast.ScopedName) !?Symbol {
        const sym = (try self.resolveScopedName(sn)) orelse return null;
        if (sym.tag == .except_dcl) {
            try self.addDiag(.exception_as_type, sn.span, "'{s}' is an exception, which may appear only in a raises expression, not as a type (IDL 4.2 §7.4.3.4.2)", .{sym.name});
            return null;
        }
        return sym;
    }

    /// Whether a member is annotated `@external`: bare, or with a value that
    /// evaluates TRUE, as the IR builder reads it. One whose value cannot be
    /// evaluated counts, leaving its error to the builder.
    fn isExternal(self: *Analyzer, annotations: []const ast.AnnotationAppl) !bool {
        for (annotations) |*a| {
            const parts = a.name.parts;
            if (parts.len == 0 or !std.ascii.eqlIgnoreCase(parts[parts.len - 1], "external")) continue;
            const expr = ast.annotationValue(a) orelse return true;
            var ignored: std.ArrayListUnmanaged(Diagnostic) = .empty;
            const value = const_eval.evaluate(expr, self.currentScope(), self.arena.allocator(), &ignored) catch |err|
                return if (err == error.OutOfMemory) err else true;
            return value != .boolean or value.boolean;
        }
        return false;
    }

    /// Resolves a struct member's or union case's type. IDL 4.2
    /// §7.4.1.4.4.4.4 lets an incomplete struct or union (one forward
    /// declared, or still being defined) be only a sequence's element; XTypes
    /// 1.3 §7.2.2.4.9 also lets an `@external` member be one. Anything else
    /// would contain itself.
    fn resolveMemberType(self: *Analyzer, ts: *const ast.TypeSpec, annotations: []const ast.AnnotationAppl, span: ast.Span) !void {
        if (ts.* != .scoped_name) return self.resolveTypeSpec(ts);
        const named = (try self.resolveNamedType(&ts.scoped_name)) orelse return;
        if (try self.isExternal(annotations)) return;
        if (self.incompleteTarget(named)) |sym| try self.addDiag(
            .incomplete_member_type,
            span,
            "'{s}' is not yet defined here, so a member of it would contain itself: make the member @external, or a sequence of it (IDL 4.2 §7.4.1.4.4.4.4, XTypes 1.3 §7.2.2.4.9)",
            .{sym.name},
        );
    }

    // ---- @try_construct (XTypes 1.3 §7.2.2.7, §7.3.1.2.1.12) ---------------

    const TryConstructKind = enum { discard, use_default, trim };

    /// The kind `a` names (the bare form is USE_DEFAULT), or null after
    /// reporting an invalid one.
    fn tryConstructKind(self: *Analyzer, a: *const ast.AnnotationAppl) !?TryConstructKind {
        const expr = ast.annotationValue(a) orelse return .use_default;
        const text: ?[]const u8 = switch (expr.*) {
            .scoped_name => |*sn| sn.parts[sn.parts.len - 1],
            .literal => |*lit| if (lit.value == .string) lit.value.string else null,
            else => null,
        };
        if (text) |t| {
            if (std.ascii.eqlIgnoreCase(t, "DISCARD")) return .discard;
            if (std.ascii.eqlIgnoreCase(t, "USE_DEFAULT")) return .use_default;
            if (std.ascii.eqlIgnoreCase(t, "TRIM")) return .trim;
        }
        try self.addDiag(.invalid_annotation, a.span, "@try_construct takes DISCARD, USE_DEFAULT or TRIM", .{});
        return null;
    }

    /// Whether `ts` may be a string, sequence or map, the types TRIM applies
    /// to (Table 11). An alias the IR builder resolves is checked there.
    fn maybeTrimmable(self: *Analyzer, ts: *const ast.TypeSpec) !bool {
        return switch (ts.*) {
            .base => false,
            .template => |*t| t.* != .fixed_pt,
            .scoped_name => |*sn| blk: {
                var sym = lookupScopedQuiet(sn, self.currentScope(), self.global_scope) orelse break :blk true;
                var hops: usize = 0;
                while (sym.tag == .typedef_dcl and hops < max_alias_hops) : (hops += 1) {
                    if (!sym.typedef_trimmable) break :blk false;
                    const target = sym.alias_of orelse break;
                    sym = lookupScopedQuiet(target, sym.alias_scope.?, self.global_scope) orelse break :blk true;
                }
                break :blk sym.tag == .typedef_dcl;
            },
        };
    }

    fn checkTrim(self: *Analyzer, a: *const ast.AnnotationAppl, ts: *const ast.TypeSpec, what: []const u8) !void {
        if (!try self.maybeTrimmable(ts)) try self.addDiag(
            .invalid_annotation,
            a.span,
            "@try_construct(TRIM) applies only to a string, sequence or map, not to {s} of this type (XTypes 1.3 Table 11)",
            .{what},
        );
    }

    fn checkMemberTryConstruct(self: *Analyzer, annotations: []const ast.AnnotationAppl, ts: *const ast.TypeSpec, declarators: []const ast.Declarator) !void {
        for (annotations) |*a| {
            if (!std.ascii.eqlIgnoreCase(a.name.parts[a.name.parts.len - 1], "try_construct")) continue;
            if (try self.tryConstructKind(a) != .trim) continue;
            try self.checkTrim(a, ts, "a member");
            for (declarators) |*d| if (d.* != .simple) {
                try self.addDiag(.invalid_annotation, a.span, "@try_construct(TRIM) can't trim an array (XTypes 1.3 Table 11)", .{});
                break;
            };
        }
    }

    /// A sequence's element or a map's key or value takes only `@try_construct`.
    fn checkElementAnnotations(self: *Analyzer, annotations: []const ast.AnnotationAppl, ts: *const ast.TypeSpec, what: []const u8) !void {
        for (annotations) |*a| {
            const name = a.name.parts[a.name.parts.len - 1];
            if (!std.ascii.eqlIgnoreCase(name, "try_construct")) {
                try self.addDiag(.invalid_annotation, a.span, "@{s} can't annotate {s}; only @try_construct can", .{ name, what });
                continue;
            }
            if (try self.tryConstructKind(a) == .trim) try self.checkTrim(a, ts, what);
        }
    }

    /// A union's discriminator takes only `@try_construct`, and not TRIM;
    /// a key discriminator isn't supported yet.
    fn checkDiscriminatorAnnotations(self: *Analyzer, annotations: []const ast.AnnotationAppl) !void {
        for (annotations) |*a| {
            const name = a.name.parts[a.name.parts.len - 1];
            if (std.ascii.eqlIgnoreCase(name, "key")) {
                try self.addDiag(.invalid_annotation, a.span, "a key union discriminator isn't supported yet", .{});
            } else if (!std.ascii.eqlIgnoreCase(name, "try_construct")) {
                try self.addDiag(.invalid_annotation, a.span, "@{s} can't annotate a union's discriminator; only @try_construct can", .{name});
            } else if (try self.tryConstructKind(a) == .trim) {
                try self.addDiag(.invalid_annotation, a.span, "@try_construct(TRIM) can't apply to a union's discriminator (XTypes 1.3 Table 11)", .{});
            }
        }
    }

    /// The incomplete struct or union (one forward declared, or still being
    /// defined) that `named` is, through aliases, or null. An alias of a
    /// sequence ends at the sequence, but one of an incomplete type (or an
    /// array of it) is still incomplete.
    fn incompleteTarget(self: *Analyzer, named: Symbol) ?Symbol {
        var sym = named;
        var hops: usize = 0;
        while (sym.tag == .typedef_dcl and hops < max_alias_hops) : (hops += 1) {
            const target = sym.alias_of orelse break;
            sym = lookupScopedQuiet(target, sym.alias_scope.?, self.global_scope) orelse break;
        }
        const incomplete = switch (sym.tag) {
            .struct_fwd, .union_fwd => true,
            .struct_def, .union_def => for (self.scope_stack.items) |open| {
                if (sym.scope == open) break true;
            } else false,
            else => false,
        };
        return if (incomplete) sym else null;
    }

    /// Resolves the type of an operation's parameter or result, or of an
    /// attribute (`what`). IDL 4.2 §7.4.1.4.4.4.4: an incomplete struct or
    /// union may appear only as a sequence's element. (An alias of one is
    /// accepted, as a member's is, and checked where it is used.)
    fn resolveCompleteType(self: *Analyzer, ts: *const ast.TypeSpec, what: []const u8, span: ast.Span) !void {
        if (ts.* != .scoped_name) return self.resolveTypeSpec(ts);
        const named = (try self.resolveNamedType(&ts.scoped_name)) orelse return;
        if (self.incompleteTarget(named)) |sym| try self.addDiag(
            .incomplete_type_use,
            span,
            "'{s}' is not yet defined here, and until it is it may be only a sequence's element, not {s}: define it first (IDL 4.2 §7.4.1.4.4.4.4)",
            .{ sym.name, what },
        );
    }

    fn resolveTemplateTypeSpec(self: *Analyzer, tmpl: *const ast.TemplateTypeSpec) !void {
        switch (tmpl.*) {
            .sequence => |*s| {
                try self.resolveTypeSpec(s.element_type);
                try self.checkElementAnnotations(s.element_annotations, s.element_type, "a sequence's element");
                if (s.bound) |b| try self.resolveConstExpr(b);
            },
            .string => |*s| if (s.bound) |b| try self.resolveConstExpr(b),
            .wide_string => |*s| if (s.bound) |b| try self.resolveConstExpr(b),
            .fixed_pt => |*f| {
                try self.resolveConstExpr(f.digits);
                try self.resolveConstExpr(f.scale);
            },
            .map => |*m| {
                try self.resolveTypeSpec(m.key_type);
                try self.resolveTypeSpec(m.value_type);
                try self.checkElementAnnotations(m.key_annotations, m.key_type, "a map's key");
                try self.checkElementAnnotations(m.value_annotations, m.value_type, "a map's value");
                if (m.bound) |b| try self.resolveConstExpr(b);
            },
        }
    }

    /// Resolve any scoped-name references inside a const expression.
    fn resolveConstExpr(self: *Analyzer, expr: *const ast.ConstExpr) !void {
        switch (expr.*) {
            .literal => {},
            .scoped_name => |*sn| _ = try self.resolveScopedName(sn),
            .unary => |u| try self.resolveConstExpr(u.operand),
            .binary => |b| {
                try self.resolveConstExpr(b.left);
                try self.resolveConstExpr(b.right);
            },
        }
    }

    // ---- potential-scope introduction (§7.5.3) ------------------------------

    /// Mark `name` as introduced into `scope` from an outer scope.
    /// For non-module scopes, this starts a potential scope.
    fn introduceIntoScope(self: *Analyzer, scope: *Scope, name: []const u8, span: ast.Span) !void {
        if (scope.isModuleScope()) {
            return;
        }
        const alloc = self.arena.allocator();
        const lower = try self.toLower(name);
        // Only mark if not already defined in this scope.
        if (scope.symbols.get(lower) != null) {
            return;
        }
        if (scope.potential.get(lower) == null) {
            try scope.potential.put(alloc, lower, span);
        }
    }

    // ---- definition dispatch ------------------------------------------------

    fn analyzeDefinition(self: *Analyzer, def: *const ast.Definition) anyerror!void {
        switch (def.kind) {
            .module => |*m| try self.analyzeModuleDcl(m),
            .const_dcl => |*c| try self.analyzeConstDcl(c),
            .type_dcl => |*t| try self.analyzeTypeDcl(t, def.annotations),
            .except_dcl => |*e| try self.analyzeExceptDcl(e),
            .interface_dcl => |*i| try self.analyzeInterfaceDcl(i),
            .value_dcl => |*v| try self.analyzeValueDcl(v),
            .type_id_dcl => |*ti| try self.resolveTypedName(&ti.name),
            .type_prefix_dcl => |*tp| try self.resolveTypedName(&tp.name),
            .import_dcl => |*imp| try self.analyzeImportDcl(imp),
            .component_dcl => |*c| try self.analyzeComponentDcl(c),
            .home_dcl => |*h| try self.analyzeHomeDcl(h),
            .event_dcl => |*e| try self.analyzeEventDcl(e),
            .porttype_dcl => |*p| try self.analyzePorttypeDcl(p),
            .connector_dcl => |*c| try self.analyzeConnectorDcl(c),
            .template_module_dcl => |*t| try self.analyzeTemplateModuleDcl(t),
            .template_module_inst => |*t| try self.analyzeTemplateModuleInst(t),
            .annotation_dcl => |*a| try self.analyzeAnnotationDcl(a),
        }
    }

    // ---- module -------------------------------------------------------------

    fn analyzeModuleDcl(self: *Analyzer, m: *const ast.ModuleDcl) !void {
        const parent = self.currentScope();
        const scope = try self.openScope(parent, .module, .module, m.name, m.span);
        try self.pushScope(scope);
        defer self.popScope();
        for (m.definitions) |*def| {
            try self.analyzeDefinition(def);
        }
    }

    // ---- const --------------------------------------------------------------

    fn analyzeConstDcl(self: *Analyzer, c: *const ast.ConstDcl) !void {
        const decl_type = try self.resolveConstType(&c.const_type);
        const parent = self.currentScope();
        const lower = try self.toLower(c.name);
        const already_declared = parent.symbols.contains(lower);
        var initializer_enum: ?*const ast.EnumDcl = null;
        var initializer_length: ?usize = if (c.value == .literal) c.value.literal.string_length else null;
        const base = if (decl_type) |ty| if (ty == .base) ty.base else null else null;
        var value: ?ConstValue = blk: {
            if (c.value == .scoped_name) {
                const sym = (try self.resolveScopedName(&c.value.scoped_name)) orelse break :blk null;
                initializer_enum = sym.enum_decl;
                initializer_length = sym.const_string_length;
                if (sym.tag == .enumerator and initializer_enum != null) {
                    break :blk .{ .enumerator = sym.name };
                }
            } else try self.resolveConstExpr(&c.value);
            break :blk const_eval.evaluateForType(&c.value, parent, self.arena.allocator(), &self.diagnostics, base) catch |err| {
                if (err == error.OutOfMemory) return err;
                if (err != error.Undeclared) {
                    try self.addDiag(.const_eval_error, c.span, "cannot evaluate const initializer ({s})", .{@errorName(err)});
                }
                break :blk null;
            };
        };

        _ = try self.defineSymbol(parent, .const_dcl, c.name, c.span, null);
        if (decl_type) |ty| {
            if (ty == .invalid or (value != null and !constValueFitsType(value.?, ty, initializer_enum))) {
                try self.addDiag(.const_type_mismatch, c.span, "const initializer value is not compatible with declared type (§7.4.3)", .{});
                return;
            }
            if (ty == .base and value != null and value.? == .integer and
                !integerValueFitsBase(value.?.integer, ty.base))
            {
                try self.addDiag(.const_value_out_of_range, constExprSpan(&c.value), "const initializer {d} is out of range for declared type '{s}'", .{ value.?.integer, @tagName(ty.base) });
                return;
            }
        }
        if (value) |initializer| {
            // Store the declared precision before publishing the constant.
            if (base == .float or base == .double or base == .long_double) {
                const wide: f128 = switch (initializer) {
                    .integer => |n| @floatFromInt(n),
                    .float => |n| n,
                    .long_float => |n| n,
                    else => unreachable,
                };
                if (base == .long_double) {
                    value = .{ .long_float = wide };
                } else {
                    const maximum: f128 = if (base == .float) std.math.floatMax(f32) else std.math.floatMax(f64);
                    if (@abs(wide) > maximum) {
                        try self.addDiag(.const_value_out_of_range, constExprSpan(&c.value), "const initializer {e} is out of range for declared type '{s}'", .{ wide, @tagName(base.?) });
                        return;
                    }
                    const rounded: f64 = if (base == .float) @as(f32, @floatCast(wide)) else @floatCast(wide);
                    value = .{ .float = rounded };
                }
            }
        }
        if (value) |v| {
            initializer_length = initializer_length orelse switch (v) {
                .string => |bytes| std.unicode.utf8CountCodepoints(bytes) catch bytes.len,
                .wide_string => |codepoints| codepoints.len,
                else => null,
            };
            if (decl_type) |ty| {
                const bound = switch (ty) {
                    .string => |n| n,
                    .wide_string => |n| n,
                    else => null,
                };
                if (bound) |limit| {
                    const length = initializer_length.?;
                    if (length > limit) {
                        try self.addDiag(.const_value_out_of_range, constExprSpan(&c.value), "const initializer has {d} characters and exceeds the {s} bound of {d}", .{
                            length, if (ty == .string) "string" else "wstring", limit,
                        });
                        return;
                    }
                }
            }
        }
        if (!already_declared) {
            const sym = parent.symbols.getPtr(lower).?;
            sym.const_value = value;
            sym.const_string_length = initializer_length;
            sym.enum_decl = initializer_enum;
        }
    }

    fn resolveConstType(self: *Analyzer, ty: *const ast.TypeSpec) !?ConstType {
        return switch (ty.*) {
            .scoped_name => |*sn| if (try self.resolveNamedType(sn)) |sym| constTypeForSymbol(sym) else null,
            .base => |bt| .{ .base = bt },
            .template => |*tmpl| blk: {
                try self.resolveTemplateTypeSpec(tmpl);
                break :blk switch (tmpl.*) {
                    .string => |st| .{ .string = try self.evaluateStringBound(st.bound) },
                    .wide_string => |st| .{ .wide_string = try self.evaluateStringBound(st.bound) },
                    .fixed_pt => .fixed_pt,
                    else => .invalid,
                };
            },
        };
    }

    fn evaluateStringBound(self: *Analyzer, bound: ?*ast.ConstExpr) !?u64 {
        const expr = bound orelse return null;
        const value = const_eval.evaluate(expr, self.currentScope(), self.arena.allocator(), &self.diagnostics) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err == error.Undeclared) return null;
            try self.addDiag(.invalid_string_bound, constExprSpan(expr), "cannot evaluate string bound ({s})", .{@errorName(err)});
            return null;
        };
        if (value == .integer and value.integer > 0) return std.math.cast(u64, value.integer);
        try self.addDiag(.invalid_string_bound, constExprSpan(expr), "string bound must be a positive integer", .{});
        return null;
    }

    // ---- type declarations --------------------------------------------------

    fn analyzeTypeDcl(self: *Analyzer, t: *const ast.TypeDcl, annotations: []const ast.AnnotationAppl) !void {
        switch (t.*) {
            .typedef => |*td| try self.analyzeTypedefDcl(td),
            .native => |*n| try self.analyzeNativeDcl(n),
            .struct_dcl => |*s| try self.analyzeStructDcl(s),
            .union_dcl => |*u| try self.analyzeUnionDcl(u),
            .enum_dcl => |*e| try self.analyzeEnumDcl(e),
            .bitset_dcl => |*b| try self.analyzeBitsetDcl(b),
            .bitmask_dcl => |*b| try self.analyzeBitmaskDcl(b, annotations),
        }
    }

    fn analyzeTypedefDcl(self: *Analyzer, td: *const ast.TypedefDcl) !void {
        const d = &td.declarator;
        // Resolve at the declaration so aliases retain their meaning when
        // imported or used in a scope with a different name binding.
        const const_type = try self.resolveConstType(&d.type_spec);
        const parent = self.currentScope();
        for (d.declarators) |*decl| {
            const name = declaratorName(decl);
            const lower = try self.toLower(name);
            const already_declared = parent.symbols.contains(lower);
            _ = try self.defineSymbol(parent, .typedef_dcl, name, td.span, null);
            if (!already_declared) {
                const sym = parent.symbols.getPtr(lower).?;
                sym.typedef_const_type = if (decl.* == .array) .invalid else const_type;
                sym.typedef_trimmable = decl.* != .array and switch (d.type_spec) {
                    .base => false,
                    .template => |*t| t.* != .fixed_pt,
                    .scoped_name => true,
                };
                if (d.type_spec == .scoped_name) {
                    sym.alias_of = &d.type_spec.scoped_name;
                    sym.alias_scope = parent;
                }
            }
        }
    }

    fn analyzeNativeDcl(self: *Analyzer, n: *const ast.NativeDcl) !void {
        _ = try self.defineSymbol(self.currentScope(), .native_dcl, n.name, n.span, null);
    }

    fn analyzeStructDcl(self: *Analyzer, s: *const ast.StructDcl) !void {
        switch (s.*) {
            .def => |*def| {
                const parent = self.currentScope();
                const struct_scope = try self.openScope(parent, .struct_, .struct_def, def.name, def.span);
                if (def.base) |*base| _ = try self.resolveScopedName(base);
                try self.pushScope(struct_scope);
                defer self.popScope();
                for (def.members) |*member| {
                    try self.resolveMemberType(&member.type_spec, member.annotations, member.span);
                    try self.checkMemberTryConstruct(member.annotations, &member.type_spec, member.declarators);
                    for (member.declarators) |*decl| {
                        const name = declaratorName(decl);
                        _ = try self.defineSymbol(struct_scope, .state_member, name, member.span, null);
                    }
                }
            },
            .forward => |*fwd| {
                _ = try self.defineSymbol(self.currentScope(), .struct_fwd, fwd.name, fwd.span, null);
            },
        }
    }

    fn analyzeUnionDcl(self: *Analyzer, u: *const ast.UnionDcl) !void {
        switch (u.*) {
            .def => |*def| {
                const parent = self.currentScope();
                const union_scope = try self.openScope(parent, .union_, .union_def, def.name, def.span);
                const discriminant = try self.resolveSwitchTypeSpec(&def.switch_type, def.span);
                try self.checkDiscriminatorAnnotations(def.switch_annotations);
                try self.pushScope(union_scope);
                defer self.popScope();
                var labels: std.AutoHashMapUnmanaged(UnionLabelKey, void) = .empty;
                const alloc = self.arena.allocator();
                defer labels.deinit(alloc);
                var default_span: ?ast.Span = null;
                for (def.cases) |*case| {
                    for (case.labels) |label| {
                        if (label == .default and default_span == null) default_span = case.span;
                        const key: UnionLabelKey = switch (label) {
                            .default => .{ .kind = .default, .value = 0 },
                            .value => |expr| (try self.unionLabelKey(expr, discriminant)) orelse continue,
                        };
                        if ((try labels.getOrPut(alloc, key)).found_existing) {
                            const span = switch (label) {
                                .default => case.span,
                                .value => |expr| constExprSpan(expr),
                            };
                            try self.addDiag(.duplicate_union_label, span, "{s}", .{switch (label) {
                                .default => "union has more than one default label",
                                .value => "duplicate union case label",
                            }});
                        }
                    }
                    try self.resolveMemberType(&case.type_spec, case.annotations, case.span);
                    try self.checkMemberTryConstruct(case.annotations, &case.type_spec, (&case.declarator)[0..1]);
                    const name = declaratorName(&case.declarator);
                    _ = try self.defineSymbol(union_scope, .state_member, name, case.span, null);
                }
                if (default_span) |span| {
                    if (discriminant) |target| {
                        if (unionDiscriminantSize(target)) |size| {
                            if (labels.count() - 1 == size) {
                                try self.addDiag(.unreachable_union_default, span, "union default label is unreachable because case labels cover every discriminant value", .{});
                            }
                        }
                    }
                }
            },
            .forward => |*fwd| {
                _ = try self.defineSymbol(self.currentScope(), .union_fwd, fwd.name, fwd.span, null);
            },
        }
    }

    const UnionLabelKey = struct {
        kind: enum { default, integer, boolean, character, wide_character, enumerator },
        value: i128,
    };

    fn unionLabelKey(self: *Analyzer, expr: *const ast.ConstExpr, discriminant: ?Discriminant) !?UnionLabelKey {
        if (expr.* == .scoped_name) {
            const sym = (try self.resolveScopedName(&expr.scoped_name)) orelse return null;
            const enumerator = if (sym.tag == .enumerator) sym.name else if (sym.const_value) |cv|
                if (cv == .enumerator) cv.enumerator else null
            else
                null;
            if (enumerator) |name| {
                if (discriminant) |target| {
                    if (target != .invalid and
                        (target != .enumeration or target.enumeration != sym.enum_decl))
                    {
                        try self.addDiag(.invalid_union_label, expr.scoped_name.span, "union case enumerator '{s}' must belong to the discriminant enum", .{sym.name});
                        return null;
                    }
                }
                // The declared name's AST storage identifies the same enumerator
                // through both qualified and unqualified references.
                return .{ .kind = .enumerator, .value = @intFromPtr(name.ptr) };
            }
        } else {
            try self.resolveConstExpr(expr);
        }
        const expr_base = if (discriminant) |target| if (target == .base) target.base else null else null;
        const value = const_eval.evaluateForType(expr, self.currentScope(), self.arena.allocator(), &self.diagnostics, expr_base) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err != error.Undeclared) {
                try self.addDiag(.invalid_union_label, constExprSpan(expr), "cannot evaluate union case label ({s})", .{@errorName(err)});
            }
            return null;
        };
        const base: ?ast.BaseTypeSpec = if (discriminant) |target| switch (target) {
            .base => |bt| bt,
            .enumeration => {
                try self.addDiag(.invalid_union_label, constExprSpan(expr), "union case label must be an enumerator of the discriminant enum", .{});
                return null;
            },
            .invalid => null,
        } else null;
        if (base) |bt| {
            if (!constValueFitsBase(value, bt)) {
                try self.addDiag(.invalid_union_label, constExprSpan(expr), "union case label is incompatible with discriminant type '{s}'", .{@tagName(bt)});
                return null;
            }
            if (value == .integer and !integerValueFitsBase(value.integer, bt)) {
                try self.addDiag(.invalid_union_label, constExprSpan(expr), "union case label {d} is out of range for discriminant type '{s}'", .{ value.integer, @tagName(bt) });
                return null;
            }
        }
        return switch (value) {
            // The evaluator returns integers for operations on boolean and
            // character operands. Compare those results in the switch's domain.
            .integer => |v| .{
                .kind = switch (base orelse .long) {
                    .boolean => .boolean,
                    .char => .character,
                    .wchar => .wide_character,
                    else => .integer,
                },
                .value = v,
            },
            .boolean => |v| .{ .kind = .boolean, .value = @intFromBool(v) },
            .character => |v| .{ .kind = .character, .value = v },
            .wide_character => |v| .{ .kind = .wide_character, .value = v },
            else => null,
        };
    }

    fn resolveSwitchTypeSpec(self: *Analyzer, st: *const ast.SwitchTypeSpec, span: ast.Span) !?Discriminant {
        switch (st.*) {
            .base => |bt| {
                const kind = discriminantForBase(bt);
                if (kind == .invalid) {
                    try self.addDiag(
                        .invalid_discriminant_type,
                        span,
                        "union discriminant must be an integer type, char, boolean, wchar, octet, or enum (§7.4.8); got '{s}'",
                        .{@tagName(bt)},
                    );
                }
                return kind;
            },
            .scoped_name => |*sn| {
                if (try self.resolveScopedName(sn)) |sym| {
                    const kind = discriminantForSymbol(sym) orelse return null;
                    if (kind == .invalid) {
                        try self.addDiag(
                            .invalid_discriminant_type,
                            sn.span,
                            "union discriminant '{s}' must be an integer, char, boolean, wchar, octet, or enum type (§7.4.8)",
                            .{sn.parts[sn.parts.len - 1]},
                        );
                    }
                    return kind;
                }
                return null;
            },
        }
    }

    fn analyzeEnumDcl(self: *Analyzer, e: *const ast.EnumDcl) !void {
        const parent = self.currentScope();
        // enum itself is visible as a type in the enclosing scope.
        const enum_key = try self.toLower(e.name);
        const enum_already_declared = parent.symbols.contains(enum_key);
        _ = try self.defineSymbol(parent, .enum_dcl, e.name, e.span, null);
        if (!enum_already_declared) parent.symbols.getPtr(enum_key).?.enum_decl = e;
        // Enumerators are introduced into the *enclosing* scope (§7.5.2 rule 5).
        for (e.enumerators) |*en| {
            const lower = try self.toLower(en.name);
            const already_declared = parent.symbols.contains(lower);
            _ = try self.defineSymbol(parent, .enumerator, en.name, en.span, null);
            if (!already_declared) parent.symbols.getPtr(lower).?.enum_decl = e;
        }
    }

    fn analyzeBitsetDcl(self: *Analyzer, b: *const ast.BitsetDcl) !void {
        const parent = self.currentScope();
        const bscope = try self.openScope(parent, .struct_, .bitset_dcl, b.name, b.span);
        var total: u64 = 0;
        if (b.base) |*base| if (try self.resolveScopedName(base)) |sym| {
            if (sym.scope == bscope) {
                try self.addDiag(.invalid_bitset, base.span, "bitset '{s}' cannot inherit from itself", .{b.name});
            } else if (sym.tag == .bitset_dcl) {
                total = sym.bitset_bits;
            } else try self.addDiag(.invalid_bitset, base.span, "bitset '{s}' inherits from '{s}', which is not a bitset", .{ b.name, sym.name });
        };
        try self.pushScope(bscope);
        defer self.popScope();
        for (b.bitfields) |*bf| {
            try self.resolveConstExpr(bf.spec.bits);
            for (bf.names) |n| {
                _ = try self.defineSymbol(bscope, .state_member, n.name, n.span, null);
            }
            const bits = try self.bitfieldBits(bf) orelse continue;
            total += bits * @max(bf.names.len, 1);
        }
        // Its encoding is one integer holder, and XTypes 1.3 defines none
        // wider than 64 bits.
        if (total > 64) try self.addDiag(.invalid_bitset, b.span, "bitset '{s}' takes {d} bits{s}; a bitset is encoded as one integer of at most 64 bits", .{ b.name, total, if (b.base != null) ", its base's included" else "" });
        if (parent.symbols.getPtr(try self.toLower(b.name))) |sym| {
            if (sym.scope == bscope) sym.bitset_bits = total;
        }
    }

    /// A bitfield's size, checked: 1 to 64 bits, and no more than its
    /// destination type holds (IDL 4.2 §7.4.13.4.3.2). Null when invalid.
    fn bitfieldBits(self: *Analyzer, bf: *const ast.Bitfield) !?u64 {
        const value = const_eval.evaluate(bf.spec.bits, self.currentScope(), self.arena.allocator(), &self.diagnostics) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err != error.Undeclared) try self.addDiag(.invalid_bitset, bf.spec.span, "cannot evaluate the bitfield's size ({s})", .{@errorName(err)});
            return null;
        };
        if (value != .integer or value.integer < 1 or value.integer > 64) {
            try self.addDiag(.invalid_bitset, bf.spec.span, "a bitfield holds 1 to 64 bits (IDL 4.2 §7.4.13.4.3.2)", .{});
            return null;
        }
        const bits: u64 = @intCast(value.integer);
        if (bf.spec.destination) |dest| {
            const holds: u64 = switch (dest) {
                .boolean => 1,
                .octet, .int8, .uint8 => 8,
                .short, .int16, .unsigned_short, .uint16 => 16,
                .long, .int32, .unsigned_long, .uint32 => 32,
                .long_long, .int64, .unsigned_long_long, .uint64 => 64,
                else => {
                    try self.addDiag(.invalid_bitset, bf.spec.span, "a bitfield's destination type is boolean, octet or an integer type (IDL 4.2 §7.4.13.4.3.2)", .{});
                    return null;
                },
            };
            if (bits > holds) {
                try self.addDiag(.invalid_bitset, bf.spec.span, "a {d}-bit bitfield doesn't fit its {d}-bit destination type (IDL 4.2 §7.4.13.4.3.2)", .{ bits, holds });
                return null;
            }
        }
        return bits;
    }

    fn analyzeBitmaskDcl(self: *Analyzer, b: *const ast.BitmaskDcl, annotations: []const ast.AnnotationAppl) !void {
        const parent = self.currentScope();
        _ = try self.defineSymbol(parent, .bitmask_dcl, b.name, b.span, null);
        for (b.values) |v| {
            _ = try self.defineSymbol(parent, .enumerator, v.name, v.span, null);
        }
        try self.checkBitPositions(b, annotations);
    }

    /// IDL 4.2 §7.4.13.4.3.3: a bitmask holds at most 64 bits (32 unless
    /// `@bit_bound` says otherwise), and each bit value sits at its own
    /// position within them: its `@position`, else just after the value
    /// before it.
    fn checkBitPositions(self: *Analyzer, b: *const ast.BitmaskDcl, annotations: []const ast.AnnotationAppl) !void {
        var bound: u64 = 32;
        for (annotations) |*a| {
            const parts = a.name.parts;
            if (parts.len == 0 or !std.ascii.eqlIgnoreCase(parts[parts.len - 1], "bit_bound")) continue;
            const expr = ast.annotationValue(a) orelse {
                try self.addDiag(.invalid_bitmask, a.span, "@bit_bound has no value", .{});
                return;
            };
            try self.resolveConstExpr(expr);
            const value = const_eval.evaluate(expr, self.currentScope(), self.arena.allocator(), &self.diagnostics) catch |err| {
                if (err == error.OutOfMemory) return err;
                if (err != error.Undeclared) try self.addDiag(.invalid_bitmask, a.span, "cannot evaluate @bit_bound ({s})", .{@errorName(err)});
                return;
            };
            if (value != .integer or value.integer < 1 or value.integer > 64) {
                try self.addDiag(.invalid_bitmask, a.span, "a bitmask's @bit_bound must be an integer from 1 to 64 (IDL 4.2 §7.4.13.4.3.3)", .{});
                return;
            }
            bound = @intCast(value.integer);
        }
        var used: u64 = 0;
        var next: u64 = 0;
        for (b.values) |*v| {
            var pos = next;
            if (v.position()) |a| {
                const expr = ast.annotationValue(a) orelse {
                    try self.addDiag(.invalid_bitmask, a.span, "@position of '{s}' has no value", .{v.name});
                    return;
                };
                try self.resolveConstExpr(expr);
                const value = const_eval.evaluate(expr, self.currentScope(), self.arena.allocator(), &self.diagnostics) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    if (err != error.Undeclared) try self.addDiag(.invalid_bitmask, a.span, "cannot evaluate @position of '{s}' ({s})", .{ v.name, @errorName(err) });
                    return;
                };
                if (value != .integer or value.integer < 0) {
                    try self.addDiag(.invalid_bitmask, a.span, "@position of '{s}' must be a non-negative integer", .{v.name});
                    return;
                }
                pos = std.math.cast(u64, value.integer) orelse std.math.maxInt(u64);
            }
            if (pos >= bound) {
                try self.addDiag(.invalid_bitmask, v.span, "'{s}' is at position {d}, outside the bitmask's {d} bits (IDL 4.2 §7.4.13.4.3.3)", .{ v.name, pos, bound });
                return;
            }
            const bit = @as(u64, 1) << @intCast(pos);
            if (used & bit != 0) {
                try self.addDiag(.invalid_bitmask, v.span, "'{s}' is at position {d}, which another bit value already holds (IDL 4.2 §7.4.13.4.3.3)", .{ v.name, pos });
                return;
            }
            used |= bit;
            next = pos + 1;
        }
    }

    // ---- exception ----------------------------------------------------------

    fn analyzeExceptDcl(self: *Analyzer, e: *const ast.ExceptDcl) !void {
        const parent = self.currentScope();
        const escope = try self.openScope(parent, .exception, .except_dcl, e.name, e.span);
        try self.pushScope(escope);
        defer self.popScope();
        for (e.members) |*member| {
            try self.resolveTypeSpec(&member.type_spec);
            for (member.declarators) |*decl| {
                const name = declaratorName(decl);
                _ = try self.defineSymbol(escope, .state_member, name, member.span, null);
            }
        }
    }

    // ---- interface ----------------------------------------------------------

    fn analyzeInterfaceDcl(self: *Analyzer, i: *const ast.InterfaceDcl) !void {
        switch (i.*) {
            .def => |*def| {
                const parent = self.currentScope();
                const iscope = try self.openScope(parent, .interface, .interface_def, def.name, def.span);

                // Resolve base interfaces and collect their scopes for
                // inheritance-aware name lookup (§7.5.2 search-order step 2).
                if (def.inheritance) |*inh| {
                    var bases = std.ArrayListUnmanaged(*Scope).empty;
                    for (inh.bases) |*base| {
                        if (try self.resolveScopedName(base)) |sym| {
                            if (sym.scope) |bs| {
                                try bases.append(self.arena.allocator(), bs);
                            }
                        }
                    }
                    iscope.inherited_scopes = try bases.toOwnedSlice(self.arena.allocator());

                    // Check for direct naming conflicts between base interfaces (§7.5.2).
                    // If two bases each directly define the same identifier, the name
                    // is ambiguous in any derived interface that inherits both.
                    // Note: names that both bases *inherit* from a common ancestor are
                    // not ambiguous (same definition reachable via two paths).
                    for (iscope.inherited_scopes, 0..) |base_i, bi| {
                        var it = base_i.symbols.iterator();
                        while (it.next()) |entry| {
                            const lower = entry.key_ptr.*;
                            for (iscope.inherited_scopes[bi + 1 ..]) |base_j| {
                                if (base_j.lookupLocal(lower)) |_| {
                                    try self.addDiag(
                                        .ambiguous_inherited_name,
                                        def.span,
                                        "'{s}' is defined in multiple base interfaces of '{s}' (§7.5.2)",
                                        .{ entry.value_ptr.name, def.name },
                                    );
                                }
                            }
                        }
                    }
                }

                try self.pushScope(iscope);
                defer self.popScope();
                for (def.body.exports) |*exp| {
                    try self.analyzeExport(exp);
                }
            },
            .forward => |*fwd| {
                _ = try self.defineSymbol(self.currentScope(), .interface_fwd, fwd.name, fwd.span, null);
            },
        }
    }

    fn analyzeExport(self: *Analyzer, exp: *const ast.Export) !void {
        const scope = self.currentScope();
        switch (exp.*) {
            .op => |*op| try self.analyzeOpDcl(op, scope),
            .op_oneway => |*op| try self.analyzeOpOneWay(op, scope),
            .readonly_attr => |*ra| try self.analyzeReadonlyAttr(ra, scope),
            .attr => |*a| try self.analyzeAttr(a, scope),
            .type_dcl => |*t| try self.analyzeTypeDcl(t, &.{}),
            .const_dcl => |*c| try self.analyzeConstDcl(c),
            .except_dcl => |*e| try self.analyzeExceptDcl(e),
            .type_id_dcl => |*ti| try self.resolveTypedName(&ti.name),
            .type_prefix_dcl => |*tp| try self.resolveTypedName(&tp.name),
            .import_dcl => |*imp| try self.analyzeImportDcl(imp),
        }
    }

    fn analyzeOpDcl(self: *Analyzer, op: *const ast.OpDcl, parent: *Scope) !void {
        if (!op.is_void) {
            try self.resolveCompleteType(&op.return_type, "an operation's result", op.span);
        }
        _ = try self.defineSymbol(parent, .operation, op.name, op.span, null);
        const param_scope = try self.openAnonymousScope(.operation_params, op.span);
        try self.pushScope(param_scope);
        defer self.popScope();
        for (op.params) |*param| {
            try self.resolveCompleteType(&param.type_spec, "a parameter", param.span);
            if (param.name) |n| _ = try self.defineSymbol(param_scope, .param_dcl, n, param.span, null);
        }
        if (op.raises) |*r| {
            for (r.exceptions) |*ex| _ = try self.resolveScopedName(ex);
        }
    }

    fn analyzeOpOneWay(self: *Analyzer, op: *const ast.OpOneWayDcl, parent: *Scope) !void {
        _ = try self.defineSymbol(parent, .op_oneway, op.name, op.span, null);
        const param_scope = try self.openAnonymousScope(.operation_params, op.span);
        try self.pushScope(param_scope);
        defer self.popScope();
        for (op.params) |*param| {
            try self.resolveCompleteType(&param.type_spec, "a parameter", param.span);
            if (param.name) |n| _ = try self.defineSymbol(param_scope, .param_dcl, n, param.span, null);
        }
    }

    fn analyzeReadonlyAttr(self: *Analyzer, ra: *const ast.ReadonlyAttrDcl, parent: *Scope) !void {
        try self.resolveCompleteType(&ra.type_spec, "an attribute", ra.span);
        switch (ra.declarator) {
            .with_raises => |*wr| {
                _ = try self.defineSymbol(parent, .readonly_attribute, wr.name, wr.span, null);
                for (wr.raises.exceptions) |*ex| _ = try self.resolveScopedName(ex);
            },
            .names => |names| {
                for (names) |n| {
                    _ = try self.defineSymbol(parent, .readonly_attribute, n.name, n.span, null);
                }
            },
        }
    }

    fn analyzeAttr(self: *Analyzer, a: *const ast.AttrDcl, parent: *Scope) !void {
        try self.resolveCompleteType(&a.type_spec, "an attribute", a.span);
        switch (a.declarator) {
            .with_raises => |*wr| {
                _ = try self.defineSymbol(parent, .attribute, wr.name, wr.span, null);
                if (wr.raises.get_exceptions) |*ge| {
                    for (ge.exceptions) |*ex| _ = try self.resolveScopedName(ex);
                }
                if (wr.raises.set_exceptions) |*se| {
                    for (se.exceptions) |*ex| _ = try self.resolveScopedName(ex);
                }
            },
            .names => |names| {
                for (names) |n| {
                    _ = try self.defineSymbol(parent, .attribute, n.name, n.span, null);
                }
            },
        }
    }

    fn openAnonymousScope(self: *Analyzer, kind: ScopeKind, span: ast.Span) !*Scope {
        _ = span;
        const alloc = self.arena.allocator();
        const s = try alloc.create(Scope);
        s.* = Scope.init(kind, "", self.currentScope());
        return s;
    }

    // ---- value types --------------------------------------------------------

    fn analyzeValueDcl(self: *Analyzer, v: *const ast.ValueDcl) !void {
        switch (v.*) {
            .def => |*def| {
                const parent = self.currentScope();
                const vscope = try self.openScope(parent, .valuetype, .valuetype_def, def.name, def.span);
                if (def.inheritance) |*inh| try self.resolveValueInheritance(inh);
                try self.pushScope(vscope);
                defer self.popScope();
                for (def.elements) |*el| try self.analyzeValueElement(el);
            },
            .box_def => |*box| {
                try self.resolveTypeSpec(&box.type_spec);
                _ = try self.defineSymbol(self.currentScope(), .valuetype_box, box.name, box.span, null);
            },
            .abs_def => |*abs| {
                const parent = self.currentScope();
                const vscope = try self.openScope(parent, .valuetype, .valuetype_abs, abs.name, abs.span);
                if (abs.inheritance) |*inh| try self.resolveValueInheritance(inh);
                try self.pushScope(vscope);
                defer self.popScope();
                for (abs.exports) |*exp| try self.analyzeExport(exp);
            },
            .forward => |*fwd| {
                _ = try self.defineSymbol(self.currentScope(), .valuetype_fwd, fwd.name, fwd.span, null);
            },
        }
    }

    fn resolveValueInheritance(self: *Analyzer, inh: *const ast.ValueInheritanceSpec) !void {
        if (inh.base) |*base| _ = try self.resolveScopedName(base);
        for (inh.supports) |*sup| _ = try self.resolveScopedName(sup);
    }

    fn analyzeValueElement(self: *Analyzer, el: *const ast.ValueElement) !void {
        const scope = self.currentScope();
        switch (el.*) {
            .export_ => |*exp| try self.analyzeExport(exp),
            .state_member => |*sm| {
                try self.resolveTypeSpec(&sm.type_spec);
                for (sm.declarators) |*decl| {
                    const name = declaratorName(decl);
                    _ = try self.defineSymbol(scope, .state_member, name, sm.span, null);
                }
            },
            .init_dcl => |*idcl| {
                _ = try self.defineSymbol(scope, .init_dcl, idcl.name, idcl.span, null);
                const param_scope = try self.openAnonymousScope(.operation_params, idcl.span);
                try self.pushScope(param_scope);
                defer self.popScope();
                for (idcl.params) |*p| {
                    try self.resolveTypeSpec(&p.type_spec);
                    _ = try self.defineSymbol(param_scope, .param_dcl, p.name, p.span, null);
                }
            },
        }
    }

    // ---- component ----------------------------------------------------------

    fn analyzeComponentDcl(self: *Analyzer, c: *const ast.ComponentDcl) !void {
        switch (c.*) {
            .def => |*def| {
                const parent = self.currentScope();
                const cscope = try self.openScope(parent, .component, .component_def, def.name, def.span);
                if (def.inheritance) |*inh| _ = try self.resolveScopedName(&inh.base);
                if (def.supported) |*sup| {
                    for (sup.interfaces) |*i| _ = try self.resolveScopedName(i);
                }
                try self.pushScope(cscope);
                defer self.popScope();
                for (def.exports) |*exp| try self.analyzeComponentExport(exp);
            },
            .forward => |*fwd| {
                _ = try self.defineSymbol(self.currentScope(), .component_fwd, fwd.name, fwd.span, null);
            },
        }
    }

    fn analyzeComponentExport(self: *Analyzer, exp: *const ast.ComponentExport) !void {
        const scope = self.currentScope();
        switch (exp.*) {
            .provides => |*p| {
                _ = try self.resolveScopedName(&p.interface_type);
                _ = try self.defineSymbol(scope, .provides_dcl, p.name, p.span, null);
            },
            .uses => |*u| {
                _ = try self.resolveScopedName(&u.interface_type);
                _ = try self.defineSymbol(scope, .uses_dcl, u.name, u.span, null);
            },
            .attr => |*a| try self.analyzeAttr(a, scope),
            .readonly_attr => |*ra| try self.analyzeReadonlyAttr(ra, scope),
            .emits => |*e| {
                _ = try self.resolveScopedName(&e.event_type);
                _ = try self.defineSymbol(scope, .emits_dcl, e.name, e.span, null);
            },
            .publishes => |*p| {
                _ = try self.resolveScopedName(&p.event_type);
                _ = try self.defineSymbol(scope, .publishes_dcl, p.name, p.span, null);
            },
            .consumes => |*c| {
                _ = try self.resolveScopedName(&c.event_type);
                _ = try self.defineSymbol(scope, .consumes_dcl, c.name, c.span, null);
            },
            .port => |*p| {
                _ = try self.resolveScopedName(&p.port_type);
                _ = try self.defineSymbol(scope, .port_dcl, p.name, p.span, null);
            },
        }
    }

    // ---- home ---------------------------------------------------------------

    fn analyzeHomeDcl(self: *Analyzer, h: *const ast.HomeDcl) !void {
        const parent = self.currentScope();
        const hscope = try self.openScope(parent, .home, .home_dcl, h.name, h.span);
        if (h.inheritance) |*inh| _ = try self.resolveScopedName(&inh.base);
        if (h.supported) |*sup| {
            for (sup.interfaces) |*i| _ = try self.resolveScopedName(i);
        }
        _ = try self.resolveScopedName(&h.manages);
        if (h.primary_key) |*pk| _ = try self.resolveScopedName(&pk.key);
        try self.pushScope(hscope);
        defer self.popScope();
        for (h.body) |*exp| {
            switch (exp.*) {
                .export_ => |*e| try self.analyzeExport(e),
                .factory => |*f| {
                    _ = try self.defineSymbol(hscope, .factory_dcl, f.name, f.span, null);
                    const pscope = try self.openAnonymousScope(.operation_params, f.span);
                    try self.pushScope(pscope);
                    defer self.popScope();
                    for (f.params) |*p| {
                        try self.resolveTypeSpec(&p.type_spec);
                        _ = try self.defineSymbol(pscope, .param_dcl, p.name, p.span, null);
                    }
                },
                .finder => |*f| {
                    _ = try self.defineSymbol(hscope, .finder_dcl, f.name, f.span, null);
                    const pscope = try self.openAnonymousScope(.operation_params, f.span);
                    try self.pushScope(pscope);
                    defer self.popScope();
                    for (f.params) |*p| {
                        try self.resolveTypeSpec(&p.type_spec);
                        _ = try self.defineSymbol(pscope, .param_dcl, p.name, p.span, null);
                    }
                },
            }
        }
    }

    // ---- events -------------------------------------------------------------

    fn analyzeEventDcl(self: *Analyzer, e: *const ast.EventDcl) !void {
        switch (e.*) {
            .def => |*def| {
                const parent = self.currentScope();
                const escope = try self.openScope(parent, .eventtype, .event_def, def.name, def.span);
                if (def.inheritance) |*inh| try self.resolveValueInheritance(inh);
                try self.pushScope(escope);
                defer self.popScope();
                for (def.elements) |*el| try self.analyzeValueElement(el);
            },
            .abs_def => |*abs| {
                const parent = self.currentScope();
                const escope = try self.openScope(parent, .eventtype, .event_def, abs.name, abs.span);
                if (abs.inheritance) |*inh| try self.resolveValueInheritance(inh);
                try self.pushScope(escope);
                defer self.popScope();
                for (abs.exports) |*exp| try self.analyzeExport(exp);
            },
            .forward => |*fwd| {
                _ = try self.defineSymbol(self.currentScope(), .event_fwd, fwd.name, fwd.span, null);
            },
        }
    }

    // ---- porttype / connector -----------------------------------------------

    fn analyzePorttypeDcl(self: *Analyzer, p: *const ast.PorttypeDcl) !void {
        switch (p.*) {
            .def => |*def| {
                const parent = self.currentScope();
                const pscope = try self.openScope(parent, .porttype, .porttype_def, def.name, def.span);
                try self.pushScope(pscope);
                defer self.popScope();
                try self.analyzePortRef(&def.body.first, pscope);
                for (def.body.exports) |*exp| {
                    switch (exp.*) {
                        .port_ref => |*pr| try self.analyzePortRef(pr, pscope),
                        .attr => |*a| try self.analyzeAttr(a, pscope),
                        .readonly_attr => |*ra| try self.analyzeReadonlyAttr(ra, pscope),
                    }
                }
            },
            .forward => |*fwd| {
                _ = try self.defineSymbol(self.currentScope(), .porttype_fwd, fwd.name, fwd.span, null);
            },
        }
    }

    fn analyzePortRef(self: *Analyzer, pr: *const ast.PortRef, scope: *Scope) !void {
        switch (pr.*) {
            .provides => |*p| {
                _ = try self.resolveScopedName(&p.interface_type);
                _ = try self.defineSymbol(scope, .provides_dcl, p.name, p.span, null);
            },
            .uses => |*u| {
                _ = try self.resolveScopedName(&u.interface_type);
                _ = try self.defineSymbol(scope, .uses_dcl, u.name, u.span, null);
            },
            .port => |*p| {
                _ = try self.resolveScopedName(&p.port_type);
                _ = try self.defineSymbol(scope, .port_dcl, p.name, p.span, null);
            },
        }
    }

    fn analyzeConnectorDcl(self: *Analyzer, c: *const ast.ConnectorDcl) !void {
        const parent = self.currentScope();
        const cscope = try self.openScope(parent, .connector, .connector_dcl, c.name, c.span);
        if (c.inherits) |*inh| _ = try self.resolveScopedName(&inh.base);
        try self.pushScope(cscope);
        defer self.popScope();
        for (c.exports) |*exp| {
            switch (exp.*) {
                .port_ref => |*pr| try self.analyzePortRef(pr, cscope),
                .attr => |*a| try self.analyzeAttr(a, cscope),
                .readonly_attr => |*ra| try self.analyzeReadonlyAttr(ra, cscope),
            }
        }
    }

    // ---- template modules ---------------------------------------------------

    fn analyzeTemplateModuleDcl(self: *Analyzer, t: *const ast.TemplateModuleDcl) !void {
        const parent = self.currentScope();
        const tscope = try self.openScope(parent, .module, .template_module_dcl, t.name, t.span);
        try self.pushScope(tscope);
        defer self.popScope();
        // Define formal parameters in the template scope.
        for (t.params) |*param| {
            _ = try self.defineSymbol(tscope, .typedef_dcl, param.name, param.span, null);
        }
        for (t.definitions) |*tdef| {
            switch (tdef.*) {
                .definition => |def| try self.analyzeDefinition(def),
                .template_module_ref => |*ref| {
                    _ = try self.resolveScopedName(&ref.alias);
                    _ = try self.defineSymbol(tscope, .template_module_dcl, ref.name, ref.span, null);
                },
            }
        }
    }

    fn analyzeTemplateModuleInst(self: *Analyzer, t: *const ast.TemplateModuleInst) !void {
        _ = try self.resolveScopedName(&t.template_name);
        for (t.params) |*param| {
            switch (param.*) {
                .type_spec => |*ts| try self.resolveTypeSpec(ts),
                .const_expr => |*ce| try self.resolveConstExpr(ce),
            }
        }
        _ = try self.defineSymbol(self.currentScope(), .template_module_inst, t.name, t.span, null);
    }

    // ---- annotations --------------------------------------------------------

    fn analyzeAnnotationDcl(self: *Analyzer, a: *const ast.AnnotationDcl) !void {
        const parent = self.currentScope();
        const ascope = try self.openScope(parent, .annotation, .annotation_dcl, a.name, a.span);
        try self.pushScope(ascope);
        defer self.popScope();
        for (a.members) |*mbr| {
            switch (mbr.*) {
                .member => |*m| {
                    switch (m.member_type) {
                        .const_type => |*ts| try self.resolveTypeSpec(ts),
                        .any => {},
                        .scoped_name => |*sn| _ = try self.resolveScopedName(sn),
                    }
                    if (m.default) |*def| try self.resolveConstExpr(def);
                    _ = try self.defineSymbol(ascope, .state_member, m.name, m.span, null);
                },
                .enum_dcl => |*e| try self.analyzeEnumDcl(e),
                .const_dcl => |*c| try self.analyzeConstDcl(c),
                .typedef_dcl => |*td| try self.analyzeTypedefDcl(td),
            }
        }
    }

    // ---- misc ---------------------------------------------------------------

    fn analyzeImportDcl(self: *Analyzer, imp: *const ast.ImportDcl) !void {
        switch (imp.scope) {
            .scoped_name => {
                // Scoped-name imports (e.g. `import ::Foo;`) are not supported.
                // Use the string-literal form: import "file.idl";
                try self.addDiag(
                    .undeclared_identifier,
                    imp.span,
                    "scoped-name import not supported — use: import \"file.idl\";",
                    .{},
                );
            },
            .string_literal => {
                // The caller (main.zig) resolved this import and called
                // preloadScope() before analyze() was invoked.  Nothing to do.
            },
        }
    }

    /// Preload a dependency before analysis. Reopened modules are merged into
    /// analyzer-owned scopes. The dependency must outlive IR construction.
    pub fn preloadScope(self: *Analyzer, external_scope: *const Scope) !void {
        try self.mergeImportedScope(self.global_scope, external_scope);
    }

    fn mergeImportedScope(self: *Analyzer, dest: *Scope, source: *const Scope) anyerror!void {
        const alloc = self.arena.allocator();
        var it = source.symbols.iterator();
        while (it.next()) |entry| {
            var sym = entry.value_ptr.*;
            const lower = try self.toLower(sym.name);
            const existing = dest.symbols.get(lower);
            if (sym.tag == .module) {
                const dest_module = if (existing) |prior| blk: {
                    if (prior.tag != .module) continue;
                    break :blk prior.scope.?;
                } else blk: {
                    const child = try alloc.create(Scope);
                    child.* = Scope.init(.module, sym.name, dest);
                    sym.scope = child;
                    sym.is_imported = true;
                    try dest.symbols.put(alloc, lower, sym);
                    break :blk child;
                };
                try self.mergeImportedScope(dest_module, entry.value_ptr.scope.?);
            } else if (existing == null or isForwardOf(existing.?.tag, sym.tag)) {
                sym.is_imported = true;
                // An alias resolves here, where what it names may since be
                // complete, not in the imported file's scope.
                if (sym.alias_of != null) sym.alias_scope = dest;
                try dest.symbols.put(alloc, lower, sym);
            }
        }
    }

    fn resolveTypedName(self: *Analyzer, sn: *const ast.ScopedName) !void {
        _ = try self.resolveScopedName(sn);
    }
};

// ============================================================================
// Helpers
// ============================================================================

fn constTypeForSymbol(sym: Symbol) ?ConstType {
    return switch (sym.tag) {
        .enum_dcl => .{ .enumeration = sym.enum_decl orelse return null },
        .typedef_dcl => sym.typedef_const_type,
        else => .invalid,
    };
}

fn constValueFitsType(val: ConstValue, ty: ConstType, initializer_enum: ?*const ast.EnumDcl) bool {
    return switch (ty) {
        .base => |bt| constValueFitsBase(val, bt),
        .enumeration => |e| val == .enumerator and initializer_enum == e,
        .string => val == .string,
        .wide_string => val == .wide_string,
        .fixed_pt => val == .fixed_pt or val == .integer or val == .float,
        .invalid => false,
    };
}

fn constValueFitsBase(val: ConstValue, bt: ast.BaseTypeSpec) bool {
    return switch (bt) {
        .short,
        .long,
        .long_long,
        .unsigned_short,
        .unsigned_long,
        .unsigned_long_long,
        .octet,
        .int8,
        .int16,
        .int32,
        .int64,
        .uint8,
        .uint16,
        .uint32,
        .uint64,
        => switch (val) {
            .integer => true,
            else => false,
        },
        .float, .double, .long_double => switch (val) {
            .integer, .float, .long_float => true,
            else => false,
        },
        // const_eval coerces boolean/char operands to i64 for arithmetic
        // (intVal), so arithmetic expressions like `TRUE & TRUE` or `'a' + 1`
        // produce .integer.  Accept .integer as a compatible result per §7.4.3
        // C-arithmetic semantics.
        .char => switch (val) {
            .character, .integer => true,
            else => false,
        },
        .wchar => switch (val) {
            .wide_character, .integer => true,
            else => false,
        },
        .boolean => switch (val) {
            .boolean, .integer => true,
            else => false,
        },
        else => false, // any/object/value_base are not constant types
    };
}

/// Null means an earlier resolution error or a dependent template type.
fn discriminantForSymbol(sym: Symbol) ?Discriminant {
    return switch (constTypeForSymbol(sym) orelse return null) {
        .base => |bt| discriminantForBase(bt),
        .enumeration => |e| .{ .enumeration = e },
        else => .invalid,
    };
}

/// Classify a union discriminant base type (§7.4.8).
fn discriminantForBase(bt: ast.BaseTypeSpec) Discriminant {
    return switch (bt) {
        .short,
        .long,
        .long_long,
        .unsigned_short,
        .unsigned_long,
        .unsigned_long_long,
        .int8,
        .int16,
        .int32,
        .int64,
        .uint8,
        .uint16,
        .uint32,
        .uint64,
        .octet,
        .char,
        .wchar,
        .boolean,
        => .{ .base = bt },
        else => .invalid,
    };
}

fn unionDiscriminantSize(discriminant: Discriminant) ?u128 {
    return switch (discriminant) {
        .invalid => null,
        .enumeration => |e| e.enumerators.len,
        .base => |bt| switch (bt) {
            .boolean => 2,
            .int8, .uint8, .octet, .char => 1 << 8,
            .short, .unsigned_short, .int16, .uint16 => 1 << 16,
            .long, .unsigned_long, .int32, .uint32, .wchar => 1 << 32,
            .long_long, .unsigned_long_long, .int64, .uint64 => 1 << 64,
            else => unreachable,
        },
    };
}

fn constExprSpan(expr: *const ast.ConstExpr) ast.Span {
    return switch (expr.*) {
        inline else => |node| node.span,
    };
}

fn integerValueFitsBase(value: i128, base: ast.BaseTypeSpec) bool {
    return switch (base) {
        .int8 => std.math.cast(i8, value) != null,
        .int16, .short => std.math.cast(i16, value) != null,
        .int32, .long => std.math.cast(i32, value) != null,
        .int64, .long_long => std.math.cast(i64, value) != null,
        .uint8, .octet, .char => std.math.cast(u8, value) != null,
        .uint16, .unsigned_short => std.math.cast(u16, value) != null,
        .uint32, .unsigned_long, .wchar => std.math.cast(u32, value) != null,
        .uint64, .unsigned_long_long => std.math.cast(u64, value) != null,
        .boolean => value == 0 or value == 1,
        // Integer initializers of floating-point types are allowed.
        else => true,
    };
}

fn declaratorName(d: *const ast.Declarator) []const u8 {
    return switch (d.*) {
        .simple => |s| s.name,
        .array => |a| a.name,
    };
}

fn lowerSlice(src: []const u8, buf: []u8) []u8 {
    const n = @min(src.len, buf.len);
    for (src[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..n];
}

/// Bounds following a chain of typedefs, which can loop only in IDL the
/// analyzer rejects elsewhere.
const max_alias_hops = 64;

/// `resolveScopedName` from `from`, without diagnostics or potential-scope
/// introduction: for re-resolving a name already resolved once.
fn lookupScopedQuiet(sn: *const ast.ScopedName, from: *const Scope, global: *const Scope) ?Symbol {
    var sc: *const Scope = if (sn.absolute) global else from;
    var buf: [256]u8 = undefined;
    var sym: ?Symbol = null;
    for (sn.parts, 0..) |part, idx| {
        // Each part but the first is looked up in the scope the last opened.
        if (idx > 0) sc = sym.?.scope orelse return null;
        if (part.len > buf.len) return null;
        const lower = lowerSlice(part, &buf);
        sym = (if (idx == 0 and !sn.absolute) sc.lookupChain(lower) else sc.lookupLocal(lower)) orelse return null;
    }
    return sym;
}

/// True when `fwd_tag` is a forward declaration and `def_tag` is the
/// corresponding full definition (or the same forward tag, allowing repeated
/// forward declarations of the same entity).
fn isForwardOf(fwd_tag: SymbolTag, def_tag: SymbolTag) bool {
    return switch (fwd_tag) {
        .struct_fwd => def_tag == .struct_def or def_tag == .struct_fwd,
        .union_fwd => def_tag == .union_def or def_tag == .union_fwd,
        .interface_fwd => def_tag == .interface_def or def_tag == .interface_fwd,
        .valuetype_fwd => def_tag == .valuetype_def or def_tag == .valuetype_abs or def_tag == .valuetype_box or def_tag == .valuetype_fwd,
        .component_fwd => def_tag == .component_def or def_tag == .component_fwd,
        .event_fwd => def_tag == .event_def or def_tag == .event_fwd,
        .porttype_fwd => def_tag == .porttype_def or def_tag == .porttype_fwd,
        else => false,
    };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const parser_mod = @import("../parser.zig");

fn parseAndAnalyze(source: []const u8, alloc: std.mem.Allocator) !Analyzer {
    var arena_parse = std.heap.ArenaAllocator.init(alloc);
    defer arena_parse.deinit();
    var p = parser_mod.Parser.init(source, arena_parse.allocator());
    const spec = try p.parseSpecification();
    var analyzer = try Analyzer.init(alloc);
    errdefer analyzer.deinit();
    try analyzer.analyze(&spec);
    return analyzer;
}

test "analyzer: empty module" {
    var a = try parseAndAnalyze("module M {};", testing.allocator);
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    const sym = a.global_scope.lookupLocal("m");
    try testing.expect(sym != null);
    try testing.expect(sym.?.tag == .module);
}

test "analyzer: duplicate in module" {
    var a = try parseAndAnalyze(
        "module M { typedef long Foo; typedef short Foo; };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
    try testing.expect(a.diagnostics.items[0].kind == .duplicate_definition);
}

test "analyzer: module re-opening" {
    var a = try parseAndAnalyze(
        "module M { typedef long A; }; module M { typedef short B; };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    // Both A and B should be in M's scope.
    const m_sym = a.global_scope.lookupLocal("m");
    try testing.expect(m_sym != null);
    const m_scope = m_sym.?.scope.?;
    try testing.expect(m_scope.lookupLocal("a") != null);
    try testing.expect(m_scope.lookupLocal("b") != null);
}

test "analyzer: enumerator in enclosing scope" {
    var a = try parseAndAnalyze(
        "enum Color { Red, Green, Blue };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    // Enumerators go into the global scope, not into any nested scope.
    try testing.expect(a.global_scope.lookupLocal("red") != null);
    try testing.expect(a.global_scope.lookupLocal("green") != null);
    try testing.expect(a.global_scope.lookupLocal("blue") != null);
    try testing.expect(a.global_scope.lookupLocal("color") != null);
}

test "analyzer: enumerator collision" {
    var a = try parseAndAnalyze(
        "module M { enum A { X }; enum B { X }; };",
        testing.allocator,
    );
    defer a.deinit();
    // 'X' from enum A and 'X' from enum B both go into M's scope → duplicate.
    try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
    try testing.expect(a.diagnostics.items[0].kind == .duplicate_definition);
}

test "analyzer: typedef resolved in interface" {
    var a = try parseAndAnalyze(
        "typedef long MyInt; interface I { void op(in MyInt x); };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: undeclared type reference" {
    var a = try parseAndAnalyze(
        "interface I { void op(in NoSuchType x); };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expect(a.diagnostics.items.len >= 1);
    try testing.expect(a.diagnostics.items[0].kind == .undeclared_identifier);
}

test "analyzer: struct member names" {
    var a = try parseAndAnalyze(
        "struct Point { long x; long y; };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    const sym = a.global_scope.lookupLocal("point");
    try testing.expect(sym != null);
    const sscope = sym.?.scope.?;
    try testing.expect(sscope.lookupLocal("x") != null);
    try testing.expect(sscope.lookupLocal("y") != null);
}

test "analyzer: duplicate struct member" {
    var a = try parseAndAnalyze(
        "struct S { long x; short x; };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
    try testing.expect(a.diagnostics.items[0].kind == .duplicate_definition);
}

test "analyzer: const evaluation stored in symbol" {
    var a = try parseAndAnalyze(
        "const long SIZE = 10;",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    const sym = a.global_scope.lookupLocal("size");
    try testing.expect(sym != null);
    try testing.expect(sym.?.const_value != null);
    try testing.expectEqual(@as(i64, 10), sym.?.const_value.?.integer);
}

test "analyzer: qualified scoped name resolution" {
    var a = try parseAndAnalyze(
        "module M { typedef long T; }; typedef M::T Alias;",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: case inconsistency" {
    var a = try parseAndAnalyze(
        "typedef long MyType; typedef MyTYPE Alias;",
        testing.allocator,
    );
    defer a.deinit();
    // Should have one case-inconsistency diagnostic.
    try testing.expect(a.diagnostics.items.len >= 1);
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .case_inconsistency) break true;
    } else false;
    try testing.expect(found);
}

test "analyzer: forward declaration then definition" {
    var a = try parseAndAnalyze(
        "struct S; struct S { long x; };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    const sym = a.global_scope.lookupLocal("s");
    try testing.expect(sym != null);
    try testing.expect(sym.?.tag == .struct_def);
    try testing.expect(sym.?.scope != null);
}

test "analyzer: repeated forward declarations allowed" {
    var a = try parseAndAnalyze(
        "struct S; struct S;",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: all forward declaration types" {
    var a = try parseAndAnalyze(
        \\struct S;
        \\union U;
        \\interface I;
        \\struct S { long x; };
        \\union U switch(long) { case 1: long v; };
        \\interface I {};
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    try testing.expect(a.global_scope.lookupLocal("s").?.tag == .struct_def);
    try testing.expect(a.global_scope.lookupLocal("u").?.tag == .union_def);
    try testing.expect(a.global_scope.lookupLocal("i").?.tag == .interface_def);
}

test "analyzer: inherited name visible in derived interface" {
    var a = try parseAndAnalyze(
        \\interface Base { typedef long T; };
        \\interface Derived : Base { void op(in T x); };
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: transitive inheritance lookup" {
    var a = try parseAndAnalyze(
        \\interface A { typedef long T; };
        \\interface B : A {};
        \\interface C : B { void op(in T x); };
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: interface forward then definition" {
    var a = try parseAndAnalyze(
        "interface I; interface I { void op(); };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    try testing.expect(a.global_scope.lookupLocal("i").?.tag == .interface_def);
}

test "analyzer: potential scope violation" {
    // MyT is introduced into I's scope when op resolves the outer typedef.
    // Re-defining MyT inside I afterwards is a §7.5.3 violation.
    var a = try parseAndAnalyze(
        \\typedef long MyT;
        \\interface I {
        \\    void op(in MyT x);
        \\    typedef short MyT;
        \\};
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
    try testing.expect(a.diagnostics.items[0].kind == .potential_scope_violation);
}

test "analyzer: ambiguous name from multiple base interfaces" {
    // Both A and B directly define T — ambiguous in C.
    var a = try parseAndAnalyze(
        \\interface A { typedef long T; };
        \\interface B { typedef short T; };
        \\interface C : A, B {};
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
    try testing.expect(a.diagnostics.items[0].kind == .ambiguous_inherited_name);
}

test "analyzer: diamond inheritance not ambiguous" {
    // T from common ancestor Root is the same definition in both A and B.
    var a = try parseAndAnalyze(
        \\interface Root { typedef long T; };
        \\interface A : Root {};
        \\interface B : Root {};
        \\interface C : A, B {};
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

// ── const type-mismatch checks ────────────────────────────────────────────────

test "analyzer: const integer value matches integer type" {
    var a = try parseAndAnalyze("const long X = 42;", testing.allocator);
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: const integer literal matches float type" {
    // Integer literals are promotable to float/double per IDL §7.4.3.
    var a = try parseAndAnalyze("const float X = 3;", testing.allocator);
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: const float value matches float type" {
    var a = try parseAndAnalyze("const double X = 3.14;", testing.allocator);
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: const string value matches string type" {
    var a = try parseAndAnalyze("const string X = \"hello\";", testing.allocator);
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: const boolean value matches boolean type" {
    var a = try parseAndAnalyze("const boolean X = TRUE;", testing.allocator);
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: const string value for integer type is mismatch" {
    var a = try parseAndAnalyze("const long X = \"hello\";", testing.allocator);
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .const_type_mismatch) break true;
    } else false;
    try testing.expect(found);
}

test "analyzer: const integer value for string type is mismatch" {
    var a = try parseAndAnalyze("const string X = 42;", testing.allocator);
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .const_type_mismatch) break true;
    } else false;
    try testing.expect(found);
}

test "analyzer: const string value for boolean type is mismatch" {
    var a = try parseAndAnalyze("const boolean X = \"yes\";", testing.allocator);
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .const_type_mismatch) break true;
    } else false;
    try testing.expect(found);
}

test "analyzer: boolean arithmetic expression fits boolean type" {
    var a = try parseAndAnalyze("const boolean X = TRUE & TRUE;", testing.allocator);
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .const_type_mismatch) break true;
    } else false;
    try testing.expect(!found);
}

test "analyzer: char arithmetic expression fits char type" {
    var a = try parseAndAnalyze("const char X = 'a' + 1;", testing.allocator);
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .const_type_mismatch) break true;
    } else false;
    try testing.expect(!found);
}

test "analyzer: const float value for integer type is mismatch" {
    var a = try parseAndAnalyze("const long X = 3.14;", testing.allocator);
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .const_type_mismatch) break true;
    } else false;
    try testing.expect(found);
}

// ── union discriminant type checks ───────────────────────────────────────────

test "analyzer: union with integer discriminant is valid" {
    var a = try parseAndAnalyze(
        "union U switch(long) { case 1: long v; };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: union with boolean discriminant is valid" {
    var a = try parseAndAnalyze(
        "union U switch(boolean) { case TRUE: long v; };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: union with char discriminant is valid" {
    var a = try parseAndAnalyze(
        "union U switch(char) { case 'a': long v; };",
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: union with enum discriminant is valid" {
    var a = try parseAndAnalyze(
        \\enum Color { Red, Green };
        \\union U switch(Color) { case Red: long v; };
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
}

test "analyzer: union with float discriminant is invalid" {
    var a = try parseAndAnalyze(
        "union U switch(float) { case 1: long v; };",
        testing.allocator,
    );
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .invalid_discriminant_type) break true;
    } else false;
    try testing.expect(found);
}

test "analyzer: union with double discriminant is invalid" {
    var a = try parseAndAnalyze(
        "union U switch(double) { case 1: long v; };",
        testing.allocator,
    );
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .invalid_discriminant_type) break true;
    } else false;
    try testing.expect(found);
}

test "analyzer: union with struct discriminant is invalid" {
    var a = try parseAndAnalyze(
        \\struct S { long x; };
        \\union U switch(S) { case 1: long v; };
    ,
        testing.allocator,
    );
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .invalid_discriminant_type) break true;
    } else false;
    try testing.expect(found);
}

test "analyzer: typedef long discriminant is valid" {
    var a = try parseAndAnalyze(
        \\typedef long MyInt;
        \\union U switch(MyInt) { case 1: long v; };
    ,
        testing.allocator,
    );
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .invalid_discriminant_type) break true;
    } else false;
    try testing.expect(!found);
}

test "analyzer: typedef float discriminant is invalid" {
    var a = try parseAndAnalyze(
        \\typedef float BadFloat;
        \\union U switch(BadFloat) { case 1: long v; };
    ,
        testing.allocator,
    );
    defer a.deinit();
    const found = for (a.diagnostics.items) |d| {
        if (d.kind == .invalid_discriminant_type) break true;
    } else false;
    try testing.expect(found);
}

test "analyzer: union discriminant eligibility follows typedef chains" {
    var a = try parseAndAnalyze(
        \\module Source {
        \\    typedef string Text;
        \\    typedef Text Invalid;
        \\    typedef long Number, Array[2];
        \\    typedef Array InvalidArray;
        \\    enum Colour { red, blue };
        \\    typedef Colour ValidEnum;
        \\};
        \\module Consumer {
        \\    typedef long Text;
        \\    typedef Source::Invalid Bad;
        \\    typedef Source::InvalidArray BadArray;
        \\    typedef Source::Number Good;
        \\    typedef Source::ValidEnum GoodEnum;
        \\    union First switch(Bad) { case 1: long value; };
        \\    union Second switch(BadArray) { case 1: long value; };
        \\    union Third switch(Good) { case 1: long value; };
        \\    union Fourth switch(GoodEnum) { case Source::red: long value; };
        \\};
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 2), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expect(d.kind == .invalid_discriminant_type);
}

test "analyzer: duplicate union labels compare values and enumerator identity" {
    var a = try parseAndAnalyze(
        \\module M {
        \\    const long Two = 2;
        \\    enum Colour { red, blue };
        \\    union Numeric switch(long) {
        \\        case 2: case 2: long first;
        \\        case Two: case 1 + 1: long second;
        \\        default: long third;
        \\        default: long fourth;
        \\    };
        \\    union Symbolic switch(Colour) {
        \\        case red: long first;
        \\        case ::M::red: long second;
        \\        case blue: long third;
        \\    };
        \\    union Distinct switch(long) { case 2: long first; default: long second; };
        \\};
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 5), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.duplicate_union_label, d.kind);
}

test "analyzer: duplicate union labels normalize integer constant expressions to the switch kind" {
    var a = try parseAndAnalyze(
        \\typedef boolean Flag;
        \\typedef Flag SwitchFlag;
        \\const boolean Again = TRUE & TRUE;
        \\const char Letter = 'a' | 0;
        \\const wchar WideLetter = 97;
        \\union U switch(SwitchFlag) { case TRUE: long first; case Again: long second; case FALSE: long third; };
        \\union V switch(char) { case 'a': long first; case Letter: long second; };
        \\union W switch(wchar) { case L'a': long first; case WideLetter: long second; };
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 3), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.duplicate_union_label, d.kind);
}

test "analyzer: union case values match the discriminant type and range" {
    var a = try parseAndAnalyze(
        \\typedef octet Byte;
        \\typedef Byte Tag;
        \\union ByteCases switch(Tag) {
        \\    case 0: long first;
        \\    case 255: long last;
        \\    case -1: long negative;
        \\    case 255 + 1: long too_large;
        \\    case "text": long wrong_type;
        \\    case 2 / 0: long bad_expr;
        \\};
        \\union SignedCases switch(int8) {
        \\    case -128: long first;
        \\    case 127: long last;
        \\    case -129: long too_small;
        \\    case 128: long too_large;
        \\};
        \\union WideCases switch(long long) {
        \\    case -9223372036854775808: long first;
        \\    case 9223372036854775807: long last;
        \\    case -9223372036854775808 / -1: long bad_expr;
        \\};
        \\union Flags switch(boolean) { case TRUE: long yes; case 2: long invalid; };
        \\union Letters switch(char) { case 'a': long valid; case 256: long invalid; };
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 9), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.invalid_union_label, d.kind);
}

test "analyzer: union case bounds for wide and unsigned discriminants" {
    var a = try parseAndAnalyze(
        \\enum Colour { red };
        \\union EnumCase switch(Colour) { case 0: long invalid; };
        \\union Letter switch(wchar) { case L'a': long valid; case -1: long invalid; };
        \\union SignedShort switch(short) { case 32768: long invalid; };
        \\union SignedLong switch(long) { case 2147483648: long invalid; };
        \\union UnsignedShort switch(unsigned short) { case 65536: long invalid; };
        \\union UnsignedLong switch(unsigned long) { case 4294967296: long invalid; };
        \\union UnsignedWide switch(unsigned long long) { case -1: long invalid; };
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 7), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.invalid_union_label, d.kind);
}

test "analyzer: default requires an otherwise unhandled discriminant value" {
    var a = try parseAndAnalyze(
        \\enum Colour { red, green, blue };
        \\typedef boolean Flag;
        \\typedef Flag FlagAlias;
        \\const boolean On = TRUE & TRUE;
        \\union FullBool switch(FlagAlias) {
        \\    default: long fallback;
        \\    case On: case FALSE: long values;
        \\};
        \\union FullEnum switch(Colour) {
        \\    case red: case green: long warm;
        \\    case blue: default: long cool;
        \\};
        \\union PartialBool switch(Flag) { case FALSE: long off; default: long otherwise; };
        \\union PartialEnum switch(Colour) { case red: long warm; default: long otherwise; };
        \\union WithoutDefault switch(boolean) { case TRUE: long yes; case FALSE: long no; };
        \\union DefaultOnly switch(boolean) { default: long value; };
        \\union PartialShort switch(short) { case 0: long first; default: long other; };
        \\union PartialLong switch(long) { case 0: long first; default: long other; };
        \\union PartialWide switch(long long) { case 0: long first; default: long other; };
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 2), a.diagnostics.items.len);
    for (a.diagnostics.items) |diag| {
        try testing.expectEqual(DiagnosticKind.unreachable_union_default, diag.kind);
    }
}

test "analyzer: bit values sit at their @position, else just after the one before" {
    // IDL 4.2 §7.4.13.4.3.3's examples, valid and not.
    var ok = try parseAndAnalyze(
        \\const unsigned short FOUR = 4;
        \\@bit_bound(8) bitmask Sparse { @position(0) flag0, @position(1) flag1, @position(FOUR) flag4, @position(6) flag6 };
        \\bitmask Mixed { @position(0) m0, m1, @position(4) m4, @position(2) m2, m3 };
        \\@bit_bound(64) bitmask Wide { @position(63) top };
        \\const unsigned short EIGHT = 8;
        \\@bit_bound(EIGHT - 2) bitmask Narrow { @position(5) n5 };
    ,
        testing.allocator,
    );
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 0), ok.diagnostics.items.len);

    const bad = [_][]const u8{
        "bitmask Dup { @position(0) flag0, flag1, @position(4) flag4, @position(2) flag2, flag3, flagx };",
        "@bit_bound(8) bitmask Over { @position(8) flag8 };",
        "bitmask Default32 { @position(31) a, b };",
        "@bit_bound(65) bitmask TooWide { a };",
        "@bit_bound(-1) bitmask NegativeBound { a };",
        "@bit_bound(0) bitmask ZeroBound { a };",
        "@bit_bound bitmask NoBound { a };",
        "bitmask Negative { @position(-1) a };",
        "bitmask NoValue { @position a };",
    };
    for (bad) |src| {
        var a = try parseAndAnalyze(src, testing.allocator);
        defer a.deinit();
        try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
        try testing.expectEqual(DiagnosticKind.invalid_bitmask, a.diagnostics.items[0].kind);
    }
}

test "analyzer: a member of an incomplete type must be @external or a sequence's element" {
    var ok = try parseAndAnalyze(
        \\union Node;
        \\typedef sequence<Node> NodeSeq;
        \\struct Wrap { @external Node child; NodeSeq kids; sequence<Node> more; };
        \\union Node switch (octet) { case 1: long leaf; case 2: Wrap wrapped; };
        \\struct List { long v; @optional @external List next; @external(TRUE) List also; };
        \\struct After { Node n; Wrap w; };
        \\const boolean On = TRUE;
        \\struct S;
        \\typedef S Alias;
        \\typedef sequence<Alias> AliasSeq;
        \\struct S { @external(On) S again; @external Alias self; AliasSeq kids; };
        \\struct T { Alias s; };
        \\struct U { @external(Undeclared) U next; };
    ,
        testing.allocator,
    );
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 0), ok.diagnostics.items.len);

    const bad = [_][]const u8{
        "union U; struct S { U uv; }; union U switch (octet) { case 1: S sv; };",
        "struct S; struct T { S sv; }; struct S { long v; };",
        "struct List { long v; @optional List next; };",
        "struct List { long v; @external(FALSE) List next; };",
        "union U switch (long) { case 1: U again; case 2: long l; };",
        // A constant is evaluated as the IR builder evaluates it.
        "const boolean Off = FALSE; struct List { long v; @external(Off) List next; };",
        "const boolean Off = FALSE; const boolean Same = Off; struct List { long v; @external(Same) List next; };",
        // Aliases are followed, through each other, to what they name.
        "struct S; typedef S Alias; struct S { Alias self; };",
        "struct S; typedef S Alias; typedef Alias Again; struct S { Again self; };",
        "struct S; typedef S Pair[2]; struct S { Pair self; };",
        "module M { struct S; typedef S Alias; }; module M { struct S { Alias self; }; };",
        "module M { struct S; }; typedef ::M::S Alias; module M { struct S { Alias self; }; };",
    };
    for (bad) |src| {
        var a = try parseAndAnalyze(src, testing.allocator);
        defer a.deinit();
        try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
        try testing.expectEqual(DiagnosticKind.incomplete_member_type, a.diagnostics.items[0].kind);
    }
}

test "analyzer: @try_construct placement and values, with locations" {
    const ok = [_][]const u8{
        "struct S { @try_construct(TRIM) string<4> name; @try_construct long a; @try_construct(DISCARD) long b; };",
        "struct S { sequence<@try_construct(TRIM) string<4>, 10> q; map<@try_construct string, @try_construct(TRIM) sequence<long>> m; };",
        "typedef string<4> S4; typedef S4 Again; struct S { @try_construct(TRIM) Again a; };",
        "enum E { A, B }; union U switch (@try_construct(USE_DEFAULT) E) { case A: @try_construct(TRIM) string<2> s; };",
    };
    for (ok) |src| {
        var a = try parseAndAnalyze(src, testing.allocator);
        defer a.deinit();
        try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    }
    const bad = [_]struct { src: []const u8, column: u32 }{
        .{ .src = "struct S { @try_construct(TRIM) long a; };", .column = 12 },
        .{ .src = "struct S { @try_construct(KEEP) long a; };", .column = 12 },
        .{ .src = "struct S { @try_construct(TRIM) string<4> a[2]; };", .column = 12 },
        .{ .src = "struct T { long x; }; struct S { @try_construct(TRIM) T held; };", .column = 34 },
        .{ .src = "typedef long L; struct S { @try_construct(TRIM) L held; };", .column = 28 },
        .{ .src = "typedef string<4> A[3]; struct S { @try_construct(TRIM) A held; };", .column = 36 },
        .{ .src = "typedef string<4> S4; typedef S4 A[3]; typedef A Again; struct S { @try_construct(TRIM) Again held; };", .column = 68 },
        .{ .src = "typedef long L; struct S { sequence<@try_construct(TRIM) L> q; };", .column = 37 },
        .{ .src = "struct S { sequence<@key long> q; };", .column = 21 },
        .{ .src = "struct S { sequence<@try_construct(TRIM) long> q; };", .column = 21 },
        .{ .src = "struct S { map<string, @optional long> m; };", .column = 24 },
        .{ .src = "union U switch (@key long) { case 1: long x; };", .column = 17 },
        .{ .src = "union U switch (@optional long) { case 1: long x; };", .column = 17 },
        .{ .src = "enum E { A }; union U switch (@try_construct(TRIM) E) { case A: long x; };", .column = 31 },
    };
    for (bad) |case| {
        var a = try parseAndAnalyze(case.src, testing.allocator);
        defer a.deinit();
        try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
        try testing.expectEqual(DiagnosticKind.invalid_annotation, a.diagnostics.items[0].kind);
        try testing.expectEqual(case.column, a.diagnostics.items[0].span.start.column);
    }
}

test "analyzer: a parameter, result or attribute may not be of an incomplete type" {
    // Defined first, or reached through a sequence: complete enough.
    var ok = try parseAndAnalyze(
        \\struct S;
        \\typedef S Alias;
        \\typedef sequence<S> SSeq;
        \\interface Early { void put(in SSeq items, in sequence<Alias> more); };
        \\struct S { long x; };
        \\interface Late { S get(in S sv, in Alias a); attribute Alias at; readonly attribute S ro; };
        \\@callback interface L { void on(in S sv); };
    ,
        testing.allocator,
    );
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 0), ok.diagnostics.items.len);

    const bad = [_][]const u8{
        "struct S; @callback interface L { void on(in S sv); }; struct S { long x; };",
        "union U; interface I { void put(inout U uv); }; union U switch (long) { case 1: long a; };",
        "struct S; interface I { oneway void put(in S sv); }; struct S { long x; };",
        "struct S; interface I { S get(); }; struct S { long x; };",
        "struct S; interface I { attribute S at; }; struct S { long x; };",
        "struct S; interface I { readonly attribute S ro; }; struct S { long x; };",
        // Through an alias, and an array alias.
        "struct S; typedef S Alias; interface I { void put(in Alias a); }; struct S { long x; };",
        "struct S; typedef S Pair[2]; interface I { void put(in Pair p); }; struct S { long x; };",
    };
    for (bad) |src| {
        var a = try parseAndAnalyze(src, testing.allocator);
        defer a.deinit();
        try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
        try testing.expectEqual(DiagnosticKind.incomplete_type_use, a.diagnostics.items[0].kind);
    }
}

test "analyzer: an exception is no type, and appears only in a raises clause" {
    const bad = [_][]const u8{
        "exception E { long v; }; struct S { E fault; };",
        "exception E { long v; @external @optional E again; };",
        "exception E { long v; }; struct S { sequence<E> faults; };",
        "exception E { long v; }; typedef E Alias;",
        "exception E { long v; }; union U switch (long) { case 1: E fault; };",
        "exception E { long v; }; interface I { void op(in E fault); };",
        "exception E { long v; }; interface I { E op(); };",
    };
    for (bad) |src| {
        var a = try parseAndAnalyze(src, testing.allocator);
        defer a.deinit();
        try testing.expectEqual(@as(usize, 1), a.diagnostics.items.len);
        try testing.expectEqual(DiagnosticKind.exception_as_type, a.diagnostics.items[0].kind);
    }
    var ok = try parseAndAnalyze("struct Leaf { long v; }; exception E { @external Leaf at; @optional string why; }; interface I { void op() raises (E); };", testing.allocator);
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 0), ok.diagnostics.items.len);
}

test "analyzer: octet default requires all 256 distinct values to be unreachable" {
    const alloc = testing.allocator;
    var source: std.Io.Writer.Allocating = .init(alloc);
    defer source.deinit();
    try source.writer.writeAll("union U switch(octet) {\n");
    for (0..255) |value| try source.writer.print("case {d}:\n", .{value});
    try source.writer.writeAll("long values;\n");
    const before_last_case = source.written().len;

    try source.writer.writeAll("default: long fallback; };");
    var partial = try parseAndAnalyze(source.written(), alloc);
    defer partial.deinit();
    try testing.expectEqual(@as(usize, 0), partial.diagnostics.items.len);

    source.writer.end = before_last_case;
    try source.writer.writeAll("case 255: long last; default: long fallback; };");
    var full = try parseAndAnalyze(source.written(), alloc);
    defer full.deinit();
    try testing.expectEqual(@as(usize, 1), full.diagnostics.items.len);
    try testing.expectEqual(DiagnosticKind.unreachable_union_default, full.diagnostics.items[0].kind);
}

test "analyzer: constant typedefs retain their declaring type and enum identity" {
    var a = try parseAndAnalyze(
        \\module Source {
        \\    typedef long Count;
        \\    typedef Count Total;
        \\    typedef string Text;
        \\    enum Colour { red, green };
        \\    typedef Colour Shade;
        \\    const Shade Chosen = red;
        \\};
        \\module Consumer {
        \\    typedef string Count;
        \\    enum Colour { red, green };
        \\    const Source::Total GoodCount = 42;
        \\    const Source::Text GoodText = "text";
        \\    const Source::Shade GoodShade = Source::Chosen;
        \\    const Source::Total BadCount = "text";
        \\    const Source::Text BadText = 42;
        \\    const Source::Shade BadShade = red;
        \\    const Colour BadNumber = 0;
        \\    typedef long Array[2];
        \\    const Array BadArray = 1;
        \\};
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 5), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.const_type_mismatch, d.kind);
}

test "analyzer: integer constant initializers fit the resolved base type" {
    var a = try parseAndAnalyze(
        \\typedef octet Byte;
        \\typedef Byte Tag;
        \\const Tag Last = 255;
        \\const Tag TooLarge = Last + 1;
        \\const Tag BelowZero = -1;
        \\const int8 Low = -128;
        \\const int8 High = 127;
        \\const int8 BelowLow = Low - 1;
        \\const int8 AboveHigh = High + 1;
        \\const unsigned short Limit = 65535;
        \\const unsigned short AboveLimit = 65536;
        \\const uint32 WideLimit = 4294967295;
        \\const uint32 AboveWideLimit = WideLimit + 1;
        \\const unsigned long long Negative = -1;
        \\const long long Minimum = -9223372036854775808;
        \\const double IntegralDouble = 42;
        \\const boolean On = TRUE & TRUE;
        \\const boolean BadFlag = 2;
        \\const char Letter = 'a' + 1;
        \\const char BadLetter = 256;
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 9), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.const_value_out_of_range, d.kind);
}

test "analyzer: bounded string constants count decoded IDL characters through aliases" {
    var a = try parseAndAnalyze(
        \\module Source {
        \\    const long Limit = 1 + 1;
        \\    typedef string<Limit> Text;
        \\    typedef Text Alias;
        \\    typedef wstring<Limit> Wide;
        \\    const string EscapedBytes = "\xC3" "\xA9";
        \\    const wstring WideText = L"\u03A9" L"\uD83D\uDE00";
        \\};
        \\module Consumer {
        \\    const long Limit = 1;
        \\    const Source::Alias NarrowFit = "é" "x";
        \\    const Source::Alias EscapedFit = Source::EscapedBytes;
        \\    const Source::Wide WideFit = Source::WideText;
        \\    const string<1> Empty = "";
        \\    const string<1> EscapedTooLong = Source::EscapedBytes;
        \\    const Source::Alias NarrowTooLong = "éxy";
        \\    const Source::Wide WideTooLong = L"\u03A9" L"xy";
        \\    const wstring<1> DirectTooLong = Source::WideText;
        \\};
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 4), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.const_value_out_of_range, d.kind);
}

test "analyzer: string constant bounds must be positive integer expressions" {
    var a = try parseAndAnalyze(
        \\const string<0> Zero = "";
        \\typedef wstring<-1> Negative;
        \\const string<4 / 0> InvalidExpression = "";
        \\const string<TRUE> InvalidType = "";
        \\const string<Missing> Unknown = "";
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 5), a.diagnostics.items.len);
    for (a.diagnostics.items[0..4]) |d| try testing.expectEqual(DiagnosticKind.invalid_string_bound, d.kind);
    try testing.expectEqual(DiagnosticKind.undeclared_identifier, a.diagnostics.items[4].kind);
}

test "analyzer: float constant initializers fit the resolved single-precision range" {
    var a = try parseAndAnalyze(
        \\typedef float FloatType;
        \\typedef FloatType Alias;
        \\const Alias Maximum = 3.4028234663852886e38;
        \\const Alias Minimum = -3.4028234663852886e38;
        \\const Alias Approximation = 0.1;
        \\const Alias Tie = 16777217.0;
        \\const Alias IntegerTie = 16777217;
        \\const double FromFloat = Tie;
        \\const double FromIntegerFloat = IntegerTie + 1.0;
        \\const Alias Small = -1e-80;
        \\const double DoubleValue = 1e39;
        \\const float TooLarge = DoubleValue;
        \\const Alias TooNegative = -1e39;
        \\const Alias Product = 1e20 * 1e20;
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 3), a.diagnostics.items.len);
    for (a.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.const_value_out_of_range, d.kind);
    try testing.expectEqual(@as(f64, 16777216), a.global_scope.lookupLocal("fromfloat").?.const_value.?.float);
    try testing.expectEqual(@as(f64, 16777217), a.global_scope.lookupLocal("fromintegerfloat").?.const_value.?.float);
    const small = a.global_scope.lookupLocal("small").?.const_value.?.float;
    try testing.expectEqual(@as(u64, 1) << 63, @as(u64, @bitCast(small)));
}

test "analyzer: double constant references observe binary64 rounding" {
    var a = try parseAndAnalyze(
        \\typedef double DoubleType;
        \\const DoubleType Rounded = 9007199254740993;
        \\const double Difference = Rounded - 9007199254740992;
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), a.diagnostics.items.len);
    try testing.expectEqual(@as(f64, 9007199254740992), a.global_scope.lookupLocal("rounded").?.const_value.?.float);
    try testing.expectEqual(@as(f64, 0), a.global_scope.lookupLocal("difference").?.const_value.?.float);
}

test "analyzer: long double expressions preserve extended precision and range" {
    var a = try parseAndAnalyze(
        \\typedef long double Extended;
        \\const Extended Precise = 1.0 + 8.67361737988403547205962240695953369140625e-19;
        \\const Extended Delta = Precise - 1.0;
        \\const Extended Large = 1e400;
        \\const Extended NegativeZero = -0.0;
        \\const double DeltaDouble = Precise - 1.0;
        \\const double TooLarge = Large;
        \\const float TooLargeSingle = Large;
        \\const Extended Overflow = 1e4000 * 1e4000;
    ,
        testing.allocator,
    );
    defer a.deinit();
    try testing.expectEqual(@as(usize, 3), a.diagnostics.items.len);
    try testing.expectEqual(DiagnosticKind.const_value_out_of_range, a.diagnostics.items[0].kind);
    try testing.expectEqual(DiagnosticKind.const_value_out_of_range, a.diagnostics.items[1].kind);
    try testing.expectEqual(DiagnosticKind.const_eval_error, a.diagnostics.items[2].kind);
    try testing.expectEqual(@as(f128, 0x1p-60), a.global_scope.lookupLocal("delta").?.const_value.?.long_float);
    try testing.expectEqual(@as(f64, 0x1p-60), a.global_scope.lookupLocal("deltadouble").?.const_value.?.float);
    try testing.expect(std.math.signbit(a.global_scope.lookupLocal("negativezero").?.const_value.?.long_float));
}

test "analyzer: an imported alias names what this file completes" {
    const alloc = testing.allocator;
    var base_arena = std.heap.ArenaAllocator.init(alloc);
    defer base_arena.deinit();
    var base_p = parser_mod.Parser.init("module M { struct S; typedef S Alias; };", base_arena.allocator());
    const base_spec = try base_p.parseSpecification();
    var base_az = try Analyzer.init(alloc);
    defer base_az.deinit();
    try base_az.analyze(&base_spec);

    const sources = [_]struct { []const u8, usize }{
        .{ "module M { struct S { long v; }; struct T { Alias a; }; };", 0 },
        .{ "module M { struct S { Alias self; }; };", 1 },
    };
    for (sources) |case| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var p = parser_mod.Parser.init(case[0], arena.allocator());
        const spec = try p.parseSpecification();
        var az = try Analyzer.init(alloc);
        defer az.deinit();
        try az.preloadScope(base_az.global_scope);
        try az.analyze(&spec);
        try testing.expectEqual(case[1], az.diagnostics.items.len);
        for (az.diagnostics.items) |d| try testing.expectEqual(DiagnosticKind.incomplete_member_type, d.kind);
    }
}

test "analyzer: bitfields are 1 to 64 bits and fit their destination, and a bitset takes at most 64" {
    var ok = try parseAndAnalyze(
        \\bitset Low { bitfield<3> x y; bitfield<2>; bitfield<8, octet> o; bitfield<1, boolean> f; };
        \\bitset Full : Low { bitfield<47> z; };
    , testing.allocator);
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 0), ok.diagnostics.items.len);

    var a = try parseAndAnalyze(
        \\bitset Over { bitfield<65> a; };
        \\bitset Narrow { bitfield<9, octet> a; };
        \\bitset Float { bitfield<3, float> a; };
        \\bitset Wide { bitfield<40> a; bitfield<40> b; };
        \\bitset Names { bitfield<33> a b; };
        \\bitset Base { bitfield<60> a; };
        \\bitset Derived : Base { bitfield<5> b; };
        \\struct NotBits { long v; };
        \\bitset Odd : NotBits { bitfield<1> a; };
        \\bitset Self : Self { bitfield<1> a; };
    , testing.allocator);
    defer a.deinit();
    const want = [_][]const u8{
        "a bitfield holds 1 to 64 bits",
        "a 9-bit bitfield doesn't fit its 8-bit destination type",
        "a bitfield's destination type is boolean, octet or an integer type",
        "bitset 'Wide' takes 80 bits; a bitset is encoded as one integer of at most 64 bits",
        "bitset 'Names' takes 66 bits;",
        "bitset 'Derived' takes 65 bits, its base's included;",
        "bitset 'Odd' inherits from 'NotBits', which is not a bitset",
        "bitset 'Self' cannot inherit from itself",
    };
    try testing.expectEqual(want.len, a.diagnostics.items.len);
    for (a.diagnostics.items, want) |d, w| {
        try testing.expectEqual(DiagnosticKind.invalid_bitset, d.kind);
        try testing.expect(std.mem.indexOf(u8, d.message, w) != null);
    }
}

test "analyzer: an imported bitset base counts toward the 64-bit limit" {
    const alloc = testing.allocator;
    var base_arena = std.heap.ArenaAllocator.init(alloc);
    defer base_arena.deinit();
    var base_p = parser_mod.Parser.init("module M { bitset Full { bitfield<64> a; }; bitset Half { bitfield<32> a; }; };", base_arena.allocator());
    const base_spec = try base_p.parseSpecification();
    var base_az = try Analyzer.init(alloc);
    defer base_az.deinit();
    try base_az.analyze(&base_spec);

    const sources = [_]struct { []const u8, usize }{
        .{ "module N { bitset Fits : M::Half { bitfield<32> b; }; };", 0 },
        .{ "module N { bitset Over : M::Full { bitfield<1> b; }; };", 1 },
    };
    for (sources) |case| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var p = parser_mod.Parser.init(case[0], arena.allocator());
        const spec = try p.parseSpecification();
        var az = try Analyzer.init(alloc);
        defer az.deinit();
        try az.preloadScope(base_az.global_scope);
        try az.analyze(&spec);
        try testing.expectEqual(case[1], az.diagnostics.items.len);
        for (az.diagnostics.items) |d| {
            try testing.expectEqual(DiagnosticKind.invalid_bitset, d.kind);
            try testing.expect(std.mem.indexOf(u8, d.message, "takes 65 bits, its base's included") != null);
        }
    }
}
