//! Constant expression evaluator for IDL semantic analysis.
//!
//! IDL constant expressions (grammar rules 7–19) consist of:
//!   literals, scoped-name references, and arithmetic/bitwise operations.
//!
//! Evaluation is done during the analysis pass so that array sizes,
//! sequence bounds, and bitfield widths are available as concrete values.

const std = @import("std");
const ast = @import("../ast.zig");
const scope_mod = @import("scope.zig");
const error_mod = @import("error.zig");

const Scope = scope_mod.Scope;
const ConstValue = scope_mod.ConstValue;
const Diagnostic = error_mod.Diagnostic;

pub const EvalError = error{
    /// The expression references an undeclared name.
    Undeclared,
    /// The referenced symbol is not a constant.
    NotAConst,
    /// Integer overflow or similar arithmetic problem.
    Overflow,
    InvalidFloat,
    /// Division or modulo by zero.
    DivByZero,
    /// Shift amount is negative or too large.
    BadShift,
    OutOfMemory,
};

/// Evaluate a constant expression in the context of `lookup_scope`.
///
/// On success returns the computed `ConstValue`.
/// On failure appends a diagnostic to `diags` and returns an error.
pub fn evaluate(
    expr: *const ast.ConstExpr,
    lookup_scope: *const Scope,
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(Diagnostic),
) EvalError!ConstValue {
    return evaluateForType(expr, lookup_scope, alloc, diags, null);
}

/// Evaluate an initializer or label with its resolved primitive type.
pub fn evaluateForType(
    expr: *const ast.ConstExpr,
    lookup_scope: *const Scope,
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(Diagnostic),
    base: ?ast.BaseTypeSpec,
) EvalError!ConstValue {
    return evaluateExpr(expr, lookup_scope, alloc, diags, base);
}

fn evaluateExpr(
    expr: *const ast.ConstExpr,
    lookup_scope: *const Scope,
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(Diagnostic),
    base: ?ast.BaseTypeSpec,
) EvalError!ConstValue {
    switch (expr.*) {
        .literal => |lit| return evalLiteral(&lit, base),
        .scoped_name => |sn| return evalScopedName(&sn, lookup_scope, diags),
        .unary => |u| return evalUnary(u.op, u.operand, lookup_scope, alloc, diags, base),
        .binary => |b| return evalBinary(b.op, b.left, b.right, lookup_scope, alloc, diags, base),
    }
}

// ============================================================================
// Literal evaluation
// ============================================================================

fn evalLiteral(lit: *const ast.Literal, base: ?ast.BaseTypeSpec) EvalError!ConstValue {
    return switch (lit.value) {
        .integer => |v| .{ .integer = v },
        .floating_pt => |source| blk: {
            if (base != .long_double) {
                const narrow = std.fmt.parseFloat(f64, source) catch return error.InvalidFloat;
                if (std.math.isFinite(narrow)) break :blk .{ .float = narrow };
                if (base == .double or base == .float) return error.Overflow;
            }
            const wide = std.fmt.parseFloat(f128, source) catch return error.InvalidFloat;
            if (!std.math.isFinite(wide)) return error.Overflow;
            break :blk .{ .long_float = wide };
        },
        .fixed_pt => |v| .{ .fixed_pt = v },
        .character => |v| .{ .character = v },
        .wide_character => |v| .{ .wide_character = v },
        .boolean => |v| .{ .boolean = v },
        .string => |v| .{ .string = v },
        .wide_string => |v| .{ .wide_string = v },
    };
}

// ============================================================================
// Scoped-name lookup
// ============================================================================

fn evalScopedName(
    sn: *const ast.ScopedName,
    lookup_scope: *const Scope,
    diags: *std.ArrayListUnmanaged(Diagnostic),
) EvalError!ConstValue {
    _ = diags;
    // For absolute names (::X::Y), start from the global scope.
    var sc: *const Scope = lookup_scope;
    if (sn.absolute) {
        while (sc.parent) |p| sc = p;
    }

    // Resolve each component in turn.
    for (sn.parts, 0..) |part, idx| {
        var lower_buf: [256]u8 = undefined;
        if (part.len > lower_buf.len) return EvalError.Undeclared;
        const lower = lowerSlice(part, &lower_buf);

        if (idx == sn.parts.len - 1) {
            // Last component — must be a const.
            const sym = if (sn.absolute or idx > 0)
                sc.lookupLocal(lower)
            else
                sc.lookupChain(lower);
            if (sym == null) return EvalError.Undeclared;
            const s = sym.?;
            if (s.tag != .const_dcl) return EvalError.NotAConst;
            return s.const_value orelse EvalError.NotAConst;
        } else {
            // Intermediate component — must be a scope.
            const sym = if (idx == 0 and !sn.absolute)
                sc.lookupChain(lower)
            else
                sc.lookupLocal(lower);
            if (sym == null) return EvalError.Undeclared;
            sc = sym.?.scope orelse return EvalError.Undeclared;
        }
    }
    return EvalError.Undeclared;
}

