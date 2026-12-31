//! std.net - TCP networking effects for the Kira standard library.
//!
//! Provides effectful TCP networking operations:
//!   - tcp_listen: Bind a TCP server on a port
//!   - accept: Accept a connection from a listener
//!   - read: Read data from a connection
//!   - write: Write data to a connection
//!   - close: Close a connection
//!   - close_listener: Close a listener socket
//!   - http_request: Make an outbound HTTP request

const std = @import("std");
const Allocator = std.mem.Allocator;
const net = std.Io.net;
const value_mod = @import("../interpreter/value.zig");
const root = @import("root.zig");

const Value = value_mod.Value;
const InterpreterError = value_mod.InterpreterError;
const BuiltinContext = root.BuiltinContext;

// Handle tables: map integer handles to Zig networking objects.
// Value cannot hold arbitrary Zig pointers, so we store handles as integers
// and look up the real objects here.

var next_handle: i128 = 1;
var listeners: std.AutoHashMapUnmanaged(i128, net.Server) = .empty;
var connections: std.AutoHashMapUnmanaged(i128, net.Stream) = .empty;

/// Longest host name passed to the resolver (getnameinfo's NI_MAXHOST, less the terminator).
const max_host_len = 1024;

/// The interpreter makes blocking calls one at a time, so it needs neither
/// concurrency nor cancelation from `Io`.
fn blockingIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

// Lazily-loaded system CA certificate bundle for HTTPS.
var ca_bundle: ?std.crypto.Certificate.Bundle = null;
var ca_bundle_lock: std.Io.RwLock = .init;

fn getCaBundle() ?*std.crypto.Certificate.Bundle {
    if (ca_bundle == null) {
        const io = blockingIo();
        var bundle: std.crypto.Certificate.Bundle = .empty;
        bundle.rescan(std.heap.page_allocator, io, std.Io.Clock.real.now(io)) catch {
            bundle.deinit(std.heap.page_allocator);
            return null;
        };
        ca_bundle = bundle;
    }
    return &ca_bundle.?;
}

/// Reads a socket through `std.posix.read`. `net.Stream.Reader` treats the
/// EAGAIN of an expired SO_RCVTIMEO as a programmer bug and panics in Debug
/// builds; here it is an ordinary read failure.
const SocketReader = struct {
    interface: std.Io.Reader,
    handle: net.Socket.Handle,

    fn init(handle: net.Socket.Handle, buffer: []u8) SocketReader {
        return .{
            .interface = .{
                .vtable = &.{ .stream = streamFromSocket },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
            .handle = handle,
        };
    }

    fn streamFromSocket(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *SocketReader = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = std.posix.read(self.handle, dest) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }
};

/// Resolve `host` and connect to the first address that accepts, in order.
/// Calls getaddrinfo directly: `net.HostName` refuses names the system can
/// resolve, and its `lookup` blocks forever past 32 addresses without a reader.
fn connectToHost(host: []const u8, port: u16) !net.Stream {
    if (std.mem.indexOfScalar(u8, host, 0) != null) return error.UnknownHostName;
    var host_buf: [max_host_len + 1]u8 = undefined;
    const host_z = std.fmt.bufPrintZ(&host_buf, "{s}", .{host}) catch return error.NameTooLong;
    var port_buf: [8]u8 = undefined;
    const port_z = std.fmt.bufPrintZ(&port_buf, "{d}", .{port}) catch unreachable;

    const hints: std.c.addrinfo = .{
        .flags = .{ .NUMERICSERV = true },
        .family = std.c.AF.UNSPEC,
        .socktype = std.c.SOCK.STREAM,
        .protocol = std.c.IPPROTO.TCP,
        .addrlen = 0,
        .canonname = null,
        .addr = null,
        .next = null,
    };
    var addresses: ?*std.c.addrinfo = null;
    switch (std.c.getaddrinfo(host_z, port_z, &hints, &addresses)) {
        @as(std.c.EAI, @enumFromInt(0)) => {},
        .AGAIN => return error.TemporaryNameServerFailure,
        .FAIL => return error.NameServerFailure,
        .MEMORY => return error.OutOfMemory,
        .NONAME => return error.UnknownHostName,
        .ADDRFAMILY, .NODATA => return error.HostLacksNetworkAddresses,
        .FAMILY => return error.AddressFamilyNotSupported,
        .SERVICE => return error.ServiceUnavailable,
        else => return error.Unexpected,
    }
    defer if (addresses) |list| std.c.freeaddrinfo(list);

    var last_error: ?net.IpAddress.ConnectError = null;
    var next_info = addresses;
    while (next_info) |info| : (next_info = info.next) {
        const posix_address: *const std.Io.Threaded.PosixAddress = @ptrCast(@alignCast(info.addr orelse continue));
        const address = std.Io.Threaded.addressFromPosix(posix_address);
        return address.connect(blockingIo(), .{ .mode = .stream }) catch |err| {
            last_error = err;
            continue;
        };
    }
    return last_error orelse error.UnknownHostName;
}

/// Create the std.net module as a record value
pub fn createModule(allocator: Allocator) !Value {
    var fields = std.StringArrayHashMapUnmanaged(Value).empty;
    errdefer fields.deinit(allocator);

    try fields.put(allocator, "tcp_listen", root.makeEffectBuiltin("tcp_listen", &netTcpListen));
    try fields.put(allocator, "accept", root.makeEffectBuiltin("accept", &netAccept));
    try fields.put(allocator, "read", root.makeEffectBuiltin("read", &netRead));
    try fields.put(allocator, "write", root.makeEffectBuiltin("write", &netWrite));
    try fields.put(allocator, "close", root.makeEffectBuiltin("close", &netClose));
    try fields.put(allocator, "close_listener", root.makeEffectBuiltin("close_listener", &netCloseListener));
    try fields.put(allocator, "http_request", root.makeEffectBuiltin("http_request", &netHttpRequest));

    return Value{
        .record = .{
            .type_name = "std.net",
            .fields = fields,
        },
    };
}

/// tcp_listen(port: int) -> Result[TcpListener, string]
/// Binds a TCP server on 0.0.0.0:port and returns a listener record.
fn netTcpListen(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const port_val = switch (args[0]) {
        .integer => |i| i,
        else => return error.TypeMismatch,
    };

    if (port_val < 0 or port_val > 65535) {
        return makeError(ctx.allocator, "invalid port number");
    }

    const port: u16 = @intCast(port_val);

    const address: net.IpAddress = .{ .ip4 = .unspecified(port) };
    var server = address.listen(blockingIo(), .{
        .reuse_address = true,
    }) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };

    const handle = next_handle;
    next_handle += 1;

    listeners.put(std.heap.page_allocator, handle, server) catch {
        server.deinit(blockingIo());
        return makeError(ctx.allocator, "out of memory for handle table");
    };

    // Return Ok({ port: int, _handle: int })
    var rec_fields = std.StringArrayHashMapUnmanaged(Value).empty;
    rec_fields.put(ctx.allocator, "port", Value{ .integer = port_val }) catch return error.OutOfMemory;
    rec_fields.put(ctx.allocator, "_handle", Value{ .integer = handle }) catch return error.OutOfMemory;

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .record = .{ .type_name = "TcpListener", .fields = rec_fields } };
    return Value{ .ok = result };
}

