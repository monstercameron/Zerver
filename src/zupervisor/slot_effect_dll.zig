// src/zupervisor/slot_effect_dll.zig
/// DLL plugin adapter for slot-effect pipelines.
/// Built directly on canonical `zerver` types (`CtxBase`, `Effect`, `Response`, `Tracer`).

const std = @import("std");
const zerver = @import("zerver");
const effect_executors = @import("effect_executors.zig");
const route_registry = @import("route_registry.zig");

/// Enhanced server adapter with slot-effect support (C ABI).
pub const SlotEffectServerAdapter = extern struct {
    // Base fields mirroring zerver.dll_abi.ServerAdapter layout prefix
    router: *anyopaque,
    runtime_resources: *anyopaque,
    addRoute: zerver.dll_abi.AddRouteFn,
    setStatus: *const fn (*anyopaque, c_int) callconv(.c) void,
    setHeader: *const fn (*anyopaque, *anyopaque, [*c]const u8, usize, [*c]const u8, usize) callconv(.c) c_int,
    setBody: *const fn (*anyopaque, *anyopaque, [*c]const u8, usize) callconv(.c) c_int,

    // Slot-effect specific fields
    createSlotContext: *const fn (*anyopaque, [*c]const u8, usize) callconv(.c) ?*anyopaque,
    destroySlotContext: *const fn (*anyopaque) callconv(.c) void,
    executeEffect: *const fn (*anyopaque, *anyopaque, *const SlotEffectData) callconv(.c) c_int,
    traceEvent: *const fn (*anyopaque, *const TraceEventData) callconv(.c) void,
    addSlotEffectRoute: *const fn (
        *anyopaque,
        c_int,
        [*c]const u8,
        usize,
        SlotEffectHandlerFn,
        ?*const RouteMetadata,
    ) callconv(.c) c_int,
};

/// Serialized effect data for C ABI.
pub const SlotEffectData = extern struct {
    effect_type: EffectType,
    data: *anyopaque,
};

pub const EffectType = enum(c_int) {
    db_get = 0,
    db_put = 1,
    db_del = 2,
    db_query = 3,
    http_call = 4,
    compute_task = 5,
    compensate = 6,
};

/// C-compatible database GET effect.
pub const DbGetEffectData = extern struct {
    database: [*c]const u8,
    database_len: usize,
    key: [*c]const u8,
    key_len: usize,
    result_slot: u32,
};

/// C-compatible database PUT effect.
pub const DbPutEffectData = extern struct {
    database: [*c]const u8,
    database_len: usize,
    key: [*c]const u8,
    key_len: usize,
    value: [*c]const u8,
    value_len: usize,
    result_slot: u32, // Use 0xFFFFFFFF for default slot 0
};

/// C-compatible database DELETE effect.
pub const DbDelEffectData = extern struct {
    database: [*c]const u8,
    database_len: usize,
    key: [*c]const u8,
    key_len: usize,
    result_slot: u32, // Use 0xFFFFFFFF for default slot 0
};

/// Serialized trace event for C ABI.
pub const TraceEventData = extern struct {
    event_type: TraceEventType,
    request_id: [*c]const u8,
    request_id_len: usize,
    timestamp_ns: i64,
    data: *anyopaque,
};

pub const TraceEventType = enum(c_int) {
    request_start = 0,
    step_start = 1,
    step_complete = 2,
    effect_start = 3,
    effect_complete = 4,
    error_occurred = 5,
    request_complete = 6,
};

/// Handler function type for slot-effect DLLs.
/// Returns 0 on success, non-zero on error.
pub const SlotEffectHandlerFn = *const fn (
    server: *const SlotEffectServerAdapter,
    request: *anyopaque,
    response: *anyopaque,
) callconv(.c) c_int;

/// Route registration for slot-effect handlers.
pub const SlotEffectRoute = extern struct {
    method: c_int,
    path: [*c]const u8,
    path_len: usize,
    handler: SlotEffectHandlerFn,
    metadata: ?*const RouteMetadata,
};

/// Optional metadata for routes.
pub const RouteMetadata = extern struct {
    description: [*c]const u8,
    description_len: usize,
    max_body_size: usize,
    timeout_ms: u32,
    requires_auth: bool,
};

/// Function signatures for DLLs exporting routes.
pub const GetRoutesFn = *const fn () callconv(.c) [*c]const SlotEffectRoute;
pub const GetRoutesCountFn = *const fn () callconv(.c) usize;

