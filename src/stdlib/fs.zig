//! std.fs - Filesystem effects for the Kira standard library.
//!
//! Provides effectful filesystem operations:
//!   - read_file: Read entire file contents
//!   - write_file: Write contents to file
//!   - exists: Check if path exists
//!   - remove: Delete a file

const std = @import("std");
const Allocator = std.mem.Allocator;
const compat = @import("compat");
const value_mod = @import("../interpreter/value.zig");
const root = @import("root.zig");

const Value = value_mod.Value;
const InterpreterError = value_mod.InterpreterError;
const BuiltinContext = root.BuiltinContext;

/// Create the std.fs module as a record value
pub fn createModule(allocator: Allocator) !Value {
    var fields = std.StringArrayHashMapUnmanaged(Value).empty;
    errdefer fields.deinit(allocator);

    // All filesystem functions are effects
    try fields.put(allocator, "read_file", root.makeEffectBuiltin("read_file", &fsReadFile));
    try fields.put(allocator, "write_file", root.makeEffectBuiltin("write_file", &fsWriteFile));
    try fields.put(allocator, "exists", root.makeEffectBuiltin("exists", &fsExists));
    try fields.put(allocator, "remove", root.makeEffectBuiltin("remove", &fsRemove));

    // Additional filesystem functions
    try fields.put(allocator, "append_file", root.makeEffectBuiltin("append_file", &fsAppendFile));
    try fields.put(allocator, "read_dir", root.makeEffectBuiltin("read_dir", &fsReadDir));
    try fields.put(allocator, "is_file", root.makeEffectBuiltin("is_file", &fsIsFile));
    try fields.put(allocator, "is_dir", root.makeEffectBuiltin("is_dir", &fsIsDir));
    try fields.put(allocator, "create_dir", root.makeEffectBuiltin("create_dir", &fsCreateDir));

    return Value{
        .record = .{
            .type_name = "std.fs",
            .fields = fields,
        },
    };
}

/// Maximum file size to read (16 MB)
const max_file_size = 16 * 1024 * 1024;

/// Read entire file: read_file(path) -> Result[string, string]
fn fsReadFile(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    const file = compat.cwd().openFile(path, .{}) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };
    defer file.close();

    const contents = file.readToEndAlloc(ctx.allocator, max_file_size) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .string = contents };
    return Value{ .ok = result };
}

/// Write contents to file: write_file(path, contents) -> Result[void, string]
fn fsWriteFile(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 2) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    const contents = switch (args[1]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    const file = compat.cwd().createFile(path, .{}) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };
    defer file.close();

    file.writeAll(contents) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .void = {} };
    return Value{ .ok = result };
}

/// Check if path exists: exists(path) -> bool
fn fsExists(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    _ = ctx;
    if (args.len != 1) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    const exists = compat.cwd().access(path, .{}) != error.FileNotFound;
    return Value{ .boolean = exists };
}

/// Delete a file: remove(path) -> Result[void, string]
fn fsRemove(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    compat.cwd().deleteFile(path) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .void = {} };
    return Value{ .ok = result };
}

/// Append to file: append_file(path, contents) -> Result[void, string]
fn fsAppendFile(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 2) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    const contents = switch (args[1]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    const file = compat.cwd().openFile(path, .{ .mode = .write_only }) catch |err| {
        if (err == error.FileNotFound) {
            // Create new file if doesn't exist
            const new_file = compat.cwd().createFile(path, .{}) catch |create_err| {
                return makeError(ctx.allocator, @errorName(create_err));
            };
            defer new_file.close();
            new_file.writeAll(contents) catch |write_err| {
                return makeError(ctx.allocator, @errorName(write_err));
            };
            const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
            result.* = Value{ .void = {} };
            return Value{ .ok = result };
        }
        return makeError(ctx.allocator, @errorName(err));
    };
    defer file.close();

    // Seek to end and write
    file.seekFromEnd(0) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };

    file.writeAll(contents) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .void = {} };
    return Value{ .ok = result };
}

/// Read directory entries: read_dir(path) -> Result[List[string], string]
fn fsReadDir(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    var dir = compat.cwd().openDir(path, .{ .iterate = true }) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };
    defer dir.close();

    var entries = std.ArrayListUnmanaged(Value).empty;
    defer entries.deinit(ctx.allocator);

    var iter = dir.iterate();
    defer iter.deinit();
    while (iter.next() catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    }) |entry| {
        const name = ctx.allocator.dupe(u8, entry.name) catch return error.OutOfMemory;
        entries.append(ctx.allocator, Value{ .string = name }) catch return error.OutOfMemory;
    }

    // Build a proper Cons/Nil list so pattern matching works
    const list = try buildList(ctx.allocator, entries.items);

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = list;
    return Value{ .ok = result };
}

