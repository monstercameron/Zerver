// src/zerver/plugins/file_watcher.zig
/// Cross-platform file watcher for DLL hot reload
/// Uses kqueue (macOS/BSD), inotify (Linux), and directory snapshot polling (Windows)

const std = @import("std");
const builtin = @import("builtin");
const runtime_io = @import("../runtime/io.zig");
const slog = @import("../observability/slog.zig");

pub const FileWatcher = struct {
    allocator: std.mem.Allocator,
    watch_dir: std.Io.Dir,
    watch_path: []const u8,
    impl: Impl,

    const Impl = switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .freebsd, .netbsd, .openbsd, .dragonfly => KqueueImpl,
        .linux => InotifyImpl,
        .windows => WindowsImpl,
        else => @compileError("Unsupported OS for FileWatcher"),
    };

    pub fn init(allocator: std.mem.Allocator, watch_path: []const u8) !FileWatcher {
        const io = runtime_io.io();
        var dir = try std.Io.Dir.openDirAbsolute(io, watch_path, .{ .iterate = true });
        errdefer dir.close(io);

        const impl = try Impl.init(allocator, dir, watch_path);

        slog.info("FileWatcher initialized", &.{
            slog.Attr.string("path", watch_path),
            slog.Attr.string("backend", @tagName(builtin.os.tag)),
        });

        return FileWatcher{
            .allocator = allocator,
            .watch_dir = dir,
            .watch_path = watch_path,
            .impl = impl,
        };
    }

    pub fn deinit(self: *FileWatcher) void {
        self.impl.deinit();
        self.watch_dir.close(runtime_io.io());
    }

    /// Check for file changes (non-blocking)
    /// Returns the name of changed file or null
    pub fn poll(self: *FileWatcher) !?[]const u8 {
        return try self.impl.poll();
    }

    /// Wait for file changes (blocking with timeout)
    /// Returns the name of changed file or null on timeout
    pub fn wait(self: *FileWatcher, timeout_ms: u32) !?[]const u8 {
        return try self.impl.wait(timeout_ms);
    }
};

// ============================================================================
// kqueue implementation (macOS/BSD)
// ============================================================================

