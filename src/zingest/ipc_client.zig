// src/zingest/ipc_client.zig
/// Cross-platform IPC client for Zingest -> Zupervisor communication.
/// Supports Unix domain sockets (POSIX default: /tmp/zerver.sock) and
/// TCP loopback (Windows default: 127.0.0.1:9090) with persistent connection
/// reuse and automatic single retry on stale sockets.

const std = @import("std");
const builtin = @import("builtin");
const zerver = @import("zerver");
const slog = zerver.slog;
const runtime_io = zerver.runtime_io;

// Re-export shared IPC types
pub const HttpMethod = zerver.ipc_types.HttpMethod;
pub const Header = zerver.ipc_types.Header;
pub const IPCRequest = zerver.ipc_types.IPCRequest;
pub const IPCResponse = zerver.ipc_types.IPCResponse;
pub const IPCError = zerver.ipc_types.IPCError;
pub const ErrorCode = zerver.ipc_types.ErrorCode;

pub const MAX_IPC_MESSAGE_SIZE: usize = 16 * 1024 * 1024;

pub const Endpoint = union(enum) {
    tcp: struct {
        host: []const u8,
        port: u16,
    },
    unix: []const u8,
};

pub fn defaultEndpoint() []const u8 {
    return if (builtin.os.tag == .windows) "127.0.0.1:9090" else "/tmp/zerver.sock";
}

/// Parse an IPC address string into a TCP or Unix socket endpoint.
pub fn parseEndpoint(addr: []const u8) !Endpoint {
    if (std.mem.startsWith(u8, addr, "tcp://")) {
        return parseHostPort(addr["tcp://".len..]);
    }
    if (std.mem.startsWith(u8, addr, "unix://")) {
        return .{ .unix = addr["unix://".len..] };
    }
    if (std.mem.startsWith(u8, addr, "/") or std.mem.startsWith(u8, addr, "./")) {
        return .{ .unix = addr };
    }
    if (std.mem.lastIndexOfScalar(u8, addr, ':')) |_| {
        return parseHostPort(addr);
    }
    return .{ .unix = addr };
}

fn parseHostPort(host_port: []const u8) !Endpoint {
    const colon = std.mem.lastIndexOfScalar(u8, host_port, ':') orelse return error.InvalidEndpoint;
    const host = std.mem.trim(u8, host_port[0..colon], "[]");
    const port = try std.fmt.parseInt(u16, host_port[colon + 1 ..], 10);
    return .{ .tcp = .{ .host = host, .port = port } };
}

