//! IR (Intermediate Representation) types for IDL 4.2.
//!
//! The IR is the clean, resolved data structure that backends consume.
//! It is built from the (AST + Analyzer) pair by `builder.zig`.
//!
//! Key properties:
//!   - All scoped-name type references are resolved to direct `*TypeDecl` pointers.
//!   - Forward declarations are collapsed; only full definitions appear.
//!   - Well-known OMG annotations are pre-interpreted into typed fields.
//!     Unknown / vendor annotations are preserved as `RawAnnotation` slices.
//!   - Module re-opening is merged; each module appears exactly once.
//!   - Source order within each module is preserved.
//!   - All data is owned by `Spec.arena`; freeing the arena frees everything.

const std = @import("std");
const ast = @import("../ast.zig");

// ── Annotations ───────────────────────────────────────────────────────────────

/// A value stored in an annotation parameter.
/// Mirrors `scope.ConstValue` but lives in the IR arena — owned by `Spec`.
pub const AnnotationParamValue = union(enum) {
    integer: i128,
    float: f64,
    long_float: f128,
    fixed_pt: []const u8,
    boolean: bool,
    character: u8,
    wide_character: u32,
    string: []const u8,
    wide_string: []const u32,
    /// Last component of a scoped-name expression (e.g. annotation enum values).
    scoped_name: []const u8,
};

/// One parameter in an annotation application.
/// `name` is `null` for positional parameters (`@Foo(42)`).
/// `name` is non-null for named parameters (`@Foo(language="cpp")`).
pub const AnnotationParam = struct {
    name: ?[]const u8,
    value: AnnotationParamValue,
};

/// A raw / uninterpreted annotation — for `@verbatim`, `@unit`, vendor
/// annotations, and any annotation the builder does not pre-interpret.
/// Backends that understand a particular annotation inspect `name`, filter by
/// `params` (e.g. a C++ backend filters `@verbatim` by `language`), and
/// iterate over `params` to read values.
pub const RawAnnotation = struct {
    /// Simple (last-component) lowercase name, e.g. `"verbatim"`, `"unit"`.
    name: []const u8,
    span: ast.Span,
    /// Parameters supplied with this annotation, in declaration order.
    /// Empty for `@Foo` (no parens).
    params: []const AnnotationParam = &.{},
};

/// Extensibility kind, derived from `@extensibility` / `@final` /
/// `@appendable` / `@mutable`.  Default is `final` per IDL4 §8.3.1.
pub const Extensibility = enum { final, appendable, mutable };

pub const AutoId = enum { sequential, hash };

/// Pre-interpreted annotations on a type declaration (struct, union, enum, …).
pub const TypeAnnotations = struct {
    /// `@autoid`, explicit or inherited from a module; member-ID resolution
    /// records the effective mode on structs and unions.
    autoid: ?AutoId = null,
    extensibility: Extensibility = .final,
    /// `@topic` — this type is a DDS topic type.
    is_topic: bool = false,
    /// `@nested` — suppress DataWriter/DataReader generation for this type.
    is_nested: bool = false,
    /// `@pl_retain_unknown` — on a `@mutable` struct with `--zig-pl-cdr`: the
    /// generated `deserializeFromPlCdr` keeps every parameter it has no member
    /// for (`zidl_cdr.RawParam` entries in an `unknown_params` field) and
    /// `serializePlCdr` replays them, so a decode/re-encode round trip is
    /// lossless. Internal annotation for the RTPS discovery codec; not for user
    /// IDL. Ignored on non-`@mutable` types and without `--zig-pl-cdr`.
    pl_retain_unknown: bool = false,
    raw: []const RawAnnotation = &.{},
};

/// What a reader does when a member or element can't be constructed from
/// the received value (XTypes 1.3 §7.2.2.7, Table 11): `@try_construct`.
pub const TryConstruct = enum {
    /// The containing object can't be constructed either (the default).
    discard,
    /// The member or element takes its default value.
    use_default,
    /// A string, sequence or map too long for its bound keeps what fits.
    trim,
};