const KqueueImpl = struct {
    allocator: std.mem.Allocator,
    kq: std.posix.fd_t,
    watch_dir: std.Io.Dir,
    watch_dir_fd: std.posix.fd_t,
    watched_files: std.StringHashMap(WatchedFile),

    const WatchedFile = struct {
        fd: std.posix.fd_t,
        name: []const u8,
    };

    fn init(allocator: std.mem.Allocator, dir: std.Io.Dir, watch_path: []const u8) !KqueueImpl {
        _ = watch_path;

        const kq = std.c.kqueue();
        if (kq < 0) return error.KqueueInitFailed;
        errdefer _ = std.c.close(kq);

        const dir_fd = dir.handle;

        var impl = KqueueImpl{
            .allocator = allocator,
            .kq = kq,
            .watch_dir = dir,
            .watch_dir_fd = dir_fd,
            .watched_files = std.StringHashMap(WatchedFile).init(allocator),
        };

        try impl.watchDirectory();
        try impl.scanAndWatch();

        return impl;
    }

    fn watchDirectory(self: *KqueueImpl) !void {
        var event: std.c.Kevent = undefined;
        const fflags: u32 = 0x0002; // NOTE_WRITE

        event.ident = @intCast(self.watch_dir_fd);
        event.filter = -4; // EVFILT_VNODE
        event.flags = 0x0001 | 0x0020; // EV_ADD | EV_CLEAR
        event.fflags = fflags;
        event.data = 0;
        event.udata = 0;

        const changelist = [_]std.c.Kevent{event};
        const rc = std.c.kevent(self.kq, &changelist, 1, undefined, 0, null);
        if (rc < 0) return error.KeventFailed;

        slog.debug("Added directory watch", &.{
            slog.Attr.int("fd", self.watch_dir_fd),
        });
    }

    fn deinit(self: *KqueueImpl) void {
        var iter = self.watched_files.valueIterator();
        while (iter.next()) |file| {
            _ = std.c.close(file.fd);
            self.allocator.free(file.name);
        }
        self.watched_files.deinit();
        _ = std.c.close(self.kq);
    }

    fn scanAndWatch(self: *KqueueImpl) !void {
        const io = runtime_io.io();
        var iter = self.watch_dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!isDLLFile(entry.name)) continue;

            if (self.watched_files.contains(entry.name)) continue;

            try self.addWatch(entry.name);
        }
    }

    fn addWatch(self: *KqueueImpl, filename: []const u8) !void {
        const file = try self.watch_dir.openFile(runtime_io.io(), filename, .{});
        const fd = file.handle;
        errdefer _ = std.c.close(fd);

        var event: std.c.Kevent = undefined;
        const fflags: u32 = 0x0002 | 0x0001 | 0x0010; // NOTE_WRITE | NOTE_DELETE | NOTE_RENAME

        event.ident = @intCast(fd);
        event.filter = -4; // EVFILT_VNODE
        event.flags = 0x0001 | 0x0020; // EV_ADD | EV_CLEAR
        event.fflags = fflags;
        event.data = 0;
        event.udata = 0;

        const changelist = [_]std.c.Kevent{event};
        const rc = std.c.kevent(self.kq, &changelist, 1, undefined, 0, null);
        if (rc < 0) return error.KeventFailed;

        const name_copy = try self.allocator.dupe(u8, filename);
        errdefer self.allocator.free(name_copy);

        try self.watched_files.put(name_copy, .{
            .fd = fd,
            .name = name_copy,
        });

        slog.debug("Added file watch", &.{
            slog.Attr.string("file", filename),
            slog.Attr.int("fd", fd),
        });
    }

    fn poll(self: *KqueueImpl) !?[]const u8 {
        try self.scanAndWatch();

        var eventlist: [1]std.c.Kevent = undefined;
        const timeout = std.c.timespec{ .sec = 0, .nsec = 0 };

        const n = std.c.kevent(self.kq, undefined, 0, &eventlist, 1, &timeout);
        if (n < 0) return error.KeventFailed;
        if (n == 0) return null;

        return try self.handleEvent(&eventlist[0]);
    }

    fn wait(self: *KqueueImpl, timeout_ms: u32) !?[]const u8 {
        try self.scanAndWatch();

        var eventlist: [1]std.c.Kevent = undefined;
        const timeout = std.c.timespec{
            .sec = @intCast(timeout_ms / 1000),
            .nsec = @intCast((timeout_ms % 1000) * 1_000_000),
        };

        const n = std.c.kevent(self.kq, undefined, 0, &eventlist, 1, &timeout);
        if (n < 0) return error.KeventFailed;
        if (n == 0) return null;

        return try self.handleEvent(&eventlist[0]);
    }

    fn handleEvent(self: *KqueueImpl, event: *const std.c.Kevent) !?[]const u8 {
        const fd: std.posix.fd_t = @intCast(event.ident);

        if (fd == self.watch_dir_fd) {
            slog.debug("Directory changed, rescanning for new files", &.{
                slog.Attr.int("fflags", @intCast(event.fflags)),
            });

            try self.scanAndWatch();
            return null;
        }

        var iter = self.watched_files.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.fd == fd) {
                const filename = entry.value_ptr.name;

                slog.debug("File changed", &.{
                    slog.Attr.string("file", filename),
                    slog.Attr.int("fflags", @intCast(event.fflags)),
                });

                if (event.fflags & 0x0001 != 0 or // NOTE_DELETE
                    event.fflags & 0x0010 != 0) // NOTE_RENAME
                {
                    const name_copy = try self.allocator.dupe(u8, filename);
                    _ = std.c.close(fd);
                    const key = entry.key_ptr.*;
                    _ = self.watched_files.remove(filename);
                    self.allocator.free(key);
                    return name_copy;
                }

                return try self.allocator.dupe(u8, filename);
            }
        }

        return null;
    }
};

