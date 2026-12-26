// src/zingest/main.zig
/// Zingest: HTTP Ingest Server (Zig Ingest)
/// Pure HTTP I/O layer that forwards requests to Zupervisor over Unix domain
/// sockets (POSIX) or TCP loopback (Windows).
/// Provides crash isolation - Zupervisor crashes don't bring down HTTP ingress.
///
/// Concurrency & Backpressure:
/// - Fixed bounded worker pool (no unbounded thread-per-connection spawning)
/// - Bounded ring queue capped at MAX_CONNECTIONS (256); returns 503 when full
/// - HTTP/1.1 keep-alive connection reuse with carry-over buffering

const std = @import("std");
const zerver = @import("zerver");
const slog = zerver.slog;
const runtime_io = zerver.runtime_io;
const ipc = @import("ipc_client.zig");

const DEFAULT_PORT: u16 = 8080;
const MAX_CONNECTIONS: usize = 256;
const DEFAULT_WORKER_COUNT: usize = 16;
const MAX_REQUEST_HEADERS_SIZE: usize = 64 * 1024;
const MAX_REQUEST_SIZE: usize = 16 * 1024 * 1024; // 16 MB

const ConnectionItem = struct {
    stream: std.Io.net.Stream,
    connection_id: u64,
};

/// Bounded ring-buffer queue feeding accepted connections to the fixed worker pool.
const ConnectionQueue = struct {
    mutex: runtime_io.Mutex = .{},
    not_empty: runtime_io.Condition = .{},
    items: [MAX_CONNECTIONS]ConnectionItem = undefined,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,
    closed: bool = false,

    /// Attempt to enqueue a connection without blocking.
    /// Returns false when the queue is full (caller should respond 503 and close).
    fn tryPush(self: *ConnectionQueue, item: ConnectionItem) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.closed or self.count >= self.items.len) return false;
        self.items[self.tail] = item;
        self.tail = (self.tail + 1) % self.items.len;
        self.count += 1;
        self.not_empty.signal();
        return true;
    }

    /// Block until a connection is available or the queue is closed.
    fn pop(self: *ConnectionQueue) ?ConnectionItem {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.count == 0 and !self.closed) {
            self.not_empty.wait(&self.mutex);
        }
        if (self.count == 0 and self.closed) return null;
        const item = self.items[self.head];
        self.head = (self.head + 1) % self.items.len;
        self.count -= 1;
        return item;
    }

    fn close(self: *ConnectionQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.closed = true;
        self.not_empty.broadcast();
    }
};

const WorkerContext = struct {
    allocator: std.mem.Allocator,
    queue: *ConnectionQueue,
    client_pool: *ipc.IPCClientPool,
    request_counter: *std.atomic.Value(u64),
    worker_id: usize,
};

pub fn main(init: std.process.Init) !void {
    runtime_io.setGlobalIo(init.io);
    const allocator = init.gpa;

    const port = getPort(init.environ_map);
    const worker_count = getWorkerCount(init.environ_map);
    const ipc_addr = try getIpcAddr(allocator, init.environ_map);
    defer allocator.free(ipc_addr);

    slog.info("Zingest starting", &.{
        slog.Attr.int("port", port),
        slog.Attr.int("workers", @intCast(worker_count)),
        slog.Attr.int("max_connections", @intCast(MAX_CONNECTIONS)),
        slog.Attr.string("ipc_addr", ipc_addr),
    });

    // Initialize IPC client pool
    var client_pool = try ipc.IPCClientPool.init(allocator, ipc_addr, 4);
    defer client_pool.deinit();

    // Initialize bounded connection queue and fixed worker pool
    var queue = ConnectionQueue{};
    var request_counter = std.atomic.Value(u64).init(0);

    const workers = try allocator.alloc(std.Thread, worker_count);
    defer allocator.free(workers);

    var spawned: usize = 0;
    errdefer {
        queue.close();
        for (workers[0..spawned]) |w| w.join();
    }

    for (workers, 0..) |*worker, i| {
        worker.* = try std.Thread.spawn(.{}, workerLoop, .{WorkerContext{
            .allocator = allocator,
            .queue = &queue,
            .client_pool = &client_pool,
            .request_counter = &request_counter,
            .worker_id = i,
        }});
        spawned += 1;
    }
    defer {
        queue.close();
        for (workers[0..spawned]) |w| w.join();
    }

    // Start HTTP server
    const address = try std.Io.net.IpAddress.parseIp4("0.0.0.0", port);
    var server = try address.listen(init.io, .{ .reuse_address = true });
    defer server.deinit(init.io);

    slog.info("HTTP server listening", &.{
        slog.Attr.string("address", "0.0.0.0"),
        slog.Attr.int("port", port),
    });

    // Accept loop (never spawns unbounded threads)
    var connection_counter: u64 = 0;
    while (true) {
        const stream = server.accept(init.io) catch |err| {
            slog.err("Failed to accept connection", &.{
                slog.Attr.string("error", @errorName(err)),
            });
            continue;
        };

        connection_counter += 1;

        if (!queue.tryPush(.{
            .stream = stream,
            .connection_id = connection_counter,
        })) {
            slog.warn("Connection queue full, rejecting with 503", &.{
                slog.Attr.int("max_connections", @intCast(MAX_CONNECTIONS)),
                slog.Attr.int("connection_id", @intCast(connection_counter)),
            });
            sendErrorResponse(init.io, stream, 503, "Service Unavailable", "Service Unavailable");
            stream.close(init.io);
        }
    }
}

