// tests/unit/continuation_tests.zig
/// Tests for continuation resume logic, saga compensation rollback, and circuit breaker integration.
const std = @import("std");
const zerver = @import("zerver");

const db_get_effect = [_]zerver.Effect{
    .{ .db_get = .{
        .key = "test:123",
        .token = 2,
        .required = true,
    } },
};

const user_get_effect = [_]zerver.Effect{
    .{ .db_get = .{
        .key = "users:123",
        .token = 1,
        .required = true,
    } },
};

const data_get_effect = [_]zerver.Effect{
    .{ .db_get = .{
        .key = "data:processed",
        .token = 2,
        .required = true,
    } },
};

fn stepRequestEffect(_: *zerver.CtxBase) anyerror!zerver.Decision {
    return zerver.need(.{
        .effects = &db_get_effect,
        .mode = .Sequential,
        .join = .all,
        .continuation = continuationHandleResult,
    });
}

fn continuationHandleResult(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    const result = (try ctx._get(2, []const u8)) orelse return zerver.fail(zerver.ErrorCode.NotFound, "result", "missing");
    return zerver.done(.{
        .status = 200,
        .body = .{ .complete = result },
    });
}

fn stepFirstEffect(_: *zerver.CtxBase) anyerror!zerver.Decision {
    return zerver.need(.{
        .effects = &user_get_effect,
        .mode = .Sequential,
        .join = .all,
        .continuation = continuationAfterLoadUser,
    });
}

fn continuationAfterLoadUser(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    _ = (try ctx._get(1, []const u8)) orelse return zerver.fail(zerver.ErrorCode.NotFound, "user", "not_found");
    return zerver.need(.{
        .effects = &data_get_effect,
        .mode = .Sequential,
        .join = .all,
        .continuation = continuationAfterProcess,
    });
}

fn continuationAfterProcess(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    const state = (try ctx._get(0, u32)) orelse return zerver.fail(zerver.ErrorCode.InternalError, "context", "missing_state");
    const processed = (try ctx._get(2, []const u8)) orelse return zerver.fail(zerver.ErrorCode.NotFound, "data", "missing");
    if (state != 42) return zerver.fail(zerver.ErrorCode.InternalError, "context", "wrong_state");
    return zerver.done(.{
        .status = 200,
        .body = .{ .complete = processed },
    });
}

test "continuation: basic effect resume" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    var decision = try stepRequestEffect(&ctx);
    switch (decision) {
        .need => |n| {
            try std.testing.expectEqual(@as(usize, 1), n.effects.len);
            try ctx._put(2, @as([]const u8, "result_data"));

            const cont = n.continuation orelse return error.MissingContinuation;
            decision = try cont(&ctx);

            switch (decision) {
                .Done => |response| {
                    try std.testing.expectEqual(@as(u16, 200), response.status);
                    try std.testing.expectEqualStrings("result_data", response.body.complete);
                },
                else => return error.ExpectedDone,
            }
        },
        else => return error.ExpectedNeed,
    }
}

test "continuation: multi-step chain preserves context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    try ctx._put(0, @as(u32, 42));

    var decision = try stepFirstEffect(&ctx);
    try std.testing.expect(decision == .need);
    try ctx._put(1, @as([]const u8, "alice"));

    decision = try decision.need.continuation.?(&ctx);
    try std.testing.expect(decision == .need);
    try ctx._put(2, @as([]const u8, "processed_alice"));

    decision = try decision.need.continuation.?(&ctx);
    switch (decision) {
        .Done => |resp| {
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expectEqualStrings("processed_alice", resp.body.complete);
        },
        else => return error.ExpectedDone,
    }
}

test "continuation: missing slot returns Fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    const decision = try continuationHandleResult(&ctx);
    switch (decision) {
        .Fail => |err| {
            try std.testing.expectEqual(zerver.ErrorCode.NotFound, err.kind);
            try std.testing.expectEqualStrings("result", err.ctx.what);
        },
        else => return error.ExpectedFail,
    }
}

// Track LIFO compensation execution order via Executor + SagaLog
var g_comp_log: [4]u8 = undefined;
var g_comp_len: usize = 0;