/// Single persistent IPC client connection with mutex serialization.
pub const IPCClient = struct {
    allocator: std.mem.Allocator,
    socket_path: []const u8,
    stream: ?std.Io.net.Stream,
    mutex: runtime_io.Mutex,

    pub fn init(allocator: std.mem.Allocator, socket_path: []const u8) !IPCClient {
        return .{
            .allocator = allocator,
            .socket_path = try allocator.dupe(u8, socket_path),
            .stream = null,
            .mutex = .{},
        };
    }

    pub fn deinit(self: *IPCClient) void {
        self.disconnect();
        self.allocator.free(self.socket_path);
    }

    fn connectLocked(self: *IPCClient) !void {
        if (self.stream != null) return;
        const io = runtime_io.io();
        const endpoint = try parseEndpoint(self.socket_path);

        const stream = switch (endpoint) {
            .tcp => |tcp| blk: {
                const address = try std.Io.net.IpAddress.parse(tcp.host, tcp.port);
                break :blk try address.connect(io, .{ .mode = .stream });
            },
            .unix => |path| blk: {
                const address = try std.Io.net.UnixAddress.init(path);
                break :blk try address.connect(io);
            },
        };

        self.stream = stream;
        slog.debug("IPC client connected", &.{
            slog.Attr.string("endpoint", self.socket_path),
        });
    }

    fn disconnectLocked(self: *IPCClient) void {
        if (self.stream) |stream| {
            stream.close(runtime_io.io());
            self.stream = null;
        }
    }

    pub fn connect(self: *IPCClient) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.connectLocked();
    }

    pub fn disconnect(self: *IPCClient) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.disconnectLocked();
    }

    /// Send a request over the pooled connection.
    /// Reuses the existing connection; on transport error, disconnects,
    /// reconnects, and retries exactly once.
    pub fn sendRequest(
        self: *IPCClient,
        allocator: std.mem.Allocator,
        request: *const IPCRequest,
    ) !IPCResponse {
        const request_json = try serializeRequest(allocator, request);
        defer allocator.free(request_json);

        self.mutex.lock();
        defer self.mutex.unlock();

        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            const reused = self.stream != null;
            if (!reused) {
                try self.connectLocked();
            }

            const stream = self.stream orelse return error.NotConnected;
            const response_data = exchange(allocator, stream, request_json) catch |err| {
                self.disconnectLocked();
                // Retry once if the failure happened on a reused (possibly stale) socket
                if (reused and attempt == 0 and isRetryableTransportError(err)) {
                    continue;
                }
                return err;
            };
            defer allocator.free(response_data);

            return try deserializeResponse(allocator, response_data);
        }
    }

    fn isRetryableTransportError(err: anyerror) bool {
        return switch (err) {
            error.ResponseTooLarge, error.OutOfMemory => false,
            else => true,
        };
    }

    fn exchange(
        allocator: std.mem.Allocator,
        stream: std.Io.net.Stream,
        request_json: []const u8,
    ) ![]u8 {
        const io = runtime_io.io();
        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);

        // Send 4-byte big-endian length prefix + payload
        var length_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &length_buf, @intCast(request_json.len), .big);

        try writer.interface.writeAll(&length_buf);
        try writer.interface.writeAll(request_json);
        try writer.interface.flush();

        // Read 4-byte big-endian response length
        var response_length_buf: [4]u8 = undefined;
        try reader.interface.readSliceAll(&response_length_buf);
        const response_length = std.mem.readInt(u32, &response_length_buf, .big);

        if (response_length > MAX_IPC_MESSAGE_SIZE) {
            return error.ResponseTooLarge;
        }

        // Read response payload
        const response_data = try allocator.alloc(u8, response_length);
        errdefer allocator.free(response_data);
        try reader.interface.readSliceAll(response_data);

        return response_data;
    }

    fn serializeRequest(
        allocator: std.mem.Allocator,
        request: *const IPCRequest,
    ) ![]const u8 {
        var out = std.Io.Writer.Allocating.init(allocator);
        errdefer out.deinit();
        const writer = &out.writer;

        try writer.writeAll("{");
        try writer.print("\"request_id\":{d},", .{request.request_id});
        try writer.print("\"method\":{d},", .{@backingInt(request.method)});
        try writer.writeAll("\"path\":");
        try writeJsonString(writer, request.path);
        try writer.writeAll(",\"headers\":[");

        for (request.headers, 0..) |header, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.writeAll("{\"name\":");
            try writeJsonString(writer, header.name);
            try writer.writeAll(",\"value\":");
            try writeJsonString(writer, header.value);
            try writer.writeAll("}");
        }

        try writer.writeAll("],\"body\":");
        try writeJsonString(writer, request.body);
        try writer.writeAll(",\"remote_addr\":");
        try writeJsonString(writer, request.remote_addr);
        try writer.print(",\"timestamp_ns\":{d}}}", .{request.timestamp_ns});

        return try out.toOwnedSlice();
    }

    fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
        try writer.writeByte('"');
        for (s) |c| {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                0x00...0x07, 0x0B, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{c}),
                else => try writer.writeByte(c),
            }
        }
        try writer.writeByte('"');
    }

    fn deserializeResponse(
        allocator: std.mem.Allocator,
        data: []const u8,
    ) !IPCResponse {
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            data,
            .{},
        );
        defer parsed.deinit();

        const root = parsed.value.object;

        const request_id: u128 = @intCast(root.get("request_id").?.integer);
        const status: u16 = @intCast(root.get("status").?.integer);
        const processing_time_us: u64 = @intCast(root.get("processing_time_us").?.integer);

        const headers_array = root.get("headers").?.array;
        var headers = try allocator.alloc(Header, headers_array.items.len);
        var built: usize = 0;
        errdefer {
            for (headers[0..built]) |header| {
                allocator.free(header.name);
                allocator.free(header.value);
            }
            allocator.free(headers);
        }

        for (headers_array.items, 0..) |header_obj, i| {
            const header = header_obj.object;
            const name = try allocator.dupe(u8, header.get("name").?.string);
            errdefer allocator.free(name);
            const value = try allocator.dupe(u8, header.get("value").?.string);
            headers[i] = .{ .name = name, .value = value };
            built += 1;
        }

        const body = try allocator.dupe(u8, root.get("body").?.string);

        return IPCResponse{
            .request_id = request_id,
            .status = status,
            .headers = headers,
            .body = body,
            .processing_time_us = processing_time_us,
        };
    }
};

