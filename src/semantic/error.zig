//! Diagnostic types for IDL semantic analysis.

const std = @import("std");
const ast = @import("../ast.zig");

pub const Severity = enum { err, note };

pub const DiagnosticKind = enum {
    /// An identifier is defined more than once in the same scope (§7.5.2 rule 1).
    duplicate_definition,
    /// A reference uses different capitalization from the defining occurrence (§7.2.3).
    case_inconsistency,
    /// A scope-forming name is redefined within its own immediate scope (§7.5.2 rule 4).
    self_reference,
    /// A scoped name cannot be resolved to any declaration.
    undeclared_identifier,
    /// A name inherited from two different bases resolves to different definitions (§7.5.2).
    ambiguous_inherited_name,
    /// A non-module scope redefines a type name after it has been introduced (§7.5.3).
    potential_scope_violation,
    /// A component of a qualified name is not a scope-forming entity.
    not_a_scope,
    /// Constant expression evaluation error (overflow, divide-by-zero, etc.).
    const_eval_error,
    /// A constant expression contains a reference to a non-constant.
    not_a_const,
    /// A `const` initializer value is incompatible with the declared type (§7.4.3).
    const_type_mismatch,
    /// An integer initializer falls outside the declared constant type’s range.
    const_value_out_of_range,
    /// A string type bound is not a positive integer constant.
    invalid_string_bound,
    /// A union discriminant type is not an integer, char, boolean, wchar, octet, or enum (§7.4.8).
    invalid_discriminant_type,
    /// A union repeats a case value or declares more than one default label.
    duplicate_union_label,
    /// A union case expression is incompatible with the discriminant.
    invalid_union_label,
    /// A default label has no remaining discriminant value to select.
    unreachable_union_default,
    /// A bitmask's @bit_bound, or a bit value's position, is invalid, out of bounds or repeated (IDL 4.2 §7.4.13.4.3.3).
    invalid_bitmask,
    /// A bitfield's size or destination type is invalid, or a bitset takes more than 64 bits (IDL 4.2 §7.4.13.4.3.2).
    invalid_bitset,
    /// A member's type is incomplete there and the member is not @external (IDL 4.2 §7.4.1.4.4.4.4).
    incomplete_member_type,
    /// An operation's parameter or result, or an attribute, takes a struct or union still incomplete there (IDL 4.2 §7.4.1.4.4.4.4).
    incomplete_type_use,
    /// An exception is used as a type; it may appear only in a raises expression (IDL 4.2 §7.4.3.4.2).
    exception_as_type,
    /// An annotation is misplaced or its value invalid: `@try_construct` (XTypes 1.3 §7.3.1.2.1.12).
    invalid_annotation,
};

/// A single diagnostic message attached to a source location.
pub const Diagnostic = struct {
    kind: DiagnosticKind,
    severity: Severity,
    span: ast.Span,
    /// Null-terminated message string; owned by the Analyzer's arena.
    message: []const u8,
};

test "Diagnostic fields" {
    const d = Diagnostic{
        .kind = .duplicate_definition,
        .severity = .err,
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
        .message = "test",
    };
    try std.testing.expect(d.severity == .err);
    try std.testing.expect(d.kind == .duplicate_definition);
}
