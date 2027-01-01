//! Zig 0.16 compatibility shims for APIs that were removed or gutted.
//!
//! This module provides drop-in replacements for std library APIs that existed
//! in Zig 0.15 but were either removed or moved behind a mandatory `Io`
//! context in Zig 0.16. The implementations here use libc directly (the
//! project already links libc) to keep the source changes minimal.
//!
//! Covers:
//!   * `std.fs.cwd()` / `std.fs.File` / `std.fs.Dir`
//!   * `std.fs.accessAbsolute`, `std.fs.selfExePath`
//!   * `std.process.argsAlloc` / `argsFree` / `getEnvVarOwned` / `exit`
//!   * `std.process.Child`
//!   * `std.heap.GeneralPurposeAllocator` (trivial rename to DebugAllocator)
//!
//! The goal is API compatibility with the Zig 0.15 surface the Klar compiler
//! was using, not full feature parity with the Zig stdlib.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

// -----------------------------------------------------------------------------
// ArrayList writer shim — 0.16 removed `.writer(allocator)` on
// ArrayListUnmanaged. Provide a tiny GenericWriter-compatible wrapper that
// forwards `writeAll`/`print`/`writeByte` to the underlying list.
// -----------------------------------------------------------------------------

pub const ArrayListWriterError = std.mem.Allocator.Error;

pub fn ArrayListWriter(comptime T: type) type {
    _ = T;
    return struct {
        list: *std.ArrayListUnmanaged(u8),
        allocator: std.mem.Allocator,

        pub const Error = std.mem.Allocator.Error;

        pub fn writeAll(self: @This(), bytes: []const u8) Error!void {
            try self.list.appendSlice(self.allocator, bytes);
        }

        pub fn writeByte(self: @This(), byte: u8) Error!void {
            try self.list.append(self.allocator, byte);
        }

        pub fn print(self: @This(), comptime fmt: []const u8, args: anytype) Error!void {
            const formatted = try std.fmt.allocPrint(self.allocator, fmt, args);
            defer self.allocator.free(formatted);
            try self.list.appendSlice(self.allocator, formatted);
        }
    };
}

pub fn listWriter(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) ArrayListWriter(u8) {
    return .{ .list = list, .allocator = allocator };
}

// -----------------------------------------------------------------------------
// FixedBufferWriter — drop-in replacement for `std.io.fixedBufferStream` on
// byte buffers. The old pattern was:
//     var fbs = std.io.fixedBufferStream(&buf);
//     const writer = fbs.writer();
//     try writeThing(writer);
//     const result = fbs.getWritten();
// The new pattern is:
//     var fbs = compat.FixedBufferWriter{ .buf = &buf };
//     try writeThing(&fbs);
//     const result = fbs.getWritten();
// -----------------------------------------------------------------------------

pub const FixedBufferWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub const Error = error{NoSpaceLeft};

    pub fn writeAll(self: *FixedBufferWriter, bytes: []const u8) Error!void {
        if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn writeByte(self: *FixedBufferWriter, byte: u8) Error!void {
        if (self.pos >= self.buf.len) return error.NoSpaceLeft;
        self.buf[self.pos] = byte;
        self.pos += 1;
    }

    pub fn print(self: *FixedBufferWriter, comptime fmt: []const u8, args: anytype) Error!void {
        const remaining = self.buf[self.pos..];
        const s = std.fmt.bufPrint(remaining, fmt, args) catch return error.NoSpaceLeft;
        self.pos += s.len;
    }

    pub fn getWritten(self: *const FixedBufferWriter) []const u8 {
        return self.buf[0..self.pos];
    }
};

// -----------------------------------------------------------------------------
// Path helpers — re-exports from remaining stdlib pieces.
// -----------------------------------------------------------------------------

pub const path = std.fs.path;
pub const max_path_bytes = std.fs.max_path_bytes;

// -----------------------------------------------------------------------------
// Error sets matching what the 0.15 stdlib produced. Callers pattern-match
// on a handful of specific error names (FileNotFound, AccessDenied, ...).
// -----------------------------------------------------------------------------

pub const OpenError = error{
    FileNotFound,
    AccessDenied,
    IsDir,
    NotDir,
    SymLinkLoop,
    NameTooLong,
    SystemResources,
    Unexpected,
    OutOfMemory,
};

pub const ReadError = error{
    IsDir,
    InputOutput,
    SystemResources,
    BrokenPipe,
    Unexpected,
    OutOfMemory,
};

pub const WriteError = error{
    DiskQuota,
    NoSpaceLeft,
    InputOutput,
    BrokenPipe,
    AccessDenied,
    Unexpected,
};

pub const AccessError = error{
    FileNotFound,
    AccessDenied,
    PermissionDenied,
    ReadOnlyFileSystem,
    SymLinkLoop,
    NameTooLong,
    InputOutput,
    SystemResources,
    Unexpected,
};

pub const StatError = error{
    FileNotFound,
    AccessDenied,
    SystemResources,
    Unexpected,
};

pub const MakeDirError = error{
    PathAlreadyExists,
    AccessDenied,
    PermissionDenied,
    DiskQuota,
    SymLinkLoop,
    LinkQuotaExceeded,
    SystemResources,
    ReadOnlyFileSystem,
    FileNotFound,
    NameTooLong,
    NoSpaceLeft,
    NotDir,
    Unexpected,
};

pub const DeleteError = error{
    FileNotFound,
    AccessDenied,
    PermissionDenied,
    BadPathName,
    FileSystem,
    SymLinkLoop,
    NameTooLong,
    NotDir,
    SystemResources,
    ReadOnlyFileSystem,
    IsDir,
    FileBusy,
    Unexpected,
};

pub const RenameError = error{
    FileNotFound,
    AccessDenied,
    Unexpected,
};

pub const RealPathError = error{
    FileNotFound,
    AccessDenied,
    NameTooLong,
    SystemResources,
    OutOfMemory,
    Unexpected,
};

pub const EnvVarError = error{
    EnvironmentVariableNotFound,
    OutOfMemory,
};

// -----------------------------------------------------------------------------
// Options structs — keep field names from 0.15.
// -----------------------------------------------------------------------------

pub const OpenFlags = struct {
    pub const Mode = enum { read_only, write_only, read_write };
    mode: Mode = .read_only,
};

pub const CreateFlags = struct {
    read: bool = false,
    truncate: bool = true,
    exclusive: bool = false,
};

pub const OpenDirOptions = struct {
    iterate: bool = false,
    access_sub_paths: bool = true,
    no_follow: bool = false,
};

pub const AccessOptions = struct {
    mode: u32 = 0, // F_OK
};

pub const CopyFileOptions = struct {
    override_mode: ?std.c.mode_t = null,
};

pub const Stat = struct {
    size: u64,
    mtime: i128,
    kind: Kind,

    pub const Kind = enum {
        file,
        directory,
        sym_link,
        named_pipe,
        character_device,
        block_device,
        unix_domain_socket,
        whiteout,
        door,
        event_port,
        unknown,
    };
};

// -----------------------------------------------------------------------------
// libc helpers
// -----------------------------------------------------------------------------

// Some libc extern declarations that aren't in std.c directly on all platforms.
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;

// Returns errno threaded through errno global. Zig's std.c has this under the
// name `_errno_location` or similar; fallback uses the `.getErrno` wrapper.
fn errnoOf(rc: anytype) posix.E {
    _ = rc;
    return posix.errno(-1);
}

