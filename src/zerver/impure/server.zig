// src/zerver/impure/server.zig
/// Server: concurrent HTTP/1.1 listener, routing, request parsing, and pipeline execution.
const std = @import("std");
const types = @import("../core/types.zig");
const ctx_module = @import("../core/ctx.zig");
const router_module = @import("../routes/router.zig");
const executor_module = @import("executor.zig");
const tracer_module = @import("../observability/tracer.zig");
const slog = @import("../observability/slog.zig");
const http_status = @import("../core/http_status.zig").HttpStatus;
const telemetry = @import("../observability/telemetry.zig");
const correlation = @import("../observability/correlation.zig");
const net_handler = @import("../runtime/handler.zig");
const http_headers = @import("../runtime/http/headers.zig");
const http_request_reader = @import("../runtime/http/request_reader.zig");
const response_sse = @import("../runtime/http/response/sse.zig");
const response_formatter = @import("../runtime/http/response/formatter.zig");
const runtime_io = @import("../runtime/io.zig");

const default_content_type = "text/plain; charset=utf-8";

pub const Address = struct {
    ip: [4]u8,
    port: u16,
};

pub const TraceMode = enum {
    off,
    auto,
    always,
};

pub const Config = struct {
    addr: Address,
    on_error: *const fn (*ctx_module.CtxBase) anyerror!types.Decision,
    debug: bool = false,
    /// Per-request tracing mode:
    /// - `.off`: never create a Tracer or emit `X-Zerver-Trace`
    /// - `.auto`: enable when `debug == true` or request includes `X-Zerver-Trace: 1`
    /// - `.always`: always record the in-memory X-ray timeline for every request
    trace_mode: TraceMode = .auto,
    /// Control whether `X-Zerver-Trace` JSON is serialized into HTTP response headers:
    /// - `null` (default): emit when `debug == true` or request includes `X-Zerver-Trace: 1`
    /// - `true`: always serialize `X-Zerver-Trace` when tracing is enabled
    /// - `false`: keep full in-memory X-ray timeline (`ctx.formatTimeline`, OTEL) without header JSON overhead
    emit_trace_header: ?bool = null,
    telemetry: telemetry.RequestTelemetryOptions = .{},
    /// Allowed Content-Type media types for incoming requests (null = standard web/API defaults + `+json`).
    allowed_content_types: ?[]const []const u8 = null,
    /// Allowed Accept media types for content negotiation (null = text/plain for RFC 9110 default).
    allowed_accept_types: ?[]const []const u8 = null,
    /// Maximum number of active + queued accepted connections before returning 503 Service Unavailable.
    max_connections: usize = 256,
    /// Number of worker threads (0 = auto min(cpu_count, 16), min 2).
    worker_count: usize = 0,
    /// Idle keep-alive timeout in milliseconds between requests on a persistent connection.
    keep_alive_timeout_ms: u32 = 15_000,
    /// Maximum allowed HTTP request header section size in bytes (mapped to 431).
    max_header_bytes: usize = 8192,
    /// Maximum allowed HTTP request body size in bytes (mapped to 413).
    max_body_bytes: usize = 1024 * 1024,
};

const CorrelationContext = correlation.CorrelationContext;

/// Flow stores slug and spec.
const Flow = struct {
    slug: []const u8,
    spec: types.FlowSpec,
};

/// Parsed HTTP request referencing slices backed by `request_text` or `arena`.
pub const ParsedRequest = struct {
    method: types.Method,
    path: []const u8,
    headers: std.StringHashMap(std.ArrayList([]const u8)),
    query: std.StringHashMap([]const u8),
    body: []const u8,
    keep_alive: bool = true,
};

/// Response result that can be either complete or streaming.
pub const ResponseResult = union(enum) {
    complete: []const u8,
    streaming: StreamingResponse,
};

/// Streaming response for SSE and other use cases.
pub const StreamingResponse = struct {
    headers: []const u8,
    writer: *const fn (*anyopaque, []const u8) anyerror!void,
    context: *anyopaque,
};

const HandledRequest = struct {
    result: ResponseResult,
    keep_alive: bool,
};