/// Heap-allocated response accumulator passed through the C ABI boundary and
/// converted to canonical `zerver.Response`.
pub const ResponseBuilder = struct {
    allocator: std.mem.Allocator,
    status: u16 = 200,
    headers: std.ArrayList(zerver.Header) = .empty,
    body: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator) ResponseBuilder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ResponseBuilder) void {
        for (self.headers.items) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.headers.deinit(self.allocator);
        if (self.body) |b| {
            self.allocator.free(b);
        }
    }

    pub fn addHeader(self: *ResponseBuilder, name: []const u8, value: []const u8) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        try self.headers.append(self.allocator, .{ .name = name_copy, .value = value_copy });
    }

    pub fn setBody(self: *ResponseBuilder, data: []const u8) !void {
        const copy = try self.allocator.dupe(u8, data);
        if (self.body) |old| self.allocator.free(old);
        self.body = copy;
    }

    pub fn toResponse(self: *const ResponseBuilder) zerver.Response {
        return .{
            .status = self.status,
            .headers = self.headers.items,
            .body = .{ .complete = self.body orelse "" },
        };
    }
};

/// Arena-backed container giving every `zerver.CtxBase` created by Zupervisor
/// a deterministic, leak-free lifetime across the C ABI boundary.
const ManagedCtx = struct {
    backing_allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    ctx: zerver.CtxBase,
};

pub fn destroyManagedContext(ctx: *zerver.CtxBase) void {
    const node: *ManagedCtx = @fieldParentPtr("ctx", ctx);
    const backing = node.backing_allocator;
    node.ctx.deinit();
    node.arena.deinit();
    backing.destroy(node);
}

pub fn createManagedContext(backing_allocator: std.mem.Allocator, request_id: []const u8) !*zerver.CtxBase {
    const node = try backing_allocator.create(ManagedCtx);
    errdefer backing_allocator.destroy(node);

    node.backing_allocator = backing_allocator;
    node.arena = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer node.arena.deinit();

    node.ctx = try zerver.CtxBase.init(node.arena.allocator());
    errdefer node.ctx.deinit();

    const id_copy = try node.arena.allocator().dupe(u8, request_id);
    node.ctx.setRequestId(id_copy);
    return &node.ctx;
}

/// Runtime bridge that connects canonical `zerver` contexts/effects to the DLL ABI.
pub const SlotEffectBridge = struct {
    allocator: std.mem.Allocator,
    effect_executor: effect_executors.UnifiedEffectExecutor,
    tracer: zerver.Tracer,

    pub fn init(allocator: std.mem.Allocator, db_path: []const u8) !SlotEffectBridge {
        return .{
            .allocator = allocator,
            .effect_executor = try effect_executors.UnifiedEffectExecutor.init(allocator, db_path),
            .tracer = zerver.Tracer.init(allocator),
        };
    }

    pub fn deinit(self: *SlotEffectBridge) void {
        self.tracer.deinit();
        self.effect_executor.deinit();
    }

    /// Create a canonical `zerver.CtxBase` backed by a request-scoped arena.
    pub fn createContext(self: *SlotEffectBridge, request_id: []const u8) !*zerver.CtxBase {
        return try createManagedContext(self.allocator, request_id);
    }

    /// Destroy a `zerver.CtxBase` created by `createContext`.
    pub fn destroyContext(self: *SlotEffectBridge, ctx: *zerver.CtxBase) void {
        _ = self;
        destroyManagedContext(ctx);
    }

    /// Execute a canonical `zerver.Effect` against `ctx`.
    pub fn executeEffect(
        self: *SlotEffectBridge,
        ctx: *zerver.CtxBase,
        effect: zerver.Effect,
    ) !void {
        try self.effect_executor.execute(ctx, effect);
    }

    /// Build the C ABI server adapter for DLLs.
    pub fn buildAdapter(self: *SlotEffectBridge, router: *anyopaque) SlotEffectServerAdapter {
        return .{
            .router = router,
            .runtime_resources = @ptrCast(self),
            .addRoute = addRouteImpl,
            .setStatus = setStatusImpl,
            .setHeader = setHeaderImpl,
            .setBody = setBodyImpl,
            .createSlotContext = createSlotContextImpl,
            .destroySlotContext = destroySlotContextImpl,
            .executeEffect = executeEffectImpl,
            .traceEvent = traceEventImpl,
            .addSlotEffectRoute = addSlotEffectRouteImpl,
        };
    }
};