// ============================================================================
// inotify implementation (Linux)
// ============================================================================

const InotifyImpl = struct {
    allocator: std.mem.Allocator,
    inotify_fd: std.posix.fd_t,
    watch_fd: std.posix.fd_t,
    watch_path: []const u8,

    fn init(allocator: std.mem.Allocator, dir: std.Io.Dir, watch_path: []const u8) !InotifyImpl {
        _ = dir;

        const rc = std.os.linux.inotify_init1(std.os.linux.IN.CLOEXEC | std.os.linux.IN.NONBLOCK);
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) return error.InotifyInitFailed;
        const inotify_fd: std.posix.fd_t = @intCast(rc);
        errdefer _ = std.os.linux.close(inotify_fd);

        const path_z = try std.posix.toPosixPath(watch_path);
        const mask = std.os.linux.IN.MODIFY |
            std.os.linux.IN.CREATE |
            std.os.linux.IN.DELETE |
            std.os.linux.IN.MOVED_TO;

        const wd_rc = std.os.linux.inotify_add_watch(inotify_fd, &path_z, mask);
        const wd_err = std.os.linux.errno(wd_rc);
        if (wd_err != .SUCCESS) return error.InotifyAddWatchFailed;
        const watch_fd: std.posix.fd_t = @intCast(wd_rc);

        slog.debug("inotify watch added", &.{
            slog.Attr.string("path", watch_path),
            slog.Attr.int("watch_fd", watch_fd),
        });

        return InotifyImpl{
            .allocator = allocator,
            .inotify_fd = inotify_fd,
            .watch_fd = watch_fd,
            .watch_path = watch_path,
        };
    }

    fn deinit(self: *InotifyImpl) void {
        _ = std.os.linux.close(self.inotify_fd);
    }

    fn poll(self: *InotifyImpl) !?[]const u8 {
        return try self.readEvent(false, 0);
    }

    fn wait(self: *InotifyImpl, timeout_ms: u32) !?[]const u8 {
        return try self.readEvent(true, timeout_ms);
    }

    fn readEvent(self: *InotifyImpl, blocking: bool, timeout_ms: u32) !?[]const u8 {
        var buf: [4096]u8 align(@alignOf(std.os.linux.inotify_event)) = undefined;

        const len = blk: {
            if (blocking) {
                var fds = [_]std.posix.pollfd{.{
                    .fd = self.inotify_fd,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};

                const ready = try std.posix.poll(&fds, @intCast(timeout_ms));
                if (ready == 0) return null;

                break :blk try std.posix.read(self.inotify_fd, &buf);
            } else {
                break :blk std.posix.read(self.inotify_fd, &buf) catch |err| {
                    if (err == error.WouldBlock) return null;
                    return err;
                };
            }
        };

        if (len == 0) return null;

        const event = @as(*const std.os.linux.inotify_event, @ptrCast(&buf[0]));
        const name_len = event.len;

        if (name_len == 0) return null;

        const name_start = @sizeOf(std.os.linux.inotify_event);
        const name = buf[name_start .. name_start + name_len];
        const filename = std.mem.sliceTo(name, 0);

        if (!isDLLFile(filename)) return null;

        slog.debug("inotify event", &.{
            slog.Attr.string("file", filename),
            slog.Attr.int("mask", @intCast(event.mask)),
        });

        return try self.allocator.dupe(u8, filename);
    }
};

// ============================================================================
// Windows implementation (directory snapshot polling over std.Io.Dir)
// ============================================================================

