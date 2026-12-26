// src/zerver/runtime/http/response/writer.zig
/// HTTP response writing utilities.
const std = @import("std");
const slog = @import("../../../observability/slog.zig");
const runtime_io = @import("../../io.zig");

/// Send an HTTP response over a `std.Io.net.Stream`.
/// Ensures errors are logged and propagated back to callers.
pub fn sendResponse(
    stream: std.Io.net.Stream,
    response: []const u8,
) !void {
    const io = runtime_io.io();
    var write_buf: [4096]u8 = undefined;
    var stream_writer = stream.writer(io, &write_buf);
    stream_writer.interface.writeAll(response) catch |err| {
        const detail = stream_writer.err;
        slog.err("Response write error", &.{
            slog.Attr.string("error", if (detail) |d| @errorName(d) else @errorName(err)),
        });
        return if (detail) |d| d else err;
    };
    stream_writer.interface.flush() catch |err| {
        const detail = stream_writer.err;
        slog.err("Response flush error", &.{
            slog.Attr.string("error", if (detail) |d| @errorName(d) else @errorName(err)),
        });
        return if (detail) |d| d else err;
    };
}

/// Send a streaming HTTP response (for SSE and other streaming use cases).
/// Sends headers immediately; streaming body writes can follow via the stream.
pub fn sendStreamingResponse(
    stream: std.Io.net.Stream,
    headers: []const u8,
    writer: *const fn (*anyopaque, []const u8) anyerror!void,
    context: *anyopaque,
) !void {
    try sendResponse(stream, headers);
    _ = writer;
    _ = context;
}

/// Send a plain-text error response with the provided status and message.
pub fn sendErrorResponse(
    stream: std.Io.net.Stream,
    status: []const u8,
    message: []const u8,
) !void {
    var buf: [4096]u8 = undefined;
    const response = try std.fmt.bufPrint(&buf, "HTTP/1.1 {s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{
        status,
        message.len,
        message,
    });
    try sendResponse(stream, response);
}