fn sagaEffectHandler(effect: *const zerver.Effect, _: zerver.EffectExecOptions) anyerror!zerver.EffectResult {
    switch (effect.*) {
        .db_put => |p| {
            if (std.mem.eql(u8, p.key, "fail_step")) {
                return .{ .failure = .{
                    .kind = zerver.ErrorCode.InternalServerError,
                    .ctx = .{ .what = "db", .key = "write_failed" },
                } };
            }
            return .{ .success = .{ .bytes = @constCast("ok"), .allocator = null } };
        },
        .db_del => |d| {
            if (g_comp_len < g_comp_log.len and d.key.len > 0) {
                g_comp_log[g_comp_len] = d.key[d.key.len - 1];
                g_comp_len += 1;
            }
            return .{ .success = .{ .bytes = @constCast("deleted"), .allocator = null } };
        },
        else => return .{ .success = .{ .bytes = @constCast("ok"), .allocator = null } },
    }
}

fn stepWithSagaFailure(_: *zerver.CtxBase) anyerror!zerver.Decision {
    const effects = [_]zerver.Effect{
        zerver.Effect.dbPut(1, "fail_step", "v"),
    };
    const comps = [_]zerver.Compensation{
        .{ .label = "undo_1", .trigger = .on_failure, .effect = zerver.Effect.dbDel(10, "step_A") },
        .{ .label = "undo_2", .trigger = .on_failure, .effect = zerver.Effect.dbDel(11, "step_B") },
    };
    return zerver.need(.{
        .effects = &effects,
        .mode = .Sequential,
        .join = .all,
        .compensations = &comps,
    });
}

test "executor: executes saga compensations in LIFO order on failure" {
    g_comp_len = 0;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    var exec = zerver.Executor.init(std.testing.allocator, sagaEffectHandler);
    const decision = try exec.executeStep(&ctx, stepWithSagaFailure);
    try std.testing.expect(decision == .Fail);
    try std.testing.expectEqual(@as(usize, 2), g_comp_len);
    // LIFO: step_B undone before step_A
    try std.testing.expectEqualStrings("BA", g_comp_log[0..g_comp_len]);
}

var g_cb_calls: usize = 0;

fn alwaysFailEffect(_: *const zerver.Effect, _: zerver.EffectExecOptions) anyerror!zerver.EffectResult {
    g_cb_calls += 1;
    return .{ .failure = .{
        .kind = zerver.ErrorCode.BadGateway,
        .ctx = .{ .what = "http", .key = "down" },
    } };
}

fn stepCallExternal(_: *zerver.CtxBase) anyerror!zerver.Decision {
    const effects = [_]zerver.Effect{
        zerver.Effect.httpGet(1, "https://payments.example.com/charge"),
    };
    return zerver.need(.{
        .effects = &effects,
        .mode = .Sequential,
        .join = .all,
    });
}

test "executor: circuit breaker trips and short-circuits failing targets" {
    g_cb_calls = 0;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var pool = zerver.CircuitBreakerPool.init(std.testing.allocator);
    defer pool.deinit();
    _ = try pool.get("https://payments.example.com/charge", 2, 1, 60_000);

    var exec = zerver.Executor.initWithCircuitBreakers(std.testing.allocator, alwaysFailEffect, &pool);

    // First 2 failures trip the breaker
    var ctx1 = try zerver.CtxBase.init(arena.allocator());
    defer ctx1.deinit();
    const d1 = try exec.executeStep(&ctx1, stepCallExternal);
    try std.testing.expect(d1 == .Fail);

    var ctx2 = try zerver.CtxBase.init(arena.allocator());
    defer ctx2.deinit();
    const d2 = try exec.executeStep(&ctx2, stepCallExternal);
    try std.testing.expect(d2 == .Fail);
    try std.testing.expectEqual(@as(usize, 2), g_cb_calls);

    // 3rd call must be short-circuited by open circuit breaker without invoking handler
    var ctx3 = try zerver.CtxBase.init(arena.allocator());
    defer ctx3.deinit();
    const d3 = try exec.executeStep(&ctx3, stepCallExternal);
    try std.testing.expect(d3 == .Fail);
    try std.testing.expectEqual(zerver.ErrorCode.ServiceUnavailable, d3.Fail.kind);
    try std.testing.expectEqualStrings("circuit_breaker", d3.Fail.ctx.what);
    try std.testing.expectEqual(@as(usize, 2), g_cb_calls);
}

var g_straggler_done = std.atomic.Value(bool).init(false);
var g_straggler_key_intact = std.atomic.Value(bool).init(false);

