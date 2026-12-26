// src/zupervisor/slot_effect_integration_test.zig
/// Integration tests for Zupervisor's slot-effect DLL bridge running directly
/// on the single canonical `zerver` engine.

const std = @import("std");
const testing = std.testing;
const zerver = @import("zerver");
const slot_effect_dll = @import("slot_effect_dll.zig");
const slot_effect_executor = @import("slot_effect_executor.zig");
const route_registry = @import("route_registry.zig");
const http_slot_adapter = @import("http_slot_adapter.zig");
const ipc_server = @import("ipc_server.zig");

// ============================================================================
// Test slot schema (canonical zerver.SlotSchema)
// ============================================================================

const TestSlot = enum(u32) {
    input_data = 0,
    processed_data = 1,
    output_data = 2,
    persisted_data = 3,
};

fn testSlotType(comptime slot: TestSlot) type {
    return switch (slot) {
        .input_data => []const u8,
        .processed_data => u32,
        .output_data => []const u8,
        .persisted_data => []const u8,
    };
}

const TestSchema = zerver.SlotSchema(TestSlot, testSlotType);

// ============================================================================
// Test steps (canonical zerver.CtxView)
// ============================================================================

const ProcessView = zerver.CtxView(.{
    .slotTypeFn = testSlotType,
    .reads = &.{TestSlot.input_data},
    .writes = &.{TestSlot.processed_data},
});

fn processStep(ctx: *ProcessView) !zerver.Decision {
    const input = try ctx.require(.input_data);
    try ctx.put(.processed_data, @intCast(input.len));
    return zerver.continue_();
}

const OutputView = zerver.CtxView(.{
    .slotTypeFn = testSlotType,
    .reads = &.{TestSlot.processed_data},
    .writes = &.{TestSlot.output_data},
});

fn outputStep(ctx: *OutputView) !zerver.Decision {
    const value = try ctx.require(.processed_data);
    const output = try std.fmt.allocPrint(ctx.base.allocator, "Processed: {d}", .{value});
    try ctx.put(.output_data, output);
    return zerver.done(.{
        .status = 200,
        .body = .{ .complete = output },
    });
}

const PersistWriteView = zerver.CtxView(.{
    .slotTypeFn = testSlotType,
    .reads = &.{TestSlot.input_data},
    .writes = &.{TestSlot.persisted_data},
});

fn persistWriteStep(ctx: *PersistWriteView) !zerver.Decision {
    const input = try ctx.require(.input_data);
    return ctx.base.runEffects(&.{ctx.dbPut(.persisted_data, "greeting", input)});
}

const PersistReadView = zerver.CtxView(.{
    .slotTypeFn = testSlotType,
    .reads = &.{TestSlot.persisted_data},
    .writes = &.{TestSlot.output_data},
});

fn persistReadStep(ctx: *PersistReadView) !zerver.Decision {
    const val = try ctx.require(.persisted_data);
    try ctx.put(.output_data, val);
    return zerver.done(.{
        .status = 200,
        .body = .{ .complete = val },
    });
}

fn testHandler(
    server: *const slot_effect_dll.SlotEffectServerAdapter,
    request: *anyopaque,
    response: *anyopaque,
) callconv(.c) c_int {
    _ = server;
    _ = request;
    _ = response;
    return 0;
}

// ============================================================================
// Integration tests
// ============================================================================

test "SlotEffectBridge - full lifecycle" {
    var bridge = try slot_effect_dll.SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    const ctx = try bridge.createContext("test-req-001");
    defer bridge.destroyContext(ctx);

    try testing.expect((try ctx.slotGetString(0)) == null);
    try testing.expectEqualStrings("test-req-001", ctx.requestId());
}

test "SlotEffectBridge - context initialization via adapter" {
    var bridge = try slot_effect_dll.SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var dummy_router: u32 = 0;
    const adapter = bridge.buildAdapter(@ptrCast(&dummy_router));

    const ctx_ptr = adapter.createSlotContext(
        adapter.runtime_resources,
        "test-req-002",
        12,
    );
    try testing.expect(ctx_ptr != null);

    adapter.destroySlotContext(ctx_ptr.?);
}

