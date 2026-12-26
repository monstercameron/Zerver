// src/zerver/runtime/http/request_reader.zig
/// HTTP request reading utilities with cross-platform timeout handling.
/// Reads in 4096-byte chunks with incremental header-terminator scanning and
/// configurable header/body size limits (mapped to 431/413 in Server).
const std = @import("std");
const builtin = @import("builtin");
const runtime_io = @import("../io.zig");

pub const default_max_header_bytes: usize = 8192;
pub const default_max_body_bytes: usize = 1024 * 1024;
const read_chunk_size: usize = 4096;

/// Check if a string contains CTL characters (control characters 0x00-0x1F, 0x7F).
/// Per RFC 9110 Section 5.5, these must be rejected in header field values.
fn containsCtlCharacters(value: []const u8) bool {
    for (value) |byte| {
        if (byte <= 0x1F or byte == 0x7F) {
            return true;
        }
    }
    return false;
}

const default_poll_slice_ms: i64 = 100;

/// Read an HTTP request from a connection with timeout and default size limits.
pub fn readRequestWithTimeout(
    stream: std.Io.net.Stream,
    allocator: std.mem.Allocator,
    timeout_ms: u32,
) ![]u8 {
    return readRequestWithLimitsAndStop(
        stream,
        allocator,
        timeout_ms,
        default_max_header_bytes,
        default_max_body_bytes,
        null,
    );
}

/// Read an HTTP request from a connection with timeout and explicit header/body limits.
/// Returns `error.HeaderFieldsTooLarge` when the header section exceeds `max_header_bytes`
/// and `error.PayloadTooLarge` when Content-Length or chunked body exceeds `max_body_bytes`.
pub fn readRequestWithLimits(
    stream: std.Io.net.Stream,
    allocator: std.mem.Allocator,
    timeout_ms: u32,
    max_header_bytes: usize,
    max_body_bytes: usize,
) ![]u8 {
    return readRequestWithLimitsAndStop(
        stream,
        allocator,
        timeout_ms,
        max_header_bytes,
        max_body_bytes,
        null,
    );
}

/// Read an HTTP request with enforced socket read timeouts and optional cooperative shutdown flag.
/// When `running` becomes `false`, waiting reads exit promptly with `error.ConnectionClosed`.
pub fn readRequestWithLimitsAndStop(
    stream: std.Io.net.Stream,
    allocator: std.mem.Allocator,
    timeout_ms: u32,
    max_header_bytes: usize,
    max_body_bytes: usize,
    running: ?*const std.atomic.Value(bool),
) ![]u8 {
    const initial_cap = @min(@max(max_header_bytes, 1024), 4096);
    var req_buf = try std.ArrayList(u8).initCapacity(allocator, initial_cap);
    errdefer req_buf.deinit(allocator);

    var read_buf: [read_chunk_size]u8 = undefined;
    const start_time = runtime_io.nowMs();

    // Phase 1: Read headers in 4096-byte chunks, scanning incrementally for "\r\n\r\n".
    var headers_end: ?usize = null;
    var scan_pos: usize = 0;

    while (headers_end == null) {
        const bytes_read = readWithTimeout(stream, read_buf[0..], timeout_ms, start_time, running) catch |err| {
            return err;
        };

        if (bytes_read == 0) {
            if (req_buf.items.len == 0) {
                return error.ConnectionClosed;
            }
            return error.InvalidRequest;
        }

        try req_buf.appendSlice(allocator, read_buf[0..bytes_read]);

        const search_from = if (scan_pos >= 3) scan_pos - 3 else 0;
        if (std.mem.indexOfPos(u8, req_buf.items, search_from, "\r\n\r\n")) |idx| {
            if (idx > max_header_bytes) {
                return error.HeaderFieldsTooLarge;
            }
            headers_end = idx;
            break;
        }

        scan_pos = req_buf.items.len;
        if (req_buf.items.len > max_header_bytes) {
            return error.HeaderFieldsTooLarge;
        }
    }

    const hdr_end = headers_end orelse return error.InvalidRequest;
    const header_section = req_buf.items[0..hdr_end];
    const body_start = hdr_end + 4;

    // Phase 2: Inspect headers for CTL validation, Content-Length, and Transfer-Encoding.
    var content_length: ?usize = null;
    var has_chunked_encoding = false;

    var header_lines = std.mem.splitSequence(u8, header_section, "\r\n");
    _ = header_lines.next(); // Skip request line

    while (header_lines.next()) |line| {
        if (line.len == 0) break;

        if (std.mem.indexOfScalar(u8, line, ':')) |colon_idx| {
            const header_name = std.mem.trim(u8, line[0..colon_idx], " \t");
            const header_value = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");

            // RFC 9110 Section 5.5: Reject CTL characters in field values to prevent smuggling.
            if (containsCtlCharacters(header_value)) {
                return error.InvalidRequest;
            }

            if (std.ascii.eqlIgnoreCase(header_name, "content-length")) {
                if (std.fmt.parseInt(usize, header_value, 10)) |parsed_cl| {
                    if (parsed_cl > max_body_bytes) {
                        return error.PayloadTooLarge;
                    }
                    content_length = parsed_cl;
                } else |err| {
                    if (err == error.Overflow) {
                        return error.PayloadTooLarge;
                    }
                    // Invalid syntax is validated and mapped to 400 in Server.parseRequest.
                }
            } else if (std.ascii.eqlIgnoreCase(header_name, "transfer-encoding")) {
                var encodings = std.mem.splitScalar(u8, header_value, ',');
                while (encodings.next()) |encoding| {
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, encoding, " \t"), "chunked")) {
                        has_chunked_encoding = true;
                        break;
                    }
                }
            }
        }
    }

    // Phase 3: Read body if expected.
    if (has_chunked_encoding) {
        try readChunkedBody(&req_buf, body_start, stream, allocator, timeout_ms, start_time, max_body_bytes, running);
    } else if (content_length) |cl| {
        if (cl > max_body_bytes) {
            return error.PayloadTooLarge;
        }
        try readContentLengthBody(&req_buf, body_start, stream, allocator, cl, timeout_ms, start_time, running);
    }

    return req_buf.items;
}