fn dupeZPath(allocator: std.mem.Allocator, p: []const u8) ![:0]u8 {
    return allocator.dupeZ(u8, p);
}

// Tiny allocator-less dupeZ into a fixed buffer. Returns a sentinel slice.
// Refuses a zero byte: libc would silently use only the path before it.
fn tmpZPath(buf: *[4096]u8, p: []const u8) error{ NameTooLong, BadPathName }![:0]u8 {
    if (p.len >= buf.len) return error.NameTooLong;
    if (std.mem.indexOfScalar(u8, p, 0) != null) return error.BadPathName;
    @memcpy(buf[0..p.len], p);
    buf[p.len] = 0;
    return buf[0..p.len :0];
}

// -----------------------------------------------------------------------------
// File
// -----------------------------------------------------------------------------

pub const File = struct {
    handle: posix.fd_t,

    pub const Kind = Stat.Kind;

    pub fn close(self: File) void {
        _ = std.c.close(self.handle);
    }

    pub fn writeAll(self: File, bytes: []const u8) WriteError!void {
        var index: usize = 0;
        while (index < bytes.len) {
            const rc = std.c.write(self.handle, bytes.ptr + index, bytes.len - index);
            if (rc < 0) {
                switch (posix.errno(rc)) {
                    .INTR => continue,
                    .AGAIN => continue,
                    .BADF => return WriteError.InputOutput,
                    .DQUOT => return WriteError.DiskQuota,
                    .NOSPC => return WriteError.NoSpaceLeft,
                    .PIPE => return WriteError.BrokenPipe,
                    .IO => return WriteError.InputOutput,
                    .PERM, .ACCES => return WriteError.AccessDenied,
                    else => return WriteError.Unexpected,
                }
            }
            index += @intCast(rc);
        }
    }

    pub fn write(self: File, bytes: []const u8) WriteError!usize {
        const rc = std.c.write(self.handle, bytes.ptr, bytes.len);
        if (rc < 0) {
            switch (posix.errno(rc)) {
                .INTR, .AGAIN => return 0,
                .DQUOT => return WriteError.DiskQuota,
                .NOSPC => return WriteError.NoSpaceLeft,
                .PIPE => return WriteError.BrokenPipe,
                .IO => return WriteError.InputOutput,
                .PERM, .ACCES => return WriteError.AccessDenied,
                else => return WriteError.Unexpected,
            }
        }
        return @intCast(rc);
    }

    pub fn readAll(self: File, buffer: []u8) ReadError!usize {
        var total: usize = 0;
        while (total < buffer.len) {
            const rc = std.c.read(self.handle, buffer.ptr + total, buffer.len - total);
            if (rc < 0) {
                switch (posix.errno(rc)) {
                    .INTR => continue,
                    .AGAIN => continue,
                    .IO => return ReadError.InputOutput,
                    .ISDIR => return ReadError.IsDir,
                    else => return ReadError.Unexpected,
                }
            }
            if (rc == 0) break;
            total += @intCast(rc);
        }
        return total;
    }

    pub fn read(self: File, buffer: []u8) ReadError!usize {
        while (true) {
            const rc = std.c.read(self.handle, buffer.ptr, buffer.len);
            if (rc < 0) {
                switch (posix.errno(rc)) {
                    .INTR => continue,
                    .AGAIN => continue,
                    .IO => return ReadError.InputOutput,
                    .ISDIR => return ReadError.IsDir,
                    else => return ReadError.Unexpected,
                }
            }
            return @intCast(rc);
        }
    }

    pub fn getEndPos(self: File) !u64 {
        const SEEK_SET: std.c.whence_t = 0;
        const SEEK_CUR: std.c.whence_t = 1;
        const SEEK_END: std.c.whence_t = 2;
        const cur = std.c.lseek(self.handle, 0, SEEK_CUR);
        if (cur < 0) return error.Unexpected;
        const end = std.c.lseek(self.handle, 0, SEEK_END);
        if (end < 0) return error.Unexpected;
        _ = std.c.lseek(self.handle, cur, SEEK_SET);
        return @intCast(end);
    }

    pub fn stat(self: File) !Stat {
        return statAt(self.handle, null) orelse error.Unexpected;
    }

    pub fn readToEndAlloc(self: File, allocator: std.mem.Allocator, max_bytes: usize) ![]u8 {
        // Only a hint: devices and /proc files report sizes unrelated to their contents.
        const size_hint = self.getEndPos() catch 0;
        return readAllAllocGrow(self, allocator, size_hint, max_bytes);
    }

    pub fn readToEndAllocOptions(
        self: File,
        allocator: std.mem.Allocator,
        max_bytes: usize,
        size_hint: ?usize,
        comptime alignment: u29,
        comptime sentinel: ?u8,
    ) ![]align(alignment) u8 {
        _ = size_hint;
        _ = sentinel;
        const size = self.getEndPos() catch {
            return error.Unexpected;
        };
        if (size > max_bytes) return error.FileTooBig;
        const raw = try allocator.alignedAlloc(u8, @enumFromInt(std.math.log2_int(u29, alignment)), @intCast(size));
        errdefer allocator.free(raw);
        const n = try self.readAll(raw);
        return raw[0..n];
    }

    pub fn seekTo(self: File, pos: u64) !void {
        const SEEK_SET: std.c.whence_t = 0;
        const rc = std.c.lseek(self.handle, @intCast(pos), SEEK_SET);
        if (rc < 0) return error.Unexpected;
    }

    pub fn seekFromEnd(self: File, offset: i64) !void {
        const SEEK_END: std.c.whence_t = 2;
        const rc = std.c.lseek(self.handle, @intCast(offset), SEEK_END);
        if (rc < 0) return error.Unexpected;
    }

    pub fn seekBy(self: File, offset: i64) !void {
        const SEEK_CUR: std.c.whence_t = 1;
        const rc = std.c.lseek(self.handle, @intCast(offset), SEEK_CUR);
        if (rc < 0) return error.Unexpected;
    }

    pub const Writer = struct {
        file: File,
        pub fn writeAll(self: Writer, bytes: []const u8) !void {
            try self.file.writeAll(bytes);
        }
        pub fn writeByte(self: Writer, byte: u8) !void {
            try self.file.writeAll(&[_]u8{byte});
        }
        pub fn print(self: Writer, comptime fmt: []const u8, args: anytype) !void {
            var buf: [1024]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, fmt, args) catch return WriteError.Unexpected;
            try self.file.writeAll(s);
        }
    };

    pub const Reader = struct {
        file: File,
        pub fn read(self: Reader, buf: []u8) !usize {
            return self.file.read(buf);
        }
        pub fn readAll(self: Reader, buf: []u8) !usize {
            return self.file.readAll(buf);
        }
    };

    pub fn writer(self: File) Writer {
        return .{ .file = self };
    }

    pub fn reader(self: File) Reader {
        return .{ .file = self };
    }

    pub fn stdout() File {
        return .{ .handle = if (builtin.os.tag == .windows)
            std.os.windows.kernel32.GetStdHandle(std.os.windows.STD_OUTPUT_HANDLE) orelse @panic("failed to get stdout handle")
        else
            std.posix.STDOUT_FILENO };
    }

    pub fn stderr() File {
        return .{ .handle = if (builtin.os.tag == .windows)
            std.os.windows.kernel32.GetStdHandle(std.os.windows.STD_ERROR_HANDLE) orelse @panic("failed to get stderr handle")
        else
            std.posix.STDERR_FILENO };
    }

    pub fn stdin() File {
        return .{ .handle = if (builtin.os.tag == .windows)
            std.os.windows.kernel32.GetStdHandle(std.os.windows.STD_INPUT_HANDLE) orelse @panic("failed to get stdin handle")
        else
            std.posix.STDIN_FILENO };
    }

    pub fn isTty(self: File) bool {
        if (builtin.os.tag == .windows) return false;
        return std.c.isatty(self.handle) != 0;
    }

    pub fn supportsAnsiEscapeCodes(self: File) bool {
        return self.isTty();
    }
};