const WindowsImpl = struct {
    allocator: std.mem.Allocator,
    watch_dir: std.Io.Dir,
    snapshots: std.StringHashMap(FileSnapshot),

    const FileSnapshot = struct {
        mtime_ns: i128,
        size: u64,
    };

    fn init(allocator: std.mem.Allocator, dir: std.Io.Dir, watch_path: []const u8) !WindowsImpl {
        _ = watch_path;

        var impl = WindowsImpl{
            .allocator = allocator,
            .watch_dir = dir,
            .snapshots = std.StringHashMap(FileSnapshot).init(allocator),
        };
        errdefer impl.deinit();

        const io = runtime_io.io();
        var iter = impl.watch_dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!isDLLFile(entry.name)) continue;

            const stat = impl.watch_dir.statFile(io, entry.name, .{}) catch continue;
            const name_copy = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name_copy);

            try impl.snapshots.put(name_copy, .{
                .mtime_ns = stat.mtime.nanoseconds,
                .size = stat.size,
            });
        }

        return impl;
    }

    fn deinit(self: *WindowsImpl) void {
        var iter = self.snapshots.keyIterator();
        while (iter.next()) |key| {
            self.allocator.free(key.*);
        }
        self.snapshots.deinit();
    }

    fn poll(self: *WindowsImpl) !?[]const u8 {
        const io = runtime_io.io();

        var seen = std.StringHashMap(void).init(self.allocator);
        defer {
            var seen_it = seen.keyIterator();
            while (seen_it.next()) |key| {
                self.allocator.free(key.*);
            }
            seen.deinit();
        }

        var iter = self.watch_dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!isDLLFile(entry.name)) continue;

            const stat = self.watch_dir.statFile(io, entry.name, .{}) catch continue;
            const snap = FileSnapshot{
                .mtime_ns = stat.mtime.nanoseconds,
                .size = stat.size,
            };

            const seen_key = try self.allocator.dupe(u8, entry.name);
            errdefer self.allocator.free(seen_key);
            try seen.put(seen_key, {});

            if (self.snapshots.getPtr(entry.name)) |existing| {
                if (existing.mtime_ns != snap.mtime_ns or existing.size != snap.size) {
                    existing.* = snap;
                    slog.debug("File modified", &.{
                        slog.Attr.string("file", entry.name),
                    });
                    return try self.allocator.dupe(u8, entry.name);
                }
            } else {
                const name_copy = try self.allocator.dupe(u8, entry.name);
                errdefer self.allocator.free(name_copy);
                try self.snapshots.put(name_copy, snap);
                slog.debug("File created", &.{
                    slog.Attr.string("file", entry.name),
                });
                return try self.allocator.dupe(u8, entry.name);
            }
        }

        // Detect deleted files and remove them so recreation triggers a new event.
        var snap_iter = self.snapshots.iterator();
        while (snap_iter.next()) |entry| {
            if (!seen.contains(entry.key_ptr.*)) {
                const key = entry.key_ptr.*;
                const name_copy = try self.allocator.dupe(u8, key);
                _ = self.snapshots.remove(key);
                self.allocator.free(key);
                slog.debug("File deleted", &.{
                    slog.Attr.string("file", name_copy),
                });
                return name_copy;
            }
        }

        return null;
    }

    fn wait(self: *WindowsImpl, timeout_ms: u32) !?[]const u8 {
        const poll_interval_ms: u64 = 50;
        const start_ms = runtime_io.monotonicMs();
        const deadline_ms = start_ms + @as(i64, @intCast(timeout_ms));

        while (true) {
            if (try self.poll()) |changed| {
                return changed;
            }
            const now_ms = runtime_io.monotonicMs();
            if (now_ms >= deadline_ms) return null;
            const remaining: u64 = @intCast(deadline_ms - now_ms);
            runtime_io.sleepMs(@min(remaining, poll_interval_ms));
        }
    }
};

// ============================================================================
// Helper functions
// ============================================================================

fn isDLLFile(filename: []const u8) bool {
    return std.mem.endsWith(u8, filename, ".so") or
        std.mem.endsWith(u8, filename, ".dylib") or
        std.mem.endsWith(u8, filename, ".dll");
}

// ============================================================================
// Tests
// ============================================================================

test "FileWatcher - basic init" {
    const testing = std.testing;
    const io = runtime_io.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var watcher = try FileWatcher.init(testing.allocator, tmp_path);
    defer watcher.deinit();

    const result = try watcher.poll();
    try testing.expect(result == null);
}