fn readChunkedBody(
    req_buf: *std.ArrayList(u8),
    body_start: usize,
    stream: std.Io.net.Stream,
    allocator: std.mem.Allocator,
    timeout_ms: u32,
    start_time: i64,
    max_body_bytes: usize,
    running: ?*const std.atomic.Value(bool),
) !void {
    var read_buf: [read_chunk_size]u8 = undefined;
    var chunk_start = body_start;
    var decoded_total: usize = 0;

    while (true) {
        const now = runtime_io.nowMs();
        if (now - start_time > timeout_ms) {
            return error.Timeout;
        }

        const line_end = while (true) {
            if (std.mem.indexOfPos(u8, req_buf.items, chunk_start, "\r\n")) |idx| {
                break idx;
            }
            if (req_buf.items.len - body_start > max_body_bytes + 65536) {
                return error.PayloadTooLarge;
            }
            const bytes_read = try readWithTimeout(stream, &read_buf, timeout_ms, start_time, running);
            if (bytes_read == 0) return error.ConnectionClosed;
            try req_buf.appendSlice(allocator, read_buf[0..bytes_read]);
        };

        const chunk_line = req_buf.items[chunk_start..line_end];
        const size_end = std.mem.indexOfScalar(u8, chunk_line, ';') orelse chunk_line.len;
        const size_str = std.mem.trim(u8, chunk_line[0..size_end], " \t");
        if (size_str.len == 0) {
            return error.InvalidChunkedEncoding;
        }
        const chunk_size = std.fmt.parseInt(usize, size_str, 16) catch |err| {
            if (err == error.Overflow) return error.PayloadTooLarge;
            return error.InvalidChunkedEncoding;
        };

        if (chunk_size == 0) {
            const trailer_start = line_end + 2;
            while (true) {
                const rem = req_buf.items[trailer_start..];
                if (std.mem.startsWith(u8, rem, "\r\n")) break;
                if (std.mem.indexOf(u8, rem, "\r\n\r\n") != null) break;
                if (req_buf.items.len - body_start > max_body_bytes + 65536) {
                    return error.PayloadTooLarge;
                }
                const bytes_read = try readWithTimeout(stream, &read_buf, timeout_ms, start_time, running);
                if (bytes_read == 0) return error.ConnectionClosed;
                try req_buf.appendSlice(allocator, read_buf[0..bytes_read]);
            }
            break;
        }

        const next_decoded = std.math.add(usize, decoded_total, chunk_size) catch return error.PayloadTooLarge;
        if (next_decoded > max_body_bytes) {
            return error.PayloadTooLarge;
        }
        decoded_total = next_decoded;

        const chunk_data_start = line_end + 2;
        const expected_crlf_pos = std.math.add(usize, chunk_data_start, chunk_size) catch return error.PayloadTooLarge;
        const needed_total = std.math.add(usize, expected_crlf_pos, 2) catch return error.PayloadTooLarge;

        if (needed_total > req_buf.items.len) {
            try req_buf.ensureUnusedCapacity(allocator, needed_total - req_buf.items.len);
        }

        while (req_buf.items.len < needed_total) {
            const bytes_read = try readWithTimeout(stream, &read_buf, timeout_ms, start_time, running);
            if (bytes_read == 0) return error.ConnectionClosed;
            try req_buf.appendSlice(allocator, read_buf[0..bytes_read]);
        }

        if (!std.mem.eql(u8, req_buf.items[expected_crlf_pos..needed_total], "\r\n")) {
            return error.InvalidChunkedEncoding;
        }

        chunk_start = needed_total;
    }
}