/// Pre-interpreted annotations on a struct member or union case.
pub const MemberAnnotations = struct {
    /// `@key` — this member is part of the DDS key.
    is_key: bool = false,
    /// `@optional` — member may be absent in the wire encoding (XTYPES).
    is_optional: bool = false,
    /// `@external` — the member is held apart from its container (XTypes 1.3
    /// §7.3.1.2.1.4), so a type may contain itself.
    is_external: bool = false,
    /// `@id(N)` — explicit XTYPES member ID.  Null when not specified.
    id: ?u32 = null,
    /// Explicit @hashid value; empty string means the member's own name.
    hash_id: ?[]const u8 = null,
    /// Canonical ID assigned after all local/imported declarations are filled.
    resolved_id: ?u32 = null,

    /// `@must_understand` — receivers that don't know this member must drop.
    must_understand: bool = false,
    /// `@try_construct` — see `TryConstruct`.
    try_construct: TryConstruct = .discard,
    /// `@pl_repeated` — serialize as one PID entry per element (RTPS repeated-parameter
    /// encoding).  Only valid on `sequence<T>` members inside `@mutable` structs when
    /// `--zig-pl-cdr` is in effect.  Validated in the IR builder.
    is_pl_repeated: bool = false,
    /// `@default(V)` — vendor annotation providing a non-zero default value.
    /// Used by all backends: C emits `apply_defaults` for optional+default members;
    /// C++, Zig, and Java emit inline initializers for both optional and non-optional members.
    default_value: ?AnnotationParamValue = null,
    /// The value of a `@default` naming a constant (`@default(X)`,
    /// `@default(::M::X)`), resolved as IDL scoping resolves the name.
    /// `default_value` keeps the name (its last part) for backends that refer
    /// to the constant; a backend that cannot (C, whose constants are
    /// module-prefixed macros) uses this. Null for anything else, enumerators
    /// included.
    default_constant: ?AnnotationParamValue = null,
    raw: []const RawAnnotation = &.{},
    /// Fallback supports manually constructed IR; built struct/union Specs resolve IDs.
    pub fn memberId(self: MemberAnnotations, fallback: u32) u32 {
        return self.resolved_id orelse self.id orelse fallback;
    }

    /// Whether the member's wire header carries must-understand:
    /// `@must_understand`, or a key member, whose must-understand attribute
    /// XTypes 1.3 fixes at true (7.2.2.4.4.4.8; M_FLAG per 7.4.3.5.3).
    /// TypeObject member flags keep `@must_understand` alone: 1.3 defines
    /// IS_MUST_UNDERSTAND and IS_KEY as separate flags (Annex B), and type
    /// hashes must match Cyclone's and OpenDDS's, which do the same.
    pub fn wireMustUnderstand(self: MemberAnnotations) bool {
        return self.must_understand or self.is_key;
    }
};

/// Pre-interpreted annotations on an enum or bitmask declaration.
pub const EnumAnnotations = struct {
    /// `@bit_bound(N)` — explicit storage width.  Null = implementation default.
    bit_bound: ?u16 = null,
    /// `@final` / `@appendable` / `@mutable` / `@extensibility` on an enum or
    /// bitmask. It does not change the encoding, only type assignability
    /// (and so the XTypes TypeObject flags).
    extensibility: Extensibility = .final,
    raw: []const RawAnnotation = &.{},
};

// ── Resolved type reference ───────────────────────────────────────────────────

/// Follow dimension-less typedefs to the aliased type. Stops at an array
/// typedef, which is a distinct (array) type.
pub fn resolveAlias(tr: TypeRef) TypeRef {
    var t = tr;
    while (true) {
        switch (t) {
            .named => |td| switch (td) {
                .typedef => |td2| if (td2.dimensions.len == 0) {
                    t = td2.type_ref;
                    continue;
                },
                else => {},
            },
            else => {},
        }
        return t;
    }
}

