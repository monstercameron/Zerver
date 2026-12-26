// src/zerver/runtime/http/response/formatter.zig
/// Render complete HTTP/1.1 responses from the internal Response type.
/// Caches the 29-byte RFC 9110 Date header per second to avoid per-request
/// calendar math and heap allocation.
const std = @import("std");
const types = @import("../../../core/types.zig");
const runtime_io = @import("../../io.zig");

const day_names = [_][3]u8{
    "Sun".*, "Mon".*, "Tue".*, "Wed".*, "Thu".*, "Fri".*, "Sat".*,
};
const month_names = [_][3]u8{
    "Jan".*, "Feb".*, "Mar".*, "Apr".*, "May".*, "Jun".*,
    "Jul".*, "Aug".*, "Sep".*, "Oct".*, "Nov".*, "Dec".*,
};

var date_cache_sec = std.atomic.Value(i64).init(-1);
var date_cache_mutex: runtime_io.Mutex = .{};
var date_cache_buf: [29]u8 = undefined;

pub const CorrelationHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const FormatOptions = struct {
    is_head: bool = false,
    keep_alive: bool = true,
    trace_header: []const u8 = "",
    correlation_header: ?CorrelationHeader = null,
};

/// Format the response line, headers, and optional body into a single buffer.
pub fn formatResponse(
    arena: std.mem.Allocator,
    response: types.Response,
    options: FormatOptions,
) ![]const u8 {
    var buf = try std.Io.Writer.Allocating.initCapacity(arena, 512);
    const w = &buf.writer;

    const status = response.status;
    try w.writeAll("HTTP/1.1 ");
    try w.print("{d}", .{status});
    try w.writeByte(' ');
    try w.writeAll(statusText(status));
    try w.writeAll("\r\n");

    const send_date = !((status >= 100 and status < 200) or status == 204 or status == 304);
    if (send_date and !headerExists(response.headers, "Date")) {
        var date_buf: [29]u8 = undefined;
        const date_str = getCachedHttpDate(runtime_io.nowSec(), &date_buf);
        try w.writeAll("Date: ");
        try w.writeAll(date_str);
        try w.writeAll("\r\n");
    }

    if (!headerExists(response.headers, "Server")) {
        try w.writeAll("Server: Zerver/1.0\r\n");
    }

    if (options.keep_alive) {
        try w.writeAll("Connection: keep-alive\r\n");
    } else {
        try w.writeAll("Connection: close\r\n");
    }

    if (options.trace_header.len > 0) {
        try w.writeAll("X-Zerver-Trace: ");
        try w.writeAll(options.trace_header);
        try w.writeAll("\r\n");
    }

    if (options.correlation_header) |corr| {
        if (corr.name.len != 0 and corr.value.len != 0 and !headerExists(response.headers, corr.name)) {
            try w.writeAll(corr.name);
            try w.writeAll(": ");
            try w.writeAll(corr.value);
            try w.writeAll("\r\n");
        }
    }

    if (!headerExists(response.headers, "Content-Language")) {
        try w.writeAll("Content-Language: en\r\n");
    }

    if (!headerExists(response.headers, "Vary")) {
        try w.writeAll("Vary: Accept, Accept-Encoding, Accept-Charset, Accept-Language\r\n");
    }

    for (response.headers) |header| {
        if (!send_date and std.ascii.eqlIgnoreCase(header.name, "date")) continue;
        try w.writeAll(header.name);
        try w.writeAll(": ");
        try w.writeAll(header.value);
        try w.writeAll("\r\n");
    }

    switch (response.body) {
        .complete => |body| {
            const is_sse = status == 200 and blk: {
                for (response.headers) |header| {
                    if (std.ascii.eqlIgnoreCase(header.name, "content-type") and
                        std.mem.eql(u8, header.value, "text/event-stream"))
                    {
                        break :blk true;
                    }
                }
                break :blk false;
            };

            if (!is_sse and !headerExists(response.headers, "Content-Length")) {
                try w.print("Content-Length: {d}\r\n", .{body.len});
            }

            try w.writeAll("\r\n");

            if (!options.is_head) {
                try w.writeAll(body);
            }
        },
        .streaming => {
            try w.writeAll("\r\n");
        },
    }

    return buf.written();
}