fn readAllAllocGrow(file: File, allocator: std.mem.Allocator, size_hint: u64, max_bytes: usize) ![]u8 {
    const min_capacity = 1024;
    var contents: std.ArrayListUnmanaged(u8) = .empty;
    errdefer contents.deinit(allocator);
    // One spare byte lets a correct hint reach end of file without growing.
    const expected_len: usize = @intCast(@min(size_hint, max_bytes));
    try contents.ensureTotalCapacity(allocator, @max(expected_len, min_capacity) +| 1);
    while (true) {
        try contents.ensureUnusedCapacity(allocator, 1);
        const n = try file.read(contents.unusedCapacitySlice());
        if (n == 0) break;
        contents.items.len += n;
        if (contents.items.len > max_bytes) return error.FileTooBig;
    }
    return contents.toOwnedSlice(allocator);
}

/// Stat `sub_path` relative to `fd`, or `fd` itself when it is null.
/// Returns null when the call fails.
fn statAt(fd: posix.fd_t, sub_path: ?[*:0]const u8) ?Stat {
    if (builtin.os.tag == .linux) {
        // Zig 0.16 declares no `struct stat` for Linux, only statx.
        const linux = std.os.linux;
        var stx: linux.Statx = undefined;
        const flags: u32 = if (sub_path == null) linux.AT.EMPTY_PATH else 0;
        const mask: linux.STATX = .{ .TYPE = true, .MTIME = true, .SIZE = true };
        if (std.c.statx(fd, sub_path orelse "", flags, mask, &stx) != 0) return null;
        return .{
            .size = stx.size,
            .mtime = @as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec,
            .kind = kindFromMode(stx.mode),
        };
    }

    var st: std.c.Stat = undefined;
    const rc = if (sub_path) |p| std.c.fstatat(fd, p, &st, 0) else std.c.fstat(fd, &st);
    if (rc != 0) return null;
    const mtime = st.mtime();
    return .{
        .size = @intCast(st.size),
        .mtime = @as(i128, mtime.sec) * std.time.ns_per_s + mtime.nsec,
        .kind = kindFromMode(st.mode),
    };
}

fn kindFromMode(mode: std.c.mode_t) Stat.Kind {
    const S = std.c.S;
    if (S.ISDIR(mode)) return .directory;
    if (S.ISREG(mode)) return .file;
    if (S.ISLNK(mode)) return .sym_link;
    if (S.ISFIFO(mode)) return .named_pipe;
    if (S.ISCHR(mode)) return .character_device;
    if (S.ISBLK(mode)) return .block_device;
    if (S.ISSOCK(mode)) return .unix_domain_socket;
    return .unknown;
}

// -----------------------------------------------------------------------------
// Dir
// -----------------------------------------------------------------------------