test "RouteRegistry - mixed route types" {
    var registry = route_registry.RouteRegistry.init(testing.allocator);
    defer registry.deinit();

    const StepHandler = struct {
        fn handle(_: *zerver.dll_abi.RequestContext, _: *zerver.dll_abi.ResponseBuilder) callconv(.c) c_int {
            return 0;
        }
    };

    try registry.registerStepRoute(.GET, "/api/legacy", StepHandler.handle);
    try registry.registerSlotEffectRoute(
        .POST,
        "/api/slot-effect",
        testHandler,
        .{
            .description = "Slot-effect endpoint",
            .max_body_size = 2048,
            .timeout_ms = 5000,
            .requires_auth = false,
        },
    );

    try testing.expectEqual(@as(usize, 2), registry.count());

    const legacy_route = registry.findRoute(.GET, "/api/legacy");
    try testing.expect(legacy_route != null);
    try testing.expect(legacy_route.?.handler == .step_pipeline);

    const slot_route = registry.findRoute(.POST, "/api/slot-effect");
    try testing.expect(slot_route != null);
    try testing.expect(slot_route.?.handler == .slot_effect);
    try testing.expect(slot_route.?.metadata != null);
}

test "RouteRegistry - DLL route registration" {
    var registry = route_registry.RouteRegistry.init(testing.allocator);
    defer registry.deinit();

    const dll_routes = [_]slot_effect_dll.SlotEffectRoute{
        .{ .method = 0, .path = "/api/users", .path_len = 10, .handler = testHandler, .metadata = null },
        .{ .method = 1, .path = "/api/users", .path_len = 10, .handler = testHandler, .metadata = null },
    };

    try registry.registerDllRoutes(&dll_routes);
    try testing.expectEqual(@as(usize, 2), registry.count());
}

test "Dispatcher - route dispatch and 404" {
    var registry = route_registry.RouteRegistry.init(testing.allocator);
    defer registry.deinit();

    var bridge = try slot_effect_dll.SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var dispatcher = route_registry.Dispatcher.init(testing.allocator, &registry, &bridge);

    try registry.registerSlotEffectRoute(.GET, "/api/test", testHandler, null);

    var dummy_request: u32 = 0;
    var dummy_response: u32 = 0;

    const result = try dispatcher.dispatch(.GET, "/api/test", @ptrCast(&dummy_request), @ptrCast(&dummy_response));
    try testing.expectEqual(@as(c_int, 0), result);

    try testing.expectError(
        error.RouteNotFound,
        dispatcher.dispatch(.GET, "/api/nonexistent", @ptrCast(&dummy_request), @ptrCast(&dummy_response)),
    );
}

test "Integration - canonical zerver pipeline execution with bridge" {
    var bridge = try slot_effect_dll.SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var executor = slot_effect_executor.PipelineExecutor.init(testing.allocator, &bridge);

    const ctx = try bridge.createContext("test-pipeline-001");
    defer bridge.destroyContext(ctx);

    const SeedView = zerver.CtxView(.{
        .slotTypeFn = testSlotType,
        .reads = &.{},
        .writes = &.{TestSlot.input_data},
    });
    const seed = SeedView{ .base = ctx };
    try seed.put(.input_data, "Hello, World!");

    const steps = [_]zerver.Step{
        zerver.step("process", processStep),
        zerver.step("output", outputStep),
    };

    const response = try executor.execute(ctx, &steps);
    try testing.expectEqual(@as(u16, 200), response.status);
    try testing.expectEqualStrings("Processed: 13", response.body.complete);
}

test "Integration - canonical zerver SQLite effect pipeline" {
    var bridge = try slot_effect_dll.SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var executor = slot_effect_executor.PipelineExecutor.init(testing.allocator, &bridge);

    const ctx = try bridge.createContext("test-sqlite-pipeline-001");
    defer bridge.destroyContext(ctx);

    const SeedView = zerver.CtxView(.{
        .slotTypeFn = testSlotType,
        .reads = &.{},
        .writes = &.{TestSlot.input_data},
    });
    const seed = SeedView{ .base = ctx };
    try seed.put(.input_data, "hello-sqlite");

    const steps = [_]zerver.Step{
        zerver.step("persist_write", persistWriteStep),
        zerver.step("persist_read", persistReadStep),
    };

    const response = try executor.execute(ctx, &steps);
    try testing.expectEqual(@as(u16, 200), response.status);
    try testing.expectEqualStrings("hello-sqlite", response.body.complete);
}

test "Integration - error handling in pipeline" {
    var bridge = try slot_effect_dll.SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var executor = slot_effect_executor.PipelineExecutor.init(testing.allocator, &bridge);

    const ctx = try bridge.createContext("test-error-001");
    defer bridge.destroyContext(ctx);

    const steps = [_]zerver.Step{
        zerver.step("process", processStep),
    };

    // Missing required slot triggers Executor crash-to-500 Fail response
    const response = try executor.execute(ctx, &steps);
    try testing.expect(response.status >= 400);
}

