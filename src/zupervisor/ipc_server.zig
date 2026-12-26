// src/zupervisor/ipc_server.zig
/// Cross-platform IPC server for Zupervisor.
/// Listens on Unix domain socket (POSIX default: /tmp/zerver.sock) or
/// TCP loopback (Windows default: 127.0.0.1:9090) for length-prefixed JSON
/// requests from Zingest. Supports persistent pooled connections.

const std = @import("std");
const builtin = @import("builtin");
const zerver = @import("zerver");
const slog = zerver.slog;
const ipc_types = zerver.ipc_types;
const runtime_io = zerver.runtime_io;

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
/// Supports:
///   - "tcp://host:port"
///   - "unix:///path/to.sock"
///   - "/path/to.sock" or "./path.sock" (Unix socket)
///   - "127.0.0.1:9090" (TCP host:port)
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

/// IPC server that accepts connections from Zingest
pub const IPCServer = struct {
    allocator: std.mem.Allocator,
    socket_path: []const u8,
    server: ?std.Io.net.Server,
    handler: *const RequestHandler,
    running: std.atomic.Value(bool),
    in_accept_loop: std.atomic.Value(bool),
    active_connections: std.atomic.Value(usize),

    pub const RequestHandler = fn (
        allocator: std.mem.Allocator,
        request: *const ipc_types.IPCRequest,
    ) anyerror!ipc_types.IPCResponse;

    pub fn init(
        allocator: std.mem.Allocator,
        socket_path: []const u8,
        handler: *const RequestHandler,
    ) !IPCServer {
        return .{
            .allocator = allocator,
            .socket_path = try allocator.dupe(u8, socket_path),
            .server = null,
            .handler = handler,
            .running = std.atomic.Value(bool).init(false),
            .in_accept_loop = std.atomic.Value(bool).init(false),
            .active_connections = std.atomic.Value(usize).init(0),
        };
    }

    pub fn localPort(self: *const IPCServer) ?u16 {
        const srv = self.server orelse return null;
        return srv.socket.address.getPort();
    }

    pub fn waitForIdle(self: *const IPCServer) void {
        while (self.active_connections.load(.acquire) != 0) {
            runtime_io.sleepMs(1);
        }
    }

    pub fn deinit(self: *IPCServer) void {
        self.stop();
        self.allocator.free(self.socket_path);
    }

    pub fn start(self: *IPCServer) !void {
        const io = runtime_io.io();
        const endpoint = try parseEndpoint(self.socket_path);

        self.server = switch (endpoint) {
            .tcp => |tcp| blk: {
                const address = try std.Io.net.IpAddress.parse(tcp.host, tcp.port);
                break :blk try address.listen(io, .{ .reuse_address = true });
            },
            .unix => |path| blk: {
                deleteSocketFile(io, path);
                const address = try std.Io.net.UnixAddress.init(path);
                break :blk try address.listen(io, .{});
            },
        };

        self.running.store(true, .release);

        slog.info("IPC server listening", &.{
            slog.Attr.string("endpoint", self.socket_path),
        });
    }

    pub fn stop(self: *IPCServer) void {
        const was_running = self.running.swap(false, .acq_rel);
        const io = runtime_io.io();

        // Wake a blocked acceptLoop via self-connect instead of closing the
        // listening socket underneath it (on Windows, closing a socket during
        // netAcceptWindows triggers `.CANCELLED => unreachable` in stdlib).
        if (was_running and self.in_accept_loop.load(.acquire)) {
            if (self.server) |srv| {
                self.wakeAcceptLoop(io, srv.socket.address.getPort());
            }
            var waited_ms: u32 = 0;
            while (self.in_accept_loop.load(.acquire) and waited_ms < 2000) : (waited_ms += 1) {
                runtime_io.sleepMs(1);
            }
        }

        if (self.server) |*server| {
            server.deinit(io);
            self.server = null;
        }

        if (parseEndpoint(self.socket_path)) |endpoint| {
            switch (endpoint) {
                .unix => |path| deleteSocketFile(io, path),
                .tcp => {},
            }
        } else |_| {}
    }

    fn wakeAcceptLoop(self: *const IPCServer, io: std.Io, bound_port: u16) void {
        const endpoint = parseEndpoint(self.socket_path) catch return;
        const stream = switch (endpoint) {
            .tcp => |tcp| blk: {
                const wake_host = if (std.mem.eql(u8, tcp.host, "0.0.0.0"))
                    "127.0.0.1"
                else if (std.mem.eql(u8, tcp.host, "::"))
                    "::1"
                else
                    tcp.host;
                const addr = std.Io.net.IpAddress.parse(wake_host, bound_port) catch return;
                break :blk addr.connect(io, .{ .mode = .stream }) catch return;
            },
            .unix => |path| blk: {
                const addr = std.Io.net.UnixAddress.init(path) catch return;
                break :blk addr.connect(io) catch return;
            },
        };
        stream.close(io);
    }

    pub fn acceptLoop(self: *IPCServer) !void {
        var server = self.server orelse return error.ServerNotStarted;
        const io = runtime_io.io();

        self.in_accept_loop.store(true, .release);
        defer self.in_accept_loop.store(false, .release);

        while (self.running.load(.acquire)) {
            const stream = server.accept(io) catch |err| {
                if (!self.running.load(.acquire)) break;
                slog.err("Failed to accept connection", &.{
                    slog.Attr.string("error", @errorName(err)),
                });
                continue;
            };

            if (!self.running.load(.acquire)) {
                stream.close(io);
                break;
            }

            _ = self.active_connections.fetchAdd(1, .acq_rel);
            const thread = std.Thread.spawn(.{}, handleConnection, .{
                self.allocator,
                stream,
                self.handler,
                &self.active_connections,
            }) catch |err| {
                _ = self.active_connections.fetchSub(1, .acq_rel);
                slog.err("Failed to spawn handler thread", &.{
                    slog.Attr.string("error", @errorName(err)),
                });
                stream.close(io);
                continue;
            };
            thread.detach();
        }
    }

    fn deleteSocketFile(io: std.Io, path: []const u8) void {
        if (std.fs.path.isAbsolute(path)) {
            std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        } else {
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
        }
    }

    fn handleConnection(
        allocator: std.mem.Allocator,
        stream: std.Io.net.Stream,
        handler: *const RequestHandler,
        active_connections: *std.atomic.Value(usize),
    ) void {
        defer _ = active_connections.fetchSub(1, .acq_rel);
        const io = runtime_io.io();
        defer stream.close(io);

        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);

        // Serve multiple requests sequentially on the same pooled connection
        while (true) {
            handleSingleRequest(allocator, &reader.interface, &writer.interface, handler) catch |err| {
                if (err == error.EndOfStream) return;

                slog.err("IPC request handling failed", &.{
                    slog.Attr.string("error", @errorName(err)),
                });

                sendErrorResponse(&writer.interface, err) catch {};
                return;
            };
        }
    }

    fn handleSingleRequest(
        allocator: std.mem.Allocator,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        handler: *const RequestHandler,
    ) !void {
        // Read 4-byte big-endian request length
        var length_buf: [4]u8 = undefined;
        try reader.readSliceAll(&length_buf);
        const request_length = std.mem.readInt(u32, &length_buf, .big);

        if (request_length > MAX_IPC_MESSAGE_SIZE) {
            return error.RequestTooLarge;
        }

        // Read request payload
        const request_data = try allocator.alloc(u8, request_length);
        defer allocator.free(request_data);
        try reader.readSliceAll(request_data);

        // Deserialize request
        const request = try deserializeRequest(allocator, request_data);
        defer freeRequest(allocator, request);

        // Handle request
        const response = try handler(allocator, &request);
        defer freeResponse(allocator, response);

        // Serialize response
        const response_data = try serializeResponse(allocator, &response);
        defer allocator.free(response_data);

        // Send response length + payload
        var response_length_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &response_length_buf, @intCast(response_data.len), .big);

        try writer.writeAll(&response_length_buf);
        try writer.writeAll(response_data);
        try writer.flush();
    }

    fn deserializeRequest(
        allocator: std.mem.Allocator,
        data: []const u8,
    ) !ipc_types.IPCRequest {
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            data,
            .{},
        );
        defer parsed.deinit();

        const root = parsed.value.object;

        const path = try allocator.dupe(u8, root.get("path").?.string);
        errdefer allocator.free(path);
        const body = try allocator.dupe(u8, root.get("body").?.string);
        errdefer allocator.free(body);
        const remote_addr = try allocator.dupe(u8, root.get("remote_addr").?.string);
        errdefer allocator.free(remote_addr);

        const headers_array = root.get("headers").?.array;
        var headers = try allocator.alloc(ipc_types.Header, headers_array.items.len);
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

        return .{
            .request_id = @intCast(root.get("request_id").?.integer),
            .method = @fromBackingInt(@as(u8, @intCast(root.get("method").?.integer))),
            .path = path,
            .headers = headers,
            .body = body,
            .remote_addr = remote_addr,
            .timestamp_ns = root.get("timestamp_ns").?.integer,
        };
    }

    fn freeRequest(allocator: std.mem.Allocator, request: ipc_types.IPCRequest) void {
        allocator.free(request.path);
        allocator.free(request.body);
        allocator.free(request.remote_addr);

        for (request.headers) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }
        allocator.free(request.headers);
    }

    fn serializeResponse(
        allocator: std.mem.Allocator,
        response: *const ipc_types.IPCResponse,
    ) ![]const u8 {
        var out = std.Io.Writer.Allocating.init(allocator);
        errdefer out.deinit();
        const writer = &out.writer;

        try writer.writeAll("{");
        try writer.print("\"request_id\":{d},", .{response.request_id});
        try writer.print("\"status\":{d},", .{response.status});
        try writer.writeAll("\"headers\":[");

        for (response.headers, 0..) |header, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.writeAll("{\"name\":");
            try writeJsonString(writer, header.name);
            try writer.writeAll(",\"value\":");
            try writeJsonString(writer, header.value);
            try writer.writeAll("}");
        }

        try writer.writeAll("],\"body\":");
        try writeJsonString(writer, response.body);
        try writer.print(",\"processing_time_us\":{d}}}", .{response.processing_time_us});

        return try out.toOwnedSlice();
    }

    fn freeResponse(allocator: std.mem.Allocator, response: ipc_types.IPCResponse) void {
        for (response.headers) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }
        allocator.free(response.headers);
        allocator.free(response.body);
    }

    fn sendErrorResponse(writer: *std.Io.Writer, err: anyerror) !void {
        const error_msg = @errorName(err);
        var buf: [512]u8 = undefined;
        const json = try std.fmt.bufPrint(&buf,
            \\{{"request_id":0,"status":500,"headers":[{{"name":"Content-Type","value":"text/plain"}}],"body":"{s}","processing_time_us":0}}
        , .{error_msg});

        var length_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &length_buf, @intCast(json.len), .big);

        try writer.writeAll(&length_buf);
        try writer.writeAll(json);
        try writer.flush();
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
};