fn workerLoop(ctx: WorkerContext) void {
    while (ctx.queue.pop()) |item| {
        handleConnection(
            ctx.allocator,
            item.stream,
            ctx.client_pool,
            ctx.request_counter,
            item.connection_id,
        );
    }
}

fn sendErrorResponse(
    io: std.Io,
    stream: std.Io.net.Stream,
    status: u16,
    reason: []const u8,
    body: []const u8,
) void {
    var write_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    writer.interface.print(
        "HTTP/1.1 {d} {s}\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ status, reason, body.len, body },
    ) catch return;
    writer.interface.flush() catch {};
}

/// Serve one or more HTTP requests over a single TCP connection using HTTP/1.1 keep-alive.
fn handleConnection(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    client_pool: *ipc.IPCClientPool,
    request_counter: *std.atomic.Value(u64),
    connection_id: u64,
) void {
    const io = runtime_io.io();
    defer stream.close(io);

    var read_buf: [8192]u8 = undefined;
    var write_buf: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);

    // Carry-over buffer preserves extra bytes read past a request boundary on keep-alive connections.
    var carry: std.ArrayList(u8) = .empty;
    defer carry.deinit(allocator);

    while (true) {
        const request_id = request_counter.fetchAdd(1, .monotonic) + 1;
        const keep_alive = handleSingleRequest(
            allocator,
            &reader.interface,
            &writer.interface,
            &carry,
            client_pool,
            request_id,
        ) catch |err| {
            if (err == error.ClientClosed) return;

            slog.err("Request handling failed", &.{
                slog.Attr.string("error", @errorName(err)),
                slog.Attr.int("connection_id", @intCast(connection_id)),
                slog.Attr.int("request_id", @intCast(request_id)),
            });

            switch (err) {
                error.HeadersTooLarge => sendErrorResponse(io, stream, 431, "Request Header Fields Too Large", "Headers Too Large"),
                error.PayloadTooLarge => sendErrorResponse(io, stream, 413, "Payload Too Large", "Payload Too Large"),
                error.InvalidRequest, error.UnsupportedMethod => sendErrorResponse(io, stream, 400, "Bad Request", "Bad Request"),
                else => sendErrorResponse(io, stream, 500, "Internal Server Error", "Internal Server Error"),
            }
            return;
        };

        if (!keep_alive) return;
    }
}