/// accept(listener) -> Result[TcpConnection, string]
/// Accepts a connection from the listener. Blocks until a client connects.
fn netAccept(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const listener_rec = switch (args[0]) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };

    const handle_val = listener_rec.fields.get("_handle") orelse return error.TypeMismatch;
    const handle = switch (handle_val) {
        .integer => |i| i,
        else => return error.TypeMismatch,
    };

    const server = listeners.getPtr(handle) orelse {
        return makeError(ctx.allocator, "invalid listener handle");
    };

    const conn = server.accept(blockingIo()) catch |err| {
        return makeError(ctx.allocator, @errorName(err));
    };

    const conn_handle = next_handle;
    next_handle += 1;

    connections.put(std.heap.page_allocator, conn_handle, conn) catch {
        conn.close(blockingIo());
        return makeError(ctx.allocator, "out of memory for handle table");
    };

    // Return Ok({ id: int, _handle: int })
    var rec_fields = std.StringArrayHashMapUnmanaged(Value).empty;
    rec_fields.put(ctx.allocator, "id", Value{ .integer = conn_handle }) catch return error.OutOfMemory;
    rec_fields.put(ctx.allocator, "_handle", Value{ .integer = conn_handle }) catch return error.OutOfMemory;

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .record = .{ .type_name = "TcpConnection", .fields = rec_fields } };
    return Value{ .ok = result };
}

/// read(conn) -> Result[string, string]
/// Reads an HTTP request from a connection using buffered accumulation.
/// Reads until \r\n\r\n (end of headers), then reads Content-Length body bytes.
/// Returns Ok(string) with the complete request, or Err(string) on failure.
fn netRead(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const conn_rec = switch (args[0]) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };

    const handle_val = conn_rec.fields.get("_handle") orelse return error.TypeMismatch;
    const handle = switch (handle_val) {
        .integer => |i| i,
        else => return error.TypeMismatch,
    };

    const stream = connections.getPtr(handle) orelse {
        return makeError(ctx.allocator, "invalid connection handle");
    };

    // Set a read timeout (30 seconds) to avoid blocking forever
    const timeout = std.posix.timeval{ .sec = 30, .usec = 0 };
    std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch {};

    // Accumulate data into a dynamic buffer
    var accum = std.ArrayListUnmanaged(u8).empty;
    defer accum.deinit(ctx.allocator);

    var buf: [4096]u8 = undefined;

    // Phase 1: Read until we find \r\n\r\n (end of HTTP headers)
    var header_end: ?usize = null;
    while (header_end == null) {
        const n = std.posix.read(stream.socket.handle, &buf) catch |err| {
            if (accum.items.len == 0) {
                return makeError(ctx.allocator, @errorName(err));
            }
            // Return what we have so far
            break;
        };

        if (n == 0) {
            if (accum.items.len == 0) {
                return makeError(ctx.allocator, "connection_closed");
            }
            break; // Client closed, return what we have
        }

        accum.appendSlice(ctx.allocator, buf[0..n]) catch return error.OutOfMemory;

        // Check for \r\n\r\n in the accumulated data
        if (accum.items.len >= 4) {
            const search_start = if (accum.items.len > n + 3) accum.items.len - n - 3 else 0;
            if (std.mem.indexOfPos(u8, accum.items, search_start, "\r\n\r\n")) |pos| {
                header_end = pos + 4;
            }
        }

        // Safety limit: 1MB max request
        if (accum.items.len > 1024 * 1024) {
            return makeError(ctx.allocator, "request_too_large");
        }
    }

    // Phase 2: If we found headers, check for Content-Length and read body
    if (header_end) |hend| {
        const headers = accum.items[0..hend];
        if (parseContentLength(headers)) |content_length| {
            const total_needed = std.math.add(usize, hend, content_length) catch {
                return makeError(ctx.allocator, "request_too_large");
            };
            while (accum.items.len < total_needed) {
                const n = std.posix.read(stream.socket.handle, &buf) catch break;
                if (n == 0) break;
                accum.appendSlice(ctx.allocator, buf[0..n]) catch return error.OutOfMemory;
            }
        }
    }

    const data = ctx.allocator.dupe(u8, accum.items) catch return error.OutOfMemory;

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .string = data };
    return Value{ .ok = result };
}

/// Parse Content-Length from HTTP headers.
fn parseContentLength(headers: []const u8) ?usize {
    var pos: usize = 0;
    while (pos < headers.len) {
        const line_end = std.mem.indexOfPos(u8, headers, pos, "\r\n") orelse break;
        const line = headers[pos..line_end];
        pos = line_end + 2;

        // Case-insensitive match for "Content-Length:"
        if (line.len > 16 and matchHeaderName(line[0..16], "content-length: ")) {
            const val_str = std.mem.trim(u8, line[16..], " ");
            return std.fmt.parseInt(usize, val_str, 10) catch null;
        }
        if (line.len > 15 and matchHeaderName(line[0..15], "content-length:")) {
            const val_str = std.mem.trim(u8, line[15..], " ");
            return std.fmt.parseInt(usize, val_str, 10) catch null;
        }
    }
    return null;
}

/// Case-insensitive header name match.
fn matchHeaderName(actual: []const u8, expected: []const u8) bool {
    if (actual.len != expected.len) return false;
    for (actual, expected) |a, e| {
        if (std.ascii.toLower(a) != std.ascii.toLower(e)) return false;
    }
    return true;
}

/// write(conn, data: string) -> Result[bool, string]
/// Writes string bytes to the connection stream.
fn netWrite(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 2) return error.ArityMismatch;

    const conn_rec = switch (args[0]) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };

    const data = switch (args[1]) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    const handle_val = conn_rec.fields.get("_handle") orelse return error.TypeMismatch;
    const handle = switch (handle_val) {
        .integer => |i| i,
        else => return error.TypeMismatch,
    };

    const stream = connections.getPtr(handle) orelse {
        return makeError(ctx.allocator, "invalid connection handle");
    };

    // Unbuffered: every write goes straight to the socket.
    var writer = stream.writer(blockingIo(), &.{});
    writer.interface.writeAll(data) catch {
        return makeError(ctx.allocator, @errorName(writer.err orelse error.Unexpected));
    };

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .boolean = true };
    return Value{ .ok = result };
}

/// close(conn) -> Result[bool, string]
/// Closes a connection stream and removes its handle.
fn netClose(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const conn_rec = switch (args[0]) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };

    const handle_val = conn_rec.fields.get("_handle") orelse return error.TypeMismatch;
    const handle = switch (handle_val) {
        .integer => |i| i,
        else => return error.TypeMismatch,
    };

    // Try connections first, then listeners
    if (connections.fetchRemove(handle)) |entry| {
        var stream = entry.value;
        stream.close(blockingIo());
    } else if (listeners.fetchRemove(handle)) |entry| {
        var server = entry.value;
        server.deinit(blockingIo());
    } else {
        return makeError(ctx.allocator, "invalid handle");
    }

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .boolean = true };
    return Value{ .ok = result };
}