test "Integration - schema validation" {
    TestSchema.verifyExhaustive();
    try testing.expectEqual(@as(u32, 0), TestSchema.slotId(.input_data));
    try testing.expectEqual(@as(u32, 1), TestSchema.slotId(.processed_data));
    try testing.expectEqual(@as(u32, 2), TestSchema.slotId(.output_data));
    try testing.expect(TestSchema.TypeOf(.input_data) == []const u8);
}

test "Regression - HttpSlotAdapter bridge pointer validity and getPathParam NUL termination" {
    var adapter: http_slot_adapter.HttpSlotAdapter = undefined;
    try adapter.initInPlace(testing.allocator, ":memory:");
    defer adapter.deinit();

    try testing.expect(adapter.executor.bridge == &adapter.bridge);

    const ParamCheck = struct {
        fn handle(_: *zerver.dll_abi.RequestContext, _: *zerver.dll_abi.ResponseBuilder) callconv(.c) c_int {
            const raw = http_slot_adapter.getPathParam("slug", 4) orelse return 1;
            const span = std.mem.span(raw);
            if (!std.mem.eql(u8, span, "hello-world")) return 2;
            if (raw[span.len] != 0) return 3;
            return 0;
        }
    };

    try adapter.registry.registerStepRoute(.GET, "/articles/{slug}", ParamCheck.handle);

    var response = try adapter.handleRequest(.{
        .method = "GET",
        .path = "/articles/hello-world",
        .headers = &.{},
        .body = "",
    });
    defer response.deinit(testing.allocator);

    try testing.expectEqual(@as(u16, 200), response.status);
}

// ============================================================================
// End-to-End IPC Loopback Tests
// ============================================================================

var g_ipc_requests_seen = std.atomic.Value(u32).init(0);

fn testEchoIpcHandler(
    allocator: std.mem.Allocator,
    request: *const zerver.ipc_types.IPCRequest,
) anyerror!zerver.ipc_types.IPCResponse {
    const seq = g_ipc_requests_seen.fetchAdd(1, .acq_rel) + 1;

    var headers = try allocator.alloc(zerver.ipc_types.Header, request.headers.len + 2);
    var built: usize = 0;
    errdefer {
        for (headers[0..built]) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(headers);
    }

    for (request.headers, 0..) |h, i| {
        const name = try allocator.dupe(u8, h.name);
        errdefer allocator.free(name);
        const value = try allocator.dupe(u8, h.value);
        headers[i] = .{ .name = name, .value = value };
        built += 1;
    }

    {
        const name = try allocator.dupe(u8, "X-Echo-Path");
        errdefer allocator.free(name);
        const value = try allocator.dupe(u8, request.path);
        headers[built] = .{ .name = name, .value = value };
        built += 1;
    }
    {
        const name = try allocator.dupe(u8, "X-Request-Seq");
        errdefer allocator.free(name);
        const value = try std.fmt.allocPrint(allocator, "{d}", .{seq});
        headers[built] = .{ .name = name, .value = value };
        built += 1;
    }

    const body = try allocator.dupe(u8, request.body);
    const status: u16 = if (request.method == .POST) 201 else 200;

    return .{
        .request_id = request.request_id,
        .status = status,
        .headers = headers,
        .body = body,
        .processing_time_us = 7,
    };
}

