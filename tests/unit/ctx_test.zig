// tests/unit/ctx_test.zig
const std = @import("std");
const zerver = @import("zerver");
const ctx_module = zerver.ctx_module;

const allocator = std.testing.allocator;

test "CtxBase header lookup normalizes names" {
    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    try ctx.headers.put("content-type", "application/json");
    try ctx.headers.put("x-super-long-header-used-for-case-testing-abcdefghijklmnopqrstuvwxyz", "v1");

    try std.testing.expectEqualStrings("application/json", ctx.header("Content-Type").?);
    try std.testing.expectEqualStrings(
        "v1",
        ctx.header("X-SUPER-LONG-HEADER-USED-FOR-CASE-TESTING-ABCDEFGHIJKLMNOPQRSTUVWXYZ").?,
    );
    try std.testing.expect(ctx.header("missing") == null);
}

test "CtxBase ensureRequestId generates once" {
    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    try std.testing.expectEqual(@as(usize, 0), ctx.request_id.len);
    ctx.ensureRequestId();
    const first = ctx.request_id;
    try std.testing.expect(first.len > 0);
    try std.testing.expect(ctx._owns_request_id);

    ctx.ensureRequestId();
    try std.testing.expectEqualStrings(first, ctx.request_id);
}

test "CtxBase setUser duplicates input" {
    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    ctx.setUser("user-123");
    try std.testing.expect(ctx._owns_user_sub);
    try std.testing.expectEqualStrings("user-123", ctx.user());
}

fn exitCallback(comptime marker: u8) ctx_module.ExitCallback {
    return struct {
        fn cb(ctx: *zerver.CtxBase) void {
            ctx.request_bytes = ctx.request_bytes * 10 + marker;
        }
    }.cb;
}

test "CtxBase runExitCallbacks executes in reverse order" {
    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    ctx.request_bytes = 0;
    ctx.onExit(exitCallback(1));
    ctx.onExit(exitCallback(2));

    ctx.runExitCallbacks();
    try std.testing.expectEqual(@as(usize, 21), ctx.request_bytes);
    try std.testing.expectEqual(@as(usize, 0), ctx.exit_cbs.items.len);
}

test "CtxBase bufFmt duplicates returned slice" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    const formatted = ctx.bufFmt("req-{d}", .{42});
    try std.testing.expectEqualStrings("req-42", formatted);
}

test "CtxBase toJson escapes strings" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    const Payload = struct { name: []const u8, text: []const u8 };
    const payload = Payload{ .name = "Zig", .text = "line\nquote\"" };
    const json = try ctx.toJson(payload);

    try std.testing.expectEqualStrings("{\"name\":\"Zig\",\"text\":\"line\\nquote\\\"\"}", json);
}

test "CtxBase json parses escaped strings without use-after-free" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    // Escaped sequences force std.json to allocate new strings inside the arena.
    // Previously `defer parsed.deinit()` freed those strings before returning `value`.
    ctx.body = "{\"id\": 7, \"title\": \"hello \\\"zerver\\\"\\nline2\"}";
    const Parsed = struct { id: u8, title: []const u8 };
    const value = try ctx.json(Parsed);
    try std.testing.expectEqual(@as(u8, 7), value.id);
    try std.testing.expectEqualStrings("hello \"zerver\"\nline2", value.title);
}

test "CtxBase roleAllow matches role" {
    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    const roles = [_][]const u8{ "reader", "admin" };
    try std.testing.expect(ctx.roleAllow(&roles, "admin"));
    try std.testing.expect(!ctx.roleAllow(&roles, "editor"));
}

test "CtxBase idempotencyKey reads header" {
    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    try ctx.headers.put("idempotency-key", "KEY-123");
    try std.testing.expectEqualStrings("KEY-123", ctx.idempotencyKey());
}

test "CtxBase newId returns non-empty duplicate" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    const id = ctx.newId();
    try std.testing.expect(id.len > 0);
}

test "CtxBase inline and overflow slots enforce runtime type safety" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    // Inline slot (< 64)
    try ctx.slotPutString(11, "value");
    const stored = try ctx._get(11, []const u8);
    try std.testing.expectEqualStrings("value", stored.?);
    try std.testing.expectEqualStrings("value", (try ctx.slotGetString(11)).?);

    // Reading string slot as u32 must fail with SlotTypeMismatch (never UB ptrCast)
    try std.testing.expectError(error.SlotTypeMismatch, ctx._get(11, u32));

    // Overflow slot (>= 64)
    try ctx._put(128, @as(u64, 9999));
    try std.testing.expectEqual(@as(?u64, 9999), try ctx._get(128, u64));
    try std.testing.expectError(error.SlotTypeMismatch, ctx._get(128, []const u8));
}

const Slot = enum(u32) { name, count, raw_json };

fn slotType(comptime slot: Slot) type {
    return switch (slot) {
        .name => []const u8,
        .count => u32,
        .raw_json => []const u8,
    };
}

const View = ctx_module.CtxView(.{
    .slotTypeFn = slotType,
    .reads = &.{Slot.name},
    .writes = &.{ Slot.name, Slot.count, Slot.raw_json },
});

test "CtxView supports both typed tags and enum literals plus slot-checked effects" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();
    var view = View{ .base = &ctx };

    try view.put(.name, "hello");
    try view.put(Slot.count, 42);

    try std.testing.expectEqualStrings("hello", try view.require(.name));
    try std.testing.expectEqual(@as(u32, 42), try view.require(Slot.count));
    try std.testing.expectEqualStrings("hello", (try view.optional(.name)).?);

    // Slot-checked effect helper guarantees .raw_json is in .writes and has []const u8 type
    const eff = view.dbGet(.raw_json, "items/1");
    try std.testing.expect(eff == .db_get);
    try std.testing.expectEqual(@as(u32, @backingInt(Slot.raw_json)), eff.db_get.token);
}

const StrictWriteOnlyView = ctx_module.CtxView(.{
    .slotTypeFn = slotType,
    .reads = &.{},
    .writes = &.{Slot.count},
    .allow_write_read = false,
});

test "CtxView strict write-only view and SlotSchema work together" {
    const Schema = zerver.SlotSchema(Slot, slotType);
    comptime Schema.verifyExhaustive();
    try std.testing.expectEqual(@as(u32, 0), Schema.slotId(.name));
    try std.testing.expectEqual(@as(u32, 1), Schema.slotId(.count));

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    var writer = StrictWriteOnlyView{ .base = &ctx };
    try writer.put(.count, 99);
    try std.testing.expectEqual(@as(?u32, 99), try writer.optional(.count));
}