/// close_listener(listener) -> Result[bool, string]
/// Explicitly closes a listener socket and removes its handle.
fn netCloseListener(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const listener_rec = switch (args[0]) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };

    const handle_val = listener_rec.fields.get("_handle") orelse return error.TypeMismatch;
    const handle = switch (handle_val) {
        .integer => |i| i,
        else => return error.TypeMismatch,
    };

    if (listeners.fetchRemove(handle)) |entry| {
        var server = entry.value;
        server.deinit(blockingIo());
    } else {
        return makeError(ctx.allocator, "invalid listener handle");
    }

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .boolean = true };
    return Value{ .ok = result };
}

/// Close all open network handles (listeners and connections).
/// Called during interpreter shutdown to prevent resource leaks.
pub fn closeAllHandles() void {
    // Close all open connections
    var conn_iter = connections.iterator();
    while (conn_iter.next()) |entry| {
        var stream = entry.value_ptr.*;
        stream.close(blockingIo());
    }
    connections.clearRetainingCapacity();

    // Close all open listeners
    var list_iter = listeners.iterator();
    while (list_iter.next()) |entry| {
        var server = entry.value_ptr.*;
        server.deinit(blockingIo());
    }
    listeners.clearRetainingCapacity();

    // Free cached CA certificate bundle
    if (ca_bundle) |*bundle| {
        bundle.deinit(std.heap.page_allocator);
        ca_bundle = null;
    }

    next_handle = 1;
}

// ============================================================================
// HTTP Client Implementation
// ============================================================================

const UrlParts = struct {
    host: []const u8,
    port: u16,
    path: []const u8,
    is_https: bool,
};

/// Parse a URL into host, port, path components.
/// Handles: http://host/path, http://host:port/path?query, https://...
fn parseUrlParts(url: []const u8) ?UrlParts {
    var is_https = false;
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, url, "http://")) {
        rest = url["http://".len..];
    } else if (std.mem.startsWith(u8, url, "https://")) {
        rest = url["https://".len..];
        is_https = true;
    } else {
        return null;
    }

    // Split host[:port] from path[?query]
    const path_start = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const host_port = rest[0..path_start];
    var path: []const u8 = if (path_start < rest.len) rest[path_start..] else "/";

    // Strip fragment
    if (std.mem.indexOfScalar(u8, path, '#')) |frag| {
        path = path[0..frag];
    }
    if (path.len == 0) path = "/";

    // Split host:port
    if (std.mem.indexOfScalar(u8, host_port, ':')) |colon| {
        const host = host_port[0..colon];
        const port = std.fmt.parseInt(u16, host_port[colon + 1 ..], 10) catch return null;
        return .{ .host = host, .port = port, .path = path, .is_https = is_https };
    } else {
        if (host_port.len == 0) return null;
        const default_port: u16 = if (is_https) 443 else 80;
        return .{ .host = host_port, .port = default_port, .path = path, .is_https = is_https };
    }
}

/// A line break inside a request line or header would start a new header.
fn hasLineBreak(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "\r\n") != null;
}

