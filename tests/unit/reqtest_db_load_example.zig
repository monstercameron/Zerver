// tests/unit/reqtest_db_load_example.zig
/// ReqTest example: Unit testing a database load step in isolation.
const std = @import("std");
const zerver = @import("zerver");

const TodoSlot = enum(u32) { TodoId, TodoItem, UserId };

fn TodoSlotType(comptime slot: TodoSlot) type {
    return switch (slot) {
        .TodoId => []const u8,
        .TodoItem => []const u8,
        .UserId => []const u8,
    };
}

fn step_load_todo_by_id(ctx_base: *zerver.CtxBase) !zerver.Decision {
    const LoadView = zerver.CtxView(.{
        .slotTypeFn = TodoSlotType,
        .reads = &.{TodoSlot.TodoId},
        .writes = &.{TodoSlot.TodoItem},
    });

    var ctx: LoadView = .{ .base = ctx_base };
    const todo_id = try ctx.require(TodoSlot.TodoId);

    const key = ctx_base.bufFmt("todo:{s}", .{todo_id});
    const Static = struct {
        var eff: [1]zerver.Effect = undefined;
    };
    Static.eff[0] = .{
        .db_get = .{
            .key = key,
            .token = @intFromEnum(TodoSlot.TodoItem),
            .timeout_ms = 300,
            .required = true,
        },
    };

    return zerver.need(.{
        .effects = &Static.eff,
        .mode = .Sequential,
        .join = .all,
        .continuation = step_handle_todo_loaded,
    });
}

fn step_handle_todo_loaded(ctx: *zerver.CtxBase) !zerver.Decision {
    const HandleView = zerver.CtxView(.{
        .slotTypeFn = TodoSlotType,
        .reads = &.{TodoSlot.TodoItem},
        .writes = &.{},
    });

    var ctx_view: HandleView = .{ .base = ctx };
    const item = try ctx_view.optional(TodoSlot.TodoItem);

    if (item) |_| {
        return zerver.done(.{
            .status = 200,
            .body = .{ .complete = "loaded" },
        });
    } else {
        return zerver.fail(zerver.ErrorCode.NotFound, "todo", "not_found");
    }
}

fn test_load_existing_todo() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    try req.seedSlotStringMove(@intFromEnum(TodoSlot.TodoId), "42");

    const decision = try req.runStep(zerver.step("load_todo", step_load_todo_by_id));
    const n = try req.assertNeed(decision);
    defer allocator.free(@constCast(n.effects[0].db_get.key));

    try std.testing.expectEqual(@as(usize, 1), n.effects.len);
    try std.testing.expect(n.effects[0] == .db_get);
    try std.testing.expectEqual(@intFromEnum(TodoSlot.TodoItem), n.effects[0].db_get.token);
}

fn test_continuation_success() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    try req.seedSlotStringMove(@intFromEnum(TodoSlot.TodoId), "42");
    try req.seedSlotStringMove(@intFromEnum(TodoSlot.TodoItem), "{}");

    const decision = try req.runStep(zerver.step("handle_todo", step_handle_todo_loaded));
    try req.assertDone(decision, 200);
}

fn test_continuation_not_found() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    try req.seedSlotStringMove(@intFromEnum(TodoSlot.TodoId), "99");

    const first = try req.runStep(zerver.step("load_todo", step_load_todo_by_id));
    const n = try req.assertNeed(first);
    defer allocator.free(@constCast(n.effects[0].db_get.key));

    const cont = n.continuation orelse return error.MissingContinuation;
    const second = try cont(&req.ctx);
    try req.assertFail(second, zerver.ErrorCode.NotFound);
}

fn test_parameter_access() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    try req.setParam("id", "123");
    const id = req.ctx.param("id") orelse return error.ParamNotSet;
    try std.testing.expectEqualStrings("123", id);
}

pub fn main() !void {
    try test_load_existing_todo();
    try test_continuation_success();
    try test_continuation_not_found();
    try test_parameter_access();
}

pub const tests = .{
    &test_load_existing_todo,
    &test_continuation_success,
    &test_continuation_not_found,
    &test_parameter_access,
};