/// A fully resolved type reference.  No scoped names remain — every named
/// reference is a pointer to the `TypeDecl` node in the IR arena.
pub const TypeRef = union(enum) {
    /// A built-in IDL primitive type (long, float, boolean, …).
    base: ast.BaseTypeSpec,
    /// A named user-defined type.  Points into the IR arena.
    named: TypeDecl,
    /// `sequence<T>` or `sequence<T, N>`.
    sequence: struct { element: *const TypeRef, bound: ?u64, element_try_construct: TryConstruct = .discard },
    /// `string` or `string<N>`.  Null = unbounded.
    string: ?u64,
    /// `wstring` or `wstring<N>`.  Null = unbounded.
    wstring: ?u64,
    /// `fixed<D,S>`.
    fixed_pt: struct { digits: u8, scale: u8 },
    /// `map<K,V>` or `map<K,V,N>`.
    map: struct {
        key: *const TypeRef,
        value: *const TypeRef,
        bound: ?u64,
        key_try_construct: TryConstruct = .discard,
        value_try_construct: TryConstruct = .discard,
    },
};

// ── Named type declarations ───────────────────────────────────────────────────

/// Every kind of named type that can appear as a `TypeRef.named`.
/// Each variant is a pointer into the IR arena.
pub const TypeDecl = union(enum) {
    struct_: *Struct,
    union_: *Union,
    enum_: *Enum,
    typedef: *Typedef,
    bitset: *Bitset,
    bitmask: *Bitmask,
    exception: *Exception,
    native: *Native,
    interface: *Interface,
};

/// Return the simple (unqualified) name of any TypeDecl.
pub fn typeDeclName(td: TypeDecl) []const u8 {
    return switch (td) {
        inline else => |p| p.name,
    };
}

/// Return the fully qualified name of any TypeDecl.
pub fn typeDeclQualifiedName(td: TypeDecl) []const u8 {
    return switch (td) {
        inline else => |p| p.qualified_name,
    };
}

/// Return the source span of any TypeDecl.
pub fn typeDeclSpan(td: TypeDecl) ast.Span {
    return switch (td) {
        inline else => |p| p.span,
    };
}

// ── Struct ────────────────────────────────────────────────────────────────────

pub const Struct = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    /// IDL struct inheritance (`struct Derived : Base`).  Null if none.
    base: ?TypeDecl = null,
    members: []const StructMember,
    annotations: TypeAnnotations,
    /// This is an exception's view as a final struct (`Exception.as_struct`):
    /// it has no XTypes type and is no topic type.
    exception: bool = false,
};

pub const StructMember = struct {
    name: []const u8,
    span: ast.Span,
    type_ref: TypeRef,
    /// Array dimensions in declaration order.  Empty = scalar.
    /// e.g. `long v[3]` → `[3]`; `long m[2][4]` → `[2, 4]`.
    dimensions: []const u64,
    annotations: MemberAnnotations,
};

// ── Union ─────────────────────────────────────────────────────────────────────

pub const Union = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    discriminant: TypeRef,
    /// `switch (@try_construct E)` — see `TryConstruct`.
    discriminant_try_construct: TryConstruct = .discard,
    cases: []const UnionCase,
    annotations: TypeAnnotations,
};

pub const UnionCase = struct {
    /// Empty slice = `default` arm.
    labels: []const UnionLabel,
    name: []const u8,
    span: ast.Span,
    type_ref: TypeRef,
    dimensions: []const u64,
    annotations: MemberAnnotations,
};

pub const UnionLabel = union(enum) {
    integer: i128,
    boolean: bool,
    /// Enumerator name (simple, unqualified).
    enumerator: []const u8,
    default: void,
};

// ── Enum ──────────────────────────────────────────────────────────────────────