/// http_request(request_record) -> Result[Response, HttpError]
/// Makes an outbound HTTP/1.1 request and returns the response.
fn netHttpRequest(ctx: BuiltinContext, args: []const Value) InterpreterError!Value {
    if (args.len != 1) return error.ArityMismatch;

    const req_rec = switch (args[0]) {
        .record => |r| r,
        else => return error.TypeMismatch,
    };

    // Extract method name from variant
    const method_name = switch (req_rec.fields.get("method") orelse return error.TypeMismatch) {
        .variant => |v| v.name,
        else => return error.TypeMismatch,
    };

    // Extract URL
    const url = switch (req_rec.fields.get("url") orelse return error.TypeMismatch) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };

    // Extract body (Option[string])
    const body: ?[]const u8 = blk: {
        const body_val = req_rec.fields.get("body") orelse break :blk null;
        switch (body_val) {
            .some => |ptr| switch (ptr.*) {
                .string => |s| break :blk s,
                else => break :blk null,
            },
            .none => break :blk null,
            else => break :blk null,
        }
    };

    // Parse URL
    const parsed = parseUrlParts(url) orelse {
        return makeHttpError(ctx.allocator, "InvalidUrl", "Could not parse URL");
    };
    if (hasLineBreak(url)) {
        return makeHttpError(ctx.allocator, "InvalidUrl", "URL contains a line break");
    }

    // Extract timeout (Option[i32], in milliseconds)
    const timeout_ms: i64 = blk: {
        const timeout_val = req_rec.fields.get("timeout") orelse break :blk 30000;
        switch (timeout_val) {
            .some => |ptr| switch (ptr.*) {
                .integer => |i| break :blk @intCast(i),
                else => break :blk 30000,
            },
            .none => break :blk 30000,
            else => break :blk 30000,
        }
    };

    // Connect to remote host
    const stream = connectToHost(parsed.host, parsed.port) catch |err| {
        return makeHttpError(ctx.allocator, "ConnectionFailed", @errorName(err));
    };
    defer stream.close(blockingIo());

    // Set read timeout from request (default 30s)
    if (timeout_ms > 0) {
        const timeout_sec: i64 = @divTrunc(timeout_ms, 1000);
        const timeout_usec: i64 = @mod(timeout_ms, 1000) * 1000;
        const timeout = std.posix.timeval{ .sec = @intCast(timeout_sec), .usec = @intCast(timeout_usec) };
        std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch {};
    }

    // Build HTTP request into buffer
    var req_buf = std.ArrayListUnmanaged(u8).empty;
    defer req_buf.deinit(ctx.allocator);

    // Request line: METHOD /path HTTP/1.1\r\n
    req_buf.appendSlice(ctx.allocator, method_name) catch return error.OutOfMemory;
    req_buf.append(ctx.allocator, ' ') catch return error.OutOfMemory;
    req_buf.appendSlice(ctx.allocator, parsed.path) catch return error.OutOfMemory;
    req_buf.appendSlice(ctx.allocator, " HTTP/1.1\r\n") catch return error.OutOfMemory;

    // Host header
    req_buf.appendSlice(ctx.allocator, "Host: ") catch return error.OutOfMemory;
    req_buf.appendSlice(ctx.allocator, parsed.host) catch return error.OutOfMemory;
    if ((!parsed.is_https and parsed.port != 80) or (parsed.is_https and parsed.port != 443)) {
        var port_buf: [8]u8 = undefined;
        const port_str = std.fmt.bufPrint(&port_buf, ":{d}", .{parsed.port}) catch unreachable;
        req_buf.appendSlice(ctx.allocator, port_str) catch return error.OutOfMemory;
    }
    req_buf.appendSlice(ctx.allocator, "\r\n") catch return error.OutOfMemory;

    // User headers from request record (cons/nil list)
    var has_user_agent = false;
    {
        var header_list = req_rec.fields.get("headers") orelse Value{ .nil = {} };
        while (true) {
            switch (header_list) {
                .cons => |c| {
                    const header_rec = switch (c.head.*) {
                        .record => |r| r,
                        else => break,
                    };
                    const hname = switch (header_rec.fields.get("name") orelse break) {
                        .string => |s| s,
                        else => break,
                    };
                    const hvalue = switch (header_rec.fields.get("value") orelse break) {
                        .string => |s| s,
                        else => break,
                    };
                    if (hasLineBreak(hname) or hasLineBreak(hvalue)) {
                        return makeHttpError(ctx.allocator, "ConnectionFailed", "header contains a line break");
                    }
                    if (matchHeaderName(hname, "user-agent")) has_user_agent = true;
                    req_buf.appendSlice(ctx.allocator, hname) catch return error.OutOfMemory;
                    req_buf.appendSlice(ctx.allocator, ": ") catch return error.OutOfMemory;
                    req_buf.appendSlice(ctx.allocator, hvalue) catch return error.OutOfMemory;
                    req_buf.appendSlice(ctx.allocator, "\r\n") catch return error.OutOfMemory;
                    header_list = c.tail.*;
                },
                .nil => break,
                else => break,
            }
        }
    }

    // Default User-Agent
    if (!has_user_agent) {
        req_buf.appendSlice(ctx.allocator, "User-Agent: kira/1.0\r\n") catch return error.OutOfMemory;
    }

    // Content-Length if we have a body
    if (body) |b| {
        var len_buf: [48]u8 = undefined;
        const len_str = std.fmt.bufPrint(&len_buf, "Content-Length: {d}\r\n", .{b.len}) catch unreachable;
        req_buf.appendSlice(ctx.allocator, len_str) catch return error.OutOfMemory;
    }

    // Connection: close so server closes after responding
    req_buf.appendSlice(ctx.allocator, "Connection: close\r\n") catch return error.OutOfMemory;

    // End of headers + optional body
    req_buf.appendSlice(ctx.allocator, "\r\n") catch return error.OutOfMemory;
    if (body) |b| {
        req_buf.appendSlice(ctx.allocator, b) catch return error.OutOfMemory;
    }

    // ---- Unified I/O through std.Io.Reader / std.Io.Writer ----
    // Both plain HTTP and HTTPS use the same read/write interface.
    // For HTTPS, a TLS client wraps the stream.
    const tls = std.crypto.tls;
    const min_buf = tls.Client.min_buffer_len;

    // Buffered stream I/O (required for TLS, works for plain too)
    var raw_read_buf: [min_buf]u8 = undefined;
    var raw_write_buf: [min_buf]u8 = undefined;
    var stream_reader = SocketReader.init(stream.socket.handle, &raw_read_buf);
    var stream_writer = stream.writer(blockingIo(), &raw_write_buf);

    // Optional TLS layer
    var tls_client: ?tls.Client = null;
    var tls_read_buf: [min_buf]u8 = undefined;
    var tls_write_buf: [min_buf]u8 = undefined;

    if (parsed.is_https) {
        const bundle = getCaBundle() orelse {
            return makeHttpError(ctx.allocator, "TlsError", "Failed to load system CA certificates");
        };
        const io = blockingIo();
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        io.randomSecure(&entropy) catch {
            return makeHttpError(ctx.allocator, "TlsError", "No secure random source");
        };
        tls_client = tls.Client.init(
            &stream_reader.interface,
            &stream_writer.interface,
            .{
                .host = .{ .explicit = parsed.host },
                .ca = .{ .bundle = .{
                    .gpa = std.heap.page_allocator,
                    .io = io,
                    .lock = &ca_bundle_lock,
                    .bundle = bundle,
                } },
                .entropy = &entropy,
                .realtime_now = std.Io.Clock.real.now(io),
                .read_buffer = &tls_read_buf,
                .write_buffer = &tls_write_buf,
                .allow_truncation_attacks = true,
            },
        ) catch {
            return makeHttpError(ctx.allocator, "TlsError", "TLS handshake failed");
        };
    }

    // Get unified reader/writer
    const io_writer: *std.Io.Writer = if (tls_client != null) &tls_client.?.writer else &stream_writer.interface;
    const io_reader: *std.Io.Reader = if (tls_client != null) &tls_client.?.reader else &stream_reader.interface;

    // Send request
    io_writer.writeAll(req_buf.items) catch {
        return makeHttpError(ctx.allocator, "ConnectionFailed", "write failed");
    };
    io_writer.flush() catch {
        return makeHttpError(ctx.allocator, "ConnectionFailed", "flush failed");
    };
    // For HTTPS, the TLS writer flushes to the stream writer's buffer,
    // but the stream writer itself may not have flushed to the socket yet.
    if (tls_client != null) {
        stream_writer.interface.flush() catch {
            return makeHttpError(ctx.allocator, "ConnectionFailed", "stream flush failed");
        };
    }

    // Read response
    var resp_buf = std.ArrayListUnmanaged(u8).empty;
    defer resp_buf.deinit(ctx.allocator);

    var read_buf: [4096]u8 = undefined;

    // Read until we have complete headers. `head_start` moves past interim (1xx) replies.
    var head_start: usize = 0;
    var searched: usize = 0;
    const hend = while (true) {
        if (std.mem.indexOfPos(u8, resp_buf.items, searched, "\r\n\r\n")) |pos| {
            const head_end = pos + 4;
            const status_code = parseStatusCode(firstLine(resp_buf.items[head_start..head_end])) orelse {
                return makeHttpError(ctx.allocator, "InvalidResponse", "Invalid status line");
            };
            // 101 is final: it answers a request to switch protocols.
            if (status_code >= 200 or status_code < 100 or status_code == 101) break head_end;
            head_start = head_end;
            searched = head_end;
            continue;
        }
        searched = @max(head_start, resp_buf.items.len -| 3);
        if (resp_buf.items.len > 10 * 1024 * 1024) {
            return makeHttpError(ctx.allocator, "InvalidResponse", "Response too large");
        }

        const n = readAvailable(io_reader, &read_buf) catch |err| {
            if (err == error.ReadFailed and resp_buf.items.len == 0) {
                return makeHttpError(ctx.allocator, "ConnectionFailed", "read failed");
            }
            return makeHttpError(ctx.allocator, "InvalidResponse", "No complete HTTP response received");
        };
        resp_buf.appendSlice(ctx.allocator, read_buf[0..n]) catch return error.OutOfMemory;
    };

    const headers_data = resp_buf.items[head_start..hend];
    const status_line = firstLine(headers_data);
    const status_code = parseStatusCode(status_line) orelse {
        return makeHttpError(ctx.allocator, "InvalidResponse", "Invalid status line");
    };

    // Read body based on Content-Length or until EOF
    const has_no_body = std.mem.eql(u8, method_name, "HEAD") or switch (status_code) {
        101, 204, 304 => true,
        else => false,
    };
    var body_end = hend;
    if (has_no_body) {
        // Any length these replies declare describes a body they do not carry.
    } else if (parseContentLength(headers_data)) |content_length| {
        const total_needed = std.math.add(usize, hend, content_length) catch {
            return makeHttpError(ctx.allocator, "InvalidResponse", "Response too large");
        };
        while (resp_buf.items.len < total_needed) {
            const n = readAvailable(io_reader, &read_buf) catch {
                return makeHttpError(ctx.allocator, "InvalidResponse", "Response ended early");
            };
            resp_buf.appendSlice(ctx.allocator, read_buf[0..n]) catch return error.OutOfMemory;
        }
        body_end = total_needed;
    } else {
        // No Content-Length: only the close ends the body, so a failed read leaves it incomplete.
        while (true) {
            const n = readAvailable(io_reader, &read_buf) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return makeHttpError(ctx.allocator, "InvalidResponse", "Response ended early"),
            };
            resp_buf.appendSlice(ctx.allocator, read_buf[0..n]) catch return error.OutOfMemory;
            // One buffer of slack: a body that ends just past the limit is complete.
            if (resp_buf.items.len > 10 * 1024 * 1024 + read_buf.len) {
                return makeHttpError(ctx.allocator, "InvalidResponse", "Response too large");
            }
        }
        body_end = resp_buf.items.len;
    }

    // Build response record
    const resp_body = ctx.allocator.dupe(u8, resp_buf.items[hend..body_end]) catch return error.OutOfMemory;
    const resp_headers = try buildResponseHeaders(ctx.allocator, headers_data[status_line.len + 2 .. headers_data.len - 2]);
    const status_val = statusCodeToVariant(ctx.allocator, status_code) catch return error.OutOfMemory;

    var resp_fields = std.StringArrayHashMapUnmanaged(Value).empty;
    resp_fields.put(ctx.allocator, "status", status_val) catch return error.OutOfMemory;
    resp_fields.put(ctx.allocator, "headers", resp_headers) catch return error.OutOfMemory;
    resp_fields.put(ctx.allocator, "body", Value{ .string = resp_body }) catch return error.OutOfMemory;

    const result = ctx.allocator.create(Value) catch return error.OutOfMemory;
    result.* = Value{ .record = .{ .type_name = "Response", .fields = resp_fields } };
    return Value{ .ok = result };
}