/// Pool of persistent IPC client connections.
pub const IPCClientPool = struct {
    allocator: std.mem.Allocator,
    clients: []IPCClient,
    next_client: std.atomic.Value(usize),

    pub fn init(allocator: std.mem.Allocator, socket_path: []const u8, pool_size: usize) !IPCClientPool {
        const clients = try allocator.alloc(IPCClient, pool_size);
        errdefer allocator.free(clients);

        var initialized: usize = 0;
        errdefer {
            for (clients[0..initialized]) |*client| {
                client.deinit();
            }
        }

        for (clients) |*client| {
            client.* = try IPCClient.init(allocator, socket_path);
            initialized += 1;
        }

        slog.info("IPC client pool initialized", &.{
            slog.Attr.int("pool_size", @intCast(pool_size)),
            slog.Attr.string("endpoint", socket_path),
        });

        return .{
            .allocator = allocator,
            .clients = clients,
            .next_client = std.atomic.Value(usize).init(0),
        };
    }

    pub fn deinit(self: *IPCClientPool) void {
        for (self.clients) |*client| {
            client.deinit();
        }
        self.allocator.free(self.clients);
    }

    pub fn sendRequest(
        self: *IPCClientPool,
        allocator: std.mem.Allocator,
        request: *const IPCRequest,
    ) !IPCResponse {
        const client_index = self.next_client.fetchAdd(1, .monotonic) % self.clients.len;
        var client = &self.clients[client_index];
        return try client.sendRequest(allocator, request);
    }
};

// ============================================================================
// Tests
// ============================================================================

