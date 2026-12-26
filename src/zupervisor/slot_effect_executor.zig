// src/zupervisor/slot_effect_executor.zig
/// Pipeline executor for Zupervisor operating directly on canonical `zerver` types
/// (`Executor`, `CtxBase`, `Step`, `Response`, `Decision`, `Error`).

const std = @import("std");
const zerver = @import("zerver");
const slot_effect_dll = @import("slot_effect_dll.zig");

threadlocal var g_active_bridge: ?*slot_effect_dll.SlotEffectBridge = null;

fn bridgeEffectHandler(
    effect: *const zerver.Effect,
    opts: zerver.EffectExecOptions,
) anyerror!zerver.EffectResult {
    _ = opts;
    const bridge = g_active_bridge orelse return .{ .failure = .{
        .kind = zerver.ErrorCode.InternalServerError,
        .ctx = .{ .what = "zupervisor", .key = "bridge_not_initialized" },
    } };
    return try bridge.effect_executor.executeForZerver(effect);
}

/// Pipeline executor delegating execution and effect dispatch to canonical `zerver.Executor`.
pub const PipelineExecutor = struct {
    allocator: std.mem.Allocator,
    bridge: *slot_effect_dll.SlotEffectBridge,

    pub fn init(allocator: std.mem.Allocator, bridge: *slot_effect_dll.SlotEffectBridge) PipelineExecutor {
        return .{
            .allocator = allocator,
            .bridge = bridge,
        };
    }

    /// Execute a pipeline of canonical `zerver.Step`s against a `zerver.CtxBase`.
    pub fn execute(
        self: *PipelineExecutor,
        ctx: *zerver.CtxBase,
        steps: []const zerver.Step,
    ) !zerver.Response {
        const prev_bridge = g_active_bridge;
        g_active_bridge = self.bridge;
        defer g_active_bridge = prev_bridge;

        var exec = zerver.Executor.init(ctx.allocator, bridgeEffectHandler);

        for (steps) |s| {
            const decision = try exec.executeStep(ctx, s.call);
            switch (decision) {
                .Continue => continue,
                .Done => |response| return response,
                .Fail => |err| return try self.buildErrorResponse(ctx, err),
                .need => return try self.buildErrorResponse(ctx, .{
                    .kind = zerver.ErrorCode.InternalServerError,
                    .ctx = .{ .what = "pipeline", .key = "unresolved_need" },
                }),
            }
        }

        return try self.buildErrorResponse(ctx, .{
            .kind = zerver.ErrorCode.InternalServerError,
            .ctx = .{ .what = "pipeline", .key = "no_response" },
        });
    }

    fn buildErrorResponse(
        self: *PipelineExecutor,
        ctx: *zerver.CtxBase,
        err: zerver.Error,
    ) !zerver.Response {
        _ = self;
        const arena = ctx.allocator;
        const error_json = try std.fmt.allocPrint(
            arena,
            "{{\"error\":\"{s}\",\"key\":\"{s}\",\"code\":{d}}}",
            .{ err.ctx.what, err.ctx.key, err.kind },
        );
        const headers = try arena.dupe(zerver.Header, &.{
            .{ .name = "Content-Type", .value = "application/json" },
        });
        return .{
            .status = err.kind,
            .headers = headers,
            .body = .{ .complete = error_json },
        };
    }
};

/// Request context builder creating arena-backed canonical `zerver.CtxBase` instances.
pub const RequestContextBuilder = struct {
    allocator: std.mem.Allocator,

    pub const Header = struct {
        name: []const u8,
        value: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator) RequestContextBuilder {
        return .{ .allocator = allocator };
    }

    /// Build a canonical `zerver.CtxBase` from HTTP request fields.
    pub fn buildFromHttp(
        self: *RequestContextBuilder,
        request_id: []const u8,
        method: []const u8,
        path: []const u8,
        headers: []const Header,
        body: []const u8,
    ) !*zerver.CtxBase {
        const ctx = try slot_effect_dll.createManagedContext(self.allocator, request_id);
        errdefer slot_effect_dll.destroyManagedContext(ctx);

        const arena = ctx.allocator;
        ctx.method_str = try arena.dupe(u8, method);
        ctx.path_str = try arena.dupe(u8, path);
        ctx.body = try arena.dupe(u8, body);

        for (headers) |h| {
            const name_lower = try std.ascii.allocLowerString(arena, h.name);
            const value_copy = try arena.dupe(u8, h.value);
            try ctx.headers.put(name_lower, value_copy);
        }

        return ctx;
    }

    pub fn destroy(self: *RequestContextBuilder, ctx: *zerver.CtxBase) void {
        _ = self;
        slot_effect_dll.destroyManagedContext(ctx);
    }
};