/// Copies what has already arrived, waiting only when nothing has. Never returns 0.
fn readAvailable(reader: *std.Io.Reader, buf: []u8) std.Io.Reader.Error!usize {
    const available = try reader.peekGreedy(1);
    const n = @min(available.len, buf.len);
    @memcpy(buf[0..n], available[0..n]);
    reader.toss(n);
    return n;
}

/// The text before the first CRLF, or all of it.
fn firstLine(head: []const u8) []const u8 {
    return head[0 .. std.mem.indexOf(u8, head, "\r\n") orelse head.len];
}

/// Create an HttpError variant wrapped in Err.
fn makeHttpError(allocator: Allocator, variant_name: []const u8, message: []const u8) InterpreterError!Value {
    const variant_val = allocator.create(Value) catch return error.OutOfMemory;
    if (std.mem.eql(u8, variant_name, "Timeout")) {
        variant_val.* = Value{ .variant = .{ .name = variant_name, .fields = null } };
    } else {
        const tuple = allocator.alloc(Value, 1) catch return error.OutOfMemory;
        tuple[0] = Value{ .string = message };
        variant_val.* = Value{ .variant = .{ .name = variant_name, .fields = .{ .tuple = tuple } } };
    }
    return Value{ .err = variant_val };
}

/// Parse "HTTP/1.x NNN reason" → status code
fn parseStatusCode(line: []const u8) ?u16 {
    const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const after = line[first_space + 1 ..];
    const code_end = std.mem.indexOfScalar(u8, after, ' ') orelse after.len;
    return std.fmt.parseInt(u16, after[0..code_end], 10) catch null;
}

/// Map HTTP status code to Kira Status variant value.
fn statusCodeToVariant(allocator: Allocator, code: u16) !Value {
    const name: ?[]const u8 = switch (code) {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        204 => "NoContent",
        301 => "MovedPermanently",
        302 => "Found",
        304 => "NotModified",
        307 => "TemporaryRedirect",
        308 => "PermanentRedirect",
        400 => "BadRequest",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "NotFound",
        405 => "MethodNotAllowed",
        409 => "Conflict",
        500 => "InternalError",
        501 => "NotImplemented",
        502 => "BadGateway",
        503 => "ServiceUnavailable",
        else => null,
    };

    if (name) |n| {
        return Value{ .variant = .{ .name = n, .fields = null } };
    }

    // Custom(code)
    const tuple = try allocator.alloc(Value, 1);
    tuple[0] = Value{ .integer = @intCast(code) };
    return Value{ .variant = .{ .name = "Custom", .fields = .{ .tuple = tuple } } };
}

/// Parse response headers into a Kira List[Header] (cons/nil chain).
fn buildResponseHeaders(allocator: Allocator, header_data: []const u8) InterpreterError!Value {
    var result = Value{ .nil = {} };

    var pos: usize = 0;
    while (pos < header_data.len) {
        const line_end = std.mem.indexOfPos(u8, header_data, pos, "\r\n") orelse break;
        const line = header_data[pos..line_end];
        pos = line_end + 2;

        if (line.len == 0) continue;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const hname = allocator.dupe(u8, std.mem.trim(u8, line[0..colon], " ")) catch return error.OutOfMemory;
        const hvalue = allocator.dupe(u8, std.mem.trim(u8, line[colon + 1 ..], " ")) catch return error.OutOfMemory;

        var hfields = std.StringArrayHashMapUnmanaged(Value).empty;
        hfields.put(allocator, "name", Value{ .string = hname }) catch return error.OutOfMemory;
        hfields.put(allocator, "value", Value{ .string = hvalue }) catch return error.OutOfMemory;

        const head_val = allocator.create(Value) catch return error.OutOfMemory;
        head_val.* = Value{ .record = .{ .type_name = "Header", .fields = hfields } };

        const tail_val = allocator.create(Value) catch return error.OutOfMemory;
        tail_val.* = result;

        result = Value{ .cons = .{ .head = head_val, .tail = tail_val } };
    }

    return result;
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

test "net module creation" {
    const allocator = std.testing.allocator;

    const module = try createModule(allocator);
    defer {
        var fields = module.record.fields;
        fields.deinit(allocator);
    }

    try std.testing.expect(module.record.fields.contains("tcp_listen"));
    try std.testing.expect(module.record.fields.contains("accept"));
    try std.testing.expect(module.record.fields.contains("read"));
    try std.testing.expect(module.record.fields.contains("write"));
    try std.testing.expect(module.record.fields.contains("close"));
    try std.testing.expect(module.record.fields.contains("close_listener"));
    try std.testing.expect(module.record.fields.contains("http_request"));
}

test "tcp_listen arity mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    // No args
    const result = netTcpListen(ctx, &.{});
    try std.testing.expectError(error.ArityMismatch, result);

    // Too many args
    const result2 = netTcpListen(ctx, &.{ Value{ .integer = 8080 }, Value{ .integer = 1 } });
    try std.testing.expectError(error.ArityMismatch, result2);
}

test "tcp_listen type mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netTcpListen(ctx, &.{Value{ .string = "8080" }});
    try std.testing.expectError(error.TypeMismatch, result);
}

test "tcp_listen invalid port" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    // Negative port
    const r1 = try netTcpListen(ctx, &.{Value{ .integer = -1 }});
    try std.testing.expect(r1 == .err);
    allocator.destroy(r1.err);

    // Port too high
    const r2 = try netTcpListen(ctx, &.{Value{ .integer = 70000 }});
    try std.testing.expect(r2 == .err);
    allocator.destroy(r2.err);
}

