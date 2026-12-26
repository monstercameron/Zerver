// examples/slot_effect_simple_demo.zig
/// Minimal self-contained demonstration of Zerver's canonical slot-effect engine.
/// Shows: SlotSchema -> typed CtxView steps -> routeChecked -> Executor -> Tracer.formatTimeline.

const std = @import("std");
const zerver = @import("zerver");

// ============================================================================
// 1. Define Slot Schema
// ============================================================================

const CalcSlot = enum(u32) {
    input_a = 1,
    input_b = 2,
    operation = 3,
    result = 4,
    formatted = 5,
};

fn calcSlotType(comptime slot: CalcSlot) type {
    return switch (slot) {
        .input_a => f64,
        .input_b => f64,
        .operation => []const u8,
        .result => f64,
        .formatted => []const u8,
    };
}

const CalcSchema = zerver.SlotSchema(CalcSlot, calcSlotType);

// ============================================================================
// 2. Define Pure Pipeline Steps with Typed CtxView Permissions
// ============================================================================

const InitView = zerver.CtxView(.{
    .slotTypeFn = calcSlotType,
    .reads = &.{},
    .writes = &.{ CalcSlot.input_a, CalcSlot.input_b, CalcSlot.operation },
});

fn initializeStep(ctx: *InitView) !zerver.Decision {
    try ctx.put(.input_a, 42.0);
    try ctx.put(.input_b, 8.0);
    try ctx.put(.operation, "add");

    std.debug.print("[Step 1] Initialized: a=42.0, b=8.0, op=add\n", .{});
    return zerver.continue_();
}

const CalcView = zerver.CtxView(.{
    .slotTypeFn = calcSlotType,
    .reads = &.{ CalcSlot.input_a, CalcSlot.input_b, CalcSlot.operation },
    .writes = &.{CalcSlot.result},
});

fn calculateStep(ctx: *CalcView) !zerver.Decision {
    const a = try ctx.require(.input_a);
    const b = try ctx.require(.input_b);
    const op = try ctx.require(.operation);

    const result = if (std.mem.eql(u8, op, "add"))
        a + b
    else if (std.mem.eql(u8, op, "subtract"))
        a - b
    else if (std.mem.eql(u8, op, "multiply"))
        a * b
    else if (std.mem.eql(u8, op, "divide"))
        a / b
    else
        return zerver.fail(zerver.ErrorCode.BadRequest, "operation", "unknown_operation");

    try ctx.put(.result, result);
    std.debug.print("[Step 2] Calculated: {d} {s} {d} = {d}\n", .{ a, op, b, result });
    return zerver.continue_();
}

const FormatView = zerver.CtxView(.{
    .slotTypeFn = calcSlotType,
    .reads = &.{ CalcSlot.input_a, CalcSlot.input_b, CalcSlot.operation, CalcSlot.result },
    .writes = &.{CalcSlot.formatted},
});

fn formatStep(ctx: *FormatView) !zerver.Decision {
    const a = try ctx.require(.input_a);
    const b = try ctx.require(.input_b);
    const op = try ctx.require(.operation);
    const result = try ctx.require(.result);

    const formatted = try std.fmt.allocPrint(
        ctx.base.allocator,
        "{d} {s} {d} = {d}",
        .{ a, op, b, result },
    );
    try ctx.put(.formatted, formatted);

    std.debug.print("[Step 3] Formatted: {s}\n", .{formatted});

    return try ctx.base.jsonResponse(200, .{
        .result = result,
        .expression = formatted,
    });
}

// ============================================================================
// 3. Comptime-Validated Route Pipeline
// ============================================================================

const pipeline_steps = [_]zerver.Step{
    zerver.step("initialize", initializeStep),
    zerver.step("calculate", calculateStep),
    zerver.step("format", formatStep),
};

const calc_route = zerver.routeChecked(.{ .steps = &pipeline_steps });

fn noopEffectHandler(
    effect: *const zerver.Effect,
    opts: zerver.EffectExecOptions,
) anyerror!zerver.EffectResult {
    _ = opts;
    return .{ .failure = .{
        .kind = zerver.ErrorCode.NotImplemented,
        .ctx = .{ .what = "effect", .key = @tagName(effect.*) },
    } };
}

// ============================================================================
// 4. Main Demo
// ============================================================================

pub fn main(init: std.process.Init) !void {
    zerver.runtime_io.setGlobalIo(init.io);
    const allocator = init.gpa;

    std.debug.print("\n=== Zerver Slot-Effect Simple Demo ===\n\n", .{});

    CalcSchema.verifyExhaustive();
    std.debug.print("[ok] Schema verified exhaustively at compile time\n", .{});
    std.debug.print("[ok] Pipeline validated with routeChecked ({d} steps)\n\n", .{calc_route.steps.len});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();
    ctx.setRequestId("calc-001");

    var tracer = zerver.Tracer.init(allocator);
    defer tracer.deinit();
    ctx.tracer = &tracer;

    var exec = zerver.Executor.init(arena.allocator(), noopEffectHandler);

    std.debug.print("--- Executing Pipeline ---\n\n", .{});
    tracer.recordRequestStart();

    var final_response: zerver.Response = .{ .status = 500, .body = .{ .complete = "" } };
    for (calc_route.steps) |s| {
        tracer.recordStepStart(s.name);
        const decision = try exec.executeStep(&ctx, s.call);
        tracer.recordStepEnd(s.name, @tagName(decision));

        switch (decision) {
            .Continue => continue,
            .Done => |resp| {
                final_response = resp;
                break;
            },
            .Fail => |err| {
                final_response = .{
                    .status = err.kind,
                    .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
                    .body = .{ .complete = ctx.bufFmt("{{\"error\":\"{s}\",\"key\":\"{s}\"}}", .{ err.ctx.what, err.ctx.key }) },
                };
                break;
            },
            .need => return error.UnexpectedEffect,
        }
    }
    tracer.recordRequestEnd();

    std.debug.print("\n--- Pipeline Complete ---\n\n", .{});
    std.debug.print("Final Response:\n", .{});
    std.debug.print("  Status: {d}\n", .{final_response.status});
    std.debug.print("  Headers: {d}\n", .{final_response.headers.len});
    for (final_response.headers) |header| {
        std.debug.print("    {s}: {s}\n", .{ header.name, header.value });
    }
    const body_content = switch (final_response.body) {
        .complete => |content| content,
        .streaming => "(streaming)",
    };
    std.debug.print("  Body: {s}\n\n", .{body_content});

    const timeline = try tracer.formatTimeline(allocator);
    defer allocator.free(timeline);
    std.debug.print("{s}\n", .{timeline});
}