test "IPCClient - persistent connection reuse and JSON escaping loopback" {
    const testing = std.testing;
    const io = runtime_io.io();

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const ServerCtx = struct {
        listener: *std.Io.net.Server,
        requests_handled: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(ctx: *@This()) void {
            const s_io = runtime_io.io();
            const stream = ctx.listener.accept(s_io) catch {
                ctx.failed.store(true, .release);
                return;
            };
            defer stream.close(s_io);

            var rbuf: [8192]u8 = undefined;
            var wbuf: [8192]u8 = undefined;
            var reader = stream.reader(s_io, &rbuf);
            var writer = stream.writer(s_io, &wbuf);

            // Serve 2 requests over the single accepted connection
            var count: u32 = 0;
            while (count < 2) : (count += 1) {
                var len_buf: [4]u8 = undefined;
                reader.interface.readSliceAll(&len_buf) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                const req_len = std.mem.readInt(u32, &len_buf, .big);
                const req_buf = std.heap.page_allocator.alloc(u8, req_len) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                defer std.heap.page_allocator.free(req_buf);
                reader.interface.readSliceAll(req_buf) catch {
                    ctx.failed.store(true, .release);
                    return;
                };

                const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, req_buf, .{}) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                defer parsed.deinit();
                const root = parsed.value.object;

                const req_id: u64 = @intCast(root.get("request_id").?.integer);
                const body = root.get("body").?.string;
                const headers = root.get("headers").?.array.items;

                var out = std.Io.Writer.Allocating.init(std.heap.page_allocator);
                defer out.deinit();
                const jw = &out.writer;

                jw.print("{{\"request_id\":{d},\"status\":200,\"headers\":[", .{req_id}) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                for (headers, 0..) |h, i| {
                    if (i > 0) jw.writeAll(",") catch return;
                    jw.writeAll("{\"name\":") catch return;
                    IPCClient.writeJsonString(jw, h.object.get("name").?.string) catch return;
                    jw.writeAll(",\"value\":") catch return;
                    IPCClient.writeJsonString(jw, h.object.get("value").?.string) catch return;
                    jw.writeAll("}") catch return;
                }
                jw.writeAll("],\"body\":") catch return;
                IPCClient.writeJsonString(jw, body) catch return;
                jw.print(",\"processing_time_us\":{d}}}", .{count + 1}) catch return;

                const resp_bytes = out.written();
                var resp_len_buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &resp_len_buf, @intCast(resp_bytes.len), .big);
                writer.interface.writeAll(&resp_len_buf) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                writer.interface.writeAll(resp_bytes) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                writer.interface.flush() catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                _ = ctx.requests_handled.fetchAdd(1, .acq_rel);
            }
        }
    };

    var srv_ctx = ServerCtx{ .listener = &listener };
    const server_thread = try std.Thread.spawn(.{}, ServerCtx.run, .{&srv_ctx});

    var endpoint_buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "127.0.0.1:{d}", .{port});

    var client = try IPCClient.init(testing.allocator, endpoint);
    defer client.deinit();

    // Request 1: special characters requiring JSON escaping
    const special_val = "line1\n\"quoted\"\\slash\tend";
    const special_body = "{\"k\":\"v1\\n\\\"v2\\\"\\tend\"}";
    const req1 = IPCRequest{
        .request_id = 1,
        .method = .POST,
        .path = "/api/one",
        .headers = &.{.{ .name = "X-Escaped", .value = special_val }},
        .body = special_body,
        .remote_addr = "127.0.0.1",
        .timestamp_ns = 1000,
    };

    const resp1 = try client.sendRequest(testing.allocator, &req1);
    defer {
        for (resp1.headers) |h| {
            testing.allocator.free(h.name);
            testing.allocator.free(h.value);
        }
        testing.allocator.free(resp1.headers);
        testing.allocator.free(resp1.body);
    }

    try testing.expectEqual(@as(u128, 1), resp1.request_id);
    try testing.expectEqual(@as(u16, 200), resp1.status);
    try testing.expectEqualStrings("X-Escaped", resp1.headers[0].name);
    try testing.expectEqualStrings(special_val, resp1.headers[0].value);
    try testing.expectEqualStrings(special_body, resp1.body);
    try testing.expectEqual(@as(u64, 1), resp1.processing_time_us);

    // Request 2: reuses the exact same persistent TCP connection
    const req2 = IPCRequest{
        .request_id = 2,
        .method = .GET,
        .path = "/api/two",
        .headers = &.{.{ .name = "X-Seq", .value = "2" }},
        .body = "plain-body",
        .remote_addr = "127.0.0.1",
        .timestamp_ns = 2000,
    };

    const resp2 = try client.sendRequest(testing.allocator, &req2);
    defer {
        for (resp2.headers) |h| {
            testing.allocator.free(h.name);
            testing.allocator.free(h.value);
        }
        testing.allocator.free(resp2.headers);
        testing.allocator.free(resp2.body);
    }

    try testing.expectEqual(@as(u128, 2), resp2.request_id);
    try testing.expectEqual(@as(u16, 200), resp2.status);
    try testing.expectEqualStrings("2", resp2.headers[0].value);
    try testing.expectEqualStrings("plain-body", resp2.body);
    try testing.expectEqual(@as(u64, 2), resp2.processing_time_us);

    client.disconnect();
    server_thread.join();

    try testing.expect(!srv_ctx.failed.load(.acquire));
    try testing.expectEqual(@as(u32, 2), srv_ctx.requests_handled.load(.acquire));
}