pub const Dir = struct {
    handle: posix.fd_t,

    pub fn close(self: *Dir) void {
        // `cwd()` holds a constant, not an open descriptor.
        if (self.handle != std.c.AT.FDCWD) _ = std.c.close(self.handle);
    }

    pub fn openFile(self: Dir, sub_path: []const u8, flags: OpenFlags) !File {
        var buf: [4096]u8 = undefined;
        const zpath = try tmpZPath(&buf, sub_path);
        const o_flags: std.c.O = .{
            .ACCMODE = switch (flags.mode) {
                .read_only => .RDONLY,
                .write_only => .WRONLY,
                .read_write => .RDWR,
            },
            .CLOEXEC = true,
        };
        const fd = std.c.openat(self.handle, zpath.ptr, o_flags, @as(std.c.mode_t, 0));
        if (fd < 0) {
            return mapOpenErrno();
        }
        return File{ .handle = fd };
    }

    pub fn createFile(self: Dir, sub_path: []const u8, flags: CreateFlags) !File {
        var buf: [4096]u8 = undefined;
        const zpath = try tmpZPath(&buf, sub_path);
        // Flag values differ between macOS and Linux, so name them, never number them.
        const o_flags: std.c.O = .{
            .ACCMODE = if (flags.read) .RDWR else .WRONLY,
            .CREAT = true,
            .TRUNC = flags.truncate,
            .EXCL = flags.exclusive,
            .CLOEXEC = true,
        };
        const mode: std.c.mode_t = @as(std.c.mode_t, 0o666); // The umask narrows it.
        const fd = std.c.openat(self.handle, zpath.ptr, o_flags, mode);
        if (fd < 0) {
            return mapOpenErrno();
        }
        return File{ .handle = fd };
    }

    pub fn openDir(self: Dir, sub_path: []const u8, options: OpenDirOptions) !Dir {
        _ = options;
        var buf: [4096]u8 = undefined;
        const zpath = try tmpZPath(&buf, sub_path);
        const o_flags: std.c.O = .{ .DIRECTORY = true, .CLOEXEC = true };
        const fd = std.c.openat(self.handle, zpath.ptr, o_flags, @as(std.c.mode_t, 0));
        if (fd < 0) {
            return mapOpenErrno();
        }
        return Dir{ .handle = fd };
    }

    pub fn access(self: Dir, sub_path: []const u8, options: AccessOptions) AccessError!void {
        _ = options;
        var buf: [4096]u8 = undefined;
        const zpath = tmpZPath(&buf, sub_path) catch |err| return pathAccessError(err);
        // Use faccessat via libc; absolute paths resolve ignoring dirfd.
        // libc has `faccessat(dirfd, path, mode, flags)`; declare extern.
        const rc = faccessat(self.handle, zpath.ptr, 0, 0);
        if (rc != 0) return mapAccessErrno();
    }

    pub fn statFile(self: Dir, sub_path: []const u8) !Stat {
        var buf: [4096]u8 = undefined;
        const zpath = try tmpZPath(&buf, sub_path);
        return statAt(self.handle, zpath.ptr) orelse error.FileNotFound;
    }

    pub fn makePath(self: Dir, sub_path: []const u8) !void {
        // Recursive mkdir -p behavior.
        var buf: [4096]u8 = undefined;
        _ = try tmpZPath(&buf, sub_path);

        var i: usize = 0;
        while (i < sub_path.len) : (i += 1) {
            if (buf[i] == '/' and i > 0) {
                buf[i] = 0;
                _ = mkdirat_wrap(self.handle, @ptrCast(&buf[0]), 0o755);
                buf[i] = '/';
            }
        }
        buf[sub_path.len] = 0;
        const rc = mkdirat_wrap(self.handle, @ptrCast(&buf[0]), 0o755);
        if (rc != 0) {
            // EEXIST is fine; other errors bubble up.
            const err = mapMakeDirErrno();
            if (err != error.PathAlreadyExists) return err;
        }
    }

    pub fn makeDir(self: Dir, sub_path: []const u8) !void {
        var buf: [4096]u8 = undefined;
        const zpath = try tmpZPath(&buf, sub_path);
        const rc = mkdirat_wrap(self.handle, zpath.ptr, 0o755);
        if (rc != 0) return mapMakeDirErrno();
    }

    pub fn deleteFile(self: Dir, sub_path: []const u8) DeleteError!void {
        var buf: [4096]u8 = undefined;
        const zpath = try tmpZPath(&buf, sub_path);
        const rc = std.c.unlinkat(self.handle, zpath.ptr, 0);
        if (rc != 0) {
            const err: DeleteError = switch (posix.errno(rc)) {
                .NOENT => error.FileNotFound,
                .ACCES => error.AccessDenied,
                .PERM => error.PermissionDenied,
                .ISDIR => error.IsDir,
                .BUSY => error.FileBusy,
                .IO => error.FileSystem,
                .LOOP => error.SymLinkLoop,
                .NAMETOOLONG => error.NameTooLong,
                .NOTDIR => error.NotDir,
                .NOMEM => error.SystemResources,
                .ROFS => error.ReadOnlyFileSystem,
                else => error.Unexpected,
            };
            // Outside Linux, deleting a directory is reported as a permission error.
            if (builtin.os.tag != .linux and (err == error.AccessDenied or err == error.PermissionDenied)) {
                var st: std.c.Stat = undefined;
                const stat_rc = std.c.fstatat(self.handle, zpath.ptr, &st, std.c.AT.SYMLINK_NOFOLLOW);
                if (stat_rc == 0 and std.c.S.ISDIR(st.mode)) return error.IsDir;
            }
            return err;
        }
    }

    pub fn rename(self: Dir, old_sub_path: []const u8, new_sub_path: []const u8) RenameError!void {
        var old_buf: [4096]u8 = undefined;
        var new_buf: [4096]u8 = undefined;
        const old_z = tmpZPath(&old_buf, old_sub_path) catch return RenameError.Unexpected;
        const new_z = tmpZPath(&new_buf, new_sub_path) catch return RenameError.Unexpected;
        const rc = std.c.renameat(self.handle, old_z.ptr, self.handle, new_z.ptr);
        if (rc != 0) {
            const errno = posix.errno(rc);
            switch (errno) {
                .NOENT => return RenameError.FileNotFound,
                .ACCES, .PERM => return RenameError.AccessDenied,
                else => return RenameError.Unexpected,
            }
        }
    }

    pub fn deleteTree(self: Dir, sub_path: []const u8) !void {
        // Best-effort recursive delete using POSIX nftw-style open+iterate.
        var dir = self.openDir(sub_path, .{ .iterate = true }) catch |err| switch (err) {
            else => return err,
        };
        defer _ = std.c.close(dir.handle);

        var it = dir.iterate();
        defer it.deinit();
        while (try it.next()) |entry| {
            switch (entry.kind) {
                .directory => try dir.deleteTree(entry.name),
                else => dir.deleteFile(entry.name) catch {},
            }
        }
        var parent_buf: [4096]u8 = undefined;
        const zpath = tmpZPath(&parent_buf, sub_path) catch return;
        _ = std.c.unlinkat(self.handle, zpath.ptr, std.c.AT.REMOVEDIR);
    }

    pub fn copyFile(src_dir: Dir, src_sub_path: []const u8, dest_dir: Dir, dest_sub_path: []const u8, options: CopyFileOptions) !void {
        _ = options;
        const src_file = try src_dir.openFile(src_sub_path, .{});
        defer src_file.close();
        const dst_file = try dest_dir.createFile(dest_sub_path, .{});
        defer dst_file.close();

        var buf: [8192]u8 = undefined;
        while (true) {
            const n = try src_file.read(&buf);
            if (n == 0) break;
            try dst_file.writeAll(buf[0..n]);
        }
    }

    pub fn realpath(self: Dir, sub_path: []const u8, out_buffer: []u8) ![]u8 {
        _ = self;
        var zbuf: [4096]u8 = undefined;
        const zpath = try tmpZPath(&zbuf, sub_path);
        var resolved: [4096]u8 = undefined;
        const rc_opt = realpath_libc(zpath.ptr, &resolved);
        if (rc_opt == null) return error.FileNotFound;
        const len = std.mem.indexOfScalar(u8, &resolved, 0) orelse resolved.len;
        if (len > out_buffer.len) return error.NameTooLong;
        @memcpy(out_buffer[0..len], resolved[0..len]);
        return out_buffer[0..len];
    }

    pub fn realpathAlloc(self: Dir, allocator: std.mem.Allocator, sub_path: []const u8) ![]u8 {
        // For AT_FDCWD or absolute paths, just use libc realpath directly.
        if (self.handle == std.c.AT.FDCWD or (sub_path.len > 0 and sub_path[0] == '/')) {
            var zbuf: [4096]u8 = undefined;
            const zpath = try tmpZPath(&zbuf, sub_path);
            var resolved: [4096]u8 = undefined;
            const rc_opt = realpath_libc(zpath.ptr, &resolved);
            if (rc_opt == null) return error.FileNotFound;
            const len = std.mem.indexOfScalar(u8, &resolved, 0) orelse resolved.len;
            const out = try allocator.alloc(u8, len);
            @memcpy(out, resolved[0..len]);
            return out;
        }

        // For a real dirfd + relative path, open the target via openat then
        // query the kernel for its absolute path.
        var zbuf: [4096]u8 = undefined;
        const zpath = try tmpZPath(&zbuf, sub_path);
        const fd = std.c.openat(self.handle, zpath.ptr, std.c.O{ .CLOEXEC = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return error.FileNotFound;
        defer _ = std.c.close(fd);

        if (builtin.os.tag == .macos) {
            const F_GETPATH: c_int = 50;
            var path_buf: [4096]u8 = undefined;
            const rc = std.c.fcntl(fd, F_GETPATH, @intFromPtr(&path_buf));
            if (rc < 0) return error.Unexpected;
            const len = std.mem.indexOfScalar(u8, &path_buf, 0) orelse path_buf.len;
            const out = try allocator.alloc(u8, len);
            @memcpy(out, path_buf[0..len]);
            return out;
        } else {
            // Linux: read /proc/self/fd/<fd>
            var link_buf: [64]u8 = undefined;
            const link = std.fmt.bufPrintZ(&link_buf, "/proc/self/fd/{d}", .{fd}) catch return error.Unexpected;
            var path_buf: [4096]u8 = undefined;
            const n = std.c.readlink(link.ptr, &path_buf, path_buf.len);
            if (n < 0) return error.Unexpected;
            const len: usize = @intCast(n);
            const out = try allocator.alloc(u8, len);
            @memcpy(out, path_buf[0..len]);
            return out;
        }
    }

    pub fn readFileAlloc(self: Dir, allocator: std.mem.Allocator, sub_path: []const u8, max_bytes: usize) ![]u8 {
        const file = try self.openFile(sub_path, .{});
        defer file.close();
        return try file.readToEndAlloc(allocator, max_bytes);
    }

    pub fn writeFile(self: Dir, options: WriteFileOptions) !void {
        const file = try self.createFile(options.sub_path, .{});
        defer file.close();
        try file.writeAll(options.data);
    }

    pub const WriteFileOptions = struct {
        sub_path: []const u8,
        data: []const u8,
        flags: CreateFlags = .{},
    };

    pub fn iterate(self: Dir) Iterator {
        // Open a fresh DIR* via dup to avoid consuming the caller's fd.
        const dup_fd = std.c.dup(self.handle);
        if (dup_fd < 0) return .{ .dir = null, .first = true, .open_error = mapOpenErrno() };
        const dir_ptr = std.c.fdopendir(dup_fd) orelse {
            const err = mapOpenErrno();
            _ = std.c.close(dup_fd);
            return .{ .dir = null, .first = true, .open_error = err };
        };
        return .{ .dir = dir_ptr, .first = true };
    }

    pub const Iterator = struct {
        dir: ?*std.c.DIR,
        first: bool,
        /// Why `iterate` could not open the directory; `next` reports it.
        open_error: ?anyerror = null,

        pub const Entry = struct {
            name: []const u8,
            kind: Stat.Kind,
        };

        pub fn next(self: *Iterator) !?Entry {
            if (self.open_error) |err| return err;
            const dir = self.dir orelse return null;
            while (true) {
                const ent = std.c.readdir(dir) orelse {
                    return null;
                };
                const name_ptr: [*:0]const u8 = @ptrCast(&ent.name);
                const name = std.mem.span(name_ptr);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const kind: Stat.Kind = switch (ent.type) {
                    // POSIX DT_ constants
                    1 => .named_pipe, // DT_FIFO
                    2 => .character_device, // DT_CHR
                    4 => .directory, // DT_DIR
                    6 => .block_device, // DT_BLK
                    8 => .file, // DT_REG
                    10 => .sym_link, // DT_LNK
                    12 => .unix_domain_socket, // DT_SOCK
                    else => .unknown,
                };
                return Entry{ .name = name, .kind = kind };
            }
        }

        pub fn deinit(self: *Iterator) void {
            if (self.dir) |d| _ = std.c.closedir(d);
            self.dir = null;
        }
    };

    pub fn walk(self: Dir, allocator: std.mem.Allocator) !Walker {
        var stack = std.ArrayListUnmanaged(Walker.StackItem).empty;
        try stack.append(allocator, .{
            .iter = self.iterate(),
            .dir_handle = self.handle,
            .owned = false,
            .path = try allocator.dupe(u8, ""),
        });
        return Walker{
            .allocator = allocator,
            .stack = stack,
            .name_buffer = std.ArrayListUnmanaged(u8).empty,
        };
    }

    pub const Walker = struct {
        allocator: std.mem.Allocator,
        stack: std.ArrayListUnmanaged(StackItem),
        name_buffer: std.ArrayListUnmanaged(u8),

        pub const StackItem = struct {
            iter: Iterator,
            dir_handle: posix.fd_t,
            owned: bool,
            path: []const u8,
        };

        pub const Entry = struct {
            basename: []const u8,
            path: []const u8,
            kind: Stat.Kind,
            dir: Dir,
        };

        pub fn next(self: *Walker) !?Entry {
            while (self.stack.items.len > 0) {
                const top = &self.stack.items[self.stack.items.len - 1];
                const maybe_entry = try top.iter.next();
                if (maybe_entry) |e| {
                    self.name_buffer.clearRetainingCapacity();
                    try self.name_buffer.appendSlice(self.allocator, top.path);
                    if (top.path.len > 0) try self.name_buffer.append(self.allocator, '/');
                    try self.name_buffer.appendSlice(self.allocator, e.name);
                    const full_path = self.name_buffer.items;

                    if (e.kind == .directory) {
                        const parent_dir = Dir{ .handle = top.dir_handle };
                        const subdir = parent_dir.openDir(e.name, .{ .iterate = true }) catch {
                            return Entry{
                                .basename = e.name,
                                .path = full_path,
                                .kind = e.kind,
                                .dir = Dir{ .handle = -1 },
                            };
                        };
                        const path_dup = try self.allocator.dupe(u8, full_path);
                        try self.stack.append(self.allocator, .{
                            .iter = subdir.iterate(),
                            .dir_handle = subdir.handle,
                            .owned = true,
                            .path = path_dup,
                        });
                        return Entry{
                            .basename = e.name,
                            .path = full_path,
                            .kind = e.kind,
                            .dir = subdir,
                        };
                    }
                    return Entry{
                        .basename = e.name,
                        .path = full_path,
                        .kind = e.kind,
                        .dir = Dir{ .handle = top.dir_handle },
                    };
                }
                var done = self.stack.pop() orelse break;
                done.iter.deinit();
                if (done.owned and done.dir_handle >= 0) _ = std.c.close(done.dir_handle);
                self.allocator.free(done.path);
            }
            return null;
        }

        pub fn deinit(self: *Walker) void {
            while (self.stack.items.len > 0) {
                var item = self.stack.pop() orelse break;
                item.iter.deinit();
                if (item.owned and item.dir_handle >= 0) _ = std.c.close(item.dir_handle);
                self.allocator.free(item.path);
            }
            self.stack.deinit(self.allocator);
            self.name_buffer.deinit(self.allocator);
        }
    };
};

// These tables give each errno the error name Zig 0.15 gave it, because
// Kira programs receive the names as strings.

fn mapOpenErrno() anyerror {
    return switch (posix.errno(-1)) {
        .NOENT => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .ISDIR => error.IsDir,
        .NOTDIR => error.NotDir,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .INVAL => error.BadPathName,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NODEV, .NXIO => error.NoDevice,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .BUSY => error.DeviceBusy,
        .AGAIN => error.WouldBlock,
        .TXTBSY => error.FileBusy,
        else => error.Unexpected,
    };
}

fn mapMakeDirErrno() MakeDirError {
    return switch (posix.errno(-1)) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .DQUOT => error.DiskQuota,
        .EXIST => error.PathAlreadyExists,
        .LOOP => error.SymLinkLoop,
        .MLINK => error.LinkQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NOENT => error.FileNotFound,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .NOTDIR => error.NotDir,
        .ROFS => error.ReadOnlyFileSystem,
        else => error.Unexpected,
    };
}

/// Only a missing path is `FileNotFound`: `std.fs.exists` reads every other
/// error as "it exists".
fn mapAccessErrno() AccessError {
    return switch (posix.errno(-1)) {
        .NOENT, .NOTDIR => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .ROFS => error.ReadOnlyFileSystem,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .IO => error.InputOutput,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

/// No file can have a zero byte in its name, so such a path does not exist.
fn pathAccessError(err: error{ NameTooLong, BadPathName }) AccessError {
    return switch (err) {
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.FileNotFound,
    };
}

extern "c" fn faccessat(dirfd: c_int, path: [*:0]const u8, mode: c_int, flags: c_int) c_int;
const realpath_libc = @extern(*const fn ([*:0]const u8, [*]u8) callconv(.c) ?[*:0]u8, .{ .name = "realpath" });

fn mkdirat_wrap(dirfd: posix.fd_t, p: [*:0]const u8, mode: std.c.mode_t) c_int {
    return std.c.mkdirat(dirfd, p, mode);
}

// -----------------------------------------------------------------------------
// cwd()
// -----------------------------------------------------------------------------

pub fn cwd() Dir {
    return Dir{ .handle = std.c.AT.FDCWD };
}

pub fn accessAbsolute(absolute_path: []const u8, options: AccessOptions) AccessError!void {
    _ = options;
    var buf: [4096]u8 = undefined;
    const zpath = tmpZPath(&buf, absolute_path) catch |err| return pathAccessError(err);
    const rc = std.c.access(zpath.ptr, 0);
    if (rc != 0) return mapAccessErrno();
}

pub fn selfExePath(out_buffer: []u8) ![]u8 {
    if (builtin.os.tag == .macos) {
        var size: u32 = @intCast(out_buffer.len);
        const rc = _NSGetExecutablePath(out_buffer.ptr, &size);
        if (rc != 0) return error.NameTooLong;
        const len = std.mem.indexOfScalar(u8, out_buffer, 0) orelse size;
        return out_buffer[0..len];
    } else if (builtin.os.tag == .linux) {
        const rc = std.c.readlink("/proc/self/exe", out_buffer.ptr, out_buffer.len);
        if (rc < 0) return error.Unexpected;
        return out_buffer[0..@intCast(rc)];
    } else {
        return error.Unsupported;
    }
}

// -----------------------------------------------------------------------------
// Process: args, env, exit
// -----------------------------------------------------------------------------

/// Cached argv captured once in main(). Stored as raw C-style strings so we
/// can lazily materialise allocator-owned slices on demand. On posix targets
/// the values point into the Minimal.args.vector from Zig 0.16; the
/// lifetime of the pointed-to bytes is guaranteed by `Minimal`, which lives
/// for the entire process.
var cached_argv: []const [*:0]const u8 = &.{};

pub fn initArgs(minimal: std.process.Init.Minimal) void {
    // On non-posix platforms (Windows/Wasi) the Vector type differs; this
    // compat module only targets the platforms currently exercised by the
    // Klar build (macOS, Linux).
    cached_argv = minimal.args.vector;
}

pub fn argsAllocFromMinimal(minimal: std.process.Init.Minimal, allocator: std.mem.Allocator) ![][:0]u8 {
    initArgs(minimal);
    return argsAlloc(allocator);
}

pub fn argsAlloc(allocator: std.mem.Allocator) ![][:0]u8 {
    const out = try allocator.alloc([:0]u8, cached_argv.len);
    errdefer allocator.free(out);
    for (cached_argv, 0..) |arg, i| {
        const slice = std.mem.span(arg);
        out[i] = try allocator.dupeZ(u8, slice);
    }
    return out;
}

pub fn argsFree(allocator: std.mem.Allocator, args: [][:0]u8) void {
    for (args) |a| allocator.free(a);
    allocator.free(args);
}

/// Minimal iterator over a pre-allocated args slice. Matches the shape of
/// the old `std.process.ArgIterator` API for callers that only use `.skip()`
/// and `.next()`.
pub const ArgsIter = struct {
    slice: []const [:0]u8,
    index: usize = 0,

    pub fn skip(self: *ArgsIter) bool {
        if (self.index >= self.slice.len) return false;
        self.index += 1;
        return true;
    }

    pub fn next(self: *ArgsIter) ?[:0]const u8 {
        if (self.index >= self.slice.len) return null;
        const out = self.slice[self.index];
        self.index += 1;
        return out;
    }
};

pub fn argsIter(slice: [][:0]u8) ArgsIter {
    return .{ .slice = slice, .index = 0 };
}

pub fn getEnvVarOwned(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    var buf: [4096]u8 = undefined;
    const zkey = try tmpZPath(&buf, key);
    const val = std.c.getenv(zkey.ptr) orelse return EnvVarError.EnvironmentVariableNotFound;
    const slice = std.mem.span(val);
    return allocator.dupe(u8, slice);
}

pub fn exit(code: u8) noreturn {
    std.c.exit(code);
    unreachable;
}

// -----------------------------------------------------------------------------
// Time helpers
// -----------------------------------------------------------------------------

extern "c" fn time(tloc: ?*c_longlong) c_longlong;

pub fn timestamp() i64 {
    return @intCast(time(null));
}

pub fn milliTimestamp() i64 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(.REALTIME, &ts);
    if (rc != 0) {
        return @as(i64, @intCast(time(null))) * 1000;
    }
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// Wrap libc `pipe(2)` in a 0.15-style signature returning an `[2]fd_t`.
/// `std.posix.pipe()` was removed in 0.16.
pub fn pipeFds() ![2]posix.fd_t {
    var fds: [2]c_int = undefined;
    const rc = pipe(&fds);
    if (rc != 0) return error.PipeFailed;
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

pub fn posixFork() !i32 {
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    return @intCast(pid);
}

pub fn posixExecve(exe_path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) !void {
    _ = std.c.execve(exe_path, argv, envp);
    return error.ExecFailed;
}

pub fn posixWaitpid(pid: i32) i32 {
    var status: c_int = 0;
    while (true) {
        const rc = std.c.waitpid(@intCast(pid), &status, 0);
        if (rc < 0) {
            if (posix.errno(rc) == .INTR) continue;
            return -1;
        }
        return status;
    }
}

/// Minimal replacement for std.time.Timer removed in Zig 0.16.
pub const Timer = struct {
    started_ns: u64,

    pub fn start() !Timer {
        return Timer{ .started_ns = @intCast(monotonicNs()) };
    }

    pub fn read(self: *Timer) u64 {
        const now_ns: u64 = @intCast(monotonicNs());
        return now_ns - self.started_ns;
    }

    pub fn lap(self: *Timer) u64 {
        const now_ns: u64 = @intCast(monotonicNs());
        const elapsed = now_ns - self.started_ns;
        self.started_ns = now_ns;
        return elapsed;
    }

    pub fn reset(self: *Timer) void {
        self.started_ns = @intCast(monotonicNs());
    }
};

fn monotonicNs() u128 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(.MONOTONIC, &ts);
    if (rc != 0) return 0;
    return @as(u128, @intCast(ts.sec)) * std.time.ns_per_s + @as(u128, @intCast(ts.nsec));
}

pub fn nanoTimestamp() i128 {
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(.REALTIME, &ts);
    if (rc != 0) {
        return @as(i128, @intCast(time(null))) * std.time.ns_per_s;
    }
    return @as(i128, @intCast(ts.sec)) * std.time.ns_per_s + @as(i128, @intCast(ts.nsec));
}

// -----------------------------------------------------------------------------
// Child process
// -----------------------------------------------------------------------------

pub const Child = struct {
    pub const StdIo = enum { Inherit, Pipe, Ignore, Close };
    pub const Term = union(enum) {
        Exited: u32,
        Signal: u32,
        Stopped: u32,
        Unknown: u32,
    };

    argv: []const []const u8,
    allocator: std.mem.Allocator,
    stdin_behavior: StdIo = .Inherit,
    stdout_behavior: StdIo = .Inherit,
    stderr_behavior: StdIo = .Inherit,
    stdin: ?File = null,
    stdout: ?File = null,
    stderr: ?File = null,
    pid: i32 = 0,

    pub fn init(argv: []const []const u8, allocator: std.mem.Allocator) Child {
        return .{ .argv = argv, .allocator = allocator };
    }

    pub fn spawn(self: *Child) !void {
        // Convert argv to null-terminated C strings.
        var argv_buf = try self.allocator.alloc(?[*:0]const u8, self.argv.len + 1);
        defer self.allocator.free(argv_buf);
        var owned: std.ArrayListUnmanaged([:0]u8) = .empty;
        defer {
            for (owned.items) |s| self.allocator.free(s);
            owned.deinit(self.allocator);
        }
        for (self.argv, 0..) |a, i| {
            const dup = try self.allocator.dupeZ(u8, a);
            try owned.append(self.allocator, dup);
            argv_buf[i] = dup.ptr;
        }
        argv_buf[self.argv.len] = null;

        // Every pipe end is close-on-exec; `dup2` clears that on the child's copies.
        var stdout_pipe: [2]c_int = .{ -1, -1 };
        errdefer closePipe(stdout_pipe);
        var stderr_pipe: [2]c_int = .{ -1, -1 };
        errdefer closePipe(stderr_pipe);
        if (self.stdout_behavior == .Pipe) stdout_pipe = try pipeCloexec();
        if (self.stderr_behavior == .Pipe) stderr_pipe = try pipeCloexec();

        // Carries the errno of a failed exec; a successful exec closes it empty.
        var exec_pipe = try pipeCloexec();
        errdefer closePipe(exec_pipe);

        const pid = std.c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            // Child process: only async-signal-safe calls until exec.
            if (self.stdin_behavior == .Ignore) {
                const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
                if (null_fd < 0 or dup2(null_fd, 0) < 0) reportExecFailure(exec_pipe[1]);
                if (null_fd != 0) _ = std.c.close(null_fd);
            }
            if (self.stdout_behavior == .Pipe and dup2(stdout_pipe[1], 1) < 0) reportExecFailure(exec_pipe[1]);
            if (self.stderr_behavior == .Pipe and dup2(stderr_pipe[1], 2) < 0) reportExecFailure(exec_pipe[1]);
            const argv_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(argv_buf.ptr);
            _ = execvp(argv_buf[0].?, argv_ptr);
            reportExecFailure(exec_pipe[1]);
        }

        self.pid = @intCast(pid);
        _ = std.c.close(exec_pipe[1]);
        exec_pipe[1] = -1;
        var exec_errno: c_int = 0;
        const n = (File{ .handle = exec_pipe[0] }).readAll(std.mem.asBytes(&exec_errno)) catch 0;
        if (n == @sizeOf(c_int)) {
            _ = self.wait() catch {}; // Reap it; the exec failure is the error to report.
            return switch (@as(posix.E, @enumFromInt(exec_errno))) {
                .NOENT => error.FileNotFound,
                .ACCES => error.AccessDenied,
                .PERM => error.PermissionDenied,
                .NOTDIR => error.NotDir,
                .NOEXEC => error.InvalidExe,
                .@"2BIG", .NOMEM => error.SystemResources,
                else => error.Unexpected,
            };
        }
        _ = std.c.close(exec_pipe[0]);

        if (self.stdout_behavior == .Pipe) {
            _ = std.c.close(stdout_pipe[1]);
            self.stdout = File{ .handle = stdout_pipe[0] };
        }
        if (self.stderr_behavior == .Pipe) {
            _ = std.c.close(stderr_pipe[1]);
            self.stderr = File{ .handle = stderr_pipe[0] };
        }
    }

    fn pipeCloexec() ![2]c_int {
        var fds: [2]c_int = undefined;
        if (pipe(&fds) != 0) return error.PipeFailed;
        for (fds) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        return fds;
    }

    fn closePipe(fds: [2]c_int) void {
        for (fds) |fd| if (fd >= 0) {
            _ = std.c.close(fd);
        };
    }

    /// Runs in the forked child: send errno to the parent, then leave without
    /// running the parent's exit handlers.
    fn reportExecFailure(exec_fd: c_int) noreturn {
        const code: c_int = std.c._errno().*;
        _ = std.c.write(exec_fd, std.mem.asBytes(&code), @sizeOf(c_int));
        std.c._exit(127);
    }

    pub fn wait(self: *Child) !Term {
        var status: c_int = 0;
        while (true) {
            const rc = std.c.waitpid(self.pid, &status, 0);
            if (rc < 0) {
                if (posix.errno(rc) == .INTR) continue;
                return error.WaitFailed;
            }
            break;
        }
        // Decode exit status.
        if ((status & 0x7F) == 0) {
            return Term{ .Exited = @intCast((status >> 8) & 0xFF) };
        } else if (((status & 0x7F) + 1) >> 1 > 0) {
            return Term{ .Signal = @intCast(status & 0x7F) };
        }
        return Term{ .Unknown = @intCast(status) };
    }

    pub fn spawnAndWait(self: *Child) !Term {
        try self.spawn();
        return self.wait();
    }

    pub const RunResult = struct {
        term: Term,
        stdout: []u8,
        stderr: []u8,
    };

    pub const RunOptions = struct {
        allocator: std.mem.Allocator,
        argv: []const []const u8,
        max_output_bytes: usize = 50 * 1024 * 1024,
    };

    /// Reads both pipes as data arrives, so a child filling one is never stuck
    /// behind the other.
    fn collectOutput(
        self: *Child,
        allocator: std.mem.Allocator,
        stdout: *std.ArrayListUnmanaged(u8),
        stderr: *std.ArrayListUnmanaged(u8),
        max_output_bytes: usize,
    ) !void {
        const outputs = [2]*std.ArrayListUnmanaged(u8){ stdout, stderr };
        const overflow_errors = [2]anyerror{ error.StdoutStreamTooLong, error.StderrStreamTooLong };
        var fds = [2]posix.pollfd{
            .{ .fd = self.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = self.stderr.?.handle, .events = posix.POLL.IN, .revents = 0 },
        };
        var open_count: usize = fds.len;
        var chunk: [4096]u8 = undefined;
        while (open_count > 0) {
            _ = try posix.poll(&fds, -1);
            for (&fds, outputs, overflow_errors) |*fd, output, overflow_error| {
                if (fd.revents == 0) continue;
                const n = try (File{ .handle = fd.fd }).read(&chunk);
                if (n == 0) {
                    fd.fd = -1; // poll skips negative descriptors.
                    fd.revents = 0;
                    open_count -= 1;
                    continue;
                }
                if (output.items.len + n > max_output_bytes) return overflow_error;
                try output.appendSlice(allocator, chunk[0..n]);
            }
        }
    }

    /// Drop-in replacement for `std.process.Child.run` which was removed in
    /// Zig 0.16. Spawns the child with piped stdout/stderr, waits for it to
    /// exit, and returns both captured streams + the termination status.
    /// Caller owns the returned `stdout` / `stderr` slices.
    pub fn run(opts: RunOptions) !RunResult {
        var child = Child.init(opts.argv, opts.allocator);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        try child.spawn();

        var stdout_buf = std.ArrayListUnmanaged(u8).empty;
        errdefer stdout_buf.deinit(opts.allocator);
        var stderr_buf = std.ArrayListUnmanaged(u8).empty;
        errdefer stderr_buf.deinit(opts.allocator);

        {
            errdefer {
                _ = std.c.kill(child.pid, .KILL);
                _ = child.wait() catch {}; // Reap it; the read failure is the error to report.
            }
            defer child.stdout.?.close();
            defer child.stderr.?.close();
            try child.collectOutput(opts.allocator, &stdout_buf, &stderr_buf, opts.max_output_bytes);
        }

        const term = try child.wait();
        return .{
            .term = term,
            .stdout = try stdout_buf.toOwnedSlice(opts.allocator),
            .stderr = try stderr_buf.toOwnedSlice(opts.allocator),
        };
    }
};

// -----------------------------------------------------------------------------
// Tests
// -----------------------------------------------------------------------------

/// Path, from the project root, of `name` inside `tmp`. Caller owns it.
fn testPath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
}

test "createFile truncates an existing longer file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try testPath(allocator, &tmp, "out.txt");
    defer allocator.free(file_path);

    try cwd().writeFile(.{ .sub_path = file_path, .data = "a much longer first version" });
    try cwd().writeFile(.{ .sub_path = file_path, .data = "short" });

    const contents = try cwd().readFileAlloc(allocator, file_path, 1024);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("short", contents);
}