fn statusText(status: u16) []const u8 {
    return switch (status) {
        100 => "Continue",
        101 => "Switching Protocols",
        102 => "Processing",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        203 => "Non-Authoritative Information",
        204 => "No Content",
        205 => "Reset Content",
        206 => "Partial Content",
        207 => "Multi-Status",
        208 => "Already Reported",
        226 => "IM Used",
        300 => "Multiple Choices",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        305 => "Use Proxy",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        402 => "Payment Required",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        406 => "Not Acceptable",
        407 => "Proxy Authentication Required",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        412 => "Precondition Failed",
        413 => "Payload Too Large",
        414 => "URI Too Long",
        415 => "Unsupported Media Type",
        416 => "Range Not Satisfiable",
        417 => "Expectation Failed",
        418 => "I'm a teapot",
        421 => "Misdirected Request",
        422 => "Unprocessable Entity",
        423 => "Locked",
        424 => "Failed Dependency",
        425 => "Too Early",
        426 => "Upgrade Required",
        428 => "Precondition Required",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        451 => "Unavailable For Legal Reasons",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
        506 => "Variant Also Negotiates",
        507 => "Insufficient Storage",
        508 => "Loop Detected",
        510 => "Not Extended",
        511 => "Network Authentication Required",
        else => "OK",
    };
}

/// Write an RFC 9110 IMF-fixdate (exactly 29 bytes) into `out` with zero allocation.
pub fn writeHttpDate(out: *[29]u8, timestamp: i64) void {
    const ts: u64 = if (timestamp < 0) 0 else @intCast(timestamp);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = ts };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const calendar = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();

    const weekday_index: usize = @intCast(@mod(epoch_day.day + 4, 7));
    const month_index: usize = @as(usize, calendar.month.numeric()) - 1;
    const day: u8 = calendar.day_index + 1;
    const year: u16 = year_day.year;
    const hour: u8 = day_seconds.getHoursIntoDay();
    const minute: u8 = day_seconds.getMinutesIntoHour();
    const second: u8 = day_seconds.getSecondsIntoMinute();

    // Format: "Sun, 06 Nov 1994 08:49:37 GMT" (29 bytes)
    @memcpy(out[0..3], &day_names[weekday_index]);
    out[3] = ',';
    out[4] = ' ';
    out[5] = '0' + (day / 10);
    out[6] = '0' + (day % 10);
    out[7] = ' ';
    @memcpy(out[8..11], &month_names[month_index]);
    out[11] = ' ';
    out[12] = '0' + @as(u8, @intCast((year / 1000) % 10));
    out[13] = '0' + @as(u8, @intCast((year / 100) % 10));
    out[14] = '0' + @as(u8, @intCast((year / 10) % 10));
    out[15] = '0' + @as(u8, @intCast(year % 10));
    out[16] = ' ';
    out[17] = '0' + (hour / 10);
    out[18] = '0' + (hour % 10);
    out[19] = ':';
    out[20] = '0' + (minute / 10);
    out[21] = '0' + (minute % 10);
    out[22] = ':';
    out[23] = '0' + (second / 10);
    out[24] = '0' + (second % 10);
    @memcpy(out[25..29], " GMT");
}

/// Return the cached 29-byte RFC 9110 Date header for `timestamp` (second precision).
/// Copies into caller-provided `out` under a brief lock so concurrent workers never observe torn reads.
pub fn getCachedHttpDate(timestamp: i64, out: *[29]u8) []const u8 {
    const ts: i64 = if (timestamp < 0) 0 else timestamp;
    date_cache_mutex.lock();
    defer date_cache_mutex.unlock();
    if (date_cache_sec.load(.monotonic) != ts) {
        writeHttpDate(&date_cache_buf, ts);
        date_cache_sec.store(ts, .monotonic);
    }
    @memcpy(out, &date_cache_buf);
    return out[0..29];
}

pub fn formatHttpDate(arena: std.mem.Allocator, timestamp: i64) ![]const u8 {
    std.debug.assert(timestamp >= 0);
    const buf = try arena.alloc(u8, 29);
    writeHttpDate(buf[0..29], timestamp);
    return buf;
}

fn headerExists(headers: []const types.Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) {
            return true;
        }
    }
    return false;
}
