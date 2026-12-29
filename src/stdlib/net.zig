//! std.net - TCP networking effects for the Kira standard library.
//!
//! TODO(0.16): std.net was removed from Zig 0.16 stdlib. This module is
//! temporarily stubbed out and all operations return an error. Restore
//! when std.net returns or when we add libc-based sockets to compat.zig.
//!
//! Original API:
//!   - tcp_listen: Bind a TCP server on a port
//!   - accept: Accept a connection from a listener
//!   - read: Read data from a connection
//!   - write: Write data to a connection
//!   - close: Close a connection
//!   - close_listener: Close a listener socket
//!   - http_request: Make an outbound HTTP request

const std = @import("std");
const Allocator = std.mem.Allocator;
const value_mod = @import("../interpreter/value.zig");
const root = @import("root.zig");

const Value = value_mod.Value;
const InterpreterError = value_mod.InterpreterError;
const BuiltinContext = root.BuiltinContext;

fn makeError(allocator: Allocator, msg: []const u8) InterpreterError!Value {
    const dup = allocator.dupe(u8, msg) catch return error.OutOfMemory;
    const ptr = allocator.create(Value) catch return error.OutOfMemory;
    ptr.* = Value{ .string = dup };
    return Value{ .err = ptr };
}

fn stubError(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    _ = args;
    return makeError(ctx.allocator, "std.net is not available in this Zig 0.16 build");
}

/// Create the std.net module as a record value
pub fn createModule(allocator: Allocator) !Value {
    var fields = std.StringArrayHashMapUnmanaged(Value).empty;
    errdefer fields.deinit(allocator);

    try fields.put(allocator, "tcp_listen", root.makeEffectBuiltin("tcp_listen", &stubError));
    try fields.put(allocator, "accept", root.makeEffectBuiltin("accept", &stubError));
    try fields.put(allocator, "read", root.makeEffectBuiltin("read", &stubError));
    try fields.put(allocator, "write", root.makeEffectBuiltin("write", &stubError));
    try fields.put(allocator, "close", root.makeEffectBuiltin("close", &stubError));
    try fields.put(allocator, "close_listener", root.makeEffectBuiltin("close_listener", &stubError));
    try fields.put(allocator, "http_request", root.makeEffectBuiltin("http_request", &stubError));

    return Value{
        .record = .{
            .type_name = "std.net",
            .fields = fields,
        },
    };
}

/// No-op: nothing to close while the module is stubbed.
pub fn closeAllHandles() void {}