test "accept arity mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netAccept(ctx, &.{});
    try std.testing.expectError(error.ArityMismatch, result);
}

test "accept type mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netAccept(ctx, &.{Value{ .integer = 1 }});
    try std.testing.expectError(error.TypeMismatch, result);
}

test "read arity mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netRead(ctx, &.{});
    try std.testing.expectError(error.ArityMismatch, result);
}

test "write arity mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netWrite(ctx, &.{});
    try std.testing.expectError(error.ArityMismatch, result);
}

test "close arity mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netClose(ctx, &.{});
    try std.testing.expectError(error.ArityMismatch, result);
}

test "close invalid handle" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    // Build a fake connection record with an invalid handle
    var rec_fields = std.StringArrayHashMapUnmanaged(Value).empty;
    defer rec_fields.deinit(allocator);
    try rec_fields.put(allocator, "_handle", Value{ .integer = 999999 });

    const r = try netClose(ctx, &.{Value{ .record = .{ .type_name = "TcpConnection", .fields = rec_fields } }});
    try std.testing.expect(r == .err);
    allocator.destroy(r.err);
}

// ============================================================================
// HTTP Client Tests
// ============================================================================

test "parseUrlParts basic http" {
    const result = parseUrlParts("http://example.com/path") orelse unreachable;
    try std.testing.expectEqualStrings("example.com", result.host);
    try std.testing.expectEqual(@as(u16, 80), result.port);
    try std.testing.expectEqualStrings("/path", result.path);
    try std.testing.expect(!result.is_https);
}

test "parseUrlParts with port" {
    const result = parseUrlParts("http://localhost:8080/api/data") orelse unreachable;
    try std.testing.expectEqualStrings("localhost", result.host);
    try std.testing.expectEqual(@as(u16, 8080), result.port);
    try std.testing.expectEqualStrings("/api/data", result.path);
}

test "parseUrlParts https" {
    const result = parseUrlParts("https://example.com/secure") orelse unreachable;
    try std.testing.expectEqualStrings("example.com", result.host);
    try std.testing.expectEqual(@as(u16, 443), result.port);
    try std.testing.expect(result.is_https);
}

test "parseUrlParts no path" {
    const result = parseUrlParts("http://example.com") orelse unreachable;
    try std.testing.expectEqualStrings("example.com", result.host);
    try std.testing.expectEqualStrings("/", result.path);
}

test "parseUrlParts with query" {
    const result = parseUrlParts("http://example.com/search?q=hello&page=1") orelse unreachable;
    try std.testing.expectEqualStrings("/search?q=hello&page=1", result.path);
}

test "parseUrlParts with fragment stripped" {
    const result = parseUrlParts("http://example.com/page#section") orelse unreachable;
    try std.testing.expectEqualStrings("/page", result.path);
}

test "parseUrlParts invalid scheme" {
    try std.testing.expect(parseUrlParts("ftp://example.com") == null);
    try std.testing.expect(parseUrlParts("example.com") == null);
}

test "parseUrlParts empty host" {
    try std.testing.expect(parseUrlParts("http:///path") == null);
}

test "parseStatusCode valid" {
    try std.testing.expectEqual(@as(?u16, 200), parseStatusCode("HTTP/1.1 200 OK"));
    try std.testing.expectEqual(@as(?u16, 404), parseStatusCode("HTTP/1.1 404 Not Found"));
    try std.testing.expectEqual(@as(?u16, 301), parseStatusCode("HTTP/1.0 301 Moved Permanently"));
}

test "parseStatusCode invalid" {
    try std.testing.expect(parseStatusCode("not a status line") == null);
    try std.testing.expect(parseStatusCode("") == null);
}

test "statusCodeToVariant known codes" {
    const allocator = std.testing.allocator;

    const ok_val = try statusCodeToVariant(allocator, 200);
    try std.testing.expectEqualStrings("OK", ok_val.variant.name);
    try std.testing.expect(ok_val.variant.fields == null);

    const not_found = try statusCodeToVariant(allocator, 404);
    try std.testing.expectEqualStrings("NotFound", not_found.variant.name);
}

test "statusCodeToVariant custom code" {
    const allocator = std.testing.allocator;

    const val = try statusCodeToVariant(allocator, 418);
    defer allocator.free(val.variant.fields.?.tuple);
    try std.testing.expectEqualStrings("Custom", val.variant.name);
    try std.testing.expectEqual(@as(i128, 418), val.variant.fields.?.tuple[0].integer);
}

test "buildResponseHeaders parses headers" {
    const allocator = std.testing.allocator;
    const data = "Content-Type: text/html\r\nX-Custom: hello\r\n";

    const result = try buildResponseHeaders(allocator, data);
    // Result is a cons list (built in reverse order)
    try std.testing.expect(result == .cons);

    // First cons cell (last header due to reverse order)
    const h1 = result.cons.head.record;
    try std.testing.expectEqualStrings("X-Custom", h1.fields.get("name").?.string);
    try std.testing.expectEqualStrings("hello", h1.fields.get("value").?.string);

    // Second cons cell
    const tail1 = result.cons.tail.*;
    try std.testing.expect(tail1 == .cons);
    const h2 = tail1.cons.head.record;
    try std.testing.expectEqualStrings("Content-Type", h2.fields.get("name").?.string);
    try std.testing.expectEqualStrings("text/html", h2.fields.get("value").?.string);

    // Tail is nil
    try std.testing.expect(tail1.cons.tail.* == .nil);

    // Cleanup
    allocator.free(h1.fields.get("name").?.string);
    allocator.free(h1.fields.get("value").?.string);
    var h1_fields = result.cons.head.record.fields;
    h1_fields.deinit(allocator);
    allocator.destroy(result.cons.head);
    allocator.free(h2.fields.get("name").?.string);
    allocator.free(h2.fields.get("value").?.string);
    var h2_fields = tail1.cons.head.record.fields;
    h2_fields.deinit(allocator);
    allocator.destroy(tail1.cons.head);
    allocator.destroy(result.cons.tail);
    allocator.destroy(tail1.cons.tail);
}

test "http_request arity mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netHttpRequest(ctx, &.{});
    try std.testing.expectError(error.ArityMismatch, result);
}

test "http_request type mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netHttpRequest(ctx, &.{Value{ .integer = 42 }});
    try std.testing.expectError(error.TypeMismatch, result);
}

test "close_listener arity mismatch" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    const result = netCloseListener(ctx, &.{});
    try std.testing.expectError(error.ArityMismatch, result);
}

test "close_listener invalid handle" {
    const allocator = std.testing.allocator;
    const ctx = testCtx(allocator);

    var rec_fields = std.StringArrayHashMapUnmanaged(Value).empty;
    defer rec_fields.deinit(allocator);
    try rec_fields.put(allocator, "_handle", Value{ .integer = 999999 });

    const r = try netCloseListener(ctx, &.{Value{ .record = .{ .type_name = "TcpListener", .fields = rec_fields } }});
    try std.testing.expect(r == .err);
    allocator.destroy(r.err);
}

test "closeAllHandles is safe when empty" {
    // Should not panic when no handles are open
    closeAllHandles();
    try std.testing.expectEqual(@as(i128, 1), next_handle);
}

