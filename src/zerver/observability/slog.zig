// src/zerver/observability/slog.zig
/// Structured Logging Library (inspired by Go's slog)
///
/// Features:
/// - Structured logging with key-value pairs
/// - Multiple log levels (Debug, Info, Warn, Error)
/// - Multiple output formats (Text, JSON)
/// - Context support for request-scoped logging
/// - High performance with compile-time optimizations
/// - Thread-safe operations
const std = @import("std");
const builtin = @import("builtin");
const runtime_io = @import("../runtime/io.zig");

/// Log levels ordered by severity
pub const Level = enum(i8) {
    Debug = -4,
    Info = 0,
    Warn = 4,
    Error = 8,

    pub fn string(self: Level) []const u8 {
        return switch (self) {
            .Debug => "DEBUG",
            .Info => "INFO",
            .Warn => "WARN",
            .Error => "ERROR",
        };
    }
};

/// A single log record containing all information about a log event
pub const Record = struct {
    level: Level,
    message: []const u8,
    source: SourceLocation,
    time: i64,
    attrs: []const Attr,

    pub const SourceLocation = struct {
        file: []const u8,
        function: []const u8,
        line: u32,
    };
};

/// A key-value attribute for structured logging
pub const Attr = struct {
    key: []const u8,
    value: Value,

    pub const Value = union(enum) {
        string: []const u8,
        enum_tag: []const u8,
        int: i64,
        uint: u64,
        float: f64,
        bool: bool,
        duration: i64, // nanoseconds
        any: *const anyopaque, // for custom types

        pub fn format(self: Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (self) {
                .string => |s| try writer.writeAll(s),
                .enum_tag => |s| try writer.writeAll(s),
                .int => |i| try writer.print("{}", .{i}),
                .uint => |u| try writer.print("{}", .{u}),
                .float => |f| try writer.print("{d}", .{f}),
                .bool => |b| try writer.print("{}", .{b}),
                .duration => |d| try writer.print("{}ns", .{d}),
                .any => try writer.writeAll("<any>"),
            }
        }
    };

    pub fn string(key: []const u8, value: []const u8) Attr {
        return .{ .key = key, .value = .{ .string = value } };
    }

    pub fn enumeration(key: []const u8, value: anytype) Attr {
        const type_info = @typeInfo(@TypeOf(value));
        return switch (type_info) {
            .@"enum" => .{ .key = key, .value = .{ .enum_tag = @tagName(value) } },
            .@"union" => |union_info| blk: {
                if (union_info.tag_type == null) {
                    @compileError("Attr.enumeration expects a tagged union");
                }
                break :blk .{ .key = key, .value = .{ .enum_tag = @tagName(value) } };
            },
            else => @compileError("Attr.enumeration expects an enum or tagged union"),
        };
    }

    pub fn int(key: []const u8, value: i64) Attr {
        return .{ .key = key, .value = .{ .int = value } };
    }

    pub fn uint(key: []const u8, value: u64) Attr {
        return .{ .key = key, .value = .{ .uint = value } };
    }

    pub fn float(key: []const u8, value: f64) Attr {
        return .{ .key = key, .value = .{ .float = value } };
    }

    pub fn @"bool"(key: []const u8, val: bool) Attr {
        return .{ .key = key, .value = .{ .bool = val } };
    }

    pub fn duration(key: []const u8, value: i64) Attr {
        return .{ .key = key, .value = .{ .duration = value } };
    }
};

/// Handler interface for processing log records
pub const Handler = union(enum) {
    text: *TextHandler,
    json: *JSONHandler,

    pub fn handle(self: Handler, record: Record) !void {
        switch (self) {
            .text => |th| try th.handleRecord(record),
            .json => |jh| try jh.handleRecord(record),
        }
    }

    pub fn enabled(self: Handler, level: Level) bool {
        switch (self) {
            .text => |th| return @backingInt(level) >= @backingInt(th.min_level),
            .json => |jh| return @backingInt(level) >= @backingInt(jh.min_level),
        }
    }
};

