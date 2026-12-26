// src/zupervisor/http_slot_adapter.zig
/// HTTP adapter that connects IPC messages to canonical `zerver` slot-effect pipelines.
/// Bridges Zingest HTTP requests with Zupervisor handlers.

const std = @import("std");
const zerver = @import("zerver");
const slot_effect_dll = @import("slot_effect_dll.zig");
const slot_effect_executor = @import("slot_effect_executor.zig");
const route_registry = @import("route_registry.zig");

/// HTTP request data from IPC message.
pub const HttpRequest = struct {
    method: []const u8,
    path: []const u8,
    headers: []const Header,
    body: []const u8,

    pub const Header = struct {
        name: []const u8,
        value: []const u8,
    };
};

/// HTTP response data for IPC message.
pub const HttpResponse = struct {
    status: u16,
    headers: []const Header,
    body: []const u8,

    pub const Header = struct {
        name: []const u8,
        value: []const u8,
    };

    pub fn deinit(self: *HttpResponse, allocator: std.mem.Allocator) void {
        for (self.headers) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }
        allocator.free(self.headers);
        allocator.free(self.body);
    }
};

/// Thread-local storage for current request's path parameters.
threadlocal var current_path_params: ?*const route_registry.RouteRegistry.PathParams = null;

/// Get path parameter by name from current request.
/// Exposed to DLLs with C ABI; RouteRegistry.PathParams guarantees NUL-termination.
pub export fn getPathParam(name_ptr: [*c]const u8, name_len: usize) callconv(.c) ?[*:0]const u8 {
    if (current_path_params) |params| {
        const name = name_ptr[0..name_len];
        if (params.get(name)) |value| {
            return value.ptr;
        }
    }
    return null;
}