pub const Enum = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    enumerators: []const Enumerator,
    annotations: EnumAnnotations,
    is_imported: bool = false,

    /// The enumerator the enum's default value takes (XTypes 1.3
    /// §7.3.1.2.1.10, Table 9): the one annotated `@default_literal`, else
    /// the first declared. Null only for an enum without enumerators.
    pub fn defaultEnumerator(self: *const Enum) ?*const Enumerator {
        for (self.enumerators) |*en| {
            for (en.raw) |a| if (std.ascii.eqlIgnoreCase(a.name, "default_literal")) return en;
        }
        return if (self.enumerators.len > 0) &self.enumerators[0] else null;
    }
};

pub const Enumerator = struct {
    name: []const u8,
    span: ast.Span,
    /// Auto-assigned (0, 1, 2, …) unless `has_explicit_value` is true.
    value: u64,
    has_explicit_value: bool,
    raw: []const RawAnnotation,
};

// ── Bitmask / Bitset ──────────────────────────────────────────────────────────

pub const Bitmask = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    bits: []const BitmaskBit,
    annotations: EnumAnnotations,
};

pub const BitmaskBit = struct {
    name: []const u8,
    span: ast.Span,
    /// The bit's position, 0 being the least significant (IDL 4.2
    /// §7.4.13.4.3.3): its `@position`, else one past the previous bit's.
    position: u16,
};

pub const Bitset = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    base: ?TypeDecl,
    fields: []const BitsetField,
    raw: []const RawAnnotation,

    /// The bits the bitset's fields take, a base's included: each name of a
    /// bitfield is a field of its own, and an anonymous bitfield only
    /// reserves bits (IDL 4.2 §7.4.13.4.3.2). Semantic analysis allows at
    /// most 64.
    pub fn totalBits(self: *const Bitset) u32 {
        var total: u32 = if (self.base) |b| switch (b) {
            .bitset => |base| base.totalBits(),
            else => 0,
        } else 0;
        for (self.fields) |f| total += @as(u32, f.bits) * @as(u32, @intCast(@max(f.names.len, 1)));
        return total;
    }

    /// The bitset's fields in holder order, a base's first, each at its
    /// position from the least significant bit; an anonymous bitfield is
    /// one with no name.
    pub fn slots(self: *const Bitset, alloc: std.mem.Allocator) ![]BitsetSlot {
        var out: std.ArrayList(BitsetSlot) = .empty;
        errdefer out.deinit(alloc);
        var position: u32 = 0;
        try self.appendSlots(alloc, &out, &position);
        return out.toOwnedSlice(alloc);
    }

    fn appendSlots(self: *const Bitset, alloc: std.mem.Allocator, out: *std.ArrayList(BitsetSlot), position: *u32) !void {
        if (self.base) |b| if (b == .bitset) try b.bitset.appendSlots(alloc, out, position);
        for (self.fields) |f| {
            if (f.names.len == 0) {
                try out.append(alloc, .{ .name = null, .bits = f.bits, .type_ref = f.type_ref, .position = position.* });
                position.* += f.bits;
            }
            for (f.names) |n| {
                try out.append(alloc, .{ .name = n, .bits = f.bits, .type_ref = f.type_ref, .position = position.* });
                position.* += f.bits;
            }
        }
    }
};

/// One field of a bitset as it sits in the bitset's holder (`Bitset.slots`).
pub const BitsetSlot = struct {
    /// Null for an anonymous bitfield, which only reserves bits.
    name: ?[]const u8,
    bits: u8,
    /// The destination type; null for none.
    type_ref: ?TypeRef,
    /// Bits below it, a base's included.
    position: u32,
};

pub const BitsetField = struct {
    names: []const []const u8,
    bits: u8,
    /// Null = boolean (single-bit) field.
    type_ref: ?TypeRef,
    span: ast.Span,
};

// ── Typedef / Native ──────────────────────────────────────────────────────────

