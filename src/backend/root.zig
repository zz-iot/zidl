//! Backend interface and language mapping backends for zidl.
//!
//! Public API:
//!   - `interface`   — `Backend` vtable type, `Options`, `cNameFromQualified`
//!   - `c`           — C language mapping backend
//!   - `CBackend`    — re-export of `c.CBackend` for convenience
//!   - `findByLanguageId` — resolve `-b <lang>` to a backend factory

const std = @import("std");

pub const interface = @import("interface.zig");
pub const cdr_skip = @import("cdr_skip.zig");
pub const canonical_key = @import("canonical_key.zig");
pub const c = @import("c.zig");
pub const cpp = @import("cpp.zig");
pub const java = @import("java.zig");
pub const python = @import("python.zig");
pub const rust = @import("rust.zig");
pub const zig = @import("zig.zig");
pub const typesupport_library = @import("typesupport_library.zig");
pub const zig_typeobject_proto = @import("zig_typeobject_proto.zig");
pub const lifecycle_audit = @import("lifecycle_audit.zig");

pub const Backend = interface.Backend;
pub const EmittedFiles = interface.EmittedFiles;
pub const Options = interface.Options;
pub const Profile = interface.Profile;
pub const validateXrce = interface.validateXrce;
pub const CBackend = c.CBackend;
pub const CppBackend = cpp.CppBackend;
pub const JavaBackend = java.JavaBackend;
pub const PythonBackend = python.PythonBackend;
pub const RustBackend = rust.RustBackend;
pub const ZigBackend = zig.ZigBackend;

/// Create a `Backend` by language identifier (e.g. `"c"`, `"cpp"`, `"java"`, `"python"`, `"rust"`, `"zig"`).
///
/// Returns `null` for unknown language IDs.
/// The caller is responsible for calling `backend.deinit()` when done.
pub fn findByLanguageId(
    alloc: std.mem.Allocator,
    language_id: []const u8,
) !?Backend {
    if (std.mem.eql(u8, language_id, "c")) {
        const be = try CBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "cpp")) {
        const be = try CppBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "java")) {
        const be = try JavaBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "python")) {
        const be = try PythonBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "rust")) {
        const be = try RustBackend.create(alloc);
        return be.backend();
    }
    if (std.mem.eql(u8, language_id, "zig")) {
        const be = try ZigBackend.create(alloc);
        return be.backend();
    }
    return null;
}

test {
    std.testing.refAllDecls(@This());
}