/// Response serializer converting canonical `zerver.Response` into owned HTTP bytes.
pub const ResponseSerializer = struct {
    allocator: std.mem.Allocator,

    pub const ResponseHeader = struct {
        name: []const u8,
        value: []const u8,
    };

    pub const SerializedResponse = struct {
        status: u16,
        headers: []const ResponseHeader,
        body: []const u8,

        pub fn deinit(self: *SerializedResponse, allocator: std.mem.Allocator) void {
            for (self.headers) |header| {
                allocator.free(header.name);
                allocator.free(header.value);
            }
            allocator.free(self.headers);
            allocator.free(self.body);
        }
    };

    pub fn init(allocator: std.mem.Allocator) ResponseSerializer {
        return .{ .allocator = allocator };
    }

    /// Serialize canonical `zerver.Response` to owned HTTP data.
    pub fn serialize(
        self: *ResponseSerializer,
        response: zerver.Response,
    ) !SerializedResponse {
        var headers = try self.allocator.alloc(ResponseHeader, response.headers.len);
        var built: usize = 0;
        errdefer {
            for (headers[0..built]) |h| {
                self.allocator.free(h.name);
                self.allocator.free(h.value);
            }
            self.allocator.free(headers);
        }

        for (response.headers, 0..) |h, i| {
            const name = try self.allocator.dupe(u8, h.name);
            errdefer self.allocator.free(name);
            const value = try self.allocator.dupe(u8, h.value);
            headers[i] = .{ .name = name, .value = value };
            built += 1;
        }

        const body_content = switch (response.body) {
            .complete => |complete| complete,
            .streaming => "",
        };
        const body_copy = try self.allocator.dupe(u8, body_content);

        return .{
            .status = response.status,
            .headers = headers,
            .body = body_copy,
        };
    }
};

// ============================================================================
// Tests
// ============================================================================

test "PipelineExecutor - simple pipeline" {
    const testing = std.testing;

    var bridge = try slot_effect_dll.SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var executor = PipelineExecutor.init(testing.allocator, &bridge);

    const ctx = try bridge.createContext("test-exec-001");
    defer bridge.destroyContext(ctx);

    const TestStep = struct {
        fn run(_: *zerver.CtxBase) !zerver.Decision {
            return zerver.done(.{
                .status = 200,
                .body = .{ .complete = "Success" },
            });
        }
    };

    const steps = [_]zerver.Step{
        zerver.step("done", TestStep.run),
    };

    const response = try executor.execute(ctx, &steps);
    try testing.expectEqual(@as(u16, 200), response.status);
    try testing.expectEqualStrings("Success", response.body.complete);
}

test "PipelineExecutor - error handling" {
    const testing = std.testing;

    var bridge = try slot_effect_dll.SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var executor = PipelineExecutor.init(testing.allocator, &bridge);

    const ctx = try bridge.createContext("test-error-001");
    defer bridge.destroyContext(ctx);

    const ErrorStep = struct {
        fn run(_: *zerver.CtxBase) !zerver.Decision {
            return zerver.fail(zerver.ErrorCode.BadRequest, "test", "Test error");
        }
    };

    const steps = [_]zerver.Step{
        zerver.step("error", ErrorStep.run),
    };

    const response = try executor.execute(ctx, &steps);
    try testing.expectEqual(@as(u16, 400), response.status);
    try testing.expect(std.mem.indexOf(u8, response.body.complete, "Test error") != null);
}

test "RequestContextBuilder - from HTTP" {
    const testing = std.testing;

    var builder = RequestContextBuilder.init(testing.allocator);

    const headers = [_]RequestContextBuilder.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = "Bearer token123" },
    };

    const ctx = try builder.buildFromHttp(
        "req-123",
        "POST",
        "/api/test",
        &headers,
        "{\"test\":true}",
    );
    defer builder.destroy(ctx);

    try testing.expectEqualStrings("req-123", ctx.requestId());
    try testing.expectEqualStrings("POST", ctx.method());
    try testing.expectEqualStrings("/api/test", ctx.path());
    try testing.expectEqualStrings("application/json", ctx.header("Content-Type").?);
    try testing.expectEqualStrings("Bearer token123", ctx.header("Authorization").?);
}

test "ResponseSerializer - serialize response" {
    const testing = std.testing;

    var serializer = ResponseSerializer.init(testing.allocator);

    const response = zerver.Response{
        .status = 201,
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .body = .{ .complete = "{\"id\":42}" },
    };

    var serialized = try serializer.serialize(response);
    defer serialized.deinit(testing.allocator);

    try testing.expectEqual(@as(u16, 201), serialized.status);
    try testing.expectEqual(@as(usize, 1), serialized.headers.len);
    try testing.expectEqualStrings("Content-Type", serialized.headers[0].name);
    try testing.expectEqualStrings("{\"id\":42}", serialized.body);
}