test "createFile without truncate creates and keeps contents" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try testPath(allocator, &tmp, "keep.txt");
    defer allocator.free(file_path);

    (try cwd().createFile(file_path, .{ .truncate = false })).close();
    try cwd().writeFile(.{ .sub_path = file_path, .data = "kept" });
    const file = try cwd().createFile(file_path, .{ .truncate = false });
    defer file.close();
    try std.testing.expectEqual(@as(u64, 4), try file.getEndPos());
}

test "createFile exclusive refuses an existing file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try testPath(allocator, &tmp, "once.txt");
    defer allocator.free(file_path);

    (try cwd().createFile(file_path, .{ .exclusive = true })).close();
    try std.testing.expectError(error.PathAlreadyExists, cwd().createFile(file_path, .{ .exclusive = true }));
}

test "stat reports size, kind and modification time" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try testPath(allocator, &tmp, "stat.txt");
    defer allocator.free(file_path);
    try cwd().writeFile(.{ .sub_path = file_path, .data = "12345" });

    const by_path = try cwd().statFile(file_path);
    try std.testing.expectEqual(@as(u64, 5), by_path.size);
    try std.testing.expectEqual(Stat.Kind.file, by_path.kind);
    try std.testing.expect(@abs(nanoTimestamp() - by_path.mtime) < 60 * std.time.ns_per_s);

    const file = try cwd().openFile(file_path, .{});
    defer file.close();
    try std.testing.expectEqual(by_path, try file.stat());

    const dir_path = std.fs.path.dirname(file_path).?;
    try std.testing.expectEqual(Stat.Kind.directory, (try cwd().statFile(dir_path)).kind);
}