pub const Typedef = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    type_ref: TypeRef,
    /// Non-empty when the typedef declares an array type alias,
    /// e.g. `typedef long Matrix[4][4]`.
    dimensions: []const u64,
    raw: []const RawAnnotation,
};

pub const Native = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    raw: []const RawAnnotation,
};

// ── Exception ─────────────────────────────────────────────────────────────────

pub const Exception = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    members: []const StructMember,
    raw: []const RawAnnotation,
    /// The exception as a final struct with the same name and members, which
    /// backends generate as they would that struct: an exception's members
    /// are declared as a struct's are (IDL 4.2 §7.4.3.4.2).
    as_struct: *Struct,
};

// ── Interface ─────────────────────────────────────────────────────────────────

pub const Interface = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    /// Base interfaces in declaration order.
    bases: []const TypeDecl,
    /// Instance operations, including `@destructor` and `@finalizer` ones.
    operations: []const Operation,
    /// `@constructor` operations of a `@standalone` interface, in
    /// declaration order. Kept apart from `operations`: they have no
    /// receiver, are not inherited and take no vtable slot.
    constructors: []const Operation = &.{},
    /// `@static` operations, in declaration order. Like constructors they
    /// have no receiver, are not inherited and take no vtable slot, but they
    /// confer no ownership: an interface one returns is borrowed. See
    /// docs/design/static-operations.md.
    statics: []const Operation = &.{},
    attributes: []const Attribute,
    /// Type declarations nested inside the interface body.
    type_decls: []const TypeDecl,
    consts: []const Const,
    raw: []const RawAnnotation,
};

fn hasRaw(raw: []const RawAnnotation, name: []const u8) bool {
    for (raw) |ann| {
        if (std.mem.eql(u8, ann.name, name)) return true;
    }
    return false;
}

/// True for a `@standalone` interface: the application creates its objects
/// through the interface's own `@constructor` operations and destroys them
/// through its `@destructor`, instead of through a parent's operations. See
/// docs/design/standalone-construction.md.
pub fn isStandaloneInterface(iface: *const Interface) bool {
    return hasRaw(iface.raw, "standalone");
}

/// True for a `@constructor` operation: it creates an object of its
/// `@standalone` interface and has no receiver.
pub fn isConstructorOp(op: *const Operation) bool {
    return hasRaw(op.raw, "constructor");
}

/// True for a `@static` operation: it belongs to its interface, not to an
/// object, and has no receiver.
pub fn isStaticOp(op: *const Operation) bool {
    return hasRaw(op.raw, "static");
}

/// True for a `@destructor` operation: the strict destroy, whose result
/// says whether the object was destroyed.
pub fn isDestructorOp(op: *const Operation) bool {
    return hasRaw(op.raw, "destructor");
}

/// True for a `@finalizer` operation: the release a binding runs when the
/// application drops an object it never destroyed. It cannot fail.
pub fn isFinalizerOp(op: *const Operation) bool {
    return hasRaw(op.raw, "finalizer");
}

/// The `@destructor` operation of `iface`, or null.
pub fn destructorOp(iface: *const Interface) ?*const Operation {
    for (iface.operations) |*op| {
        if (isDestructorOp(op)) return op;
    }
    return null;
}

/// What a binding calls when the application drops an object of `iface`
/// without destroying it: the `@finalizer` operation if there is one,
/// otherwise the `@destructor`. Null for an interface with neither.
pub fn fallbackReleaseOp(iface: *const Interface) ?*const Operation {
    for (iface.operations) |*op| {
        if (isFinalizerOp(op)) return op;
    }
    return destructorOp(iface);
}

/// True for `@callback`-annotated interfaces (listener interfaces), which get a
/// plain C callback struct instead of an entity opaque handle / vtable. Only
/// the annotation counts: an interface's name says nothing about it.
///
/// Single canonical copy: both the IR builder (deciding whether to preserve an
/// imported interface's fill pass) and the backends (deciding whether to emit
/// a callback struct vs. an entity handle) need this same predicate.
pub fn isCallbackInterface(iface: *const Interface) bool {
    for (iface.raw) |ann| {
        if (std.mem.eql(u8, ann.name, "callback")) return true;
    }
    return false;
}