/// Text handler that outputs human-readable log lines
pub const TextHandler = struct {
    writeFn: *const fn ([]const u8) anyerror!usize,
    min_level: Level,
    mutex: runtime_io.Mutex = .{},

    pub fn init(writeFn: *const fn ([]const u8) anyerror!usize, min_level: Level) TextHandler {
        return .{
            .writeFn = writeFn,
            .min_level = min_level,
        };
    }

    pub fn handler(self: *TextHandler) Handler {
        return .{ .text = self };
    }

    fn handleRecord(self: *TextHandler, record: Record) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var stack_buf: [2048]u8 = undefined;
        var fbs = std.Io.Writer.fixed(&stack_buf);
        if (formatTextRecord(&fbs, record)) {
            _ = try self.writeFn(fbs.buffered());
            return;
        }

        // Fallback to smp_allocator only when the formatted record exceeds 2 KB.
        var out = std.Io.Writer.Allocating.initCapacity(std.heap.smp_allocator, 4096) catch return;
        defer out.deinit();
        if (!formatTextRecord(&out.writer, record)) return;
        _ = try self.writeFn(out.written());
    }
};

fn formatTextRecord(writer: *std.Io.Writer, record: Record) bool {
    writer.print("{} [{s}] {s}", .{
        @divFloor(record.time, std.time.ns_per_s),
        record.level.string(),
        record.message,
    }) catch return false;

    for (record.attrs) |attr| {
        writer.writeByte(' ') catch return false;
        writer.writeAll(attr.key) catch return false;
        writer.writeAll("=") catch return false;
        switch (attr.value) {
            .string => |s| {
                writer.writeByte('"') catch return false;
                writer.writeAll(s) catch return false;
                writer.writeByte('"') catch return false;
            },
            .enum_tag => |s| writer.writeAll(s) catch return false,
            .int => |i| writer.print("{d}", .{i}) catch return false,
            .uint => |u| writer.print("{d}", .{u}) catch return false,
            .float => |f| writer.print("{d}", .{f}) catch return false,
            .bool => |b| writer.print("{}", .{b}) catch return false,
            .duration => |d| writer.print("{d}ns", .{d}) catch return false,
            .any => writer.writeAll("<any>") catch return false,
        }
    }

    writer.writeByte('\n') catch return false;
    return true;
}

fn writeJsonEscaped(writer: *std.Io.Writer, value: []const u8) !void {
    for (value) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{@as(u16, c)});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
}

/// JSON handler that outputs structured JSON log lines
pub const JSONHandler = struct {
    writeFn: *const fn ([]const u8) anyerror!usize,
    min_level: Level,
    mutex: runtime_io.Mutex = .{},

    pub fn init(writeFn: *const fn ([]const u8) anyerror!usize, min_level: Level) JSONHandler {
        return .{
            .writeFn = writeFn,
            .min_level = min_level,
        };
    }

    pub fn handler(self: *JSONHandler) Handler {
        return .{ .json = self };
    }

    fn handleRecord(self: *JSONHandler, record: Record) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var stack_buf: [2048]u8 = undefined;
        var fbs = std.Io.Writer.fixed(&stack_buf);
        if (formatJsonRecord(&fbs, record)) {
            _ = try self.writeFn(fbs.buffered());
            return;
        }

        // Fallback to smp_allocator only when the formatted record exceeds 2 KB.
        var out = std.Io.Writer.Allocating.initCapacity(std.heap.smp_allocator, 4096) catch return;
        defer out.deinit();
        if (!formatJsonRecord(&out.writer, record)) return;
        _ = try self.writeFn(out.written());
    }
};

fn formatJsonRecord(writer: *std.Io.Writer, record: Record) bool {
    writer.writeAll("{\"time\":") catch return false;
    writer.print("{}", .{record.time}) catch return false;
    writer.writeAll(",\"level\":\"") catch return false;
    writer.writeAll(record.level.string()) catch return false;
    writer.writeAll("\",\"msg\":\"") catch return false;
    writeJsonEscaped(writer, record.message) catch return false;
    writer.writeAll("\"") catch return false;

    if (record.attrs.len > 0) {
        writer.writeAll(",\"attrs\":{") catch return false;
        for (record.attrs, 0..) |attr, idx| {
            if (idx > 0) writer.writeByte(',') catch return false;
            writer.writeByte('"') catch return false;
            writeJsonEscaped(writer, attr.key) catch return false;
            writer.writeAll("\":") catch return false;
            switch (attr.value) {
                .string => |s| {
                    writer.writeByte('"') catch return false;
                    writeJsonEscaped(writer, s) catch return false;
                    writer.writeByte('"') catch return false;
                },
                .enum_tag => |s| {
                    writer.writeByte('"') catch return false;
                    writeJsonEscaped(writer, s) catch return false;
                    writer.writeByte('"') catch return false;
                },
                .int => |i| writer.print("{d}", .{i}) catch return false,
                .uint => |u| writer.print("{d}", .{u}) catch return false,
                .float => |f| writer.print("{d}", .{f}) catch return false,
                .bool => |b| writer.print("{}", .{b}) catch return false,
                .duration => |d| writer.print("{d}", .{d}) catch return false,
                .any => writer.writeAll("\"<any>\"") catch return false,
            }
        }
        writer.writeAll("}") catch return false;
    }

    writer.writeAll("}\n") catch return false;
    return true;
}