/// Main HTTP to slot-effect adapter.
pub const HttpSlotAdapter = struct {
    allocator: std.mem.Allocator,
    bridge: slot_effect_dll.SlotEffectBridge,
    registry: route_registry.RouteRegistry,
    executor: slot_effect_executor.PipelineExecutor,
    request_counter: std.atomic.Value(u64),

    /// Initialize adapter in place so self.executor.bridge always points to self.bridge.
    pub fn initInPlace(self: *HttpSlotAdapter, allocator: std.mem.Allocator, db_path: []const u8) !void {
        var bridge = try slot_effect_dll.SlotEffectBridge.init(allocator, db_path);
        errdefer bridge.deinit();

        self.allocator = allocator;
        self.bridge = bridge;
        self.registry = route_registry.RouteRegistry.init(allocator);
        self.executor = slot_effect_executor.PipelineExecutor.init(allocator, &self.bridge);
        self.request_counter = std.atomic.Value(u64).init(0);
    }

    pub fn deinit(self: *HttpSlotAdapter) void {
        self.registry.deinit();
        self.bridge.deinit();
    }

    /// Handle an HTTP request via slot-effect pipeline.
    pub fn handleRequest(
        self: *HttpSlotAdapter,
        request: HttpRequest,
    ) !HttpResponse {
        self.executor.bridge = &self.bridge;

        const req_num = self.request_counter.fetchAdd(1, .monotonic);
        const request_id = try std.fmt.allocPrint(
            self.allocator,
            "req-{d}-{d}",
            .{ zerver.runtime_io.nowSec(), req_num },
        );
        defer self.allocator.free(request_id);

        const method = try self.parseMethod(request.method);

        const route_match = try self.registry.findRouteWithParams(self.allocator, method, request.path) orelse {
            return self.build404Response();
        };
        defer route_match.params.deinit(self.allocator);

        return switch (route_match.route.handler) {
            .step_pipeline => self.handleStepPipeline(request_id, request, route_match.route, &route_match.params),
            .slot_effect => self.handleSlotEffect(request_id, request, route_match.route),
        };
    }

    fn handleStepPipeline(
        self: *HttpSlotAdapter,
        request_id: []const u8,
        request: HttpRequest,
        route: *const route_registry.Route,
        params: *const route_registry.RouteRegistry.PathParams,
    ) !HttpResponse {
        _ = request_id;

        current_path_params = params;
        defer current_path_params = null;

        var response_builder = slot_effect_dll.ResponseBuilder.init(self.allocator);
        defer response_builder.deinit();

        const request_opaque: *zerver.dll_abi.RequestContext = @ptrCast(@constCast(&request));
        const response_opaque: *zerver.dll_abi.ResponseBuilder = @ptrCast(&response_builder);

        const result = route.handler.step_pipeline.handler(request_opaque, response_opaque);
        if (result != 0) {
            return self.buildErrorResponse(500, "Handler execution failed");
        }

        const body = try self.allocator.dupe(u8, response_builder.body orelse "");
        const headers = try self.allocator.alloc(HttpResponse.Header, response_builder.headers.items.len);
        for (response_builder.headers.items, 0..) |h, i| {
            headers[i] = .{
                .name = try self.allocator.dupe(u8, h.name),
                .value = try self.allocator.dupe(u8, h.value),
            };
        }

        return HttpResponse{
            .status = response_builder.status,
            .headers = headers,
            .body = body,
        };
    }

    fn handleSlotEffect(
        self: *HttpSlotAdapter,
        request_id: []const u8,
        request: HttpRequest,
        route: *const route_registry.Route,
    ) !HttpResponse {
        var ctx_builder = slot_effect_executor.RequestContextBuilder.init(self.allocator);

        const converted_headers = try self.allocator.alloc(slot_effect_executor.RequestContextBuilder.Header, request.headers.len);
        defer self.allocator.free(converted_headers);

        for (request.headers, 0..) |h, i| {
            converted_headers[i] = .{ .name = h.name, .value = h.value };
        }

        const ctx = try ctx_builder.buildFromHttp(
            request_id,
            request.method,
            request.path,
            converted_headers,
            request.body,
        );
        defer ctx_builder.destroy(ctx);

        var resp_builder = slot_effect_dll.ResponseBuilder.init(self.allocator);
        defer resp_builder.deinit();

        const adapter = self.bridge.buildAdapter(@ptrCast(&self.registry));

        const handler_result = route.handler.slot_effect.handler(
            &adapter,
            @ptrCast(ctx),
            @ptrCast(&resp_builder),
        );

        if (handler_result != 0) {
            return self.buildErrorResponse(500, "Handler execution failed");
        }

        var serializer = slot_effect_executor.ResponseSerializer.init(self.allocator);
        var serialized = try serializer.serialize(resp_builder.toResponse());
        errdefer serialized.deinit(self.allocator);

        const response_headers = try self.allocator.alloc(HttpResponse.Header, serialized.headers.len);
        for (serialized.headers, 0..) |h, i| {
            response_headers[i] = .{ .name = h.name, .value = h.value };
        }
        self.allocator.free(serialized.headers);

        return HttpResponse{
            .status = serialized.status,
            .headers = response_headers,
            .body = serialized.body,
        };
    }

    fn parseMethod(self: *HttpSlotAdapter, method: []const u8) !route_registry.HttpMethod {
        _ = self;
        if (std.mem.eql(u8, method, "GET")) return .GET;
        if (std.mem.eql(u8, method, "POST")) return .POST;
        if (std.mem.eql(u8, method, "PUT")) return .PUT;
        if (std.mem.eql(u8, method, "DELETE")) return .DELETE;
        if (std.mem.eql(u8, method, "PATCH")) return .PATCH;
        if (std.mem.eql(u8, method, "HEAD")) return .HEAD;
        if (std.mem.eql(u8, method, "OPTIONS")) return .OPTIONS;
        return error.UnsupportedMethod;
    }

    fn build404Response(self: *HttpSlotAdapter) !HttpResponse {
        return self.buildErrorResponse(404, "Not Found");
    }

    fn buildErrorResponse(self: *HttpSlotAdapter, status: u16, message: []const u8) !HttpResponse {
        const body = try std.fmt.allocPrint(
            self.allocator,
            "{{\"error\":\"{s}\",\"code\":{d}}}",
            .{ message, status },
        );

        const headers = try self.allocator.alloc(HttpResponse.Header, 1);
        headers[0] = .{
            .name = try self.allocator.dupe(u8, "Content-Type"),
            .value = try self.allocator.dupe(u8, "application/json"),
        };

        return HttpResponse{
            .status = status,
            .headers = headers,
            .body = body,
        };
    }
};

