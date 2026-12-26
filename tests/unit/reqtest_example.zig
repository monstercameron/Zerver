// tests/unit/reqtest_example.zig
/// Example: ReqTest harness for isolated step testing.
const std = @import("std");
const zerver = @import("zerver");

/// Test step: validates user ID parameter
fn step_validate_id(ctx: *zerver.CtxBase) !zerver.Decision {
    const id = ctx.param("id") orelse {
        return zerver.fail(zerver.ErrorCode.NotFound, "todo", "");
    };

    const id_parsed = std.fmt.parseInt(u32, id, 10) catch {
        return zerver.fail(zerver.ErrorCode.InvalidInput, "id", "not_a_number");
    };
    _ = id_parsed;

    return zerver.continue_();
}

/// Test step: checks authorization header
fn step_check_auth(ctx: *zerver.CtxBase) !zerver.Decision {
    const auth = ctx.header("Authorization") orelse {
        return zerver.fail(zerver.ErrorCode.Unauthorized, "auth", "missing_header");
    };

    if (std.mem.startsWith(u8, auth, "Bearer ")) {
        return zerver.continue_();
    }

    return zerver.fail(zerver.ErrorCode.Unauthorized, "auth", "invalid_format");
}

/// Test step: returns success
fn step_success(ctx: *zerver.CtxBase) !zerver.Decision {
    _ = ctx;
    return zerver.done(.{
        .status = 200,
        .body = .{ .complete = "Success" },
    });
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var req = try zerver.ReqTest.init(allocator);
    defer req.deinit();

    const validate_step = zerver.step("validate_id", step_validate_id);
    const auth_step = zerver.step("check_auth", step_check_auth);
    const success_step = zerver.step("success", step_success);

    // Valid ID
    try req.setParam("id", "123");
    try req.assertContinue(try req.runStep(validate_step));

    // Invalid ID
    try req.reset();
    try req.setParam("id", "not-a-number");
    try req.assertFail(try req.runStep(validate_step), zerver.ErrorCode.InvalidInput);

    // Missing ID
    try req.reset();
    try req.assertFail(try req.runStep(validate_step), zerver.ErrorCode.NotFound);

    // Valid auth header (headers stored lowercase in CtxBase)
    try req.reset();
    try req.setHeader("authorization", "Bearer my-token-123");
    try req.assertContinue(try req.runStep(auth_step));

    // Missing auth header
    try req.reset();
    try req.assertFail(try req.runStep(auth_step), zerver.ErrorCode.Unauthorized);

    // Success
    try req.reset();
    try req.assertDone(try req.runStep(success_step), 200);
}