// ============================================================================
// Unary operations
// ============================================================================

fn evalUnary(
    op: ast.UnaryOp,
    operand: *const ast.ConstExpr,
    lookup_scope: *const Scope,
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(Diagnostic),
    base: ?ast.BaseTypeSpec,
) EvalError!ConstValue {
    const val = try evaluateExpr(operand, lookup_scope, alloc, diags, base);
    return switch (op) {
        .positive => val,
        .negate => switch (val) {
            .integer => |v| checkedInteger(-v),
            .float => |v| .{ .float = -v },
            .long_float => |v| .{ .long_float = -v },
            else => EvalError.Overflow,
        },
        .bitwise_not => switch (val) {
            .integer => |v| if (((base == .uint64 or base == .unsigned_long_long) and v >= 0) or v > std.math.maxInt(i64))
                .{ .integer = ~@as(u64, @intCast(v)) }
            else
                checkedInteger(~v),
            else => EvalError.Overflow,
        },
    };
}

// ============================================================================
// Binary operations
// ============================================================================

fn evalBinary(
    op: ast.BinaryOp,
    left: *const ast.ConstExpr,
    right: *const ast.ConstExpr,
    lookup_scope: *const Scope,
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(Diagnostic),
    base: ?ast.BaseTypeSpec,
) EvalError!ConstValue {
    const lv = try evaluateExpr(left, lookup_scope, alloc, diags, base);
    const rv = try evaluateExpr(right, lookup_scope, alloc, diags, base);

    switch (op) {
        .add, .sub, .mul, .div => return evalArithmetic(op, lv, rv, base),
        .mod => {
            const r = intVal(rv) catch return EvalError.Overflow;
            if (r == 0) return EvalError.DivByZero;
            const l = intVal(lv) catch return EvalError.Overflow;
            return checkedInteger(@rem(l, r));
        },
        .bitwise_or => return checkedInteger((intVal(lv) catch return EvalError.Overflow) | (intVal(rv) catch return EvalError.Overflow)),
        .bitwise_xor => return checkedInteger((intVal(lv) catch return EvalError.Overflow) ^ (intVal(rv) catch return EvalError.Overflow)),
        .bitwise_and => return checkedInteger((intVal(lv) catch return EvalError.Overflow) & (intVal(rv) catch return EvalError.Overflow)),
        .shift_left => {
            const amount = intVal(rv) catch return EvalError.Overflow;
            if (amount < 0 or amount >= 64) return EvalError.BadShift;
            const value = intVal(lv) catch return EvalError.Overflow;
            return checkedInteger(value << @intCast(amount));
        },
        .shift_right => {
            const amount = intVal(rv) catch return EvalError.Overflow;
            if (amount < 0 or amount >= 64) return EvalError.BadShift;
            return .{ .integer = (intVal(lv) catch return EvalError.Overflow) >> @intCast(amount) };
        },
    }
}

// ============================================================================
// Helpers
// ============================================================================

// Keep the signed and unsigned IDL 64-bit domains in one intermediate.
fn checkedInteger(value: i128) EvalError!ConstValue {
    if (value < std.math.minInt(i64) or value > std.math.maxInt(u64)) return error.Overflow;
    return .{ .integer = value };
}

fn intVal(v: ConstValue) error{NotInt}!i128 {
    return switch (v) {
        .integer => |i| i,
        .boolean => |b| @intFromBool(b),
        .character => |c| @intCast(c),
        else => error.NotInt,
    };
}

fn evalArithmetic(op: ast.BinaryOp, lv: ConstValue, rv: ConstValue, base: ?ast.BaseTypeSpec) EvalError!ConstValue {
    if (lv == .long_float or rv == .long_float or (base == .long_double and (lv == .float or rv == .float))) {
        return .{ .long_float = try floatArithmetic(op, try floatVal(f128, lv), try floatVal(f128, rv)) };
    }
    if (lv == .float or rv == .float) {
        return .{ .float = try floatArithmetic(op, try floatVal(f64, lv), try floatVal(f64, rv)) };
    }
    const l = intVal(lv) catch return error.Overflow;
    const r = intVal(rv) catch return error.Overflow;
    if (op == .div and r == 0) return error.DivByZero;
    return checkedInteger(switch (op) {
        .add => l + r,
        .sub => l - r,
        .mul => std.math.mul(i128, l, r) catch return error.Overflow,
        .div => @divTrunc(l, r),
        else => unreachable,
    });
}