test "deleteTree removes nested directories" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tree_path = try testPath(allocator, &tmp, "tree");
    defer allocator.free(tree_path);
    const nested_path = try testPath(allocator, &tmp, "tree/a/b");
    defer allocator.free(nested_path);
    const file_path = try testPath(allocator, &tmp, "tree/a/b/file.txt");
    defer allocator.free(file_path);

    try cwd().makePath(nested_path);
    try cwd().writeFile(.{ .sub_path = file_path, .data = "x" });
    try cwd().deleteTree(tree_path);
    try std.testing.expectError(error.FileNotFound, cwd().access(tree_path, .{}));
}

test "createFile leaves permissions to the umask" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try testPath(allocator, &tmp, "shared.txt");
    defer allocator.free(file_path);

    const old_mask = std.c.umask(0o002);
    defer _ = std.c.umask(old_mask);
    try cwd().writeFile(.{ .sub_path = file_path, .data = "x" });

    const stat = try tmp.dir.statFile(std.testing.io, "shared.txt", .{});
    try std.testing.expectEqual(@as(std.c.mode_t, 0o664), stat.permissions.toMode() & 0o777);
}

test "failed calls keep the error names of Zig 0.15" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const missing_parent = try testPath(allocator, &tmp, "no/such");
    defer allocator.free(missing_parent);
    const dir_path = std.fs.path.dirname(std.fs.path.dirname(missing_parent).?).?;

    try std.testing.expectError(error.FileNotFound, cwd().makeDir(missing_parent));
    try std.testing.expectError(error.IsDir, cwd().deleteFile(dir_path));
    try std.testing.expectError(error.IsDir, cwd().readFileAlloc(allocator, dir_path, 1024));
}