/// Bounded ring queue of accepted TCP streams shared between the accept thread
/// and the fixed worker pool.
const ConnectionQueue = struct {
    items: []std.Io.net.Stream,
    max_total: usize,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,
    active_connections: usize = 0,
    closed: bool = false,
    mutex: runtime_io.Mutex = .{},
    not_empty: runtime_io.Condition = .{},

    fn init(allocator: std.mem.Allocator, max_connections: usize) !ConnectionQueue {
        const cap = @max(max_connections, 1);
        const items = try allocator.alloc(std.Io.net.Stream, cap);
        return .{
            .items = items,
            .max_total = cap,
        };
    }

    fn deinit(self: *ConnectionQueue, allocator: std.mem.Allocator) void {
        const io = runtime_io.io();
        while (self.count > 0) {
            const stream = self.items[self.head];
            self.head = (self.head + 1) % self.items.len;
            self.count -= 1;
            stream.close(io);
        }
        allocator.free(self.items);
    }

    fn tryPush(self: *ConnectionQueue, stream: std.Io.net.Stream) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.closed) return false;
        if (self.count >= self.items.len) return false;
        if (self.count + self.active_connections >= self.max_total) return false;

        self.items[self.tail] = stream;
        self.tail = (self.tail + 1) % self.items.len;
        self.count += 1;
        self.not_empty.signal();
        return true;
    }

    fn pop(self: *ConnectionQueue) ?std.Io.net.Stream {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.count == 0 and !self.closed) {
            self.not_empty.wait(&self.mutex);
        }
        if (self.count == 0 and self.closed) {
            return null;
        }

        const stream = self.items[self.head];
        self.head = (self.head + 1) % self.items.len;
        self.count -= 1;
        self.active_connections += 1;
        return stream;
    }

    fn connectionDone(self: *ConnectionQueue) void {
        self.mutex.lock();
        self.active_connections -= 1;
        self.mutex.unlock();
    }

    fn close(self: *ConnectionQueue) void {
        self.mutex.lock();
        self.closed = true;
        self.not_empty.broadcast();
        self.mutex.unlock();
    }
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    config: Config,
    router: router_module.Router(types.RouteSpec),
    executor: executor_module.Executor,
    flows: std.ArrayList(Flow),
    global_before: std.ArrayList(types.Step),
    telemetry_options: telemetry.RequestTelemetryOptions,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    in_accept_loop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    bound_port: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),

    // Re-export SSE types and functions from response_sse module.
    pub const SSEEvent = response_sse.SSEEvent;

    /// Format an SSE event according to HTML Living Standard.
    pub fn formatSSEEvent(self: *Server, event: SSEEvent, arena: std.mem.Allocator) ![]const u8 {
        _ = self;
        return response_sse.formatEvent(arena, event);
    }

    /// Create an SSE streaming response.
    pub fn createSSEResponse(self: *Server, writer: *const fn (*anyopaque, []const u8) anyerror!void, context: *anyopaque) types.Response {
        _ = self;
        return response_sse.createResponse(writer, context);
    }

    pub fn init(
        allocator: std.mem.Allocator,
        cfg: Config,
        effect_handler: types.EffectHandlerFn,
    ) !Server {
        return Server{
            .allocator = allocator,
            .config = cfg,
            .router = try router_module.Router(types.RouteSpec).init(allocator),
            .executor = executor_module.Executor.init(allocator, effect_handler),
            .flows = try std.ArrayList(Flow).initCapacity(allocator, 16),
            .global_before = try std.ArrayList(types.Step).initCapacity(allocator, 8),
            .telemetry_options = cfg.telemetry,
        };
    }

    pub fn deinit(self: *Server) void {
        self.stop();
        self.router.deinit();
        self.flows.deinit(self.allocator);
        self.global_before.deinit(self.allocator);
    }

    /// Return the OS-assigned listening port (useful when configured with port 0).
    pub fn boundPort(self: *const Server) u16 {
        return self.bound_port.load(.acquire);
    }

    /// Gracefully stop a running `listen()` call, waking `accept()` safely on Windows
    /// via a loopback self-connect instead of closing the socket underneath it.
    pub fn stop(self: *Server) void {
        const was_running = self.running.swap(false, .acq_rel);
        if (!was_running) return;

        if (self.in_accept_loop.load(.acquire)) {
            const port = self.bound_port.load(.acquire);
            if (port != 0) {
                self.wakeAcceptLoop(port);
            }
            var waited_ms: u32 = 0;
            while (self.in_accept_loop.load(.acquire) and waited_ms < 2000) : (waited_ms += 1) {
                runtime_io.sleepMs(1);
            }
        }
    }

    fn wakeAcceptLoop(self: *const Server, port: u16) void {
        const io = runtime_io.io();
        const wake_ip: [4]u8 = if (self.config.addr.ip[0] == 0 and
            self.config.addr.ip[1] == 0 and
            self.config.addr.ip[2] == 0 and
            self.config.addr.ip[3] == 0)
            .{ 127, 0, 0, 1 }
        else
            self.config.addr.ip;

        const wake_addr = std.Io.net.IpAddress{
            .ip4 = .{
                .bytes = wake_ip,
                .port = port,
            },
        };
        const stream = wake_addr.connect(io, .{ .mode = .stream }) catch return;
        stream.close(io);
    }

    /// Register global middleware chain.
    pub fn use(self: *Server, chain: []const types.Step) !void {
        try self.global_before.appendSlice(self.allocator, chain);
    }

    /// Register a REST route.
    pub fn addRoute(self: *Server, method: types.Method, path: []const u8, spec: types.RouteSpec) !void {
        try self.router.addRoute(method, path, spec);
    }

    /// Register a Flow endpoint.
    pub fn addFlow(self: *Server, spec: types.FlowSpec) !void {
        try self.flows.append(self.allocator, .{
            .slug = spec.slug,
            .spec = spec,
        });
    }

    /// Get all registered routes (for introspection/debugging).
    /// Caller owns the returned slice and must free it.
    pub fn getAllRoutes(self: *Server, allocator: std.mem.Allocator) ![]router_module.Router(types.RouteSpec).RouteInfo {
        return self.router.getAllRoutes(allocator);
    }

    /// Execute a pipeline for a request context.
    /// Uses a stack-local copy of `self.executor` so concurrent worker threads
    /// never race on `Executor.telemetry_ctx`.
    pub fn executePipeline(
        self: *Server,
        ctx_base: *ctx_module.CtxBase,
        telemetry_ctx: ?*telemetry.Telemetry,
        before_steps: []const types.Step,
        main_steps: []const types.Step,
    ) !types.Decision {
        var req_executor = self.executor;
        req_executor.telemetry_ctx = telemetry_ctx;

        for (self.global_before.items) |before_step| {
            const decision = if (telemetry_ctx) |t| blk: {
                t.stepStart(.global_before, before_step.name);
                const d = try req_executor.executeStepWithTelemetry(ctx_base, before_step.call, t);
                t.stepEnd(.global_before, before_step.name, @tagName(d));
                break :blk d;
            } else try req_executor.executeStep(ctx_base, before_step.call);
            if (decision != .Continue) {
                return decision;
            }
        }

        for (before_steps) |before_step| {
            const decision = if (telemetry_ctx) |t| blk: {
                t.stepStart(.route_before, before_step.name);
                const d = try req_executor.executeStepWithTelemetry(ctx_base, before_step.call, t);
                t.stepEnd(.route_before, before_step.name, @tagName(d));
                break :blk d;
            } else try req_executor.executeStep(ctx_base, before_step.call);
            if (decision != .Continue) {
                return decision;
            }
        }

        for (main_steps) |main_step| {
            const decision = if (telemetry_ctx) |t| blk: {
                t.stepStart(.main, main_step.name);
                const d = try req_executor.executeStepWithTelemetry(ctx_base, main_step.call, t);
                t.stepEnd(.main, main_step.name, @tagName(d));
                break :blk d;
            } else try req_executor.executeStep(ctx_base, main_step.call);
            if (decision != .Continue) {
                return decision;
            }
        }

        return .Continue;
    }

    /// Handle a single HTTP request: parse, route, execute.
    /// The caller provides an arena that will be used for allocations.
    /// The returned response slice is valid only while the arena is alive.
    pub fn handleRequest(
        self: *Server,
        request_text: []const u8,
        arena: std.mem.Allocator,
    ) !ResponseResult {
        return (try self.handleRequestInternal(request_text, arena)).result;
    }

    fn handleRequestInternal(
        self: *Server,
        request_text: []const u8,
        arena: std.mem.Allocator,
    ) !HandledRequest {
        const parsed = self.parseRequest(request_text, arena) catch |err| {
            const resp = switch (err) {
                error.MissingHostHeader => try self.httpResponse(.{
                    .status = http_status.bad_request,
                    .body = .{ .complete = "Bad Request: Missing Host header (required for HTTP/1.1)" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.MultipleHostHeader => try self.httpResponse(.{
                    .status = http_status.bad_request,
                    .body = .{ .complete = "Bad Request: Multiple Host headers" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.InvalidRequest, error.InvalidMethod, error.UnsupportedVersion, error.InvalidUri, error.UserinfoNotAllowed, error.InvalidHeaderFieldName => try self.httpResponse(.{
                    .status = http_status.bad_request,
                    .body = .{ .complete = "Bad Request" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.MultipleContentLength, error.InvalidContentLength, error.ContentLengthMismatch, error.InvalidPercentEncoding, error.InvalidChunkedEncoding, error.TransferEncodingConflict, error.TrailerFieldNotDeclared, error.TrailerHeaderWithoutChunked => try self.httpResponse(.{
                    .status = http_status.bad_request,
                    .body = .{ .complete = "Bad Request: Invalid request format" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.HeaderFieldsTooLarge => try self.httpResponse(.{
                    .status = http_status.request_header_fields_too_large,
                    .body = .{ .complete = "Request Header Fields Too Large" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.PayloadTooLarge => try self.httpResponse(.{
                    .status = http_status.payload_too_large,
                    .body = .{ .complete = "Payload Too Large" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.ExpectationFailed => try self.httpResponse(.{
                    .status = http_status.expectation_failed,
                    .body = .{ .complete = "Expectation Failed: Unsupported Expect header" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.UnexpectedBody => try self.httpResponse(.{
                    .status = http_status.bad_request,
                    .body = .{ .complete = "Bad Request: Body not allowed for this method" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.ContentLengthRequired => try self.httpResponse(.{
                    .status = http_status.length_required,
                    .body = .{ .complete = "Length Required: Content-Length header is required" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.UnsupportedContentEncoding => try self.httpResponse(.{
                    .status = http_status.unsupported_media_type,
                    .body = .{ .complete = "Unsupported Media Type: Content-Encoding not supported" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.UnsupportedContentType => try self.httpResponse(.{
                    .status = http_status.unsupported_media_type,
                    .body = .{ .complete = "Unsupported Media Type: Content-Type not supported" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.NotAcceptable => try self.httpResponse(.{
                    .status = http_status.not_acceptable,
                    .body = .{ .complete = "Not Acceptable: Requested representation not available" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.UnsupportedTeValue => try self.httpResponse(.{
                    .status = http_status.not_implemented,
                    .body = .{ .complete = "Not Implemented: TE header contains unsupported value" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                error.UpgradeUnsupported => try self.httpResponse(.{
                    .status = http_status.upgrade_required,
                    .body = .{ .complete = "Upgrade Required: Protocol upgrade not supported" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
                else => try self.httpResponse(.{
                    .status = http_status.internal_server_error,
                    .body = .{ .complete = "Internal Server Error" },
                    .headers = &[_]types.Header{
                        .{ .name = "Content-Type", .value = default_content_type },
                    },
                }, arena, false, false, "", null),
            };
            return .{ .result = .{ .complete = resp }, .keep_alive = false };
        };

        var ctx = try ctx_module.CtxBase.init(arena);
        defer ctx.deinit();

        ctx.method_str = methodToString(parsed.method);
        ctx.path_str = parsed.path;
        ctx.body = parsed.body;
        ctx.request_bytes = request_text.len;

        const header_count = parsed.headers.count();
        if (header_count > 0) {
            try ctx.headers.ensureTotalCapacity(header_count);
            var header_iter = parsed.headers.iterator();
            while (header_iter.next()) |entry| {
                if (entry.value_ptr.items.len == 1) {
                    ctx.headers.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.items[0]);
                } else {
                    var combined = try std.ArrayList(u8).initCapacity(arena, 64);
                    for (entry.value_ptr.items, 0..) |value, i| {
                        if (i > 0) try combined.appendSlice(arena, ", ");
                        try combined.appendSlice(arena, value);
                    }
                    ctx.headers.putAssumeCapacity(entry.key_ptr.*, combined.items);
                }
            }
        }

        // Move parsed query map directly into ctx (zero copy; ctx.deinit frees it).
        ctx.query.deinit();
        ctx.query = parsed.query;

        const correlation_ctx = try correlation.resolveCorrelation(parsed.headers, arena);
        ctx.setRequestId(correlation_ctx.id);

        if (correlation_ctx.header_name.len != 0 and correlation_ctx.header_value.len != 0) {
            ctx.headers.put(correlation_ctx.header_name, correlation_ctx.header_value) catch {};
        }

        const trace_header_requested = if (parsed.headers.get("x-zerver-trace")) |vals| blk: {
            for (vals.items) |v| {
                if (std.mem.eql(u8, std.mem.trim(u8, v, " \t"), "1")) break :blk true;
            }
            break :blk false;
        } else false;

        const trace_enabled = switch (self.config.trace_mode) {
            .off => false,
            .always => true,
            .auto => self.config.debug or trace_header_requested,
        };
        const emit_trace_hdr = trace_enabled and (self.config.emit_trace_header orelse (self.config.debug or trace_header_requested));
        const enable_telemetry_logs = self.telemetry_options.enable_logs orelse false;
        const needs_telemetry = trace_enabled or self.telemetry_options.subscriber != null or enable_telemetry_logs;

        var tracer_storage: tracer_module.Tracer = undefined;
        var tracer_ptr: ?*tracer_module.Tracer = null;
        var telemetry_storage: telemetry.Telemetry = undefined;
        var telemetry_ptr: ?*telemetry.Telemetry = null;
        defer {
            ctx.tracer = null;
            if (telemetry_ptr) |t| t.deinit();
            if (tracer_ptr) |t| t.deinit();
        }

        if (needs_telemetry) {
            tracer_storage = tracer_module.Tracer.init(arena);
            tracer_ptr = &tracer_storage;
            if (trace_enabled) {
                ctx.tracer = tracer_ptr;
            }
            const telemetry_init = telemetry.buildInitOptions(self.telemetry_options, self.config.debug);
            telemetry_storage = try telemetry.Telemetry.init(arena, tracer_ptr.?, telemetry_init);
            telemetry_ptr = &telemetry_storage;
            telemetry_ptr.?.requestStart(&ctx);
        }

        const keep_alive = parsed.keep_alive;
        const is_head = parsed.method == .HEAD;

        if (parsed.method == .OPTIONS) {
            if (telemetry_ptr) |t| t.stepStart(.system, "options_handler");
            const allowed_methods = try self.router.getAllowedMethods(parsed.path, arena);
            if (telemetry_ptr) |t| t.stepEnd(.system, "options_handler", "Continue");

            const response_body = try std.fmt.allocPrint(arena, "Allow: {s}", .{allowed_methods});
            const response = types.Response{
                .status = http_status.ok,
                .body = .{ .complete = response_body },
                .headers = &[_]types.Header{
                    .{ .name = "Allow", .value = allowed_methods },
                },
            };
            const trace_header = finishTelemetry(telemetry_ptr, response, .{
                .status_code = http_status.ok,
                .outcome = "options",
                .error_ctx = null,
            }, emit_trace_hdr, arena);

            return .{
                .result = .{ .complete = try self.httpResponse(response, arena, false, keep_alive, trace_header, correlation_ctx) },
                .keep_alive = keep_alive,
            };
        }

        if (parsed.method == .CONNECT or parsed.method == .TRACE) {
            const response = types.Response{
                .status = http_status.not_implemented,
                .body = .{ .complete = if (parsed.method == .CONNECT)
                    "Not Implemented: CONNECT tunneling unsupported"
                else
                    "Not Implemented: TRACE diagnostics disabled" },
                .headers = &[_]types.Header{
                    .{ .name = "Content-Type", .value = "text/plain" },
                },
            };

            ctx.status_code = response.status;
            const trace_header = finishTelemetry(telemetry_ptr, response, .{
                .status_code = response.status,
                .outcome = if (parsed.method == .CONNECT) "ConnectNotImplemented" else "TraceNotImplemented",
                .error_ctx = null,
            }, emit_trace_hdr, arena);
            ctx.runExitCallbacks();

            return .{
                .result = .{ .complete = try self.httpResponse(response, arena, false, keep_alive, trace_header, correlation_ctx) },
                .keep_alive = keep_alive,
            };
        }

        var route_match_opt = try self.router.match(parsed.method, parsed.path, arena);
        if (route_match_opt == null and is_head) {
            route_match_opt = try self.router.match(.GET, parsed.path, arena);
        }

        if (route_match_opt) |route_match| {
            if (telemetry_ptr) |t| t.stepStart(.system, "route_match");
            if (route_match.params.count() > 0) {
                try ctx.params.ensureTotalCapacity(route_match.params.count());
                var param_iter = route_match.params.iterator();
                while (param_iter.next()) |entry| {
                    ctx.params.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
                }
            }
            if (telemetry_ptr) |t| t.stepEnd(.system, "route_match", "Continue");

            const decision = try self.executePipeline(&ctx, telemetry_ptr, route_match.handler.before, route_match.handler.steps);

            var outcome = telemetry.RequestOutcome{
                .status_code = ctx.status(),
                .outcome = @tagName(decision),
                .error_ctx = null,
            };
            switch (decision) {
                .Done => |resp| outcome.status_code = resp.status,
                .Fail => |err| {
                    outcome.status_code = err.kind;
                    outcome.error_ctx = err.ctx;
                },
                else => {},
            }

            const result = try self.renderResponse(&ctx, telemetry_ptr, decision, outcome, arena, is_head, keep_alive, emit_trace_hdr, correlation_ctx);
            return .{ .result = result, .keep_alive = keep_alive };
        }

        const allowed_methods = try self.router.getAllowedMethods(parsed.path, arena);
        if (!std.mem.eql(u8, allowed_methods, "OPTIONS")) {
            const headers = [_]types.Header{
                .{ .name = "Allow", .value = allowed_methods },
                .{ .name = "Content-Type", .value = "text/plain" },
            };
            const response = types.Response{
                .status = http_status.method_not_allowed,
                .headers = &headers,
                .body = .{ .complete = "Method Not Allowed" },
            };

            ctx.status_code = response.status;
            const trace_header = finishTelemetry(telemetry_ptr, response, .{
                .status_code = response.status,
                .outcome = "MethodNotAllowed",
                .error_ctx = types.ErrorCtx{ .what = "routing", .key = parsed.path },
            }, emit_trace_hdr, arena);
            ctx.runExitCallbacks();

            return .{
                .result = .{ .complete = try self.httpResponse(response, arena, false, keep_alive, trace_header, correlation_ctx) },
                .keep_alive = keep_alive,
            };
        }

        if (parsed.method == .POST and std.mem.startsWith(u8, parsed.path, "/flow/v1/")) {
            const slug = parsed.path[9..];
            for (self.flows.items) |flow| {
                if (std.mem.eql(u8, flow.slug, slug)) {
                    if (telemetry_ptr) |t| {
                        t.stepStart(.system, "flow_match");
                        t.stepEnd(.system, "flow_match", "Continue");
                    }

                    const decision = try self.executePipeline(&ctx, telemetry_ptr, flow.spec.before, flow.spec.steps);

                    var outcome = telemetry.RequestOutcome{
                        .status_code = ctx.status(),
                        .outcome = @tagName(decision),
                        .error_ctx = null,
                    };
                    switch (decision) {
                        .Done => |resp| outcome.status_code = resp.status,
                        .Fail => |err| {
                            outcome.status_code = err.kind;
                            outcome.error_ctx = err.ctx;
                        },
                        else => {},
                    }

                    const result = try self.renderResponse(&ctx, telemetry_ptr, decision, outcome, arena, is_head, keep_alive, emit_trace_hdr, correlation_ctx);
                    return .{ .result = result, .keep_alive = keep_alive };
                }
            }
        }

        const not_found_error = types.Error{
            .kind = types.ErrorCode.NotFound,
            .ctx = .{ .what = "routing", .key = parsed.path },
        };
        ctx.status_code = not_found_error.kind;
        const outcome = telemetry.RequestOutcome{
            .status_code = not_found_error.kind,
            .outcome = "NotFound",
            .error_ctx = not_found_error.ctx,
        };

        const result = try self.renderError(&ctx, telemetry_ptr, not_found_error, outcome, arena, is_head, keep_alive, emit_trace_hdr, correlation_ctx);
        return .{ .result = result, .keep_alive = keep_alive };
    }

    /// Single-pass HTTP/1.1 request parser avoiding redundant allocations and rescans.
    fn parseRequest(self: *Server, text: []const u8, arena: std.mem.Allocator) !ParsedRequest {
        var pos: usize = 0;

        // Parse request line: "GET /path HTTP/1.1"
        const req_line_end = std.mem.indexOfPos(u8, text, pos, "\r\n") orelse return error.InvalidRequest;
        const request_line = text[pos..req_line_end];
        pos = req_line_end + 2;

        var request_parts = std.mem.tokenizeScalar(u8, request_line, ' ');
        const method_str = request_parts.next() orelse return error.InvalidRequest;
        const path_str = request_parts.next() orelse return error.InvalidRequest;
        const version_str = request_parts.next() orelse return error.InvalidRequest;
        if (request_parts.next() != null) {
            return error.InvalidRequest;
        }

        // RFC 9110 Section 2.5 - Parse and validate HTTP version
        if (!std.mem.eql(u8, version_str, "HTTP/1.1")) {
            return error.UnsupportedVersion;
        }

        const method = try self.parseMethod(method_str);

        // RFC 9110 Section 4.2.2 - CONNECT uses authority-form targets, others use origin/absolute.
        const normalized_target = blk: {
            if (method == .CONNECT) {
                try self.validateAuthorityForm(path_str);
                break :blk path_str;
            }
            break :blk try self.validateAndNormalizeUri(path_str, arena);
        };

        // Parse path and query string
        var path = normalized_target;
        var query = std.StringHashMap([]const u8).init(arena);
        if (std.mem.indexOfScalar(u8, normalized_target, '?')) |query_start| {
            path = normalized_target[0..query_start];
            const query_str = normalized_target[query_start + 1 ..];
            try self.parseQueryString(query_str, &query, arena);
        }

        // Single-pass header parsing, tracking exact byte offset of the message body.
        var headers = std.StringHashMap(std.ArrayList([]const u8)).init(arena);
        var body_start: ?usize = null;

        while (std.mem.indexOfPos(u8, text, pos, "\r\n")) |line_end| {
            const line = text[pos..line_end];
            pos = line_end + 2;

            if (line.len == 0) {
                body_start = pos;
                break;
            }

            const colon_idx = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeaderFieldName;

            const header_name_raw = line[0..colon_idx];
            const header_name_trimmed = std.mem.trim(u8, header_name_raw, " \t");
            if (header_name_trimmed.len == 0 or header_name_trimmed.len != header_name_raw.len) {
                return error.InvalidHeaderFieldName;
            }
            try validateHeaderFieldName(header_name_trimmed);

            const header_name = if (asciiNeedsLower(header_name_trimmed))
                try std.ascii.allocLowerString(arena, header_name_trimmed)
            else
                header_name_trimmed;

            const header_value_trimmed = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");

            const gop = try headers.getOrPut(header_name);
            if (!gop.found_existing) {
                gop.value_ptr.* = try std.ArrayList([]const u8).initCapacity(arena, 1);
            }
            try gop.value_ptr.append(arena, header_value_trimmed);
        }

        const hdr_end = (body_start orelse return error.InvalidRequest) - 4;
        if (hdr_end > self.config.max_header_bytes) {
            return error.HeaderFieldsTooLarge;
        }
        const raw_body = text[body_start.?..];

        // RFC 9110 Section 7.2 - HTTP/1.1 requires exactly one Host header
        const host_values = headers.get("host") orelse return error.MissingHostHeader;
        if (host_values.items.len != 1) {
            return error.MultipleHostHeader;
        }

        // Parse Content-Length and Transfer-Encoding
        var content_length: ?usize = null;
        var has_transfer_encoding = false;
        var unsupported_transfer_encoding = false;

        if (headers.get("content-length")) |cl_values| {
            if (cl_values.items.len > 1) {
                return error.MultipleContentLength;
            }
            const cl_str = cl_values.items[0];
            content_length = std.fmt.parseInt(usize, cl_str, 10) catch return error.InvalidContentLength;
        }

        if (headers.get("expect")) |expect_values| {
            // RFC 9110 Section 10.1.1 - Only support 100-continue; reject all others.
            for (expect_values.items) |raw_value| {
                var token_it = std.mem.splitScalar(u8, raw_value, ',');
                var saw_supported = false;
                while (token_it.next()) |token| {
                    const trimmed = std.mem.trim(u8, token, " \t");
                    if (trimmed.len == 0) continue;
                    if (std.ascii.eqlIgnoreCase(trimmed, "100-continue")) {
                        saw_supported = true;
                        continue;
                    }
                    return error.ExpectationFailed;
                }
                if (!saw_supported and raw_value.len > 0) {
                    return error.ExpectationFailed;
                }
            }
        }

        if (headers.get("content-encoding")) |encoding_values| {
            var unsupported = false;
            for (encoding_values.items) |raw_value| {
                var token_it = std.mem.splitScalar(u8, raw_value, ',');
                while (token_it.next()) |token| {
                    const trimmed = std.mem.trim(u8, token, " \t");
                    if (trimmed.len == 0) continue;
                    if (std.ascii.eqlIgnoreCase(trimmed, "identity")) continue;
                    unsupported = true;
                    break;
                }
                if (unsupported) break;
            }
            if (unsupported) {
                return error.UnsupportedContentEncoding;
            }
        }

        if (headers.get("accept")) |accept_values| {
            const accept_ok = if (self.config.allowed_accept_types) |allowed|
                http_headers.acceptsMediaTypes(accept_values.items, allowed, arena)
            else
                http_headers.acceptsTextPlain(accept_values.items, arena);
            if (!accept_ok) {
                return error.NotAcceptable;
            }
        }

        if (headers.get("accept-language")) |accept_language_values| {
            if (!http_headers.acceptLanguageAllowsEnglish(accept_language_values.items, arena)) {
                return error.NotAcceptable;
            }
        }

        if (headers.get("accept-charset")) |accept_charset_values| {
            if (!http_headers.acceptCharsetAllowsUtf8(accept_charset_values.items, arena)) {
                return error.NotAcceptable;
            }
        }

        if (headers.get("accept-encoding")) |accept_encoding_values| {
            if (!http_headers.acceptEncodingAllowsIdentity(accept_encoding_values.items, arena)) {
                return error.NotAcceptable;
            }
        }

        if (headers.get("te")) |te_values| {
            var unsupported_te = false;
            var token_buffer = std.ArrayList(u8).initCapacity(arena, 0) catch return error.UnsupportedTeValue;

            for (te_values.items) |raw_value| {
                var token_it = std.mem.splitScalar(u8, raw_value, ',');
                while (token_it.next()) |token| {
                    const trimmed = std.mem.trim(u8, token, " \t");
                    if (trimmed.len == 0) continue;

                    const sanitized_raw = http_headers.sanitizeHeaderSegment(trimmed, &token_buffer, arena) catch return error.UnsupportedTeValue;
                    const sanitized = std.mem.trim(u8, sanitized_raw, " \t");
                    if (sanitized.len == 0) continue;

                    const semicolon_idx = std.mem.indexOfScalar(u8, sanitized, ';');
                    const coding = std.mem.trim(u8, if (semicolon_idx) |idx| sanitized[0..idx] else sanitized, " \t");
                    const params = if (semicolon_idx) |idx| sanitized[idx + 1 ..] else "";
                    if (coding.len == 0) continue;

                    if (std.ascii.eqlIgnoreCase(coding, "trailers") or std.ascii.eqlIgnoreCase(coding, "chunked")) {
                        if (!http_headers.qAllowsSelection(params, arena)) {
                            unsupported_te = true;
                            break;
                        }
                    } else {
                        unsupported_te = true;
                        break;
                    }
                }
                if (unsupported_te) break;
            }

            if (unsupported_te) {
                return error.UnsupportedTeValue;
            }
        }

        // Compute both Upgrade check and keep-alive persistence in a single Connection scan.
        var connection_requests_upgrade = false;
        var keep_alive = true;
        if (headers.get("connection")) |connection_values| {
            for (connection_values.items) |value| {
                var token_it = std.mem.splitScalar(u8, value, ',');
                while (token_it.next()) |token| {
                    const trimmed = std.mem.trim(u8, token, " \t");
                    if (trimmed.len == 0) continue;
                    if (std.ascii.eqlIgnoreCase(trimmed, "upgrade")) {
                        connection_requests_upgrade = true;
                    } else if (std.ascii.eqlIgnoreCase(trimmed, "close")) {
                        keep_alive = false;
                    }
                }
            }
        }

        if (connection_requests_upgrade and headers.contains("upgrade")) {
            return error.UpgradeUnsupported;
        }

        if (headers.get("transfer-encoding")) |te_values| {
            for (te_values.items) |raw_value| {
                var token_it = std.mem.splitScalar(u8, raw_value, ',');
                while (token_it.next()) |token| {
                    const trimmed = std.mem.trim(u8, token, " \t");
                    if (trimmed.len == 0) continue;
                    if (std.ascii.eqlIgnoreCase(trimmed, "chunked")) {
                        has_transfer_encoding = true;
                    } else {
                        unsupported_transfer_encoding = true;
                    }
                }
            }
            if (unsupported_transfer_encoding) {
                return error.InvalidChunkedEncoding;
            }
        }

        if (has_transfer_encoding and content_length != null) {
            return error.TransferEncodingConflict;
        }

        var allowed_trailer_storage: std.StringHashMap(void) = undefined;
        var allowed_trailers: ?*std.StringHashMap(void) = null;
        var has_trailer_header = false;

        if (headers.get("trailer")) |trailer_values| {
            has_trailer_header = true;
            allowed_trailer_storage = std.StringHashMap(void).init(arena);

            for (trailer_values.items) |raw_value| {
                var name_it = std.mem.splitScalar(u8, raw_value, ',');
                while (name_it.next()) |segment| {
                    const trimmed = std.mem.trim(u8, segment, " \t");
                    if (trimmed.len == 0) continue;
                    try validateHeaderFieldName(trimmed);
                    const lower = if (asciiNeedsLower(trimmed))
                        try std.ascii.allocLowerString(arena, trimmed)
                    else
                        trimmed;
                    try allowed_trailer_storage.put(lower, {});
                }
            }

            if (allowed_trailer_storage.count() != 0) {
                allowed_trailers = &allowed_trailer_storage;
            }
        }

        if (has_trailer_header and !has_transfer_encoding) {
            return error.TrailerHeaderWithoutChunked;
        }

        // RFC 9110 Section 6.4 - Validate message body framing (zero-copy for non-chunked bodies).
        var body: []const u8 = "";

        if (has_transfer_encoding) {
            body = try self.parseChunkedBody(raw_body, arena, &headers, allowed_trailers);
        } else if (content_length) |cl| {
            if (cl > self.config.max_body_bytes) {
                return error.PayloadTooLarge;
            }
            if (raw_body.len != cl) {
                return error.ContentLengthMismatch;
            }
            body = raw_body;
        } else {
            if (method == .GET or method == .HEAD or method == .DELETE or method == .OPTIONS or method == .TRACE or method == .CONNECT) {
                if (raw_body.len > 0) {
                    return error.UnexpectedBody;
                }
            } else {
                return error.ContentLengthRequired;
            }
        }

        if (!self.methodAllowsPayload(method) and body.len > 0) {
            return error.UnexpectedBody;
        }

        if (headers.get("content-type")) |content_type_values| {
            const ct_ok = if (self.config.allowed_content_types) |allowed|
                http_headers.contentTypeAllowsMediaTypes(content_type_values.items, allowed, false, arena)
            else
                http_headers.contentTypeAllowsDefault(content_type_values.items, arena);
            if (!ct_ok) {
                return error.UnsupportedContentType;
            }
        }

        return ParsedRequest{
            .method = method,
            .path = path,
            .headers = headers,
            .query = query,
            .body = body,
            .keep_alive = keep_alive,
        };
    }

    fn parseMethod(self: *Server, text: []const u8) !types.Method {
        _ = self;
        if (std.mem.eql(u8, text, "GET")) return .GET;
        if (std.mem.eql(u8, text, "HEAD")) return .HEAD;
        if (std.mem.eql(u8, text, "POST")) return .POST;
        if (std.mem.eql(u8, text, "PUT")) return .PUT;
        if (std.mem.eql(u8, text, "DELETE")) return .DELETE;
        if (std.mem.eql(u8, text, "CONNECT")) return .CONNECT;
        if (std.mem.eql(u8, text, "OPTIONS")) return .OPTIONS;
        if (std.mem.eql(u8, text, "TRACE")) return .TRACE;
        if (std.mem.eql(u8, text, "PATCH")) return .PATCH;
        return error.InvalidMethod;
    }

    fn methodAllowsPayload(self: *Server, method: types.Method) bool {
        _ = self;
        return switch (method) {
            .POST, .PUT, .PATCH => true,
            else => false,
        };
    }

    fn methodToString(method: types.Method) []const u8 {
        return switch (method) {
            .GET => "GET",
            .HEAD => "HEAD",
            .POST => "POST",
            .PUT => "PUT",
            .DELETE => "DELETE",
            .CONNECT => "CONNECT",
            .OPTIONS => "OPTIONS",
            .TRACE => "TRACE",
            .PATCH => "PATCH",
        };
    }

    fn parseQueryString(self: *Server, query_str: []const u8, query_map: *std.StringHashMap([]const u8), arena: std.mem.Allocator) !void {
        _ = self;
        var it = std.mem.splitScalar(u8, query_str, '&');
        while (it.next()) |param| {
            if (std.mem.indexOfScalar(u8, param, '=')) |eq_idx| {
                const key = try urlDecode(param[0..eq_idx], arena);
                const value = try urlDecode(param[eq_idx + 1 ..], arena);
                try query_map.put(key, value);
            } else if (param.len > 0) {
                const key = try urlDecode(param, arena);
                try query_map.put(key, "");
            }
        }
    }

    /// URL decode a string per RFC 3986 (zero-alloc when no escapes present).
    fn urlDecode(encoded: []const u8, arena: std.mem.Allocator) ![]const u8 {
        const has_escapes = for (encoded) |c| {
            if (c == '%' or c == '+') break true;
        } else false;

        if (!has_escapes) return encoded;

        var result = try std.ArrayList(u8).initCapacity(arena, encoded.len);
        var i: usize = 0;

        while (i < encoded.len) {
            const c = encoded[i];
            if (c == '%') {
                if (i + 2 >= encoded.len) {
                    return error.InvalidPercentEncoding;
                }
                const high = try std.fmt.charToDigit(encoded[i + 1], 16);
                const low = try std.fmt.charToDigit(encoded[i + 2], 16);
                result.appendAssumeCapacity(@as(u8, @intCast(high * 16 + low)));
                i += 3;
            } else if (c == '+') {
                result.appendAssumeCapacity(' ');
                i += 1;
            } else {
                result.appendAssumeCapacity(c);
                i += 1;
            }
        }

        return result.items;
    }

    /// Validate and normalize URI per RFC 9110 Sections 4.2.3 and 4.2.4.
    fn validateAndNormalizeUri(self: *Server, uri: []const u8, arena: std.mem.Allocator) ![]const u8 {
        _ = self;
        if (std.mem.indexOf(u8, uri, "://")) |scheme_end| {
            const after_scheme = uri[scheme_end + 3 ..];
            if (std.mem.indexOfScalar(u8, after_scheme, '@')) |at_pos| {
                const userinfo_part = after_scheme[0..at_pos];
                if (std.mem.indexOfScalar(u8, userinfo_part, ':')) |_| {
                    return error.UserinfoNotAllowed;
                }
            }
        }

        if (uri.len == 0) return error.InvalidUri;
        if (std.mem.indexOfScalar(u8, uri, '#') != null) return error.InvalidUri;
        if (uri.len >= 2 and uri[0] == '/' and uri[1] == '/') return error.InvalidUri;
        if (std.mem.eql(u8, uri, "*")) return uri;

        if (!std.mem.startsWith(u8, uri, "/")) {
            if (!std.mem.containsAtLeast(u8, uri, 1, "://")) {
                return error.InvalidUri;
            }
        }

        var normalized = uri;

        if (std.mem.indexOf(u8, uri, "://")) |scheme_idx| {
            const scheme = uri[0..scheme_idx];
            if (!std.ascii.eqlIgnoreCase(scheme, "http")) {
                return error.InvalidUri;
            }

            const after_scheme = uri[scheme_idx + 3 ..];
            if (after_scheme.len == 0) return error.InvalidUri;

            var suffix_start = after_scheme.len;
            if (std.mem.indexOfScalar(u8, after_scheme, '/')) |slash_idx| {
                suffix_start = slash_idx;
            }
            if (std.mem.indexOfScalar(u8, after_scheme, '?')) |query_idx| {
                if (query_idx < suffix_start) {
                    suffix_start = query_idx;
                }
            }

            const authority = after_scheme[0..suffix_start];
            if (authority.len == 0) return error.InvalidUri;

            const suffix = if (suffix_start < after_scheme.len) after_scheme[suffix_start..] else "";
            const needs_leading_slash = !(suffix.len > 0 and suffix[0] == '/');
            const normalized_len = suffix.len + (if (needs_leading_slash) @as(usize, 1) else 0);
            var buffer = try arena.alloc(u8, normalized_len);

            if (needs_leading_slash) {
                buffer[0] = '/';
            }
            if (suffix.len > 0) {
                const copy_start: usize = if (needs_leading_slash) 1 else 0;
                @memcpy(buffer[copy_start .. copy_start + suffix.len], suffix);
            }
            normalized = buffer;
        }

        if (!std.mem.startsWith(u8, normalized, "/")) return error.InvalidUri;

        var i: usize = 0;
        while (i < normalized.len) : (i += 1) {
            if (normalized[i] == '%') {
                if (i + 2 >= normalized.len) return error.InvalidPercentEncoding;
                _ = std.fmt.charToDigit(normalized[i + 1], 16) catch return error.InvalidPercentEncoding;
                _ = std.fmt.charToDigit(normalized[i + 2], 16) catch return error.InvalidPercentEncoding;
                i += 2;
            }
        }

        return normalized;
    }

    fn validateAuthorityForm(self: *Server, authority: []const u8) !void {
        _ = self;
        if (authority.len == 0) return error.InvalidUri;
        if (std.mem.indexOfScalar(u8, authority, '#') != null or std.mem.indexOfScalar(u8, authority, '?') != null) {
            return error.InvalidUri;
        }
        for (authority) |ch| {
            if (ch <= 0x20 or ch == 0x7f) return error.InvalidUri;
        }

        var host_slice: []const u8 = undefined;
        var port_slice: []const u8 = undefined;

        if (authority[0] == '[') {
            const closing = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUri;
            if (closing == 1) return error.InvalidUri;
            host_slice = authority[1..closing];
            if (closing + 1 >= authority.len or authority[closing + 1] != ':') return error.InvalidUri;
            port_slice = authority[closing + 2 ..];
        } else {
            const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return error.InvalidUri;
            if (colon == 0) return error.InvalidUri;
            host_slice = authority[0..colon];
            port_slice = authority[colon + 1 ..];
        }

        if (port_slice.len == 0 or host_slice.len == 0) return error.InvalidUri;
        _ = std.fmt.parseInt(u16, port_slice, 10) catch return error.InvalidUri;
    }

    fn validateHeaderFieldName(name: []const u8) !void {
        if (name.len == 0) return error.InvalidHeaderFieldName;
        for (name) |ch| {
            if (!isTchar(ch)) {
                return error.InvalidHeaderFieldName;
            }
        }
    }

    fn isTchar(ch: u8) bool {
        return switch (ch) {
            '0'...'9', 'A'...'Z', 'a'...'z', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
    }

    inline fn asciiNeedsLower(s: []const u8) bool {
        for (s) |ch| {
            if (ch >= 'A' and ch <= 'Z') return true;
        }
        return false;
    }

    fn finishTelemetry(
        telemetry_ptr: ?*telemetry.Telemetry,
        response: types.Response,
        outcome: telemetry.RequestOutcome,
        emit_trace_header: bool,
        arena: std.mem.Allocator,
    ) []const u8 {
        const t = telemetry_ptr orelse return "";
        t.recordResponseMetrics(telemetry.Telemetry.responseMetricsFromResponse(response));
        if (!emit_trace_header) {
            t.finishNoJson(outcome);
            return "";
        }
        return t.finish(outcome, arena) catch "";
    }

    /// Render a successful response.
    fn renderResponse(
        self: *Server,
        ctx: *ctx_module.CtxBase,
        telemetry_ptr: ?*telemetry.Telemetry,
        decision: types.Decision,
        outcome: telemetry.RequestOutcome,
        arena: std.mem.Allocator,
        is_head: bool,
        keep_alive: bool,
        trace_enabled: bool,
        correlation_ctx: CorrelationContext,
    ) !ResponseResult {
        const response = switch (decision) {
            .Continue => types.Response{ .status = http_status.ok, .body = .{ .complete = "OK" } },
            .Done => |resp| resp,
            .Fail => |err| {
                return self.renderError(ctx, telemetry_ptr, err, outcome, arena, is_head, keep_alive, trace_enabled, correlation_ctx);
            },
            .need => types.Response{ .status = http_status.internal_server_error, .body = .{ .complete = "Pipeline incomplete" } },
        };

        var final_outcome = outcome;
        final_outcome.status_code = response.status;
        const trace_header = finishTelemetry(telemetry_ptr, response, final_outcome, trace_enabled, arena);

        ctx.runExitCallbacks();

        switch (response.body) {
            .streaming => |streaming| {
                if (is_head) {
                    const headers_only = try self.httpResponse(.{
                        .status = response.status,
                        .headers = response.headers,
                        .body = .{ .complete = "" },
                    }, arena, true, keep_alive, trace_header, correlation_ctx);
                    return ResponseResult{ .complete = headers_only };
                }

                const headers_only = try self.httpResponse(.{
                    .status = response.status,
                    .headers = response.headers,
                    .body = .{ .complete = "" },
                }, arena, false, keep_alive, trace_header, correlation_ctx);

                return ResponseResult{
                    .streaming = .{
                        .headers = headers_only,
                        .writer = streaming.writer,
                        .context = streaming.context,
                    },
                };
            },
            .complete => {
                const formatted = try self.httpResponse(response, arena, is_head, keep_alive, trace_header, correlation_ctx);
                return ResponseResult{ .complete = formatted };
            },
        }
    }

    fn renderError(
        self: *Server,
        ctx: *ctx_module.CtxBase,
        telemetry_ptr: ?*telemetry.Telemetry,
        _err: types.Error,
        outcome: telemetry.RequestOutcome,
        arena: std.mem.Allocator,
        is_head: bool,
        keep_alive: bool,
        trace_enabled: bool,
        correlation_ctx: CorrelationContext,
    ) !ResponseResult {
        ctx.last_error = _err;
        const response = try self.config.on_error(ctx);

        var final_response = types.Response{ .status = http_status.internal_server_error, .body = .{ .complete = "Error" } };
        switch (response) {
            .Continue => {},
            .Done => |resp| final_response = resp,
            else => {},
        }

        var final_outcome = outcome;
        final_outcome.status_code = final_response.status;
        const trace_header = finishTelemetry(telemetry_ptr, final_response, final_outcome, trace_enabled, arena);

        ctx.runExitCallbacks();

        return ResponseResult{ .complete = try self.httpResponse(final_response, arena, is_head, keep_alive, trace_header, correlation_ctx) };
    }

    /// Parse chunked transfer encoding per RFC 9112 Section 6.
    fn parseChunkedBody(
        self: *Server,
        raw_body: []const u8,
        arena: std.mem.Allocator,
        headers: *std.StringHashMap(std.ArrayList([]const u8)),
        allowed_trailers: ?*std.StringHashMap(void),
    ) ![]const u8 {

        var result = try std.ArrayList(u8).initCapacity(arena, 0);
        var pos: usize = 0;
        var saw_final_chunk = false;

        while (pos < raw_body.len) {
            const line_end = std.mem.indexOfPos(u8, raw_body, pos, "\r\n") orelse return error.InvalidChunkedEncoding;
            const chunk_size_line = raw_body[pos..line_end];

            const size_section = if (std.mem.indexOfScalar(u8, chunk_size_line, ';')) |semicolon_pos|
                chunk_size_line[0..semicolon_pos]
            else
                chunk_size_line;

            const size_str = std.mem.trim(u8, size_section, " \t");
            if (size_str.len == 0) return error.InvalidChunkedEncoding;
            const chunk_size = std.fmt.parseInt(usize, size_str, 16) catch return error.InvalidChunkedEncoding;

            pos = line_end + 2;

            if (chunk_size == 0) {
                var saw_final_blank = false;

                while (true) {
                    const trailer_end = std.mem.indexOfPos(u8, raw_body, pos, "\r\n") orelse return error.InvalidChunkedEncoding;
                    const trailer_line = raw_body[pos..trailer_end];
                    pos = trailer_end + 2;

                    if (trailer_line.len == 0) {
                        saw_final_blank = true;
                        break;
                    }

                    const colon_idx = std.mem.indexOfScalar(u8, trailer_line, ':') orelse return error.InvalidChunkedEncoding;

                    const name_raw = trailer_line[0..colon_idx];
                    const name_trimmed = std.mem.trim(u8, name_raw, " \t");
                    if (name_trimmed.len == 0 or name_trimmed.len != name_raw.len) {
                        return error.InvalidChunkedEncoding;
                    }
                    try validateHeaderFieldName(name_trimmed);
                    const name_lower = if (asciiNeedsLower(name_trimmed))
                        try std.ascii.allocLowerString(arena, name_trimmed)
                    else
                        name_trimmed;

                    if (allowed_trailers) |allowed| {
                        if (!allowed.contains(name_lower)) {
                            return error.TrailerFieldNotDeclared;
                        }
                    }

                    const value_trimmed = std.mem.trim(u8, trailer_line[colon_idx + 1 ..], " \t");

                    const gop = try headers.getOrPut(name_lower);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = try std.ArrayList([]const u8).initCapacity(arena, 1);
                    }
                    try gop.value_ptr.append(arena, value_trimmed);
                }

                if (!saw_final_blank) return error.InvalidChunkedEncoding;
                if (pos != raw_body.len) return error.InvalidChunkedEncoding;
                saw_final_chunk = true;
                break;
            }

            const chunk_end = std.math.add(usize, pos, chunk_size) catch return error.InvalidChunkedEncoding;
            const after_crlf = std.math.add(usize, chunk_end, 2) catch return error.InvalidChunkedEncoding;
            if (after_crlf > raw_body.len) {
                return error.InvalidChunkedEncoding;
            }

            const next_len = std.math.add(usize, result.items.len, chunk_size) catch return error.PayloadTooLarge;
            if (next_len > self.config.max_body_bytes) {
                return error.PayloadTooLarge;
            }
            try result.appendSlice(arena, raw_body[pos..chunk_end]);

            if (!std.mem.eql(u8, raw_body[chunk_end..after_crlf], "\r\n")) {
                return error.InvalidChunkedEncoding;
            }

            pos = after_crlf;
        }

        if (!saw_final_chunk or pos != raw_body.len) {
            return error.InvalidChunkedEncoding;
        }

        return result.items;
    }

    fn httpResponse(
        self: *Server,
        response: types.Response,
        arena: std.mem.Allocator,
        is_head: bool,
        keep_alive: bool,
        trace_header: []const u8,
        correlation_ctx: ?CorrelationContext,
    ) ![]const u8 {
        _ = self;

        const correlation_header: ?response_formatter.CorrelationHeader = if (correlation_ctx) |ctx|
            response_formatter.CorrelationHeader{
                .name = ctx.header_name,
                .value = ctx.header_value,
            }
        else
            null;

        return response_formatter.formatResponse(arena, response, .{
            .is_head = is_head,
            .keep_alive = keep_alive,
            .trace_header = trace_header,
            .correlation_header = correlation_header,
        });
    }

    fn resolveWorkerCount(configured: usize) usize {
        if (configured > 0) return configured;
        const cpu = std.Thread.getCpuCount() catch 4;
        return @min(@max(cpu, 2), 16);
    }

    fn workerLoop(self: *Server, queue: *ConnectionQueue) void {
        while (queue.pop()) |stream| {
            defer queue.connectionDone();
            self.handleConnection(stream) catch |err| {
                slog.err("Connection handling failed", &.{
                    slog.Attr.string("error", @errorName(err)),
                });
            };
        }
    }

    /// Start listening for HTTP/1.1 requests using a bounded concurrent worker pool.
    /// Call `stop()` from another thread to wake `accept()` and drain gracefully.
    pub fn listen(self: *Server) !void {
        const io = runtime_io.io();
        var ip_buf: [32]u8 = undefined;
        const ip_str = std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{
            self.config.addr.ip[0],
            self.config.addr.ip[1],
            self.config.addr.ip[2],
            self.config.addr.ip[3],
        }) catch "0.0.0.0";

        const listen_addr = std.Io.net.IpAddress{
            .ip4 = .{
                .bytes = self.config.addr.ip,
                .port = self.config.addr.port,
            },
        };
        var listener = try listen_addr.listen(io, .{ .reuse_address = true });
        defer {
            listener.deinit(io);
            self.bound_port.store(0, .release);
            self.running.store(false, .release);
        }

        const assigned_port = listener.socket.address.getPort();
        self.bound_port.store(assigned_port, .release);
        self.running.store(true, .release);

        var queue = try ConnectionQueue.init(self.allocator, self.config.max_connections);
        defer queue.deinit(self.allocator);

        const worker_count = resolveWorkerCount(self.config.worker_count);
        const workers = try self.allocator.alloc(std.Thread, worker_count);
        defer self.allocator.free(workers);

        var spawned: usize = 0;
        errdefer {
            queue.close();
            for (workers[0..spawned]) |t| t.join();
        }
        while (spawned < worker_count) : (spawned += 1) {
            workers[spawned] = try std.Thread.spawn(.{}, workerLoop, .{ self, &queue });
        }

        slog.info("Server ready for HTTP requests", &.{
            slog.Attr.string("host", ip_str),
            slog.Attr.int("port", @as(i64, @intCast(assigned_port))),
            slog.Attr.uint("workers", worker_count),
            slog.Attr.uint("max_connections", @max(self.config.max_connections, 1)),
            slog.Attr.string("status", "running"),
        });

        self.in_accept_loop.store(true, .release);
        while (self.running.load(.acquire)) {
            const stream = listener.accept(io) catch |err| {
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

            if (!queue.tryPush(stream)) {
                net_handler.sendErrorResponse(stream, "503 Service Unavailable", "Service Unavailable") catch {};
                stream.close(io);
            }
        }
        self.in_accept_loop.store(false, .release);

        queue.close();
        for (workers[0..spawned]) |t| {
            t.join();
        }
    }

    fn handleConnection(self: *Server, stream: std.Io.net.Stream) !void {
        const io = runtime_io.io();
        defer stream.close(io);

        while (self.running.load(.acquire)) {
            var request_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer request_arena.deinit();

            const request_bytes = http_request_reader.readRequestWithLimitsAndStop(
                stream,
                request_arena.allocator(),
                self.config.keep_alive_timeout_ms,
                self.config.max_header_bytes,
                self.config.max_body_bytes,
                &self.running,
            ) catch |err| {
                switch (err) {
                    error.Timeout, error.ConnectionClosed => return,
                    error.HeaderFieldsTooLarge => {
                        net_handler.sendErrorResponse(stream, "431 Request Header Fields Too Large", "Request Header Fields Too Large") catch {};
                        return;
                    },
                    error.PayloadTooLarge => {
                        net_handler.sendErrorResponse(stream, "413 Payload Too Large", "Payload Too Large") catch {};
                        return;
                    },
                    error.InvalidRequest, error.InvalidChunkedEncoding => {
                        net_handler.sendErrorResponse(stream, "400 Bad Request", "Bad Request") catch {};
                        return;
                    },
                    else => return,
                }
            };

            if (request_bytes.len == 0) return;

            const handled = self.handleRequestInternal(request_bytes, request_arena.allocator()) catch |err| {
                slog.err("Failed to handle request", &.{
                    slog.Attr.string("error", @errorName(err)),
                });
                try net_handler.sendErrorResponse(stream, "500 Internal Server Error", "Internal Server Error");
                return;
            };

            switch (handled.result) {
                .complete => |response| {
                    try net_handler.sendResponse(stream, response);
                },
                .streaming => |streaming_resp| {
                    try net_handler.sendStreamingResponse(stream, streaming_resp.headers, streaming_resp.writer, streaming_resp.context);
                    return;
                },
            }

            if (!handled.keep_alive) {
                return;
            }
        }
    }
};
