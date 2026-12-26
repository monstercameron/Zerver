// src/zerver/observability/correlation.zig
/// Request correlation and W3C Trace Context support.
///
/// This module handles request correlation ID resolution from various sources:
/// - W3C Traceparent header (traceparent)
/// - X-Request-ID header
/// - X-Correlation-ID header
/// - Generated random IDs as fallback
const std = @import("std");
const runtime_io = @import("../runtime/io.zig");

/// Source of correlation ID
pub const CorrelationSource = enum {
    traceparent,
    x_request_id,
    x_correlation_id,
    generated,
};

/// Correlation context containing ID and source information
pub const CorrelationContext = struct {
    id: []const u8,
    header_name: []const u8,
    header_value: []const u8,
    source: CorrelationSource,
    trace_id: ?[]const u8 = null,
    parent_span_id: ?[]const u8 = null,
};

/// Parsed W3C Traceparent header components (borrowed slices, zero allocation)
pub const TraceparentParts = struct {
    trace_id: []const u8,
    parent_span_id: []const u8,
    flags: []const u8,
};

/// Fast thread-local PRNG seeded once per thread from the OS CSPRNG.
threadlocal var tls_rng_initialized: bool = false;
threadlocal var tls_rng: std.Random.DefaultPrng = undefined;

fn nextRandomBytes(out: []u8) void {
    if (!tls_rng_initialized) {
        var seed_bytes: [8]u8 = undefined;
        runtime_io.io().random(&seed_bytes);
        tls_rng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed_bytes, .little));
        tls_rng_initialized = true;
    }
    tls_rng.random().bytes(out);
}

/// Resolve correlation ID from request headers with priority order:
/// 1. traceparent (W3C Trace Context)
/// 2. x-request-id
/// 3. x-correlation-id
/// 4. Generate new random ID
pub fn resolveCorrelation(
    headers: std.StringHashMap(std.ArrayList([]const u8)),
    arena: std.mem.Allocator,
) !CorrelationContext {
    if (tryTraceparent(headers, arena)) |ctx| return ctx;
    if (tryCorrelationHeader(headers, arena, "x-request-id", .x_request_id)) |ctx| return ctx;
    if (tryCorrelationHeader(headers, arena, "x-correlation-id", .x_correlation_id)) |ctx| return ctx;
    return try generateCorrelation(arena);
}

/// Try to extract correlation from W3C Traceparent header
fn tryTraceparent(
    headers: std.StringHashMap(std.ArrayList([]const u8)),
    arena: std.mem.Allocator,
) ?CorrelationContext {
    const values = headers.get("traceparent") orelse return null;
    if (values.items.len == 0) return null;
    const raw = std.mem.trim(u8, values.items[0], " \t");
    if (raw.len == 0) return null;

    if (parseTraceparentHeader(raw)) |parsed| {
        const header_value_owned = arena.dupe(u8, raw) catch return null;
        const trace_id_owned = arena.dupe(u8, parsed.trace_id) catch return null;
        const span_id_owned = arena.dupe(u8, parsed.parent_span_id) catch return null;
        return CorrelationContext{
            .id = trace_id_owned,
            .header_name = "traceparent",
            .header_value = header_value_owned,
            .source = .traceparent,
            .trace_id = trace_id_owned,
            .parent_span_id = span_id_owned,
        };
    }

    return null;
}

/// Try to extract correlation from a specific header
fn tryCorrelationHeader(
    headers: std.StringHashMap(std.ArrayList([]const u8)),
    arena: std.mem.Allocator,
    name: []const u8,
    source: CorrelationSource,
) ?CorrelationContext {
    const values = headers.get(name) orelse return null;
    if (values.items.len == 0) return null;
    const raw = std.mem.trim(u8, values.items[0], " \t");
    if (raw.len == 0) return null;

    const owned = arena.dupe(u8, raw) catch return null;
    const value_slice: []const u8 = owned;

    return CorrelationContext{
        .id = value_slice,
        .header_name = name,
        .header_value = value_slice,
        .source = source,
    };
}

/// Generate a new random correlation ID using thread-local PRNG.
fn generateCorrelation(arena: std.mem.Allocator) !CorrelationContext {
    var entropy: [16]u8 = undefined;
    nextRandomBytes(&entropy);

    const entropy_value = std.mem.readInt(u128, &entropy, .big);
    var buf: [32]u8 = undefined;
    const id_slice = std.fmt.bufPrint(&buf, "{x:0>32}", .{entropy_value}) catch unreachable;
    const owned = try arena.dupe(u8, id_slice);
    const id_value: []const u8 = owned;

    return CorrelationContext{
        .id = id_value,
        .header_name = "x-request-id",
        .header_value = id_value,
        .source = .generated,
    };
}

/// Parse and validate W3C Traceparent header per W3C Trace Context specification.
/// Format: version-trace_id-parent_id-trace_flags
/// Example: 00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01
pub fn parseTraceparentHeader(value: []const u8) ?TraceparentParts {
    const trimmed = std.mem.trim(u8, value, " \t");
    var parts = std.mem.splitScalar(u8, trimmed, '-');
    const version = parts.next() orelse return null;
    const trace_id = parts.next() orelse return null;
    const span_id = parts.next() orelse return null;
    const flags = parts.next() orelse return null;
    if (parts.next() != null) return null;

    // Validate field lengths per W3C Trace Context spec
    if (version.len != 2 or trace_id.len != 32 or span_id.len != 16 or flags.len != 2) return null;
    if (!isHexSlice(version) or !isHexSlice(trace_id) or !isHexSlice(span_id) or !isHexSlice(flags)) return null;

    // Trace ID and span ID must not be all zeros
    if (std.mem.allEqual(u8, trace_id, '0') or std.mem.allEqual(u8, span_id, '0')) return null;

    return TraceparentParts{
        .trace_id = trace_id,
        .parent_span_id = span_id,
        .flags = flags,
    };
}

/// Check if a string contains only hexadecimal characters (0-9, a-f, A-F)
fn isHexSlice(value: []const u8) bool {
    for (value) |c| {
        const is_digit = c >= '0' and c <= '9';
        const is_lower = c >= 'a' and c <= 'f';
        const is_upper = c >= 'A' and c <= 'F';
        if (!(is_digit or is_lower or is_upper)) return false;
    }
    return true;
}

test "correlation traceparent parsing and fast id generation" {
    const tp = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01";
    const parsed = parseTraceparentHeader(tp) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("0af7651916cd43dd8448eb211c80319c", parsed.trace_id);
    try std.testing.expectEqualStrings("b7ad6b7169203331", parsed.parent_span_id);
    try std.testing.expectEqualStrings("01", parsed.flags);

    try std.testing.expect(parseTraceparentHeader("00-00000000000000000000000000000000-b7ad6b7169203331-01") == null);
    try std.testing.expect(parseTraceparentHeader("00-0af7651916cd43dd8448eb211c80319c-0000000000000000-01") == null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const headers = std.StringHashMap(std.ArrayList([]const u8)).init(arena.allocator());
    const c1 = try resolveCorrelation(headers, arena.allocator());
    const c2 = try resolveCorrelation(headers, arena.allocator());
    try std.testing.expectEqual(@as(usize, 32), c1.id.len);
    try std.testing.expectEqual(@as(usize, 32), c2.id.len);
    try std.testing.expect(!std.mem.eql(u8, c1.id, c2.id));
    try std.testing.expectEqual(CorrelationSource.generated, c1.source);
}