/// Logger is the main logging interface
pub const Logger = struct {
    handler: Handler,
    context: []const Attr,

    pub fn init(handler: Handler) Logger {
        return .{
            .handler = handler,
            .context = &.{},
        };
    }

    pub fn with(self: Logger, allocator: std.mem.Allocator, attrs: []const Attr) !Logger {
        var new_context = try std.ArrayList(Attr).initCapacity(allocator, self.context.len + attrs.len);
        new_context.appendSliceAssumeCapacity(self.context);
        new_context.appendSliceAssumeCapacity(attrs);

        return .{
            .handler = self.handler,
            .context = try new_context.toOwnedSlice(allocator),
        };
    }

    pub fn debug(self: Logger, msg: []const u8, attrs: []const Attr) void {
        self.logWithSource(.Debug, msg, attrs, @src());
    }

    pub fn info(self: Logger, msg: []const u8, attrs: []const Attr) void {
        self.logWithSource(.Info, msg, attrs, @src());
    }

    pub fn warn(self: Logger, msg: []const u8, attrs: []const Attr) void {
        self.logWithSource(.Warn, msg, attrs, @src());
    }

    pub fn err(self: Logger, msg: []const u8, attrs: []const Attr) void {
        self.logWithSource(.Error, msg, attrs, @src());
    }

    fn logWithSource(self: Logger, level: Level, msg: []const u8, attrs: []const Attr, src: std.builtin.SourceLocation) void {
        self.log(level, msg, attrs, src);
    }

    fn log(self: Logger, level: Level, msg: []const u8, attrs: []const Attr, src: std.builtin.SourceLocation) void {
        if (!self.handler.enabled(level)) return;

        var stack_attrs: [16]Attr = undefined;
        var heap_attrs: std.ArrayList(Attr) = .empty;
        defer if (heap_attrs.capacity > 0) heap_attrs.deinit(std.heap.smp_allocator);

        const combined: []const Attr = if (self.context.len == 0)
            attrs
        else if (self.context.len + attrs.len <= stack_attrs.len) blk: {
            @memcpy(stack_attrs[0..self.context.len], self.context);
            @memcpy(stack_attrs[self.context.len .. self.context.len + attrs.len], attrs);
            break :blk stack_attrs[0 .. self.context.len + attrs.len];
        } else blk: {
            heap_attrs = std.ArrayList(Attr).initCapacity(std.heap.smp_allocator, self.context.len + attrs.len) catch return;
            heap_attrs.appendSliceAssumeCapacity(self.context);
            heap_attrs.appendSliceAssumeCapacity(attrs);
            break :blk heap_attrs.items;
        };

        const record = Record{
            .level = level,
            .message = msg,
            .source = .{
                .file = src.file,
                .function = src.fn_name,
                .line = src.line,
            },
            .time = @intCast(runtime_io.nowNs()),
            .attrs = combined,
        };

        self.handler.handle(record) catch {};
    }
};

/// Global default logger (defaults to Level.Info to eliminate hot-path debug overhead).
var active_min_level = std.atomic.Value(i8).init(@backingInt(Level.Info));
var default_logger: ?Logger = null;
var default_mutex: runtime_io.Mutex = .{};
var default_text_handler: ?TextHandler = null;
var file_log: ?std.Io.File = null;
var file_log_offset: u64 = 0;
var file_log_mutex: runtime_io.Mutex = .{};

fn handlerMinLevel(handler: Handler) Level {
    return switch (handler) {
        .text => |th| th.min_level,
        .json => |jh| jh.min_level,
    };
}

fn levelFromInt(val: i8) Level {
    if (val <= @backingInt(Level.Debug)) return .Debug;
    if (val <= @backingInt(Level.Info)) return .Info;
    if (val <= @backingInt(Level.Warn)) return .Warn;
    return .Error;
}

