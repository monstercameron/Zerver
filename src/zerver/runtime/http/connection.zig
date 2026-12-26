// src/zerver/runtime/http/connection.zig
/// Helpers for HTTP/1.1 connection persistence decisions (RFC 9112 Section 9).
const std = @import("std");

/// Determine if the connection should be kept alive based on the raw HTTP request.
/// Honors HTTP/1.0 (default close unless keep-alive token present) and HTTP/1.1
/// (default keep-alive unless any Connection header contains the "close" token).
pub fn shouldKeepAliveFromRaw(request_data: []const u8) bool {
    var lines = std.mem.splitSequence(u8, request_data, "\r\n");

    const request_line = lines.next() orelse return false;
    var is_http_10 = false;
    if (std.mem.lastIndexOfScalar(u8, request_line, ' ')) |space_idx| {
        const version = request_line[space_idx + 1 ..];
        if (std.mem.eql(u8, version, "HTTP/1.0")) {
            is_http_10 = true;
        }
    }

    var saw_keep_alive = false;
    while (lines.next()) |line| {
        if (line.len == 0) break;

        if (std.ascii.startsWithIgnoreCase(line, "connection:")) {
            const value = std.mem.trim(u8, line["connection:".len..], " \t");
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |token| {
                const trimmed = std.mem.trim(u8, token, " \t");
                if (trimmed.len == 0) continue;
                if (std.ascii.eqlIgnoreCase(trimmed, "close")) {
                    return false;
                }
                if (std.ascii.eqlIgnoreCase(trimmed, "keep-alive")) {
                    saw_keep_alive = true;
                }
            }
        }
    }

    return if (is_http_10) saw_keep_alive else true;
}

/// Determine if the connection should be kept alive from parsed Connection header values.
/// Any "close" token across repeated Connection headers wins (RFC 9112 Section 9.6).
pub fn shouldKeepAliveFromHeaders(headers: *const std.StringHashMap(std.ArrayList([]const u8))) bool {
    if (headers.get("connection")) |connection_values| {
        for (connection_values.items) |value| {
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |token| {
                const trimmed = std.mem.trim(u8, token, " \t");
                if (std.ascii.eqlIgnoreCase(trimmed, "close")) {
                    return false;
                }
            }
        }
    }

    // Persistent by default for HTTP/1.1 (RFC 9112 Section 9.3)
    return true;
}
