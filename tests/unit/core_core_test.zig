// tests/unit/core_core_test.zig
const std = @import("std");
const zerver = @import("zerver");
const core = zerver.core;
const ctx_module = zerver.ctx_module;

const allocator = std.testing.allocator;

const Slot = enum(u32) { foo, count };

fn slotType(comptime slot: Slot) type {
    return switch (slot) {
        .foo => []const u8,
        .count => usize,
    };
}

const View = ctx_module.CtxView(.{
    .slotTypeFn = slotType,
    .reads = &.{Slot.foo},
    .writes = &.{Slot.count},
});

fn cleanupSlot(comptime T: type, ctx: *zerver.CtxBase, slot: Slot) void {
    const id = @intFromEnum(slot);
    var ptr_opt: ?*anyopaque = null;
    if (id < ctx_module.INLINE_SLOT_COUNT) {
        ptr_opt = ctx.inline_slots[id];
        ctx.inline_slots[id] = null;
        ctx.inline_slot_types[id] = 0;
    } else if (ctx.overflow_slots) |*overflow| {
        if (overflow.fetchRemove(id)) |kv| {
            ptr_opt = kv.value.ptr;
        }
    }
    if (ptr_opt) |ptr| {
        const typed_ptr: *T = @ptrCast(@alignCast(ptr));
        if (comptime isU8SliceType(T)) {
            const slice_const: []const u8 = typed_ptr.*;
            const slice_mut: []u8 = @constCast(slice_const);
            ctx.allocator.free(slice_mut);
        }
        ctx.allocator.destroy(typed_ptr);
    }
}

fn isU8SliceType(comptime T: type) bool {
    return T == []const u8 or T == []u8;
}

fn baseHandler(ctx: *zerver.CtxBase) !zerver.Decision {
    ctx.request_bytes = 42;
    return core.continue_();
}

fn viewHandler(view: *View) !zerver.Decision {
    const input = try view.require(Slot.foo);
    try view.put(Slot.count, input.len);
    view.base.request_bytes = input.len;
    return core.continue_();
}

test "core.step returns Step for CtxBase functions" {
    const step_def = core.step("base-handler", baseHandler);
    try std.testing.expectEqualStrings("base-handler", step_def.name);
    try std.testing.expect(step_def.reads.len == 0);
    try std.testing.expect(step_def.writes.len == 0);

    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    const decision = try step_def.call(&ctx);
    switch (decision) {
        .Continue => {},
        else => try std.testing.expect(false),
    }
    try std.testing.expectEqual(@as(usize, 42), ctx.request_bytes);
}

test "core.step builds trampolines for CtxView handlers" {
    const step_def = core.step("view-handler", viewHandler);
    const expected_reads = [_]u32{@intFromEnum(Slot.foo)};
    try std.testing.expectEqualSlices(u32, &expected_reads, step_def.reads);
    const expected_writes = [_]u32{@intFromEnum(Slot.count)};
    try std.testing.expectEqualSlices(u32, &expected_writes, step_def.writes);

    var ctx = try zerver.CtxBase.init(allocator);
    defer ctx.deinit();

    try ctx._put(@intFromEnum(Slot.foo), "input");

    const decision = try step_def.call(&ctx);
    switch (decision) {
        .Continue => {},
        else => try std.testing.expect(false),
    }

    try std.testing.expectEqual(@as(usize, 5), ctx.request_bytes);

    const count_value = try ctx._get(@intFromEnum(Slot.count), usize);
    try std.testing.expect(count_value != null);
    try std.testing.expectEqual(@as(usize, 5), count_value.?);

    cleanupSlot([]const u8, &ctx, .foo);
    cleanupSlot(usize, &ctx, .count);
}

test "core decision helpers wrap outcomes" {
    const cont = core.continue_();
    switch (cont) {
        .Continue => {},
        else => try std.testing.expect(false),
    }

    const headers = [_]zerver.Header{.{ .name = "content-type", .value = "application/json" }};
    const resp = zerver.Response{
        .status = 201,
        .headers = &headers,
        .body = .{ .complete = "ok" },
    };
    const done_decision = core.done(resp);
    switch (done_decision) {
        .Done => |done_resp| {
            try std.testing.expectEqual(@as(u16, 201), done_resp.status);
            try std.testing.expectEqual(@as(usize, headers.len), done_resp.headers.len);
            try std.testing.expectEqualStrings("application/json", done_resp.headers[0].value);
            switch (done_resp.body) {
                .complete => |body| try std.testing.expectEqualStrings("ok", body),
                else => try std.testing.expect(false),
            }
        },
        else => try std.testing.expect(false),
    }

    const fail_decision = core.fail(404, "todo", "missing");
    switch (fail_decision) {
        .Fail => |err| {
            try std.testing.expectEqual(@as(u16, 404), err.kind);
            try std.testing.expectEqualStrings("todo", err.ctx.what);
            try std.testing.expectEqualStrings("missing", err.ctx.key);
        },
        else => try std.testing.expect(false),
    }

    const effects = [_]zerver.Effect{
        .{ .db_get = .{ .key = "k:1", .token = 0 } },
    };
    const need_decision = core.need(.{
        .effects = &effects,
        .mode = .Sequential,
        .join = .all,
    });
    switch (need_decision) {
        .need => |n| {
            try std.testing.expectEqual(@as(usize, 1), n.effects.len);
            try std.testing.expectEqual(zerver.types.Mode.Sequential, n.mode);
            try std.testing.expectEqual(zerver.types.Join.all, n.join);
            try std.testing.expect(n.continuation == null);
        },
        else => try std.testing.expect(false),
    }
}