fn stragglerDbGetHandler(_: *zerver.runtime.reactor.effectors.Context, get: zerver.types.DbGet) zerver.runtime.reactor.effectors.DispatchError!zerver.EffectResult {
    if (std.mem.startsWith(u8, get.key, "slow:")) {
        // Sleep long enough that the caller wakes early (.any) and frees
        // both request_arena and stack Telemetry/Tracer before we read get.key.
        zerver.runtime_io.sleepMs(60);
        const intact = std.mem.eql(u8, get.key, "slow:straggler-arena-payload-0123456789");
        g_straggler_key_intact.store(intact, .release);
        g_straggler_done.store(true, .release);
        return .{ .success = .{ .bytes = @constCast("slow_ok"), .allocator = null } };
    }
    return .{ .success = .{ .bytes = @constCast("fast_ok"), .allocator = null } };
}

fn fallbackStragglerHandler(_: *const zerver.Effect, _: zerver.EffectExecOptions) anyerror!zerver.EffectResult {
    return .{ .success = .{ .bytes = @constCast("fallback"), .allocator = null } };
}

fn stepParallelAnyArenaStrings(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    // Allocate both keys inside the per-request arena (which is destroyed immediately on return).
    const fast_key = ctx.bufFmt("fast:{s}", .{"immediate"});
    const slow_key = ctx.bufFmt("slow:{s}", .{"straggler-arena-payload-0123456789"});
    const effects = [_]zerver.Effect{
        zerver.Effect.dbGet(1, fast_key),
        zerver.Effect.dbGet(2, slow_key),
    };
    return ctx.runEffectsParallel(.any, &effects);
}

fn runParallelEarlyWakeOnInnerStack(allocator: std.mem.Allocator) !void {
    // Request arena + stack-allocated Tracer & Telemetry all die when this helper returns.
    var request_arena = std.heap.ArenaAllocator.init(allocator);
    defer request_arena.deinit();

    var tracer = zerver.Tracer.init(allocator);
    defer tracer.deinit();

    var telem = try zerver.Telemetry.init(allocator, &tracer, .{});
    defer telem.deinit();

    var ctx = try zerver.CtxBase.init(request_arena.allocator());
    defer ctx.deinit();

    var exec = zerver.Executor.init(allocator, fallbackStragglerHandler);
    exec.telemetry_ctx = &telem;
    const decision = try exec.executeStep(&ctx, stepParallelAnyArenaStrings);
    try std.testing.expect(decision == .Continue);
    const fast_val = (try ctx.slotGetString(1)) orelse return error.MissingFastResult;
    try std.testing.expectEqualStrings("fast_ok", fast_val);
}

test "executor: parallel reactor early wake (.any) keeps cloned effects safe after request arena and telemetry teardown" {
    const alloc = std.testing.allocator;
    g_straggler_done.store(false, .release);
    g_straggler_key_intact.store(false, .release);

    const cfg = zerver.runtime.config.AppConfig{
        .database = .{
            .driver = try alloc.dupe(u8, "sqlite"),
            .path = try alloc.dupe(u8, ":memory:"),
            .pool_size = 1,
        },
        .reactor = .{
            .enabled = true,
            .continuation_pool = .{ .size = 1, .queue_capacity = 16 },
            .effector_pool = .{ .size = 2, .queue_capacity = 16 },
            .compute_pool = .{ .kind = .disabled, .size = 0, .queue_capacity = 0 },
        },
        .observability = .{
            .service_name = try alloc.dupe(u8, "test"),
            .service_version = try alloc.dupe(u8, "0.1.0"),
            .environment = try alloc.dupe(u8, "test"),
            .scope_name = try alloc.dupe(u8, "test"),
            .scope_version = try alloc.dupe(u8, "0.1.0"),
            .autodetect_enabled = false,
            .autodetect_host = try alloc.dupe(u8, ""),
            .autodetect_port = 0,
            .autodetect_path = try alloc.dupe(u8, ""),
            .autodetect_scheme = try alloc.dupe(u8, ""),
        },
        .server = .{},
    };

    const resources = try zerver.runtime.global.createAndSet(alloc, cfg);
    defer zerver.runtime.global.destroyAndClear(alloc);

    const dispatcher = resources.reactorEffectDispatcher().?;
    dispatcher.setDbGetHandler(stragglerDbGetHandler);

    // Run on an inner stack frame so request_arena, Tracer, and Telemetry are all torn down
    // while the 60ms straggler job is still running on a reactor worker thread.
    try runParallelEarlyWakeOnInnerStack(alloc);

    // Wait for straggler job to complete and verify its deep-copied key remained intact.
    var waited: usize = 0;
    while (!g_straggler_done.load(.acquire) and waited < 200) : (waited += 1) {
        zerver.runtime_io.sleepMs(5);
    }
    try std.testing.expect(g_straggler_done.load(.acquire));
    try std.testing.expect(g_straggler_key_intact.load(.acquire));
}
