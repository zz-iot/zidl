//! Subprocess plugin architecture for `zidl`.
//!
//! `zidl` communicates with external `zidl-gen-<name>` plugins using a
//! versioned JSON request/response protocol over stdin/stdout (see
//! `docs/plugins.md`).

pub const protocol = @import("protocol.zig");
pub const runner = @import("runner.zig");

const std = @import("std");
test {
    std.testing.refAllDecls(@This());
}