/// True for `@shared_base`-annotated interfaces: an object implementing any
/// number of interfaces that derive from this one holds one copy of it, so
/// the interface names one identity for the object however many of its
/// descendants the object implements. Backends map it as they see fit (C++:
/// virtual inheritance, which needs the interface to declare no operations);
/// others may ignore it.
pub fn isSharedBaseInterface(iface: *const Interface) bool {
    for (iface.raw) |ann| {
        if (std.mem.eql(u8, ann.name, "shared_base")) return true;
    }
    return false;
}

/// True for `@shared_c_abi_box`-annotated interfaces — concrete implementations
/// of these share one C-ABI box (one `CachedCAbiHandle`-style cache) across
/// every interface view they present, instead of one box per view. Backends
/// that support this generate a nested `CAbiViews` type per such interface
/// (see the Zig backend's `emitInterface`) and route `self`/entity-parameter
/// unboxing at the C-ABI boundary through it instead of the plain per-view
/// `Vtable` reinterpretation `zidl_bindings.unboxAs` normally does.
///
/// Only unifies a chain reachable by always following an interface's *first*
/// declared base (see `zidl/docs/design/binding-c-abi-identity.md` for why
/// only the primary base is safe to compose this way).
/// Annotating an interface that some *other* interface reaches only via a
/// secondary base (e.g. `Topic : Entity, TopicDescription`, where
/// `TopicDescription` is annotated) is valid and intentional, not an error:
/// every backend's family-grouping walk (`CAbiViews` nesting here, C++'s
/// `sharedCAbiBoxFamilyRoot`/`collectSharedCAbiBoxFamilies`) only ever
/// inspects `bases[0]`, so `TopicDescription` simply never gets pulled into
/// `Topic`'s primary-chain family and keeps its own, independent one instead
/// — a documented, permanent limitation (see
/// `zidl/docs/design/binding-c-abi-identity.md` and `docs/decisions.md`), not a
/// composition bug to guard against.
pub fn hasSharedCAbiBox(iface: *const Interface) bool {
    for (iface.raw) |ann| {
        if (std.mem.eql(u8, ann.name, "shared_c_abi_box")) return true;
    }
    return false;
}

/// The value an operation returning `type_ref` gives on a retired receiver,
/// from `@retired_result(value)` on `type_ref`'s typedef or any typedef it
/// aliases (see docs/design/handle-lifetime.md). The IR builder has already
/// evaluated `value` in the typedef's scope into an integer parameter. Null
/// when no typedef in the chain carries the annotation.
pub fn retiredResult(type_ref: TypeRef) ?i64 {
    return typedefResult(type_ref, "retired_result");
}

/// The value an operation returning `type_ref` gives when it succeeds, from
/// `@success_result(value)` on `type_ref`'s typedef or any typedef it
/// aliases. Any other value means the operation failed and took nothing it
/// was given: a `@callback` argument it was passed is not registered (see
/// docs/annotations.md). Null when no typedef in the chain carries the
/// annotation.
pub fn successResult(type_ref: TypeRef) ?i64 {
    return typedefResult(type_ref, "success_result");
}

/// The integer parameter of `@<name>(value)` on `type_ref`'s typedef or the
/// nearest typedef it aliases that carries it.
fn typedefResult(type_ref: TypeRef, name: []const u8) ?i64 {
    var tr = type_ref;
    while (true) {
        const td = switch (tr) {
            .named => |n| switch (n) {
                .typedef => |t| t,
                else => return null,
            },
            else => return null,
        };
        for (td.raw) |ann| {
            if (!std.mem.eql(u8, ann.name, name) or ann.params.len != 1) continue;
            switch (ann.params[0].value) {
                .integer => |v| return std.math.cast(i64, v),
                else => return null,
            }
        }
        tr = td.type_ref;
    }
}