fn floatArithmetic(op: ast.BinaryOp, l: anytype, r: @TypeOf(l)) EvalError!@TypeOf(l) {
    if (op == .div and r == 0) return error.DivByZero;
    const result = switch (op) {
        .add => l + r,
        .sub => l - r,
        .mul => l * r,
        .div => l / r,
        else => unreachable,
    };
    if (!std.math.isFinite(result)) return error.Overflow;
    return result;
}

fn floatVal(comptime T: type, v: ConstValue) error{Overflow}!T {
    return switch (v) {
        .float => |f| @floatCast(f),
        .long_float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => error.Overflow,
    };
}

fn lowerSlice(src: []const u8, buf: []u8) []u8 {
    const n = @min(src.len, buf.len);
    for (src[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..n];
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn testEval(expr: *const ast.ConstExpr) !ConstValue {
    var global = Scope.init(.global, "", null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer global.deinit(arena.allocator());
    var diags: std.ArrayListUnmanaged(Diagnostic) = .empty;
    defer diags.deinit(arena.allocator());
    return evaluate(expr, &global, arena.allocator(), &diags);
}

test "const_eval: integer literal" {
    const lit = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 42 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const val = try testEval(&lit);
    try testing.expectEqual(@as(i64, 42), val.integer);
}

test "const_eval: unary negate" {
    var inner = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 10 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const expr = ast.ConstExpr{ .unary = .{
        .op = .negate,
        .operand = &inner,
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const val = try testEval(&expr);
    try testing.expectEqual(@as(i64, -10), val.integer);
}

test "const_eval: binary add" {
    var left = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 3 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    var right = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 7 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const expr = ast.ConstExpr{ .binary = .{
        .op = .add,
        .left = &left,
        .right = &right,
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const val = try testEval(&expr);
    try testing.expectEqual(@as(i64, 10), val.integer);
}

test "const_eval: shift left" {
    var left = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 1 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    var right = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 4 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const expr = ast.ConstExpr{ .binary = .{
        .op = .shift_left,
        .left = &left,
        .right = &right,
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const val = try testEval(&expr);
    try testing.expectEqual(@as(i64, 16), val.integer);
}

test "const_eval: divide by zero" {
    var left = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 5 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    var right = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 0 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const expr = ast.ConstExpr{ .binary = .{
        .op = .div,
        .left = &left,
        .right = &right,
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    try testing.expectError(EvalError.DivByZero, testEval(&expr));
}

test "const_eval: bitwise ops" {
    var left = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 0b1100 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    var right = ast.ConstExpr{ .literal = .{
        .value = .{ .integer = 0b1010 },
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const or_expr = ast.ConstExpr{ .binary = .{
        .op = .bitwise_or,
        .left = &left,
        .right = &right,
        .span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 }),
    } };
    const val = try testEval(&or_expr);
    try testing.expectEqual(@as(i64, 0b1110), val.integer);
}

test "constant arithmetic selects the operand domain before evaluating" {
    try testing.expectEqual(@as(i64, 98), (try evalArithmetic(.add, .{ .character = 'a' }, .{ .integer = 1 }, null)).integer);
    const half: ConstValue = .{ .float = 0.5 };
    const two: ConstValue = .{ .integer = 2 };
    try testing.expectEqual(@as(f64, 2.5), (try evalArithmetic(.add, half, two, null)).float);
    try testing.expectEqual(@as(f64, 1.5), (try evalArithmetic(.sub, two, half, null)).float);
    try testing.expectEqual(@as(f64, 1), (try evalArithmetic(.mul, half, two, null)).float);
    try testing.expectEqual(@as(f64, 4), (try evalArithmetic(.div, two, half, null)).float);
    try testing.expectError(error.Overflow, evalArithmetic(.mul, .{ .float = 1e308 }, .{ .float = 1e308 }, null));
    try testing.expectError(error.DivByZero, evalArithmetic(.div, half, .{ .integer = 0 }, null));
}

test "const_eval: left shifts reject overflow and invalid counts" {
    const span = ast.Span.at(.{ .offset = 0, .line = 1, .column = 1 });
    var left: ast.ConstExpr = .{ .literal = .{ .value = .{ .integer = 2 }, .span = span } };
    var right: ast.ConstExpr = .{ .literal = .{ .value = .{ .integer = 61 }, .span = span } };
    const expr: ast.ConstExpr = .{ .binary = .{ .op = .shift_left, .left = &left, .right = &right, .span = span } };

    try testing.expectEqual(@as(i64, 1) << 62, (try testEval(&expr)).integer);
    right.literal.value.integer = 62;
    try testing.expectEqual(@as(i128, 1) << 63, (try testEval(&expr)).integer);
    right.literal.value.integer = 63;
    try testing.expectError(error.Overflow, testEval(&expr));
    right.literal.value.integer = 64;
    try testing.expectError(error.BadShift, testEval(&expr));
    right.literal.value.integer = -1;
    try testing.expectError(error.BadShift, testEval(&expr));
}