// ============================================================================
// Loopback Tests
// ============================================================================

/// Serves one connection through the builtins, on its own thread and allocator.
/// With no `response`, holds the connection open until the client gives up.
const LoopbackServer = struct {
    listener: Value,
    response: ?[]const u8,
    /// Leave the connection open after the response, until the client hangs up.
    stays_open: bool = false,
    /// Sent on its own, a moment after the response.
    late_part: ?[]const u8 = null,
    request_buf: [1024]u8 = undefined,
    request_len: usize = 0,
    is_ok: bool = false,

    fn run(self: *LoopbackServer) void {
        self.serve() catch return;
        self.is_ok = true;
    }

    fn serve(self: *LoopbackServer) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const ctx = testCtx(arena.allocator());

        const accepted = try netAccept(ctx, &.{self.listener});
        if (accepted != .ok) return error.AcceptFailed;
        const conn = accepted.ok.*;

        const request = try netRead(ctx, &.{conn});
        if (request != .ok) return error.ReadFailed;
        self.request_len = @min(request.ok.string.len, self.request_buf.len);
        @memcpy(self.request_buf[0..self.request_len], request.ok.string[0..self.request_len]);

        if (self.response) |response| {
            const written = try netWrite(ctx, &.{ conn, Value{ .string = response } });
            if (written != .ok) return error.WriteFailed;
        }
        if (self.late_part) |late_part| {
            const pause: std.c.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&pause, null);
            const written = try netWrite(ctx, &.{ conn, Value{ .string = late_part } });
            if (written != .ok) return error.WriteFailed;
        }
        if (self.response == null or self.stays_open) {
            // Returns once the client hangs up.
            _ = try netRead(ctx, &.{conn});
        }

        const closed = try netClose(ctx, &.{conn});
        if (closed != .ok) return error.CloseFailed;
    }
};

/// Listens on a free port and returns the listener record and its real port.
fn testListen(ctx: BuiltinContext) !struct { Value, u16 } {
    const listened = try netTcpListen(ctx, &.{Value{ .integer = 0 }});
    if (listened != .ok) return error.ListenFailed;
    const listener = listened.ok.*;
    const handle = listener.record.fields.get("_handle").?.integer;
    return .{ listener, listeners.get(handle).?.socket.address.getPort() };
}

fn testRequest(allocator: Allocator, url: []const u8, body: []const u8, timeout_ms: i128) !Value {
    const body_val = try allocator.create(Value);
    body_val.* = .{ .string = body };
    const timeout_val = try allocator.create(Value);
    timeout_val.* = .{ .integer = timeout_ms };

    var fields = std.StringArrayHashMapUnmanaged(Value).empty;
    try fields.put(allocator, "method", .{ .variant = .{ .name = "POST", .fields = null } });
    try fields.put(allocator, "url", .{ .string = url });
    try fields.put(allocator, "body", .{ .some = body_val });
    try fields.put(allocator, "timeout", .{ .some = timeout_val });
    return .{ .record = .{ .type_name = "Request", .fields = fields } };
}

test "http_request round trip over loopback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testCtx(arena.allocator());
    defer closeAllHandles();

    const listener, const port = try testListen(ctx);
    var server = LoopbackServer{
        .listener = listener,
        .response = "HTTP/1.1 201 Created\r\nX-Test: yes\r\nContent-Length: 5\r\n\r\nhello",
    };
    const thread = try std.Thread.spawn(.{}, LoopbackServer.run, .{&server});

    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/echo", .{port});
    const request = try testRequest(arena.allocator(), url, "ping", 5000);
    const response = netHttpRequest(ctx, &.{request});
    thread.join();

    const fields = (try response).ok.record.fields;
    try std.testing.expectEqualStrings("Created", fields.get("status").?.variant.name);
    try std.testing.expectEqualStrings("hello", fields.get("body").?.string);

    try std.testing.expect(server.is_ok);
    const received = server.request_buf[0..server.request_len];
    try std.testing.expect(std.mem.startsWith(u8, received, "POST /echo HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, received, "\r\n\r\nping"));
}

test "http_request returns an error when the read times out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testCtx(arena.allocator());
    defer closeAllHandles();

    const listener, const port = try testListen(ctx);
    var server = LoopbackServer{ .listener = listener, .response = null };
    const thread = try std.Thread.spawn(.{}, LoopbackServer.run, .{&server});

    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{port});
    const request = try testRequest(arena.allocator(), url, "", 50);
    const response = netHttpRequest(ctx, &.{request});
    thread.join();

    const failure = (try response).err.variant;
    try std.testing.expectEqualStrings("ConnectionFailed", failure.name);
    try std.testing.expectEqualStrings("read failed", failure.fields.?.tuple[0].string);
    try std.testing.expect(server.is_ok);
}

test "host names with an underscore reach the system resolver" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testCtx(arena.allocator());
    defer closeAllHandles();
    _, const port = try testListen(ctx);

    // Whether the name resolves depends on the system; refusing to look it up does not.
    if (connectToHost("my_service.localhost", port)) |stream| {
        stream.close(blockingIo());
    } else |err| {
        try std.testing.expect(err != error.InvalidHostName);
    }
}

const huge_content_length = "Content-Length: 18446744073709551615\r\n\r\n";

test "read refuses a Content-Length that overflows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testCtx(arena.allocator());
    defer closeAllHandles();
    const listener, const port = try testListen(ctx);

    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    const client = try address.connect(blockingIo(), .{ .mode = .stream });
    defer client.close(blockingIo());
    var writer = client.writer(blockingIo(), &.{});
    try writer.interface.writeAll("POST / HTTP/1.1\r\n" ++ huge_content_length);

    const accepted = try netAccept(ctx, &.{listener});
    const request = try netRead(ctx, &.{accepted.ok.*});
    try std.testing.expectEqualStrings("request_too_large", request.err.string);
}

test "http_request refuses a Content-Length that overflows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testCtx(arena.allocator());
    defer closeAllHandles();

    const listener, const port = try testListen(ctx);
    var server = LoopbackServer{ .listener = listener, .response = "HTTP/1.1 200 OK\r\n" ++ huge_content_length };
    const thread = try std.Thread.spawn(.{}, LoopbackServer.run, .{&server});

    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{port});
    const request = try testRequest(arena.allocator(), url, "", 5000);
    const response = netHttpRequest(ctx, &.{request});
    thread.join();

    const failure = (try response).err.variant;
    try std.testing.expectEqualStrings("InvalidResponse", failure.name);
}