test "paths holding a zero byte are refused" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try testPath(allocator, &tmp, "secret");
    defer allocator.free(file_path);
    const cut_path = try testPath(allocator, &tmp, "secret\x00.txt");
    defer allocator.free(cut_path);
    try cwd().writeFile(.{ .sub_path = file_path, .data = "x" });

    try std.testing.expectError(error.BadPathName, cwd().openFile(cut_path, .{}));
    try std.testing.expectError(error.BadPathName, cwd().makePath(cut_path));
    try std.testing.expectError(error.FileNotFound, cwd().access(cut_path, .{}));
    try std.testing.expectError(error.FileNotFound, accessAbsolute("/\x00nothing", .{}));
}

test "readFileAlloc reads to the end whatever size the file reports" {
    const allocator = std.testing.allocator;
    // Seeking to the end of /dev/zero reports size 0, yet it never ends.
    try std.testing.expectError(error.FileTooBig, cwd().readFileAlloc(allocator, "/dev/zero", 10));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try testPath(allocator, &tmp, "five.txt");
    defer allocator.free(file_path);
    try cwd().writeFile(.{ .sub_path = file_path, .data = "12345" });
    const contents = try cwd().readFileAlloc(allocator, file_path, 5);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("12345", contents);
    try std.testing.expectError(error.FileTooBig, cwd().readFileAlloc(allocator, file_path, 4));
}