pub const Operation = struct {
    name: []const u8,
    span: ast.Span,
    is_oneway: bool,
    /// Null = `void` return type.
    return_type: ?TypeRef,
    params: []const Parameter,
    /// Exception types that may be raised.
    raises: []const TypeDecl,
    raw: []const RawAnnotation,
};

pub const ParamMode = enum { in_, out, inout };

pub const Parameter = struct {
    name: []const u8,
    span: ast.Span,
    mode: ParamMode,
    type_ref: TypeRef,
    raw: []const RawAnnotation,
};

pub const Attribute = struct {
    name: []const u8,
    span: ast.Span,
    readonly: bool,
    type_ref: TypeRef,
    raw: []const RawAnnotation,
};

// ── Constant ──────────────────────────────────────────────────────────────────

const scope_types = @import("../semantic/scope.zig");

pub const Const = struct {
    name: []const u8,
    qualified_name: []const u8,
    span: ast.Span,
    type_ref: TypeRef,
    value: scope_types.ConstValue,
    raw: []const RawAnnotation,
};

// ── Module ────────────────────────────────────────────────────────────────────

/// An item at module scope, in source order.
pub const ModuleItem = union(enum) {
    module: *Module,
    type_decl: TypeDecl,
    const_: *Const,
};

pub const Module = struct {
    autoid: ?AutoId = null,
    name: []const u8,
    /// `""` for the synthetic top-level (global) scope.
    qualified_name: []const u8,
    span: ast.Span,
    /// All contents in source order.  Module re-opening is merged.
    items: []const ModuleItem,
    raw: []const RawAnnotation,
    /// True when this module came from an `import "file.idl";` declaration
    /// rather than the current source file.  Backends skip code generation for
    /// imported modules and emit `@import` / `#include` references instead.
    is_imported: bool = false,
};

// ── Spec root ─────────────────────────────────────────────────────────────────

/// The IR for an entire IDL specification.
/// Owns all IR data via `arena`; call `deinit()` when done.
pub const Spec = struct {
    arena: std.heap.ArenaAllocator,
    /// Top-level items (outside any named module), in source order.
    items: []const ModuleItem,
    /// Non-fatal warnings emitted during IR construction.
    /// Currently used to report silently-dropped IDL4 constructs
    /// (valuetypes, components, etc.) that the builder does not yet handle.
    warnings: []const []const u8 = &.{},
    /// Top-level module names that were brought in via `import "file.idl";`
    /// declarations in the source file.  Each entry is the simple module name
    /// (e.g. `"DDS"`), not the file path.  Backends use this list to emit
    /// `@import` / `#include` lines rather than re-generating the imported types.
    imports: []const []const u8 = &.{},
    /// Imported IDL file stems in dependency order, for generated headers.
    import_files: []const []const u8 = &.{},
    /// Parallel to `imports`: the IDL file stem that declared each module.
    /// Java uses it to qualify cross-file types under the generated stem class
    /// (e.g. `Dcps.DDS.DataWriter`). Python uses it for the source module import.
    import_stems: []const []const u8 = &.{},
    /// Every interface declared by an imported file (callback and entity
    /// alike), with real `.bases`. Not part of `items` and never generated:
    /// backends use it to find an imported base interface's imported
    /// subtypes, e.g. so a parameter declared as an imported
    /// `DDS::TopicDescription` also accepts `DDS::ContentFilteredTopic` even
    /// though the generating file never names it. Entity interfaces other
    /// than the Java backend's have their members reset to the Pass-1
    /// skeleton (see `buildWithImportedUnits`); only `.bases` and names are
    /// reliable for every backend.
    imported_interfaces: []const *const Interface = &.{},

    pub fn deinit(self: *Spec) void {
        self.arena.deinit();
    }
};