/// Lock-free check whether `level` is enabled on the default global logger.
pub inline fn isEnabled(level: Level) bool {
    return @backingInt(level) >= active_min_level.load(.monotonic);
}

/// Update the minimum level on the default logger (both atomic fast-path and active handler).
pub fn setMinLevel(level: Level) void {
    active_min_level.store(@backingInt(level), .monotonic);
    default_mutex.lock();
    defer default_mutex.unlock();
    if (default_logger) |logger| {
        switch (logger.handler) {
            .text => |th| th.min_level = level,
            .json => |jh| jh.min_level = level,
        }
    }
    if (default_text_handler) |*th| {
        th.min_level = level;
    }
}

fn combinedWriter(bytes: []const u8) anyerror!usize {
    // Always mirror logs to the console
    _ = try debugWriter(bytes);

    file_log_mutex.lock();
    defer file_log_mutex.unlock();

    if (file_log) |file| {
        try file.writePositionalAll(runtime_io.io(), bytes, file_log_offset);
        file_log_offset += bytes.len;
    }

    return bytes.len;
}

pub fn setupDefaultLoggerWithFile(path: []const u8) !void {
    const io = runtime_io.io();
    const cwd = std.Io.Dir.cwd();

    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) {
            cwd.createDirPath(io, dir) catch |caught_err| switch (caught_err) {
                error.PathAlreadyExists => {},
                else => return caught_err,
            };
        }
    }

    const file = try cwd.createFile(io, path, .{
        .truncate = false,
    });
    const offset = file.length(io) catch 0;

    file_log_mutex.lock();
    if (file_log) |existing| {
        existing.close(io);
    }
    file_log = file;
    file_log_offset = offset;
    file_log_mutex.unlock();

    const min_level = levelFromInt(active_min_level.load(.monotonic));
    default_mutex.lock();
    default_text_handler = TextHandler.init(combinedWriter, min_level);
    const handler = default_text_handler.?.handler();
    default_logger = Logger.init(handler);
    active_min_level.store(@backingInt(min_level), .monotonic);
    default_mutex.unlock();
}

pub fn closeDefaultLoggerFile() void {
    file_log_mutex.lock();
    defer file_log_mutex.unlock();

    if (file_log) |file| {
        file.close(runtime_io.io());
        file_log = null;
        file_log_offset = 0;
    }
}

/// Set the default logger
pub fn setDefault(logger: Logger) void {
    default_mutex.lock();
    defer default_mutex.unlock();
    default_logger = logger;
    active_min_level.store(@backingInt(handlerMinLevel(logger.handler)), .monotonic);
}

/// Get the default logger
pub fn default() Logger {
    default_mutex.lock();
    defer default_mutex.unlock();

    if (default_logger) |logger| {
        return logger;
    }

    // Create a persistent default text handler defaulting to .Info
    const min_level = levelFromInt(active_min_level.load(.monotonic));
    default_text_handler = TextHandler.init(debugWriter, min_level);
    const handler = default_text_handler.?.handler();
    const logger = Logger.init(handler);
    default_logger = logger;
    return logger;
}

/// Convenience functions for the default logger (lock-free fast-path drop)
pub fn debug(msg: []const u8, attrs: []const Attr) void {
    if (@backingInt(Level.Debug) < active_min_level.load(.monotonic)) return;
    default().debug(msg, attrs);
}

pub fn info(msg: []const u8, attrs: []const Attr) void {
    if (@backingInt(Level.Info) < active_min_level.load(.monotonic)) return;
    default().info(msg, attrs);
}

pub fn warn(msg: []const u8, attrs: []const Attr) void {
    if (@backingInt(Level.Warn) < active_min_level.load(.monotonic)) return;
    default().warn(msg, attrs);
}

pub fn err(msg: []const u8, attrs: []const Attr) void {
    if (@backingInt(Level.Error) < active_min_level.load(.monotonic)) return;
    default().err(msg, attrs);
}

