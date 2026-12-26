// tests/unit/reqtest_test.zig
const std = @import("std");
const zerver = @import("zerver");

const allocator = std.testing.allocator;

fn continueStep(_: *anyopaque) anyerror!zerver.Decision {
    return zerver.continue_();
}

fn doneStep(_: *anyopaque) anyerror!zerver.Decision {
    return zerver.done(.{ .status = 202, .body = .{ .complete = "done" } });
}

fn failStep(_: *anyopaque) anyerror!zerver.Decision {
    return zerver.fail(403, "domain", "key");
}

test "ReqTest stores request mutations using arena copies" {
    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    var param_buf = [_]u8{ '1', '2', '3' };
    try req.setParam("id", param_buf[0..]);
    param_buf[0] = '9';
    try std.testing.expectEqualStrings("123", req.ctx.param("id").?);

    var query_buf = [_]u8{ 's', 'e', 'a', 'r', 'c', 'h' };
    try req.setQuery("q", query_buf[0..]);
    query_buf[0] = 'x';
    try std.testing.expectEqualStrings("search", req.ctx.queryParam("q").?);

    var header_value = [_]u8{ 'B', 'e', 'a', 'r', 'e', 'r', ' ', 'A' };
    try req.setHeader("Authorization", header_value[0..]);
    header_value[0] = 'X';
    try std.testing.expectEqualStrings("Bearer A", req.ctx.header("Authorization").?);
    try std.testing.expectEqualStrings("Bearer A", req.ctx.header("authorization").?);
}

test "ReqTest seedSlotString writes to ctx slots" {
    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    try req.seedSlotString(7, "value");
    const seeded = try req.ctx._get(7, []const u8);
    try std.testing.expect(seeded != null);
    try std.testing.expectEqualStrings("value", seeded.?);
}

test "ReqTest callStep bridges decision assertions" {
    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    const cont_decision = try req.callStep(continueStep);
    try req.assertContinue(cont_decision);
    try std.testing.expectError(error.AssertionFailed, req.assertContinue(zerver.done(.{ .status = 200, .body = .{ .complete = "ok" } })));

    const done_decision = try req.callStep(doneStep);
    try req.assertDone(done_decision, 202);
    try std.testing.expectError(error.AssertionFailed, req.assertDone(done_decision, 200));

    const fail_decision = try req.callStep(failStep);
    try req.assertFail(fail_decision, 403);
    try std.testing.expectError(error.AssertionFailed, req.assertFail(fail_decision, 404));
}

const StepSlot = enum(u32) {
    user_id = 0,
    score = 1,
};

fn stepSlotType(comptime slot: StepSlot) type {
    return switch (slot) {
        .user_id => []const u8,
        .score => u32,
    };
}

const StepView = zerver.CtxView(.{
    .slotTypeFn = stepSlotType,
    .reads = &.{ StepSlot.user_id, StepSlot.score },
    .writes = &.{},
});

const need_effects = [_]zerver.Effect{
    .{ .db_get = .{ .key = "user:42", .token = 0 } },
};

fn needStep(view: *StepView) !zerver.Decision {
    const uid = try view.require(StepSlot.user_id);
    const score = try view.require(StepSlot.score);
    if (std.mem.eql(u8, uid, "alice") and score == 7) {
        return zerver.need(.{
            .effects = &need_effects,
            .mode = .Sequential,
            .join = .all,
        });
    }
    return zerver.fail(zerver.ErrorCode.BadRequest, "user", "unexpected");
}

test "ReqTest seedSlot, seedSlotStringMove, runStep, assertNeed, and reset" {
    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    // Seed typed value and move-semantic string slice (zero leaks via arena)
    const owned_uid = try req.arena.allocator().dupe(u8, "alice");
    try req.seedSlotStringMove(@backingInt(StepSlot.user_id), owned_uid);
    try req.seedSlot(u32, @backingInt(StepSlot.score), 7);

    const step_def = zerver.step("need_step", needStep);
    const decision = try req.runStep(step_def);
    const n = try req.assertNeed(decision);
    try std.testing.expectEqual(@as(usize, 1), n.effects.len);
    try std.testing.expectEqualStrings("user:42", n.effects[0].db_get.key);

    // assertNeed rejects non-need decisions
    try std.testing.expectError(error.AssertionFailed, req.assertNeed(zerver.continue_()));
    try std.testing.expectError(error.AssertionFailed, req.assertNeed(zerver.done(.{ .status = 200 })));
    try std.testing.expectError(error.AssertionFailed, req.assertNeed(zerver.fail(500, "x", "y")));

    // reset clears request state and slots while keeping harness reusable
    try req.setParam("id", "99");
    try req.reset();
    try std.testing.expect(req.ctx.param("id") == null);
    try std.testing.expect((try req.ctx._get(@intFromEnum(StepSlot.user_id), []const u8)) == null);
    try std.testing.expect((try req.ctx._get(@intFromEnum(StepSlot.score), u32)) == null);

    // Re-seed after reset with a different value
    try req.seedSlotStringMove(@intFromEnum(StepSlot.user_id), "bob");
    try req.seedSlot(u32, @intFromEnum(StepSlot.score), 1);
    const fail_dec = try req.runStep(step_def);
    try req.assertFail(fail_dec, zerver.ErrorCode.BadRequest);
}

const ArenaStepView = zerver.CtxView(.{
    .slotTypeFn = stepSlotType,
    .reads = &.{StepSlot.user_id},
    .writes = &.{ StepSlot.user_id, StepSlot.score },
});

const Payload = struct {
    name: []const u8,
    score: u32,
};

fn arenaAllocatingStep(ctx: *ArenaStepView) !zerver.Decision {
    const parsed = try ctx.base.json(Payload);
    const formatted = ctx.base.bufFmt("user:{s}", .{parsed.name});
    try ctx.put(.user_id, formatted);
    try ctx.put(.score, parsed.score);
    const json_str = try ctx.base.toJson(parsed);
    const effs = [_]zerver.Effect{
        ctx.dbPut(.user_id, formatted, json_str),
    };
    return ctx.base.runEffects(&effs);
}

test "ReqTest arena-backed CtxBase handles json, put, bufFmt, toJson, and runEffects without leaks" {
    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    req.ctx.body = "{\"name\":\"alice \\\"A\\\"\",\"score\":99}";
    const step_def = zerver.step("arena_step", arenaAllocatingStep);
    const decision = try req.runStep(step_def);
    const n = try req.assertNeed(decision);
    try std.testing.expectEqual(@as(usize, 1), n.effects.len);
    try std.testing.expectEqualStrings("user:alice \"A\"", n.effects[0].db_put.key);
    try std.testing.expectEqual(@as(u32, 99), (try req.ctx._get(@intFromEnum(StepSlot.score), u32)).?);

    // Reset and run a second time to verify arena retention + clean deinit.
    try req.reset();
    req.ctx.body = "{\"name\":\"bob\",\"score\":7}";
    const decision2 = try req.runStep(step_def);
    const n2 = try req.assertNeed(decision2);
    try std.testing.expectEqualStrings("user:bob", n2.effects[0].db_put.key);
}
