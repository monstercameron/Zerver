// src/zerver/core/reqtest.zig
/// ReqTest: Testing harness for isolated step testing.
///
/// Allows:
/// - Creating a request context with arena
/// - Seeding slots with values
/// - Calling steps directly
/// - Asserting on results without running full server
const std = @import("std");
const types = @import("types.zig");
const ctx_module = @import("ctx.zig");

/// Test request builder and context.
/// Owns a heap-pinned per-request `ArenaAllocator` so `self.ctx.allocator`
/// remains valid even when `ReqTest` is returned by value, matching production
/// request-arena semantics and preventing leaks under `std.testing.allocator`.
pub const ReqTest = struct {
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    ctx: ctx_module.CtxBase,

    pub fn init(allocator: std.mem.Allocator) !ReqTest {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);

        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();

        const ctx = try ctx_module.CtxBase.init(arena.allocator());

        return .{
            .allocator = allocator,
            .arena = arena,
            .ctx = ctx,
        };
    }

    pub fn deinit(self: *ReqTest) void {
        self.ctx.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
    }

    /// Reset the test instance for reuse across multiple test cases.
    /// This amortizes arena setup costs when running large test suites.
    pub fn reset(self: *ReqTest) !void {
        self.ctx.deinit();
        _ = self.arena.reset(.retain_capacity);
        self.ctx = try ctx_module.CtxBase.init(self.arena.allocator());
    }

    /// Set a path parameter.
    pub fn setParam(self: *ReqTest, name: []const u8, value: []const u8) !void {
        const name_dup = try self.arena.allocator().dupe(u8, name);
        const value_dup = try self.arena.allocator().dupe(u8, value);
        try self.ctx.params.put(name_dup, value_dup);
    }

    /// Set a query parameter.
    pub fn setQuery(self: *ReqTest, name: []const u8, value: []const u8) !void {
        const name_dup = try self.arena.allocator().dupe(u8, name);
        const value_dup = try self.arena.allocator().dupe(u8, value);
        try self.ctx.query.put(name_dup, value_dup);
    }

    /// Set a request header.
    /// Header names are normalized to lowercase to match `CtxBase.header()`.
    pub fn setHeader(self: *ReqTest, name: []const u8, value: []const u8) !void {
        const name_dup = try self.arena.allocator().alloc(u8, name.len);
        for (name, 0..) |ch, idx| {
            name_dup[idx] = std.ascii.toLower(ch);
        }
        const value_dup = try self.arena.allocator().dupe(u8, value);
        try self.ctx.headers.put(name_dup, value_dup);
    }

    /// Seed a typed slot value for testing.
    /// The slot pointer is stored in the test arena so `deinit()` / `reset()` cleans it up automatically.
    pub fn seedSlot(self: *ReqTest, comptime T: type, token: u32, value: T) !void {
        const value_ptr = try self.arena.allocator().create(T);
        value_ptr.* = value;
        try self.ctx._putRawTyped(token, @ptrCast(value_ptr), ctx_module.typeId(T));
    }

    /// Seed a slot with a string value for testing (duplicates into the test arena).
    pub fn seedSlotString(self: *ReqTest, token: u32, value: []const u8) !void {
        const duped = try self.arena.allocator().dupe(u8, value);
        const value_ptr = try self.arena.allocator().create([]const u8);
        value_ptr.* = duped;
        try self.ctx._putRawTyped(token, @ptrCast(value_ptr), ctx_module.typeId([]const u8));
    }

    /// Seed a slot by moving ownership of an already-allocated string slice without copying its bytes.
    /// The slice pointer box is allocated in the test arena so it matches `CtxBase._get(token, []const u8)`.
    /// The caller must ensure `value` stays valid for the lifetime of this `ReqTest` (e.g. arena-allocated or static).
    pub fn seedSlotStringMove(self: *ReqTest, token: u32, value: []const u8) !void {
        const value_ptr = try self.arena.allocator().create([]const u8);
        value_ptr.* = value;
        try self.ctx._putRawTyped(token, @ptrCast(value_ptr), ctx_module.typeId([]const u8));
    }

    /// Call a raw step function pointer directly.
    pub fn callStep(self: *ReqTest, step_fn: *const fn (*anyopaque) anyerror!types.Decision) !types.Decision {
        return step_fn(@ptrCast(&self.ctx));
    }

    /// Execute a `types.Step` (produced by `core.step(...)`) against this test context.
    pub fn runStep(self: *ReqTest, step_def: types.Step) !types.Decision {
        return step_def.call(&self.ctx);
    }

    /// Assert the decision is Continue.
    pub fn assertContinue(self: *ReqTest, decision: types.Decision) !void {
        _ = self;
        if (decision != .Continue) {
            return error.AssertionFailed;
        }
    }

    /// Assert the decision is `need` and return the inner `types.Need` payload for inspection.
    pub fn assertNeed(self: *ReqTest, decision: types.Decision) !types.Need {
        _ = self;
        return switch (decision) {
            .need => |n| n,
            else => error.AssertionFailed,
        };
    }

    /// Assert the decision is Done with given status.
    pub fn assertDone(self: *ReqTest, decision: types.Decision, expected_status: u16) !void {
        _ = self;
        if (decision != .Done) {
            return error.AssertionFailed;
        }
        if (decision.Done.status != expected_status) {
            return error.AssertionFailed;
        }
    }

    /// Assert the decision is Fail with given error code.
    pub fn assertFail(self: *ReqTest, decision: types.Decision, expected_kind: u16) !void {
        _ = self;
        if (decision != .Fail) {
            return error.AssertionFailed;
        }
        if (decision.Fail.kind != expected_kind) {
            return error.AssertionFailed;
        }
    }
};

/// Tests
pub fn testReqTest() !void {
    std.debug.print("[reqtest] start\n", .{});
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var req = try ReqTest.init(allocator);
    defer req.deinit();

    try req.setParam("id", "123");
    try req.setHeader("Authorization", "Bearer token");

    if (req.ctx.param("id")) |id| {
        std.debug.assert(std.mem.eql(u8, id, "123"));
    } else {
        return error.ParamNotSet;
    }

    if (req.ctx.header("Authorization")) |auth| {
        std.debug.assert(std.mem.eql(u8, auth, "Bearer token"));
    } else {
        return error.HeaderNotSet;
    }

    std.debug.print("[reqtest] success\n", .{});
    std.debug.print("[reqtest] done\n", .{});
}

pub fn main() !void {
    try testReqTest();
}

test "ReqTest smoke and case-insensitive header lookup" {
    try testReqTest();
}

test "ReqTest seeded slots are type-checked and work across inline and overflow slots" {
    var req = try ReqTest.init(std.testing.allocator);
    defer req.deinit();

    try req.seedSlot(u32, 3, 42);
    try std.testing.expectEqual(@as(?u32, 42), try req.ctx._get(3, u32));
    try std.testing.expectError(error.SlotTypeMismatch, req.ctx._get(3, []const u8));

    try req.seedSlotStringMove(70, "overflow-value");
    try std.testing.expectEqualStrings("overflow-value", (try req.ctx.slotGetString(70)).?);
    try std.testing.expectError(error.SlotTypeMismatch, req.ctx._get(70, u32));
}