fn readContentLengthBody(
    req_buf: *std.ArrayList(u8),
    body_start: usize,
    stream: std.Io.net.Stream,
    allocator: std.mem.Allocator,
    content_length: usize,
    timeout_ms: u32,
    start_time: i64,
    running: ?*const std.atomic.Value(bool),
) !void {
    const current_body_len = req_buf.items.len - body_start;
    if (current_body_len >= content_length) {
        return;
    }

    const remaining = content_length - current_body_len;
    try req_buf.ensureUnusedCapacity(allocator, remaining);

    var read_buf: [read_chunk_size]u8 = undefined;
    var total_read: usize = 0;

    while (total_read < remaining) {
        const to_read = @min(read_buf.len, remaining - total_read);
        const bytes_read = try readWithTimeout(stream, read_buf[0..to_read], timeout_ms, start_time, running);
        if (bytes_read == 0) return error.ConnectionClosed;
        req_buf.appendSliceAssumeCapacity(read_buf[0..bytes_read]);
        total_read += bytes_read;
    }
}

const WaitResult = enum { ready, timed_out, closed };

fn waitReadable(stream: std.Io.net.Stream, wait_ms: i64) WaitResult {
    if (builtin.os.tag == .windows) {
        // Zig 0.17.1 Windows sockets are raw NT AFD handles; delegate directly to `stream.reader`.
        // TODO: enforce per-slice Windows AFD read timeouts via a multi-threaded `std.Io.Threaded` or `IOCTL.AFD.SOCKOPT`.
        return .ready;
    } else {
        var fds = [_]std.posix.pollfd{.{
            .fd = stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const rc = std.posix.poll(&fds, @intCast(@min(wait_ms, std.math.maxInt(i32)))) catch return .closed;
        if (rc == 0) return .timed_out;
        if (rc > 0) return .ready;
        return .closed;
    }
}

fn readWithTimeout(
    stream: std.Io.net.Stream,
    buffer: []u8,
    timeout_ms: u32,
    start_time: i64,
    running: ?*const std.atomic.Value(bool),
) !usize {
    const io = runtime_io.io();
    const budget_ms: i64 = @intCast(timeout_ms);

    while (true) {
        if (running) |flag| {
            if (!flag.load(.acquire)) return error.ConnectionClosed;
        }

        const elapsed = runtime_io.nowMs() - start_time;
        if (elapsed >= budget_ms) {
            return error.Timeout;
        }

        const remaining_ms = budget_ms - elapsed;
        const slice_ms: i64 = if (running != null)
            @min(remaining_ms, default_poll_slice_ms)
        else
            remaining_ms;
        const wait_ms: i64 = @max(slice_ms, 1);

        switch (waitReadable(stream, wait_ms)) {
            .timed_out => continue,
            .closed => return error.ConnectionClosed,
            .ready => {},
        }

        var reader = stream.reader(io, &.{});
        var vecs = [_][]u8{buffer};
        return reader.interface.readVec(&vecs) catch |err| switch (err) {
            error.EndOfStream => return 0,
            error.ReadFailed => {
                if (reader.err) |re| {
                    if (re == error.Timeout) return error.Timeout;
                }
                return error.ConnectionClosed;
            },
        };
    }
}
