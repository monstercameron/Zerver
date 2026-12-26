// tests/unit_tests.zig
/// Unit Tests: Comprehensive test suite for core Zerver modules.
const std = @import("std");
const zerver = @import("zerver");

// ============================================================================
// Router Tests
// ============================================================================

test "router: simple path matching" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var router = try zerver.Router.init(allocator);
    defer router.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const spec = zerver.RouteSpec{
        .before = &.{},
        .steps = &.{},
    };

    try router.addRoute(.GET, "/", spec);

    const match = try router.match(.GET, "/", arena.allocator());
    try std.testing.expect(match != null);
}

test "router: path with parameters" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var router = try zerver.Router.init(allocator);
    defer router.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const spec = zerver.RouteSpec{
        .before = &.{},
        .steps = &.{},
    };

    try router.addRoute(.GET, "/todos/:id", spec);

    const match = try router.match(.GET, "/todos/123", arena.allocator());
    try std.testing.expect(match != null);
    try std.testing.expectEqualStrings("123", match.?.params.get("id").?);
}

test "router: no match returns null" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var router = try zerver.Router.init(allocator);
    defer router.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const spec = zerver.RouteSpec{
        .before = &.{},
        .steps = &.{},
    };

    try router.addRoute(.GET, "/", spec);

    const match = try router.match(.GET, "/nonexistent", arena.allocator());
    try std.testing.expect(match == null);
}

test "router: method matching" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var router = try zerver.Router.init(allocator);
    defer router.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const spec = zerver.RouteSpec{
        .before = &.{},
        .steps = &.{},
    };

    try router.addRoute(.GET, "/", spec);

    const match = try router.match(.POST, "/", arena.allocator());
    try std.testing.expect(match == null);
}

// ============================================================================
// CtxBase Tests
// ============================================================================

test "ctx: slot storage and retrieval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    try ctx.slotPutString(0, "test_value");

    const value = try ctx._get(0, []const u8);
    try std.testing.expect(value != null);
    try std.testing.expectEqualStrings("test_value", value.?);
}

test "ctx: multiple slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    try ctx.slotPutString(0, "slot_0");
    try ctx.slotPutString(1, "slot_1");
    try ctx.slotPutString(2, "slot_2");

    try std.testing.expectEqualStrings("slot_0", (try ctx._get(0, []const u8)).?);
    try std.testing.expectEqualStrings("slot_1", (try ctx._get(1, []const u8)).?);
    try std.testing.expectEqualStrings("slot_2", (try ctx._get(2, []const u8)).?);
}

test "ctx: missing slot returns null" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    const value = try ctx._get(999, []const u8);
    try std.testing.expect(value == null);
}

test "ctx: headers and parameters" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    try ctx.headers.put("authorization", "Bearer token123");
    try ctx.params.put("id", "456");

    try std.testing.expectEqualStrings("Bearer token123", ctx.header("Authorization").?);
    try std.testing.expectEqualStrings("456", ctx.param("id").?);
}

// ============================================================================
// Decision & Effect Tests
// ============================================================================

test "decision: Continue, need, Done, Fail" {
    const cont = zerver.continue_();
    try std.testing.expect(cont == .Continue);

    const effects = [_]zerver.Effect{
        .{ .db_get = .{ .key = "user:123", .token = 0, .timeout_ms = 300, .required = true } },
    };
    const need_dec = zerver.need(.{ .effects = &effects, .mode = .Sequential, .join = .all });
    try std.testing.expect(need_dec == .need);
    try std.testing.expectEqual(@as(usize, 1), need_dec.need.effects.len);

    const done_dec = zerver.done(.{ .status = 200, .body = .{ .complete = "OK" } });
    try std.testing.expect(done_dec == .Done);
    try std.testing.expectEqual(@as(u16, 200), done_dec.Done.status);
    try std.testing.expectEqualStrings("OK", done_dec.Done.body.complete);

    const fail_dec = zerver.fail(404, "todo", "not_found");
    try std.testing.expect(fail_dec == .Fail);
    try std.testing.expectEqual(@as(u16, 404), fail_dec.Fail.kind);
}

test "effect: DbGet, HttpGet, DbPut creation" {
    const db_get = zerver.Effect{
        .db_get = .{ .key = "user:123", .token = 0, .timeout_ms = 300, .required = true },
    };
    try std.testing.expect(db_get == .db_get);
    try std.testing.expectEqualStrings("user:123", db_get.db_get.key);

    const http_get = zerver.Effect{
        .http_get = .{ .url = "https://api.example.com/data", .token = 1, .timeout_ms = 5000, .required = true },
    };
    try std.testing.expect(http_get == .http_get);
    try std.testing.expectEqualStrings("https://api.example.com/data", http_get.http_get.url);

    const db_put = zerver.Effect{
        .db_put = .{ .key = "order:789", .value = "{}", .token = 2, .idem = "order_create_abc123", .required = true },
    };
    try std.testing.expect(db_put == .db_put);
    try std.testing.expectEqualStrings("order_create_abc123", db_put.db_put.idem);
}

// ============================================================================
// Executor & Tracer Tests
// ============================================================================

fn dummy_effect_handler(_: *const zerver.Effect, _: zerver.EffectExecOptions) anyerror!zerver.executor.EffectResult {
    const empty_ptr = @constCast(&[_]u8{});
    return .{ .success = .{ .bytes = empty_ptr[0..], .allocator = null } };
}