const SchemaSlot = enum(u32) {
    request_id = 0,
    user_age = 1,
    payload = 2,
};

fn schemaSlotType(comptime slot: SchemaSlot) type {
    return switch (slot) {
        .request_id => []const u8,
        .user_age => u32,
        .payload => []const u8,
    };
}

const TestSchema = zerver.SlotSchema(SchemaSlot, schemaSlotType);

test "SlotSchema exposes slotId, TypeOf, and verifyExhaustive" {
    comptime TestSchema.verifyExhaustive();

    try std.testing.expectEqual(@as(u32, 0), TestSchema.slotId(.request_id));
    try std.testing.expectEqual(@as(u32, 1), TestSchema.slotId(.user_age));
    try std.testing.expectEqual(@as(u32, 2), TestSchema.slotId(.payload));

    try std.testing.expect(TestSchema.TypeOf(.request_id) == []const u8);
    try std.testing.expect(TestSchema.TypeOf(.user_age) == u32);
    try std.testing.expect(TestSchema.TypeOf(.payload) == []const u8);
}

const ProducerView = ctx_module.CtxView(.{
    .slotTypeFn = schemaSlotType,
    .reads = &.{},
    .writes = &.{SchemaSlot.request_id},
});

const ConsumerView = ctx_module.CtxView(.{
    .slotTypeFn = schemaSlotType,
    .reads = &.{SchemaSlot.request_id},
    .writes = &.{SchemaSlot.user_age},
});

const DuplicateWriterView = ctx_module.CtxView(.{
    .slotTypeFn = schemaSlotType,
    .reads = &.{SchemaSlot.request_id},
    .writes = &.{SchemaSlot.request_id},
});

fn producerStep(_: *ProducerView) !zerver.Decision {
    return core.continue_();
}

fn consumerStep(_: *ConsumerView) !zerver.Decision {
    return core.continue_();
}

fn duplicateWriterStep(_: *DuplicateWriterView) !zerver.Decision {
    return core.continue_();
}

test "validatePipeline and comptimeValidatePipeline accept valid ordering" {
    const valid_pipeline = comptime [_]zerver.Step{
        zerver.step("produce", producerStep),
        zerver.step("consume", consumerStep),
    };

    comptime zerver.comptimeValidatePipeline(&valid_pipeline);
    comptime zerver.comptimeValidatePipelineWithOptions(&valid_pipeline, .{
        .reject_duplicate_writers = true,
    });

    try zerver.validatePipeline(&valid_pipeline);

    const issues = try zerver.validatePipelineDetailed(allocator, &valid_pipeline, .{
        .reject_duplicate_writers = true,
    });
    defer allocator.free(issues);
    try std.testing.expectEqual(@as(usize, 0), issues.len);
}

test "validatePipeline rejects read-before-write" {
    const invalid_pipeline = [_]zerver.Step{
        zerver.step("consume_first", consumerStep),
        zerver.step("produce_later", producerStep),
    };

    try std.testing.expectError(error.ReadBeforeWrite, zerver.validatePipeline(&invalid_pipeline));

    const issues = try zerver.validatePipelineDetailed(allocator, &invalid_pipeline, .{});
    defer allocator.free(issues);
    try std.testing.expectEqual(@as(usize, 1), issues.len);
    try std.testing.expectEqual(zerver.ValidationIssueKind.read_before_write, issues[0].kind);
    try std.testing.expectEqual(@as(usize, 0), issues[0].step_index);
    try std.testing.expectEqualStrings("consume_first", issues[0].step_name);
    try std.testing.expectEqual(TestSchema.slotId(.request_id), issues[0].slot_id);

    // Pre-seeding initial_slots resolves the read-before-write issue
    const seeded_issues = try zerver.validatePipelineDetailed(allocator, &invalid_pipeline, .{
        .initial_slots = &.{TestSchema.slotId(.request_id)},
    });
    defer allocator.free(seeded_issues);
    try std.testing.expectEqual(@as(usize, 0), seeded_issues.len);
}

test "validatePipelineDetailed detects duplicate writers" {
    const dup_pipeline = [_]zerver.Step{
        zerver.step("produce", producerStep),
        zerver.step("overwrite", duplicateWriterStep),
    };

    // Allowed by default
    try zerver.validatePipeline(&dup_pipeline);

    const issues = try zerver.validatePipelineDetailed(allocator, &dup_pipeline, .{
        .reject_duplicate_writers = true,
    });
    defer allocator.free(issues);
    try std.testing.expectEqual(@as(usize, 1), issues.len);
    try std.testing.expectEqual(zerver.ValidationIssueKind.duplicate_writer, issues[0].kind);
    try std.testing.expectEqual(@as(usize, 1), issues[0].step_index);
    try std.testing.expectEqualStrings("overwrite", issues[0].step_name);
    try std.testing.expectEqual(TestSchema.slotId(.request_id), issues[0].slot_id);
}