test "http_request refuses a line break in the URL or a header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const ctx = testCtx(allocator);
    defer closeAllHandles();
    const listener, const port = try testListen(ctx);

    for ([_][]const u8{ "a HTTP/1.1\r\nX-Injected: yes", "a\nb", "a\rb" }) |path| {
        const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/{s}", .{ port, path });
        const refused = try netHttpRequest(ctx, &.{try testRequest(allocator, url, "", 50)});
        try std.testing.expectEqualStrings("InvalidUrl", refused.err.variant.name);
    }

    const plain_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/", .{port});
    for ([_][2][]const u8{ .{ "X-Test", "a\r\nX-Injected: yes" }, .{ "X-Injected: yes\r\nX-Test", "a" } }) |header| {
        var header_fields = std.StringArrayHashMapUnmanaged(Value).empty;
        try header_fields.put(allocator, "name", .{ .string = header[0] });
        try header_fields.put(allocator, "value", .{ .string = header[1] });
        const head = try allocator.create(Value);
        head.* = .{ .record = .{ .type_name = "Header", .fields = header_fields } };
        const tail = try allocator.create(Value);
        tail.* = .{ .nil = {} };
        var request = try testRequest(allocator, plain_url, "", 50);
        try request.record.fields.put(allocator, "headers", .{ .cons = .{ .head = head, .tail = tail } });

        const refused = try netHttpRequest(ctx, &.{request});
        try std.testing.expectEqualStrings("header contains a line break", refused.err.variant.fields.?.tuple[0].string);
        // The request was dropped whole: the listener sees a connection with no data.
        const accepted = try netAccept(ctx, &.{listener});
        const received = try netRead(ctx, &.{accepted.ok.*});
        try std.testing.expectEqualStrings("connection_closed", received.err.string);
    }
}

test "http_request refuses a response that is cut short" {
    const Case = struct { method: []const u8 = "GET", response: []const u8, body: ?[]const u8 };
    const cases = [_]Case{
        .{ .response = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhello", .body = null },
        .{ .response = "HTTP/1.1 200 OK\r\n\r\n" ++ "a" ** (10 * 1024 * 1024 + 8192), .body = null },
        .{ .response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", .body = "hello" },
        .{ .response = "HTTP/1.1 200 OK\r\n\r\nhello", .body = "hello" },
        // These replies never carry a body, whatever length they declare (RFC 9110 § 6.4.1).
        .{ .method = "HEAD", .response = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n", .body = "" },
        .{ .response = "HTTP/1.1 304 Not Modified\r\nContent-Length: 100\r\n\r\n", .body = "" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const ctx = testCtx(allocator);
        defer closeAllHandles();
        const listener, const port = try testListen(ctx);
        var server = LoopbackServer{ .listener = listener, .response = case.response };
        const thread = try std.Thread.spawn(.{}, LoopbackServer.run, .{&server});

        const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/", .{port});
        var request = try testRequest(allocator, url, "", 5000);
        try request.record.fields.put(allocator, "method", .{ .variant = .{ .name = case.method, .fields = null } });
        const outcome = netHttpRequest(ctx, &.{request});
        thread.join();

        const response = try outcome;
        if (case.body) |body| {
            try std.testing.expectEqualStrings(body, response.ok.record.fields.get("body").?.string);
        } else {
            try std.testing.expect(response == .err);
            try std.testing.expectEqualStrings("InvalidResponse", response.err.variant.name);
        }
    }
}

test "http_request accepts a complete body that ends at the size limit" {
    // One total just past 10 MB because of its headers, one because of its body.
    inline for (.{ 10 * 1024 * 1024 - 10, 10 * 1024 * 1024 + 100 }) |body_len| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const ctx = testCtx(arena.allocator());
        defer closeAllHandles();
        const listener, const port = try testListen(ctx);
        var server = LoopbackServer{ .listener = listener, .response = "HTTP/1.1 200 OK\r\n\r\n" ++ "a" ** body_len };
        const thread = try std.Thread.spawn(.{}, LoopbackServer.run, .{&server});

        const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{port});
        const request = try testRequest(arena.allocator(), url, "", 5000);
        const outcome = netHttpRequest(ctx, &.{request});
        thread.join();

        const response = try outcome;
        try std.testing.expect(response == .ok);
        try std.testing.expectEqual(body_len, response.ok.record.fields.get("body").?.string.len);
    }
}

/// Sends one request to a server that answers with `response`, and returns the result.
fn testExchange(allocator: Allocator, method: []const u8, response: []const u8, stays_open: bool) !Value {
    return testLateExchange(allocator, method, response, null, stays_open);
}

/// As `testExchange`, with `late_part` sent a moment after `response`.
fn testLateExchange(
    allocator: Allocator,
    method: []const u8,
    response: []const u8,
    late_part: ?[]const u8,
    stays_open: bool,
) !Value {
    const ctx = testCtx(allocator);
    defer closeAllHandles();
    const listener, const port = try testListen(ctx);
    var server = LoopbackServer{ .listener = listener, .response = response, .late_part = late_part, .stays_open = stays_open };
    const thread = try std.Thread.spawn(.{}, LoopbackServer.run, .{&server});

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/", .{port});
    var request = try testRequest(allocator, url, "", 500);
    try request.record.fields.put(allocator, "method", .{ .variant = .{ .name = method, .fields = null } });
    const outcome = netHttpRequest(ctx, &.{request});
    thread.join();
    return outcome;
}

test "http_request returns a complete response from a server that stays connected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const head = "HTTP/1.1 200 OK\r\nContent-Length: ";
    const cases = [_]struct { method: []const u8, response: []const u8, body_len: usize }{
        .{ .method = "GET", .response = head ++ "5\r\n\r\nhello", .body_len = 5 },
        .{ .method = "GET", .response = head ++ "6000\r\n\r\n" ++ "a" ** 6000, .body_len = 6000 },
        .{ .method = "HEAD", .response = head ++ "100\r\n\r\n", .body_len = 0 },
    };
    for (cases) |case| {
        const response = try testExchange(arena.allocator(), case.method, case.response, true);
        try std.testing.expect(response == .ok);
        try std.testing.expectEqual(case.body_len, response.ok.record.fields.get("body").?.string.len);
    }
}

test "http_request skips interim replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const interim = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\n";
    const final = "HTTP/1.1 201 Created\r\nContent-Length: 5\r\n\r\nhello";
    const response = try testExchange(arena.allocator(), "GET", interim ++ final, false);
    const fields = response.ok.record.fields;
    try std.testing.expectEqualStrings("Created", fields.get("status").?.variant.name);
    try std.testing.expectEqualStrings("hello", fields.get("body").?.string);
}

test "http_request reads a body that arrives after its headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const head = "HTTP/1.1 200 OK\r\n\r\n";

    const complete = try testLateExchange(arena.allocator(), "GET", head, "hello", false);
    try std.testing.expectEqualStrings("hello", complete.ok.record.fields.get("body").?.string);

    // Only the close ends this body, so without one it is not known to be complete.
    const unfinished = try testLateExchange(arena.allocator(), "GET", head, "hello", true);
    try std.testing.expect(unfinished == .err);
    try std.testing.expectEqualStrings("InvalidResponse", unfinished.err.variant.name);
}

test "http_request leaves out bytes past the end of the response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { method: []const u8, response: []const u8, body: []const u8 }{
        .{ .method = "GET", .response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello, extra", .body = "hello" },
        .{ .method = "HEAD", .response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nextra", .body = "" },
        .{ .method = "GET", .response = "HTTP/1.1 101 Switching Protocols\r\n\r\nextra", .body = "" },
    };
    for (cases) |case| {
        const response = try testExchange(arena.allocator(), case.method, case.response, true);
        try std.testing.expect(response == .ok);
        try std.testing.expectEqualStrings(case.body, response.ok.record.fields.get("body").?.string);
    }
}
