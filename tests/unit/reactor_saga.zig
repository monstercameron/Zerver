// tests/unit/reactor_saga.zig
const std = @import("std");
const zerver = @import("zerver");

const SagaLog = zerver.reactor_saga.SagaLog;

test "saga log starts empty and tolerates clear/pop" {
    var log = SagaLog.init(std.testing.allocator);
    defer log.deinit();

    try std.testing.expectEqual(@as(usize, 0), log.len());
    try std.testing.expect(log.pop() == null);
    log.clear();
    try std.testing.expectEqual(@as(usize, 0), log.len());
}

test "saga log records and pops compensations in LIFO order" {
    var log = SagaLog.init(std.testing.allocator);
    defer log.deinit();

    try log.record(.{
        .label = "delete_user",
        .trigger = .on_failure,
        .effect = .{ .db_del = .{ .key = "user:1", .token = 1 } },
    });
    try log.record(.{
        .label = "refund_charge",
        .trigger = .on_failure,
        .effect = .{ .http_post = .{ .url = "http://payments.local/refund", .body = "{}", .token = 2 } },
    });
    try log.record(.{
        .label = "release_lock",
        .trigger = .on_cancel,
        .effect = .{ .kv_cache_delete = .{ .key = "lock:order:1", .token = 3 } },
    });

    try std.testing.expectEqual(@as(usize, 3), log.len());

    const third = log.pop() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("release_lock", third.label);
    try std.testing.expectEqual(zerver.types.CompensationTrigger.on_cancel, third.trigger);
    try std.testing.expect(third.effect == .kv_cache_delete);
    try std.testing.expectEqual(@as(usize, 2), log.len());

    const second = log.pop() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("refund_charge", second.label);
    try std.testing.expect(second.effect == .http_post);
    try std.testing.expectEqual(@as(usize, 1), log.len());

    const first = log.pop() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("delete_user", first.label);
    try std.testing.expect(first.effect == .db_del);
    try std.testing.expectEqual(@as(usize, 0), log.len());

    try std.testing.expect(log.pop() == null);
}

test "saga log clear resets entries and allows reuse" {
    var log = SagaLog.init(std.testing.allocator);
    defer log.deinit();

    try log.record(.{
        .label = "step_a",
        .effect = .{ .db_del = .{ .key = "a", .token = 1 } },
    });
    try log.record(.{
        .label = "step_b",
        .effect = .{ .db_del = .{ .key = "b", .token = 2 } },
    });
    try std.testing.expectEqual(@as(usize, 2), log.len());

    log.clear();
    try std.testing.expectEqual(@as(usize, 0), log.len());
    try std.testing.expect(log.pop() == null);

    try log.record(.{
        .label = "step_c",
        .effect = .{ .db_del = .{ .key = "c", .token = 3 } },
    });
    try std.testing.expectEqual(@as(usize, 1), log.len());

    const popped = log.pop() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("step_c", popped.label);
}

test "saga log deinit frees unpopped entries without leaking" {
    var log = SagaLog.init(std.testing.allocator);
    defer log.deinit();

    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        try log.record(.{
            .label = "comp",
            .effect = .{ .db_del = .{ .key = "k", .token = i } },
        });
    }
    try std.testing.expectEqual(@as(usize, 16), log.len());
}