// ============================================================================
// Tests
// ============================================================================

test "HttpSlotAdapter - initialization" {
    const testing = std.testing;

    var adapter: HttpSlotAdapter = undefined;
    try adapter.initInPlace(testing.allocator, ":memory:");
    defer adapter.deinit();

    try testing.expectEqual(@as(u64, 0), adapter.request_counter.load(.monotonic));
    try testing.expect(adapter.executor.bridge == &adapter.bridge);
}

test "HttpSlotAdapter - 404 response" {
    const testing = std.testing;

    var adapter: HttpSlotAdapter = undefined;
    try adapter.initInPlace(testing.allocator, ":memory:");
    defer adapter.deinit();

    var response = try adapter.handleRequest(.{
        .method = "GET",
        .path = "/nonexistent",
        .headers = &.{},
        .body = "",
    });
    defer response.deinit(testing.allocator);

    try testing.expectEqual(@as(u16, 404), response.status);
    try testing.expect(std.mem.indexOf(u8, response.body, "Not Found") != null);
}

test "HttpSlotAdapter - route registration and lookup" {
    const testing = std.testing;

    var adapter: HttpSlotAdapter = undefined;
    try adapter.initInPlace(testing.allocator, ":memory:");
    defer adapter.deinit();

    const Handler = struct {
        fn handle(_: *const slot_effect_dll.SlotEffectServerAdapter, _: *anyopaque, _: *anyopaque) callconv(.c) c_int {
            return 0;
        }
    };

    try adapter.registry.registerSlotEffectRoute(.GET, "/api/test", Handler.handle, null);

    var response = try adapter.handleRequest(.{
        .method = "GET",
        .path = "/api/test",
        .headers = &.{},
        .body = "",
    });
    defer response.deinit(testing.allocator);

    try testing.expect(response.status != 404);
}

test "HttpSlotAdapter - method parsing" {
    const testing = std.testing;

    var adapter: HttpSlotAdapter = undefined;
    try adapter.initInPlace(testing.allocator, ":memory:");
    defer adapter.deinit();

    try testing.expectEqual(route_registry.HttpMethod.GET, try adapter.parseMethod("GET"));
    try testing.expectEqual(route_registry.HttpMethod.POST, try adapter.parseMethod("POST"));
    try testing.expectEqual(route_registry.HttpMethod.PUT, try adapter.parseMethod("PUT"));
    try testing.expectEqual(route_registry.HttpMethod.PATCH, try adapter.parseMethod("PATCH"));
    try testing.expectEqual(route_registry.HttpMethod.DELETE, try adapter.parseMethod("DELETE"));
    try testing.expectError(error.UnsupportedMethod, adapter.parseMethod("INVALID"));
}

test "HttpSlotAdapter - getPathParam is NUL-terminated" {
    const testing = std.testing;

    var adapter: HttpSlotAdapter = undefined;
    try adapter.initInPlace(testing.allocator, ":memory:");
    defer adapter.deinit();

    const Handler = struct {
        fn handle(_: *zerver.dll_abi.RequestContext, _: *zerver.dll_abi.ResponseBuilder) callconv(.c) c_int {
            const p = getPathParam("id", 2) orelse return 1;
            const s = std.mem.span(p);
            if (!std.mem.eql(u8, s, "abc-123")) return 2;
            if (p[s.len] != 0) return 3;
            return 0;
        }
    };

    try adapter.registry.registerStepRoute(.GET, "/posts/{id}", Handler.handle);

    var response = try adapter.handleRequest(.{
        .method = "GET",
        .path = "/posts/abc-123",
        .headers = &.{},
        .body = "",
    });
    defer response.deinit(testing.allocator);

    try testing.expectEqual(@as(u16, 200), response.status);
}