fn writeTestJsonString(writer: *std.Io.Writer, s: []const u8) !void {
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

fn sendAndRecvIpcFrame(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    request: *const zerver.ipc_types.IPCRequest,
) ![]u8 {
    var req_out = std.Io.Writer.Allocating.init(allocator);
    defer req_out.deinit();
    const jw = &req_out.writer;

    try jw.print("{{\"request_id\":{d},\"method\":{d},\"path\":", .{
        request.request_id,
        @backingInt(request.method),
    });
    try writeTestJsonString(jw, request.path);
    try jw.writeAll(",\"headers\":[");
    for (request.headers, 0..) |h, i| {
        if (i > 0) try jw.writeAll(",");
        try jw.writeAll("{\"name\":");
        try writeTestJsonString(jw, h.name);
        try jw.writeAll(",\"value\":");
        try writeTestJsonString(jw, h.value);
        try jw.writeAll("}");
    }
    try jw.writeAll("],\"body\":");
    try writeTestJsonString(jw, request.body);
    try jw.writeAll(",\"remote_addr\":");
    try writeTestJsonString(jw, request.remote_addr);
    try jw.print(",\"timestamp_ns\":{d}}}", .{request.timestamp_ns});

    const payload = req_out.written();
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(payload.len), .big);

    try writer.writeAll(&len_buf);
    try writer.writeAll(payload);
    try writer.flush();

    var resp_len_buf: [4]u8 = undefined;
    try reader.readSliceAll(&resp_len_buf);
    const resp_len = std.mem.readInt(u32, &resp_len_buf, .big);
    try testing.expect(resp_len <= ipc_server.MAX_IPC_MESSAGE_SIZE);

    const resp_bytes = try allocator.alloc(u8, resp_len);
    errdefer allocator.free(resp_bytes);
    try reader.readSliceAll(resp_bytes);
    return resp_bytes;
}

test "IPCServer - persistent connection loopback round-trip with JSON escaping" {
    g_ipc_requests_seen.store(0, .release);

    const io = zerver.runtime_io.io();

    var server = try ipc_server.IPCServer.init(testing.allocator, "127.0.0.1:0", &testEchoIpcHandler);
    errdefer server.deinit();
    try server.start();

    const port = server.localPort() orelse return error.MissingLocalPort;

    const AcceptCtx = struct {
        fn run(srv: *ipc_server.IPCServer) void {
            srv.acceptLoop() catch {};
        }
    };
    const accept_thread = try std.Thread.spawn(.{}, AcceptCtx.run, .{&server});

    var client_closed = false;
    defer {
        server.stop();
        accept_thread.join();
        server.waitForIdle();
        server.deinit();
    }

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer if (!client_closed) stream.close(io);

    var read_buf: [8192]u8 = undefined;
    var write_buf: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);

    const special_header_val = "v=\"quoted\"\nline2\\path\tend";
    const special_body = "{\"msg\":\"hello \\\"world\\\"\\nline2\",\"raw\":\"a\\b\tc\"}";
    const req1 = zerver.ipc_types.IPCRequest{
        .request_id = 101,
        .method = .POST,
        .path = "/api/echo",
        .headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "X-Special", .value = special_header_val },
        },
        .body = special_body,
        .remote_addr = "127.0.0.1",
        .timestamp_ns = 123456789,
    };

    const resp1_raw = try sendAndRecvIpcFrame(testing.allocator, &reader.interface, &writer.interface, &req1);
    defer testing.allocator.free(resp1_raw);

    const parsed1 = try std.json.parseFromSlice(std.json.Value, testing.allocator, resp1_raw, .{});
    defer parsed1.deinit();
    const root1 = parsed1.value.object;
    try testing.expectEqual(@as(i64, 101), root1.get("request_id").?.integer);
    try testing.expectEqual(@as(i64, 201), root1.get("status").?.integer);
    try testing.expectEqualStrings(special_body, root1.get("body").?.string);

    const headers1 = root1.get("headers").?.array.items;
    try testing.expectEqual(@as(usize, 4), headers1.len);
    try testing.expectEqualStrings("X-Special", headers1[1].object.get("name").?.string);
    try testing.expectEqualStrings(special_header_val, headers1[1].object.get("value").?.string);

    const body2 = "second-request\nwith\ttabs";
    const req2 = zerver.ipc_types.IPCRequest{
        .request_id = 102,
        .method = .GET,
        .path = "/api/second",
        .headers = &.{.{ .name = "X-Reuse", .value = "true" }},
        .body = body2,
        .remote_addr = "127.0.0.1",
        .timestamp_ns = 223456789,
    };

    const resp2_raw = try sendAndRecvIpcFrame(testing.allocator, &reader.interface, &writer.interface, &req2);
    defer testing.allocator.free(resp2_raw);

    const parsed2 = try std.json.parseFromSlice(std.json.Value, testing.allocator, resp2_raw, .{});
    defer parsed2.deinit();
    const root2 = parsed2.value.object;
    try testing.expectEqual(@as(i64, 102), root2.get("request_id").?.integer);
    try testing.expectEqual(@as(i64, 200), root2.get("status").?.integer);
    try testing.expectEqualStrings(body2, root2.get("body").?.string);

    stream.close(io);
    client_closed = true;

    try testing.expectEqual(@as(u32, 2), g_ipc_requests_seen.load(.acquire));
}