test "iterating an unusable directory handle is an error, not an empty listing" {
    var iter = (Dir{ .handle = -1 }).iterate();
    defer iter.deinit();
    try std.testing.expectError(error.Unexpected, iter.next());
}

fn testRun(argv: []const []const u8, max_output_bytes: usize) !Child.RunResult {
    return Child.run(.{
        .allocator = std.testing.allocator,
        .argv = argv,
        .max_output_bytes = max_output_bytes,
    });
}

test "Child.run collects more stderr than a pipe holds" {
    const allocator = std.testing.allocator;
    const result = try testRun(&.{ "sh", "-c", "head -c 200000 /dev/zero >&2; echo done" }, 1024 * 1024);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqualStrings("done\n", result.stdout);
    try std.testing.expectEqual(@as(usize, 200000), result.stderr.len);
    try std.testing.expectEqual(Child.Term{ .Exited = 0 }, result.term);
}

test "Child.run reports a missing program as an error" {
    try std.testing.expectError(error.FileNotFound, testRun(&.{"kira-no-such-program"}, 1024));
}

test "Child.run gives the child an empty stdin" {
    const allocator = std.testing.allocator;
    const result = try testRun(&.{ "sh", "-c", "read line; echo $?" }, 1024);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqualStrings("1\n", result.stdout);
}

test "Child.run fails when a stream passes the output limit" {
    const print_stdout: []const []const u8 = &.{ "sh", "-c", "echo 0123456789abcdef" };
    try std.testing.expectError(error.StdoutStreamTooLong, testRun(print_stdout, 10));
    const print_stderr: []const []const u8 = &.{ "sh", "-c", "echo 0123456789abcdef >&2" };
    try std.testing.expectError(error.StderrStreamTooLong, testRun(print_stderr, 10));
}
