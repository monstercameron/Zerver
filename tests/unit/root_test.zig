// tests/unit/root_test.zig
const std = @import("std");
const zerver = @import("zerver");

fn sampleStep(ctx: *zerver.CtxBase) !zerver.Decision {
    ctx.status_code = 201;
    return zerver.done(.{
        .status = 201,
        .body = .{ .complete = "ok" },
    });
}

test "root step helper wraps bare ctx" {
    var ctx = try zerver.CtxBase.init(std.testing.allocator);
    defer ctx.deinit();

    const step = zerver.step("sample", sampleStep);
    try std.testing.expectEqualStrings("sample", step.name);
    try std.testing.expectEqual(@as(usize, 0), step.reads.len);
    try std.testing.expectEqual(@as(usize, 0), step.writes.len);

    const decision = try step.call(&ctx);
    switch (decision) {
        .Done => |resp| {
            try std.testing.expectEqual(@as(u16, 201), resp.status);
            try std.testing.expectEqualStrings("ok", resp.body.complete);
        },
        else => try std.testing.expect(false),
    }
}

test "root continue helper returns Continue" {
    const decision = zerver.continue_();
    try std.testing.expect(decision == .Continue);
}

test "root fail helper populates error context" {
    const decision = zerver.fail(zerver.ErrorCode.BadRequest, "todo", "id-123");
    switch (decision) {
        .Fail => |err| {
            try std.testing.expectEqual(zerver.ErrorCode.BadRequest, err.kind);
            try std.testing.expectEqualStrings("todo", err.ctx.what);
            try std.testing.expectEqualStrings("id-123", err.ctx.key);
        },
        else => try std.testing.expect(false),
    }
}

test "root need helper wraps Need payload" {
    const effects = [_]zerver.Effect{
        .{ .db_get = .{ .key = "todo:1", .token = 1 } },
    };
    const decision = zerver.need(.{
        .effects = &effects,
        .mode = .Parallel,
        .join = .all_required,
    });
    switch (decision) {
        .need => |n| {
            try std.testing.expectEqual(@as(usize, 1), n.effects.len);
            try std.testing.expectEqual(zerver.types.Mode.Parallel, n.mode);
            try std.testing.expectEqual(zerver.types.Join.all_required, n.join);
        },
        else => return error.ExpectedNeed,
    }
}

test "root Tracer.formatTimeline renders human-readable X-ray output" {
    const allocator = std.testing.allocator;
    var tracer = zerver.Tracer.init(allocator);
    defer tracer.deinit();

    tracer.recordRequestStart();
    tracer.recordStepStart("load_user");
    tracer.recordStepEnd("load_user", "Need");
    tracer.recordEffectStart("db_get");
    tracer.recordEffectEnd("db_get", true);
    tracer.recordStepStart("render_response");
    tracer.recordStepEnd("render_response", "Done");
    tracer.recordRequestEnd();

    const timeline = try tracer.formatTimeline(allocator);
    defer allocator.free(timeline);

    try std.testing.expect(std.mem.indexOf(u8, timeline, "Request Timeline (total:") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "ms") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "[start]") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "load_user") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "-> Need (") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "effect db_get") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "[success]") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "render_response") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "-> Done (") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "[done]") != null);
}

test "root Tracer.formatTimeline marks incomplete steps and effects" {
    const allocator = std.testing.allocator;
    var tracer = zerver.Tracer.init(allocator);
    defer tracer.deinit();

    tracer.recordRequestStart();
    tracer.recordStepStart("hung_step");
    tracer.recordEffectStart("http_post");

    const timeline = try tracer.formatTimeline(allocator);
    defer allocator.free(timeline);

    try std.testing.expect(std.mem.indexOf(u8, timeline, "hung_step") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "http_post") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "<incomplete>") != null);
}