/// Build a proper linked list (Cons/Nil) from an array of values.
fn buildList(allocator: Allocator, items: []const Value) InterpreterError!Value {
    var result: Value = Value{ .nil = {} };

    // Build in reverse to get correct order
    var i = items.len;
    while (i > 0) {
        i -= 1;
        const head = allocator.create(Value) catch return error.OutOfMemory;
        const tail = allocator.create(Value) catch return error.OutOfMemory;
        head.* = items[i];
        tail.* = result;
        result = Value{ .cons = .{ .head = head, .tail = tail } };
    }

    return result;
}

/// Check if path is a file: is_file(path) -> bool
fn fsIsFile(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    _ = ctx;
    if (args.len != 1) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    const stat = compat.cwd().statFile(path) catch {
        return Value{ .boolean = false };
    };

    return Value{ .boolean = stat.kind == .file };
}

/// Check if path is a directory: is_dir(path) -> bool
fn fsIsDir(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    _ = ctx;
    if (args.len != 1) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    var dir = compat.cwd().openDir(path, .{}) catch {
        return Value{ .boolean = false };
    };
    dir.close();

    return Value{ .boolean = true };
}

/// Create directory: create_dir(path) -> Result[void, string]
fn fsCreateDir(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const path = switch (args[0]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    compat.cwd().makeDir(path) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .void = {} };
    return Value{ .ok = result };
}

/// Helper to create an Err value with a string message
fn makeError(allocator: Allocator, message: []const u8) InterpreterError!Value {
    const err_val = allocator.create(Value) catch return error.OutOfMemory;
    err_val.* = Value{ .string = message };
    return Value{ .err = err_val };
}

// ============================================================================
// Tests
// ============================================================================

fn testCtx(allocator: Allocator) BuiltinContext {
    return .{
        .allocator = allocator,
        .interpreter = null,
        .call_fn = null,
        .env_args = null,
    };
}

test "fs module creation" {
    const allocator = std.testing.allocator;

    const module = try createModule(allocator);
    defer {
        var fields = module.record.fields;
        fields.deinit(allocator);
    }

    // Verify module structure
    try std.testing.expect(module.record.fields.contains("read_file"));
    try std.testing.expect(module.record.fields.contains("write_file"));
    try std.testing.expect(module.record.fields.contains("exists"));
    try std.testing.expect(module.record.fields.contains("remove"));
}

test "fs exists" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    // Test with a file that should exist (the test file itself)
    const exists = try fsExists(ctx, &.{Value{ .string = "src/stdlib/fs.zig" }});
    try std.testing.expect(exists.boolean);

    // Test with a file that shouldn't exist
    const not_exists = try fsExists(ctx, &.{Value{ .string = "nonexistent_file_12345.txt" }});
    try std.testing.expect(!not_exists.boolean);
}

test "fs is_dir" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    // Test with a directory that should exist
    const is_dir_result = try fsIsDir(ctx, &.{Value{ .string = "src" }});
    try std.testing.expect(is_dir_result.boolean);

    // Test with a file (not a directory)
    const is_file_dir = try fsIsDir(ctx, &.{Value{ .string = "src/stdlib/fs.zig" }});
    try std.testing.expect(!is_file_dir.boolean);
}

/// The lowest free descriptor number; it rises when a call leaks one.
fn lowestFreeDescriptor() !std.posix.fd_t {
    const file = try compat.cwd().openFile("/dev/null", .{});
    defer file.close();
    return file.handle;
}

test "is_dir releases its descriptor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testCtx(arena.allocator());
    const src = Value{ .string = "src" };

    const free_before = try lowestFreeDescriptor();
    for (0..5) |_| {
        try std.testing.expect((try fsIsDir(ctx, &.{src})).boolean);
    }
    try std.testing.expectEqual(free_before, try lowestFreeDescriptor());
}

test "read_dir releases its descriptors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testCtx(arena.allocator());
    const src = Value{ .string = "src" };

    const free_before = try lowestFreeDescriptor();
    for (0..5) |_| {
        const listing = try fsReadDir(ctx, &.{src});
        try std.testing.expect(listing.ok.* == .cons);
    }
    try std.testing.expectEqual(free_before, try lowestFreeDescriptor());
}

test "exists is true for a file in a folder without permission" {
    // Root ignores folder permissions, so there is nothing to test.
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const locked_path = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/locked", .{&tmp.sub_path}, 0);
    defer allocator.free(locked_path);
    const file_path = try std.fmt.allocPrint(allocator, "{s}/f", .{locked_path});
    defer allocator.free(file_path);
    try compat.cwd().makeDir(locked_path);
    try compat.cwd().writeFile(.{ .sub_path = file_path, .data = "x" });

    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(locked_path, 0));
    defer _ = std.c.chmod(locked_path, 0o755);
    const exists = try fsExists(testCtx(allocator), &.{Value{ .string = file_path }});
    try std.testing.expect(exists.boolean);
}