fn logf(level: Level, comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(level) < active_min_level.load(.monotonic)) return;

    var stack_buf: [1024]u8 = undefined;
    const msg: []const u8 = std.fmt.bufPrint(&stack_buf, fmt, args) catch {
        const heap_msg = std.fmt.allocPrint(std.heap.smp_allocator, fmt, args) catch return;
        defer std.heap.smp_allocator.free(heap_msg);
        switch (level) {
            .Debug => default().debug(heap_msg, &.{}),
            .Info => default().info(heap_msg, &.{}),
            .Warn => default().warn(heap_msg, &.{}),
            .Error => default().err(heap_msg, &.{}),
        }
        return;
    };
    switch (level) {
        .Debug => default().debug(msg, &.{}),
        .Info => default().info(msg, &.{}),
        .Warn => default().warn(msg, &.{}),
        .Error => default().err(msg, &.{}),
    }
}

pub fn debugf(comptime fmt: []const u8, args: anytype) void {
    logf(.Debug, fmt, args);
}

pub fn infof(comptime fmt: []const u8, args: anytype) void {
    logf(.Info, fmt, args);
}

pub fn warnf(comptime fmt: []const u8, args: anytype) void {
    logf(.Warn, fmt, args);
}

pub fn errf(comptime fmt: []const u8, args: anytype) void {
    logf(.Error, fmt, args);
}

var test_capture_buf: [4096]u8 = undefined;
var test_capture_len: usize = 0;

fn testCaptureWriter(bytes: []const u8) anyerror!usize {
    const remaining = test_capture_buf.len - test_capture_len;
    const copy_len = @min(bytes.len, remaining);
    @memcpy(test_capture_buf[test_capture_len .. test_capture_len + copy_len], bytes[0..copy_len]);
    test_capture_len += copy_len;
    return bytes.len;
}

/// Test the logging library
pub fn testLogger() !void {
    test_capture_len = 0;

    var text_handler = TextHandler.init(testCaptureWriter, .Debug);
    const handler = text_handler.handler();
    const logger = Logger.init(handler);

    logger.info("Server started", &.{
        Attr.string("port", "8080"),
        Attr.int("workers", 4),
    });

    logger.debug("Processing request", &.{
        Attr.string("method", "GET"),
        Attr.string("path", "/api/users"),
        Attr.uint("user_id", 12345),
    });

    logger.warn("High memory usage", &.{
        Attr.uint("used_mb", 850),
        Attr.uint("total_mb", 1024),
    });

    logger.err("Database connection failed", &.{
        Attr.string("error", "connection timeout"),
        Attr.duration("retry_after", 5000000000), // 5 seconds in nanoseconds
    });

    try std.testing.expect(test_capture_len > 0);
}

/// Simple debug writer for console output
pub fn debugWriter(bytes: []const u8) anyerror!usize {
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(runtime_io.io(), bytes);
    return bytes.len;
}

test "slog TextHandler and JSONHandler" {
    try testLogger();

    const text_output = test_capture_buf[0..test_capture_len];
    try std.testing.expect(std.mem.indexOf(u8, text_output, "[INFO] Server started port=\"8080\" workers=4") != null);

    test_capture_len = 0;
    var json_handler = JSONHandler.init(testCaptureWriter, .Info);
    const logger = Logger.init(json_handler.handler());
    logger.debug("ignored", &.{});
    logger.warn("quoted \"msg\"", &.{Attr.string("k", "v\\1")});

    const json_output = test_capture_buf[0..test_capture_len];
    try std.testing.expect(std.mem.indexOf(u8, json_output, "ignored") == null);
    try std.testing.expect(std.mem.indexOf(u8, json_output, "\"level\":\"WARN\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_output, "\"msg\":\"quoted \\\"msg\\\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_output, "\"k\":\"v\\\\1\"") != null);
}

test "slog default min level is Info and lock-free fast-path respects setMinLevel" {
    try std.testing.expect(!isEnabled(.Debug));
    try std.testing.expect(isEnabled(.Info));
    try std.testing.expect(isEnabled(.Warn));
    try std.testing.expect(isEnabled(.Error));

    setMinLevel(.Warn);
    defer setMinLevel(.Info);
    try std.testing.expect(!isEnabled(.Info));
    try std.testing.expect(isEnabled(.Warn));
    debug("should be dropped before locking", &.{});
    debugf("should not format {}", .{12345});
}

test "slog handles records larger than 2KB stack buffer" {
    var big_buf: [2600]u8 = undefined;
    @memset(&big_buf, 'a');

    test_capture_len = 0;
    var text_handler = TextHandler.init(testCaptureWriter, .Info);
    const logger = Logger.init(text_handler.handler());
    logger.info(&big_buf, &.{});
    try std.testing.expectEqual(@as(usize, test_capture_buf.len), test_capture_len);
}