test "executor: init" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var executor = zerver.Executor.init(allocator, dummy_effect_handler);
    _ = &executor;
}

test "tracer: record events, toJson, and formatTimeline" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var tracer = zerver.Tracer.init(allocator);
    defer tracer.deinit();

    tracer.recordRequestStart();
    tracer.recordStepStart("test_step");
    tracer.recordEffectStart("db_get");
    tracer.recordEffectEnd("db_get", true);
    tracer.recordStepEnd("test_step", "Continue");
    tracer.recordRequestEnd();

    try std.testing.expect(tracer.eventCount() > 0);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const json = try tracer.toJson(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, json, "events") != null);

    const timeline = try tracer.formatTimeline(allocator);
    defer allocator.free(timeline);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "test_step") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "db_get") != null);
}

// ============================================================================
// Error & Response Tests
// ============================================================================

test "error: ErrorCode constants" {
    try std.testing.expectEqual(@as(u16, 400), zerver.ErrorCode.InvalidInput);
    try std.testing.expectEqual(@as(u16, 401), zerver.ErrorCode.Unauthorized);
    try std.testing.expectEqual(@as(u16, 403), zerver.ErrorCode.Forbidden);
    try std.testing.expectEqual(@as(u16, 404), zerver.ErrorCode.NotFound);
    try std.testing.expectEqual(@as(u16, 500), zerver.ErrorCode.InternalError);
}

test "response: creation" {
    const resp = zerver.Response{
        .status = 200,
        .body = .{ .complete = "Hello, World!" },
    };
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("Hello, World!", resp.body.complete);
}

fn okStep(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    return ctx.textResponse(zerver.HttpStatus.ok, "ok");
}

fn testOnError(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    const status = if (ctx.lastError()) |err| err.kind else zerver.HttpStatus.internal_server_error;
    return ctx.textResponse(status, "error");
}

test "server: 404 omits X-Zerver-Trace when trace_mode=.always and emit_trace_header=false" {
    var srv = try zerver.Server.init(std.testing.allocator, .{
        .addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .on_error = testOnError,
        .trace_mode = .always,
        .emit_trace_header = false,
    }, dummy_effect_handler);
    defer srv.deinit();

    const steps = [_]zerver.Step{zerver.step("ok", okStep)};
    try srv.addRoute(.GET, "/exists", .{ .steps = &steps });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const req_bytes = "GET /does-not-exist HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    const result = try srv.handleRequest(req_bytes, arena.allocator());
    const resp_bytes = result.complete;

    try std.testing.expect(std.mem.indexOf(u8, resp_bytes, "404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_bytes, "X-Zerver-Trace") == null);
}

fn runTestServer(srv: *zerver.Server) void {
    srv.listen() catch {};
}

test "server: idle keep-alive client times out and Server.stop exits promptly" {
    const io = zerver.runtime_io.io();

    var srv = try zerver.Server.init(std.testing.allocator, .{
        .addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .on_error = testOnError,
        .worker_count = 2,
        .max_connections = 8,
        .keep_alive_timeout_ms = 120,
    }, dummy_effect_handler);
    defer srv.deinit();

    const steps = [_]zerver.Step{zerver.step("ok", okStep)};
    try srv.addRoute(.GET, "/ping", .{ .steps = &steps });

    const server_thread = try std.Thread.spawn(.{}, runTestServer, .{&srv});

    // Wait for server to bind ephemeral port.
    var port: u16 = 0;
    var wait_attempts: usize = 0;
    while (wait_attempts < 200) : (wait_attempts += 1) {
        port = srv.boundPort();
        if (port != 0) break;
        zerver.runtime_io.sleepMs(5);
    }
    try std.testing.expect(port != 0);

    const addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };

    // (a) Send one real keep-alive request (must get 200 OK).
    {
        const idle_client = try addr.connect(io, .{ .mode = .stream });
        defer idle_client.close(io);

        var write_buf: [256]u8 = undefined;
        var writer = idle_client.writer(io, &write_buf);
        try writer.interface.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n");
        try writer.interface.flush();

        var resp_buf: [512]u8 = undefined;
        var reader = idle_client.reader(io, &resp_buf);
        const first_bytes = try reader.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, first_bytes, "200 OK") != null);
        reader.interface.toss(first_bytes.len);

        if (@import("builtin").os.tag != .windows) {
            // Stay idle on the same keep-alive connection; server must time it out ~120ms later.
            const t_idle_start = zerver.runtime_io.nowMs();
            const idle_res = reader.interface.peekGreedy(1);
            const t_idle_elapsed = zerver.runtime_io.nowMs() - t_idle_start;
            if (idle_res) |extra| {
                try std.testing.expectEqual(@as(usize, 0), extra.len);
            } else |_| {}
            try std.testing.expect(t_idle_elapsed >= 80 and t_idle_elapsed < 1500);
        }
    }

    // (b) Verify Server.stop() exits promptly.
    const t_stop_start = zerver.runtime_io.nowMs();
    srv.stop();
    server_thread.join();
    const t_stop_elapsed = zerver.runtime_io.nowMs() - t_stop_start;
    try std.testing.expect(t_stop_elapsed < 1500);
}