// ============================================================================
// C ABI implementation functions
// ============================================================================

fn addRouteImpl(
    router: *anyopaque,
    method: c_int,
    path: [*c]const u8,
    path_len: usize,
    handler: zerver.dll_abi.HandlerFn,
) callconv(.c) c_int {
    const registry: *route_registry.RouteRegistry = @ptrCast(@alignCast(router));
    const path_slice = path[0..path_len];
    const http_method: route_registry.HttpMethod = @fromBackingInt(method);

    registry.registerStepRoute(http_method, path_slice, handler) catch {
        return -1;
    };
    return 0;
}

fn setStatusImpl(response: *anyopaque, status: c_int) callconv(.c) void {
    const builder: *ResponseBuilder = @ptrCast(@alignCast(response));
    builder.status = @intCast(status);
}

fn setHeaderImpl(
    response: *anyopaque,
    runtime_resources: *anyopaque,
    name: [*c]const u8,
    name_len: usize,
    value: [*c]const u8,
    value_len: usize,
) callconv(.c) c_int {
    _ = runtime_resources;
    const builder: *ResponseBuilder = @ptrCast(@alignCast(response));
    builder.addHeader(name[0..name_len], value[0..value_len]) catch {
        return -1;
    };
    return 0;
}

fn setBodyImpl(
    response: *anyopaque,
    runtime_resources: *anyopaque,
    data: [*c]const u8,
    data_len: usize,
) callconv(.c) c_int {
    _ = runtime_resources;
    const builder: *ResponseBuilder = @ptrCast(@alignCast(response));
    builder.setBody(data[0..data_len]) catch {
        return -1;
    };
    return 0;
}

fn createSlotContextImpl(
    runtime_resources: *anyopaque,
    request_id: [*c]const u8,
    request_id_len: usize,
) callconv(.c) ?*anyopaque {
    const bridge: *SlotEffectBridge = @ptrCast(@alignCast(runtime_resources));
    const ctx = bridge.createContext(request_id[0..request_id_len]) catch return null;
    return @ptrCast(ctx);
}

fn destroySlotContextImpl(ctx: *anyopaque) callconv(.c) void {
    const slot_ctx: *zerver.CtxBase = @ptrCast(@alignCast(ctx));
    destroyManagedContext(slot_ctx);
}

fn executeEffectImpl(
    runtime_resources: *anyopaque,
    ctx: *anyopaque,
    effect_data: *const SlotEffectData,
) callconv(.c) c_int {
    const bridge: *SlotEffectBridge = @ptrCast(@alignCast(runtime_resources));
    const slot_ctx: *zerver.CtxBase = @ptrCast(@alignCast(ctx));

    const effect = deserializeEffect(effect_data) catch return -1;
    bridge.executeEffect(slot_ctx, effect) catch return -1;
    return 0;
}

fn traceEventImpl(
    runtime_resources: *anyopaque,
    event_data: *const TraceEventData,
) callconv(.c) void {
    const bridge: *SlotEffectBridge = @ptrCast(@alignCast(runtime_resources));
    switch (event_data.event_type) {
        .request_start => bridge.tracer.recordRequestStart(),
        .step_start => bridge.tracer.recordStepStart("dll_step"),
        .step_complete => bridge.tracer.recordStepEnd("dll_step", "Continue"),
        .effect_start => bridge.tracer.recordEffectStart("dll_effect"),
        .effect_complete => bridge.tracer.recordEffectEnd("dll_effect", true),
        .error_occurred => bridge.tracer.recordError("dll_error"),
        .request_complete => bridge.tracer.recordRequestEnd(),
    }
}

fn addSlotEffectRouteImpl(
    router: *anyopaque,
    method: c_int,
    path: [*c]const u8,
    path_len: usize,
    handler: SlotEffectHandlerFn,
    metadata: ?*const RouteMetadata,
) callconv(.c) c_int {
    const registry: *route_registry.RouteRegistry = @ptrCast(@alignCast(router));
    const path_slice = path[0..path_len];
    const http_method: route_registry.HttpMethod = @fromBackingInt(method);

    var route_metadata: ?route_registry.Route.RouteMetadata = null;
    if (metadata) |meta| {
        const desc = meta.description[0..meta.description_len];
        route_metadata = .{
            .description = desc,
            .max_body_size = meta.max_body_size,
            .timeout_ms = meta.timeout_ms,
            .requires_auth = meta.requires_auth,
        };
    }

    registry.registerSlotEffectRoute(http_method, path_slice, handler, route_metadata) catch {
        return -1;
    };
    return 0;
}

