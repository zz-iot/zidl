//! Numeric operations on the caller-owned, big-endian C ABI value.
const std = @import("std");
const math = std.math;

pub const Binary128 = extern struct {
    bytes: [16]u8,

    fn float(self: *const Binary128) f128 {
        return @bitCast(std.mem.readInt(u128, &self.bytes, .big));
    }

    fn fromFloat(value: f128) Binary128 {
        var result: Binary128 = undefined;
        std.mem.writeInt(u128, &result.bytes, @bitCast(value), .big);
        return result;
    }
};

const invalid: c_int = -3;

export fn zidl_cdr_f128_from_f32(value: f32, out: ?*Binary128) c_int {
    (out orelse return invalid).* = .fromFloat(value);
    return 0;
}

export fn zidl_cdr_f128_from_f64(value: f64, out: ?*Binary128) c_int {
    (out orelse return invalid).* = .fromFloat(value);
    return 0;
}

export fn zidl_cdr_f128_to_f32(value: ?*const Binary128, out: ?*f32) c_int {
    const input = value orelse return invalid;
    (out orelse return invalid).* = @floatCast(input.float());
    return 0;
}

export fn zidl_cdr_f128_to_f64(value: ?*const Binary128, out: ?*f64) c_int {
    const input = value orelse return invalid;
    (out orelse return invalid).* = @floatCast(input.float());
    return 0;
}

fn unary(comptime op: enum { neg, abs, sqrt, floor, ceil, trunc }, value: ?*const Binary128, out: ?*Binary128) c_int {
    const x = (value orelse return invalid).float();
    const result: f128 = switch (op) {
        .neg => -x,
        .abs => @abs(x),
        .sqrt => @sqrt(x),
        .floor => @floor(x),
        .ceil => @ceil(x),
        .trunc => @trunc(x),
    };
    (out orelse return invalid).* = .fromFloat(result);
    return 0;
}

fn binary(comptime op: enum { add, sub, mul, div, copysign, nextafter, fmod }, x: ?*const Binary128, y: ?*const Binary128, out: ?*Binary128) c_int {
    const lhs = (x orelse return invalid).float();
    const rhs = (y orelse return invalid).float();
    const result: f128 = switch (op) {
        .add => lhs + rhs,
        .sub => lhs - rhs,
        .mul => lhs * rhs,
        .div => lhs / rhs,
        .copysign => math.copysign(lhs, rhs),
        .nextafter => math.nextAfter(f128, lhs, rhs),
        .fmod => if (rhs == 0 or math.isInf(lhs) or math.isNan(lhs) or math.isNan(rhs))
            math.nan(f128)
        else if (math.isInf(rhs))
            lhs
        else
            @rem(lhs, @abs(rhs)),
    };
    (out orelse return invalid).* = .fromFloat(result);
    return 0;
}

export fn zidl_cdr_f128_neg(value: ?*const Binary128, out: ?*Binary128) c_int {
    return unary(.neg, value, out);
}

export fn zidl_cdr_f128_abs(value: ?*const Binary128, out: ?*Binary128) c_int {
    return unary(.abs, value, out);
}

export fn zidl_cdr_f128_sqrt(value: ?*const Binary128, out: ?*Binary128) c_int {
    return unary(.sqrt, value, out);
}

export fn zidl_cdr_f128_floor(value: ?*const Binary128, out: ?*Binary128) c_int {
    return unary(.floor, value, out);
}

export fn zidl_cdr_f128_ceil(value: ?*const Binary128, out: ?*Binary128) c_int {
    return unary(.ceil, value, out);
}

export fn zidl_cdr_f128_trunc(value: ?*const Binary128, out: ?*Binary128) c_int {
    return unary(.trunc, value, out);
}

export fn zidl_cdr_f128_add(x: ?*const Binary128, y: ?*const Binary128, out: ?*Binary128) c_int {
    return binary(.add, x, y, out);
}

export fn zidl_cdr_f128_sub(x: ?*const Binary128, y: ?*const Binary128, out: ?*Binary128) c_int {
    return binary(.sub, x, y, out);
}

export fn zidl_cdr_f128_mul(x: ?*const Binary128, y: ?*const Binary128, out: ?*Binary128) c_int {
    return binary(.mul, x, y, out);
}

export fn zidl_cdr_f128_div(x: ?*const Binary128, y: ?*const Binary128, out: ?*Binary128) c_int {
    return binary(.div, x, y, out);
}

export fn zidl_cdr_f128_copysign(x: ?*const Binary128, y: ?*const Binary128, out: ?*Binary128) c_int {
    return binary(.copysign, x, y, out);
}

export fn zidl_cdr_f128_nextafter(x: ?*const Binary128, y: ?*const Binary128, out: ?*Binary128) c_int {
    return binary(.nextafter, x, y, out);
}

export fn zidl_cdr_f128_fmod(x: ?*const Binary128, y: ?*const Binary128, out: ?*Binary128) c_int {
    return binary(.fmod, x, y, out);
}

export fn zidl_cdr_f128_fma(x: ?*const Binary128, y: ?*const Binary128, z: ?*const Binary128, out: ?*Binary128) c_int {
    const lhs = (x orelse return invalid).float();
    const rhs = (y orelse return invalid).float();
    const addend = (z orelse return invalid).float();
    (out orelse return invalid).* = .fromFloat(@mulAdd(f128, lhs, rhs, addend));
    return 0;
}

export fn zidl_cdr_f128_scalbn(value: ?*const Binary128, exponent: i32, out: ?*Binary128) c_int {
    const x = (value orelse return invalid).float();
    // Zig 0.17.1 ldexp can turn signed zero into infinity at large positive exponents.
    (out orelse return invalid).* = .fromFloat(if (x == 0) x else math.scalbn(x, exponent));
    return 0;
}

export fn zidl_cdr_f128_frexp(value: ?*const Binary128, significand: ?*Binary128, exponent: ?*i32) c_int {
    const input = value orelse return invalid;
    const fraction_out = significand orelse return invalid;
    const exponent_out = exponent orelse return invalid;
    const x = input.float();
    if (!math.isFinite(x) or x == 0) {
        fraction_out.* = input.*;
        exponent_out.* = 0;
    } else {
        const result = math.frexp(x);
        fraction_out.* = .fromFloat(result.significand);
        exponent_out.* = result.exponent;
    }
    return 0;
}

export fn zidl_cdr_f128_classify(value: ?*const Binary128, out: ?*c_int) c_int {
    const x = (value orelse return invalid).float();
    const result = out orelse return invalid;
    result.* = if (math.isNormal(x)) 2 else if (x == 0) 0 else if (math.isNan(x)) 4 else if (math.isInf(x)) 3 else 1;
    return 0;
}

export fn zidl_cdr_f128_compare(x: ?*const Binary128, y: ?*const Binary128, out: ?*c_int) c_int {
    const lhs = (x orelse return invalid).float();
    const rhs = (y orelse return invalid).float();
    const result = out orelse return invalid;
    result.* = if (math.isNan(lhs) or math.isNan(rhs)) 2 else if (lhs < rhs) -1 else if (lhs > rhs) 1 else 0;
    return 0;
}