/// Read the full HTTP request headers (until "\r\n\r\n") and complete
/// Content-Length body dynamically without truncating at a fixed buffer size.
/// Any trailing bytes belonging to the next pipelined/keep-alive request are
/// saved back into `carry`.
fn readFullHttpRequest(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    carry: *std.ArrayList(u8),
) !struct { raw: []u8, header_end: usize, body: []const u8 } {
    var buf = try std.ArrayList(u8).initCapacity(allocator, @max(4096, carry.items.len));
    errdefer buf.deinit(allocator);

    if (carry.items.len > 0) {
        try buf.appendSlice(allocator, carry.items);
        carry.clearRetainingCapacity();
    }

    var chunk: [4096]u8 = undefined;
    var header_end: ?usize = if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |idx| idx + 4 else null;

    // 1. Read until end of headers ("\r\n\r\n")
    while (header_end == null) {
        const n = try reader.readSliceShort(&chunk);
        if (n == 0) {
            if (buf.items.len == 0) return error.ClientClosed;
            return error.InvalidRequest;
        }
        try buf.appendSlice(allocator, chunk[0..n]);
        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |idx| {
            header_end = idx + 4;
            break;
        }
        if (buf.items.len > MAX_REQUEST_HEADERS_SIZE) {
            return error.HeadersTooLarge;
        }
    }

    const body_start = header_end.?;

    // 2. Parse Content-Length header (case-insensitive)
    var content_length: usize = 0;
    var lines = std.mem.splitSequence(u8, buf.items[0 .. body_start - 2], "\r\n");
    _ = lines.next(); // skip request line
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            content_length = std.fmt.parseInt(usize, val, 10) catch return error.InvalidRequest;
            if (content_length > MAX_REQUEST_SIZE) {
                return error.PayloadTooLarge;
            }
            break;
        }
    }

    // 3. Read remaining body bytes if Content-Length exceeds what we already buffered
    const target_len = body_start + content_length;
    if (buf.items.len < target_len) {
        const remaining = target_len - buf.items.len;
        const old_len = buf.items.len;
        try buf.resize(allocator, target_len);
        reader.readSliceAll(buf.items[old_len .. old_len + remaining]) catch {
            return error.UnexpectedEOF;
        };
    } else if (buf.items.len > target_len) {
        // Save leftover bytes for the next request on this keep-alive connection.
        try carry.appendSlice(allocator, buf.items[target_len..]);
        try buf.resize(allocator, target_len);
    }

    const raw = try buf.toOwnedSlice(allocator);
    const body = raw[body_start .. body_start + content_length];

    return .{ .raw = raw, .header_end = body_start, .body = body };
}

fn containsConnectionToken(value: []const u8, token: []const u8) bool {
    var iter = std.mem.splitScalar(u8, value, ',');
    while (iter.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (std.ascii.eqlIgnoreCase(trimmed, token)) return true;
    }
    return false;
}