// ============================================================================
// Serialization helpers
// ============================================================================

fn deserializeEffect(effect_data: *const SlotEffectData) !zerver.Effect {
    return switch (effect_data.effect_type) {
        .db_get => blk: {
            const data: *const DbGetEffectData = @ptrCast(@alignCast(effect_data.data));
            break :blk zerver.Effect{
                .db_get = .{
                    .key = data.key[0..data.key_len],
                    .token = data.result_slot,
                },
            };
        },
        .db_put => blk: {
            const data: *const DbPutEffectData = @ptrCast(@alignCast(effect_data.data));
            break :blk zerver.Effect{
                .db_put = .{
                    .key = data.key[0..data.key_len],
                    .value = data.value[0..data.value_len],
                    .token = if (data.result_slot == 0xFFFFFFFF) 0 else data.result_slot,
                },
            };
        },
        .db_del => blk: {
            const data: *const DbDelEffectData = @ptrCast(@alignCast(effect_data.data));
            break :blk zerver.Effect{
                .db_del = .{
                    .key = data.key[0..data.key_len],
                    .token = if (data.result_slot == 0xFFFFFFFF) 0 else data.result_slot,
                },
            };
        },
        else => error.NotImplemented,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "SlotEffectBridge - lifecycle" {
    const testing = std.testing;

    var bridge = try SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    const ctx = try bridge.createContext("test-req-123");
    defer bridge.destroyContext(ctx);

    try testing.expect((try ctx.slotGetString(0)) == null);
    try testing.expectEqualStrings("test-req-123", ctx.requestId());
}

test "SlotEffectBridge - adapter building" {
    const testing = std.testing;

    var bridge = try SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var dummy_router: u32 = 0;
    const adapter = bridge.buildAdapter(@ptrCast(&dummy_router));

    try testing.expect(@intFromPtr(adapter.router) != 0);
    try testing.expect(@intFromPtr(adapter.createSlotContext) != 0);
}

test "DLL C ABI - response building integration" {
    const testing = std.testing;

    var bridge = try SlotEffectBridge.init(testing.allocator, ":memory:");
    defer bridge.deinit();

    var resp_builder = ResponseBuilder.init(testing.allocator);
    defer resp_builder.deinit();

    const adapter = bridge.buildAdapter(@ptrCast(&resp_builder));

    adapter.setStatus(@ptrCast(&resp_builder), 201);
    try testing.expectEqual(@as(u16, 201), resp_builder.status);

    const r1 = adapter.setHeader(
        @ptrCast(&resp_builder),
        adapter.runtime_resources,
        "Content-Type",
        12,
        "application/json",
        16,
    );
    try testing.expectEqual(@as(c_int, 0), r1);
    try testing.expectEqual(@as(usize, 1), resp_builder.headers.items.len);

    const body_data = "test body content";
    const r2 = adapter.setBody(
        @ptrCast(&resp_builder),
        adapter.runtime_resources,
        body_data.ptr,
        body_data.len,
    );
    try testing.expectEqual(@as(c_int, 0), r2);
    const response = resp_builder.toResponse();
    try testing.expectEqualStrings(body_data, response.body.complete);
}

test "DLL C ABI - effect deserialization" {
    const testing = std.testing;

    var db_get_data = DbGetEffectData{
        .database = "test_db",
        .database_len = 7,
        .key = "test_key",
        .key_len = 8,
        .result_slot = 42,
    };

    const effect = try deserializeEffect(&.{
        .effect_type = .db_get,
        .data = @ptrCast(&db_get_data),
    });
    try testing.expect(effect == .db_get);
    try testing.expectEqualStrings("test_key", effect.db_get.key);
    try testing.expectEqual(@as(u32, 42), effect.db_get.token);

    var db_put_data = DbPutEffectData{
        .database = "test_db",
        .database_len = 7,
        .key = "key",
        .key_len = 3,
        .value = "value",
        .value_len = 5,
        .result_slot = 0xFFFFFFFF,
    };

    const put_effect = try deserializeEffect(&.{
        .effect_type = .db_put,
        .data = @ptrCast(&db_put_data),
    });
    try testing.expect(put_effect == .db_put);
    try testing.expectEqual(@as(u32, 0), put_effect.db_put.token);
}