test "FileWatcher - detect new file" {
    const testing = std.testing;
    const io = runtime_io.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var watcher = try FileWatcher.init(testing.allocator, tmp_path);
    defer watcher.deinit();

    const file = try tmp.dir.createFile(io, "test.so", .{});
    file.close(io);

    runtime_io.sleepMs(100);

    const result = try watcher.poll();
    try testing.expect(result != null);
    if (result) |filename| {
        defer testing.allocator.free(filename);
        try testing.expectEqualStrings("test.so", filename);
    }
}

test "FileWatcher - ignore non-DLL files" {
    const testing = std.testing;
    const io = runtime_io.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var watcher = try FileWatcher.init(testing.allocator, tmp_path);
    defer watcher.deinit();

    const file = try tmp.dir.createFile(io, "test.txt", .{});
    file.close(io);

    runtime_io.sleepMs(100);

    const result = try watcher.poll();
    try testing.expect(result == null);
}

test "FileWatcher - detect file modification" {
    const testing = std.testing;
    const io = runtime_io.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const file1 = try tmp.dir.createFile(io, "test.dylib", .{});
    try file1.writeStreamingAll(io, "initial content");
    file1.close(io);

    var watcher = try FileWatcher.init(testing.allocator, tmp_path);
    defer watcher.deinit();

    runtime_io.sleepMs(200);
    _ = try watcher.poll();

    const file2 = try tmp.dir.openFile(io, "test.dylib", .{ .mode = .write_only });
    try file2.writeStreamingAll(io, "modified content - longer");
    file2.close(io);

    runtime_io.sleepMs(200);

    const result = try watcher.poll();
    try testing.expect(result != null);
    if (result) |filename| {
        defer testing.allocator.free(filename);
        try testing.expectEqualStrings("test.dylib", filename);
    }
}

test "FileWatcher - detect file delete and recreate (rebuild scenario)" {
    const testing = std.testing;
    const io = runtime_io.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const file1 = try tmp.dir.createFile(io, "rebuild.so", .{});
    try file1.writeStreamingAll(io, "version 1");
    file1.close(io);

    var watcher = try FileWatcher.init(testing.allocator, tmp_path);
    defer watcher.deinit();

    runtime_io.sleepMs(200);
    _ = try watcher.poll();

    try tmp.dir.deleteFile(io, "rebuild.so");
    runtime_io.sleepMs(100);

    const delete_result = try watcher.poll();
    if (delete_result) |filename| {
        defer testing.allocator.free(filename);
        try testing.expectEqualStrings("rebuild.so", filename);
    }

    const file2 = try tmp.dir.createFile(io, "rebuild.so", .{});
    try file2.writeStreamingAll(io, "version 2");
    file2.close(io);

    runtime_io.sleepMs(200);

    const create_result = try watcher.poll();
    try testing.expect(create_result != null);
    if (create_result) |filename| {
        defer testing.allocator.free(filename);
        try testing.expectEqualStrings("rebuild.so", filename);
    }
}

test "FileWatcher - multiple rapid changes" {
    const testing = std.testing;
    const io = runtime_io.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var watcher = try FileWatcher.init(testing.allocator, tmp_path);
    defer watcher.deinit();

    runtime_io.sleepMs(100);

    const file1 = try tmp.dir.createFile(io, "test1.so", .{});
    file1.close(io);
    const file2 = try tmp.dir.createFile(io, "test2.dylib", .{});
    file2.close(io);
    const file3 = try tmp.dir.createFile(io, "test3.dll", .{});
    file3.close(io);

    runtime_io.sleepMs(200);

    var detected_files: std.ArrayList([]const u8) = .empty;
    defer {
        for (detected_files.items) |f| testing.allocator.free(f);
        detected_files.deinit(testing.allocator);
    }

    for (0..5) |_| {
        if (try watcher.poll()) |filename| {
            try detected_files.append(testing.allocator, filename);
        }
        runtime_io.sleepMs(50);
    }

    try testing.expect(detected_files.items.len > 0);
}
