// tests/unit/types_test.zig
const std = @import("std");
const zerver = @import("zerver");

const Retry = zerver.Retry;
const Effect = zerver.Effect;
const EffectResult = zerver.EffectResult;
const EffectExecOptions = zerver.EffectExecOptions;
const Response = zerver.Response;

fn expectEqual(comptime T: type, expected: T, actual: T) !void {
    try std.testing.expectEqual(expected, actual);
}

test "Retry policy defaults and custom configuration" {
    const default_policy = Retry{};
    try expectEqual(u8, 0, default_policy.max);
    try expectEqual(u32, 10, default_policy.initial_backoff_ms);
    try expectEqual(u32, 5000, default_policy.max_backoff_ms);
    try expectEqual(f32, 1.5, default_policy.backoff_multiplier);
    try std.testing.expect(!default_policy.jitter_enabled);

    const custom_policy = Retry{
        .max = 3,
        .initial_backoff_ms = 50,
        .max_backoff_ms = 1000,
        .backoff_multiplier = 2.0,
        .jitter_enabled = true,
    };
    try expectEqual(u8, 3, custom_policy.max);
    try std.testing.expect(custom_policy.jitter_enabled);
}

test "Effect static constructors and EffectExecOptions defaults" {
    const opts = EffectExecOptions{};
    try expectEqual(u32, 1000, opts.timeout_ms);

    const e_get = Effect.dbGet(1, "posts/1");
    try std.testing.expect(e_get == .db_get);
    try std.testing.expectEqualStrings("posts/1", e_get.db_get.key);
    try expectEqual(u32, 1, e_get.db_get.token);

    const e_http = Effect.httpPost(2, "https://example.com/api", "{}");
    try std.testing.expect(e_http == .http_post);
    try std.testing.expectEqualStrings("https://example.com/api", e_http.http_post.url);
}

test "EffectResult.deinit releases owned success bytes" {
    const allocator = std.testing.allocator;
    const owned = try allocator.dupe(u8, "payload-bytes");
    var result: EffectResult = .{ .success = .{
        .bytes = owned,
        .allocator = allocator,
    } };
    try std.testing.expectEqualStrings("payload-bytes", result.success.bytes);
    result.deinit();

    // Unowned static bytes and failures are safe to deinit
    var static_res: EffectResult = .{ .success = .{
        .bytes = @constCast("static"),
        .allocator = null,
    } };
    static_res.deinit();

    var fail_res: EffectResult = .{ .failure = .{
        .kind = zerver.ErrorCode.NotFound,
        .ctx = .{ .what = "item", .key = "missing" },
    } };
    fail_res.deinit();
}

test "Response defaults map to expected HTTP semantics" {
    const resp = Response{};
    try expectEqual(u16, 200, resp.status);
    try expectEqual(usize, 0, resp.headers.len);
    try std.testing.expect(resp.body == .complete);
    try std.testing.expectEqualStrings("", resp.body.complete);
}