/// Process a single HTTP request and return true if the connection should remain open.
fn handleSingleRequest(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    carry: *std.ArrayList(u8),
    client_pool: *ipc.IPCClientPool,
    request_id: u64,
) !bool {
    const start_time: i64 = @intCast(runtime_io.nowNs());

    const parsed_req = try readFullHttpRequest(allocator, reader, carry);
    defer allocator.free(parsed_req.raw);

    const header_block = parsed_req.raw[0..parsed_req.header_end];

    // Parse HTTP request line
    const request_line_end = std.mem.indexOf(u8, header_block, "\r\n") orelse {
        return error.InvalidRequest;
    };
    const request_line = header_block[0..request_line_end];

    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method_str = parts.next() orelse return error.InvalidRequest;
    const path = parts.next() orelse return error.InvalidRequest;
    const version = parts.next() orelse "HTTP/1.1";
    const method = try parseMethod(method_str);

    // RFC 9112 §9.3: HTTP/1.1 defaults to persistent connections; HTTP/1.0 defaults to close.
    var keep_alive = !std.mem.eql(u8, version, "HTTP/1.0");

    // Parse headers
    var headers_list: std.ArrayList(ipc.Header) = .empty;
    defer {
        for (headers_list.items) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }
        headers_list.deinit(allocator);
    }

    var header_start = request_line_end + 2;
    while (header_start < header_block.len) {
        const line_end = std.mem.indexOfPos(u8, header_block, header_start, "\r\n") orelse break;
        const line = header_block[header_start..line_end];
        header_start = line_end + 2;

        if (line.len == 0) break;

        const colon_pos = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon_pos], " \t");
        const value = std.mem.trim(u8, line[colon_pos + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "Connection")) {
            if (containsConnectionToken(value, "close")) {
                keep_alive = false;
            } else if (containsConnectionToken(value, "keep-alive")) {
                keep_alive = true;
            }
        }

        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const value_copy = try allocator.dupe(u8, value);
        errdefer allocator.free(value_copy);
        try headers_list.append(allocator, .{
            .name = name_copy,
            .value = value_copy,
        });
    }

    const ipc_request = ipc.IPCRequest{
        .request_id = @intCast(request_id),
        .method = method,
        .path = path,
        .headers = headers_list.items,
        .body = parsed_req.body,
        .remote_addr = "127.0.0.1",
        .timestamp_ns = start_time,
    };

    slog.debug("Forwarding request to Zupervisor", &.{
        slog.Attr.int("request_id", @intCast(request_id)),
        slog.Attr.string("method", method_str),
        slog.Attr.string("path", path),
    });

    const ipc_response = try client_pool.sendRequest(allocator, &ipc_request);
    defer {
        for (ipc_response.headers) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }
        allocator.free(ipc_response.headers);
        allocator.free(ipc_response.body);
    }

    // Write HTTP response
    try writer.print("HTTP/1.1 {d} {s}\r\n", .{
        ipc_response.status,
        getStatusText(ipc_response.status),
    });

    for (ipc_response.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Connection")) {
            if (containsConnectionToken(header.value, "close")) {
                keep_alive = false;
            }
            continue;
        }
        if (std.ascii.eqlIgnoreCase(header.name, "Content-Length")) continue;
        try writer.print("{s}: {s}\r\n", .{ header.name, header.value });
    }

    try writer.print("Connection: {s}\r\n", .{if (keep_alive) "keep-alive" else "close"});
    try writer.print("Content-Length: {d}\r\n\r\n", .{ipc_response.body.len});
    try writer.writeAll(ipc_response.body);
    try writer.flush();

    const duration_us = @divTrunc(runtime_io.nowNs() - start_time, 1000);
    slog.info("Request completed", &.{
        slog.Attr.int("request_id", @intCast(request_id)),
        slog.Attr.int("status", @intCast(ipc_response.status)),
        slog.Attr.int("duration_us", @intCast(duration_us)),
    });

    return keep_alive;
}

fn parseMethod(method_str: []const u8) !ipc.HttpMethod {
    if (std.mem.eql(u8, method_str, "GET")) return .GET;
    if (std.mem.eql(u8, method_str, "POST")) return .POST;
    if (std.mem.eql(u8, method_str, "PUT")) return .PUT;
    if (std.mem.eql(u8, method_str, "PATCH")) return .PATCH;
    if (std.mem.eql(u8, method_str, "DELETE")) return .DELETE;
    if (std.mem.eql(u8, method_str, "HEAD")) return .HEAD;
    if (std.mem.eql(u8, method_str, "OPTIONS")) return .OPTIONS;
    return error.UnsupportedMethod;
}

fn getStatusText(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        else => "Unknown",
    };
}

fn getPort(environ_map: *std.process.Environ.Map) u16 {
    if (environ_map.get("PORT")) |port_str| {
        return std.fmt.parseInt(u16, port_str, 10) catch DEFAULT_PORT;
    }
    return DEFAULT_PORT;
}

fn getWorkerCount(environ_map: *std.process.Environ.Map) usize {
    if (environ_map.get("WORKER_COUNT")) |wc_str| {
        const parsed = std.fmt.parseInt(usize, wc_str, 10) catch DEFAULT_WORKER_COUNT;
        return std.math.clamp(parsed, 1, MAX_CONNECTIONS);
    }
    return DEFAULT_WORKER_COUNT;
}

fn getIpcAddr(allocator: std.mem.Allocator, environ_map: *std.process.Environ.Map) ![]const u8 {
    if (environ_map.get("ZERVER_IPC_ADDR")) |addr| {
        return try allocator.dupe(u8, addr);
    }
    if (environ_map.get("ZERVER_IPC_SOCKET")) |path| {
        return try allocator.dupe(u8, path);
    }
    return try allocator.dupe(u8, ipc.defaultEndpoint());
}
