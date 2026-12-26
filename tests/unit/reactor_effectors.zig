// tests/unit/reactor_effectors.zig
const std = @import("std");
const zerver = @import("zerver");

const EffectDispatcher = zerver.reactor_effectors.EffectDispatcher;
const DispatchError = zerver.reactor_effectors.DispatchError;
const Context = zerver.reactor_effectors.Context;
const EffectResult = zerver.EffectResult;
const JobSystem = zerver.reactor_job_system.JobSystem;

fn makeContext(loop: *zerver.libuv_reactor.Loop, jobs: *JobSystem) Context {
    return Context{
        .allocator = std.testing.allocator,
        .loop = loop,
        .jobs = jobs,
    };
}

test "real compute_task and kv_cache handlers execute without stubs" {
    defer zerver.reactor_effectors.deinitGlobalKvCache();

    var loop: zerver.libuv_reactor.Loop = undefined;
    try loop.initInPlace();
    defer loop.deinit() catch {};

    var jobs: JobSystem = undefined;
    try jobs.init(.{ .allocator = std.testing.allocator, .worker_count = 0 });
    defer jobs.deinit();

    var dispatcher = EffectDispatcher.init();
    var ctx = makeContext(&loop, &jobs);

    // Compute task: uppercase
    var up_res = try dispatcher.dispatch(&ctx, .{ .compute_task = .{
        .operation = "uppercase:zerver",
        .token = 1,
    } });
    defer up_res.deinit();
    try std.testing.expect(up_res == .success);
    try std.testing.expectEqualStrings("ZERVER", up_res.success.bytes);

    // KV cache: set -> get -> delete -> get miss
    var set_res = try dispatcher.dispatch(&ctx, .{ .kv_cache_set = .{
        .key = "session:42",
        .value = "active",
        .token = 2,
        .ttl_ms = 60_000,
    } });
    defer set_res.deinit();
    try std.testing.expect(set_res == .success);

    var get_res = try dispatcher.dispatch(&ctx, .{ .kv_cache_get = .{
        .key = "session:42",
        .token = 3,
    } });
    defer get_res.deinit();
    try std.testing.expect(get_res == .success);
    try std.testing.expectEqualStrings("active", get_res.success.bytes);

    var del_res = try dispatcher.dispatch(&ctx, .{ .kv_cache_delete = .{
        .key = "session:42",
        .token = 4,
    } });
    defer del_res.deinit();
    try std.testing.expect(del_res == .success);

    var miss_res = try dispatcher.dispatch(&ctx, .{ .kv_cache_get = .{
        .key = "session:42",
        .token = 5,
    } });
    defer miss_res.deinit();
    try std.testing.expect(miss_res == .failure);
    try std.testing.expectEqual(zerver.ErrorCode.NotFound, miss_res.failure.kind);
}

test "default invalid URI and uninitialized db handlers return structured failures" {
    var loop: zerver.libuv_reactor.Loop = undefined;
    try loop.initInPlace();
    defer loop.deinit() catch {};

    var jobs: JobSystem = undefined;
    try jobs.init(.{ .allocator = std.testing.allocator, .worker_count = 0 });
    defer jobs.deinit();

    var dispatcher = EffectDispatcher.init();
    var ctx = makeContext(&loop, &jobs);

    // Invalid URI scheme returns BadRequest without making any network request
    var bad_uri_res = try dispatcher.dispatch(&ctx, .{ .http_get = .{
        .url = "ftp://invalid.local/resource",
        .token = 1,
    } });
    defer bad_uri_res.deinit();
    try std.testing.expect(bad_uri_res == .failure);
    try std.testing.expectEqual(zerver.ErrorCode.BadRequest, bad_uri_res.failure.kind);

    // DB effects without initialized runtime_global return ServiceUnavailable
    if (zerver.runtime_global.maybeGet() == null) {
        var db_res = try dispatcher.dispatch(&ctx, .{ .db_get = .{
            .key = "user:1",
            .token = 2,
        } });
        defer db_res.deinit();
        try std.testing.expect(db_res == .failure);
        try std.testing.expectEqual(zerver.ErrorCode.ServiceUnavailable, db_res.failure.kind);
        try std.testing.expectEqualStrings("runtime_not_initialized", db_res.failure.ctx.key);
    }
}

test "custom handler dispatch returns owned success and failure results" {
    var loop: zerver.libuv_reactor.Loop = undefined;
    try loop.initInPlace();
    defer loop.deinit() catch {};

    var jobs: JobSystem = undefined;
    try jobs.init(.{ .allocator = std.testing.allocator, .worker_count = 0 });
    defer jobs.deinit();

    var dispatcher = EffectDispatcher.init();
    dispatcher.setHttpGetHandler(httpGetStub);
    dispatcher.setHttpPostHandler(httpPostFailStub);

    var ctx = makeContext(&loop, &jobs);

    var get_res = try dispatcher.dispatch(&ctx, .{ .http_get = .{
        .url = "http://stub.local/data",
        .token = 0,
    } });
    defer get_res.deinit();
    try std.testing.expect(get_res == .success);
    try std.testing.expectEqualStrings("stub-ok", get_res.success.bytes);

    var post_res = try dispatcher.dispatch(&ctx, .{ .http_post = .{
        .url = "http://stub.local/fail",
        .body = "{}",
        .token = 1,
    } });
    defer post_res.deinit();
    try std.testing.expect(post_res == .failure);
    try std.testing.expectEqual(zerver.ErrorCode.ServiceUnavailable, post_res.failure.kind);
    try std.testing.expectEqualStrings("upstream_down", post_res.failure.ctx.key);
}

fn httpGetStub(ctx: *Context, payload: zerver.types.HttpGet) DispatchError!EffectResult {
    std.debug.assert(std.mem.eql(u8, payload.url, "http://stub.local/data"));
    const body = ctx.allocator.dupe(u8, "stub-ok") catch {
        return .{ .failure = .{
            .kind = zerver.ErrorCode.InternalServerError,
            .ctx = .{ .what = "http", .key = "oom" },
        } };
    };
    return .{ .success = .{
        .bytes = body,
        .allocator = ctx.allocator,
    } };
}

fn httpPostFailStub(_: *Context, payload: zerver.types.HttpPost) DispatchError!EffectResult {
    std.debug.assert(std.mem.eql(u8, payload.url, "http://stub.local/fail"));
    return .{ .failure = .{
        .kind = zerver.ErrorCode.ServiceUnavailable,
        .ctx = .{ .what = "http", .key = "upstream_down" },
    } };
}
