// src/zerver/runtime/reactor/http_effects.zig
/// HTTP effect handlers backed by a persistent, thread-safe Zig 0.17.1 `std.http.Client`
/// and `runtime/io.zig`.
///
/// Reuses a single shared `std.http.Client` (connection pool + cached TLS CA roots)
/// across all HTTP effects instead of constructing/destroying a client per request.

const std = @import("std");
const types = @import("../../core/types.zig");
const effectors = @import("effectors.zig");
const runtime_io = @import("../io.zig");
const slog = @import("../../observability/slog.zig");

var client_mutex: runtime_io.Mutex = .{};
var shared_client_initialized: bool = false;
var shared_client: std.http.Client = undefined;

fn getSharedClient() *std.http.Client {
    client_mutex.lock();
    defer client_mutex.unlock();
    if (!shared_client_initialized) {
        shared_client = .{
            .allocator = std.heap.smp_allocator,
            .io = runtime_io.io(),
        };
        shared_client_initialized = true;
    }
    return &shared_client;
}

/// Tear down the shared HTTP client during graceful shutdown.
pub fn deinitSharedClient() void {
    client_mutex.lock();
    defer client_mutex.unlock();
    if (shared_client_initialized) {
        shared_client.deinit();
        shared_client_initialized = false;
    }
}

fn mapHttpClientError(err: anyerror) u16 {
    return switch (err) {
        error.InvalidFormat,
        error.InvalidPort,
        error.InvalidHostName,
        error.UriMissingHost,
        error.UnsupportedUriScheme,
        => types.ErrorCode.BadRequest,
        error.ConnectionTimedOut,
        error.Timeout,
        => types.ErrorCode.GatewayTimeout,
        error.OutOfMemory,
        => types.ErrorCode.InternalServerError,
        else => types.ErrorCode.BadGateway,
    };
}

fn performHttpRequest(
    ctx: *effectors.Context,
    method: std.http.Method,
    url: []const u8,
    body: []const u8,
    headers: []const types.Header,
    timeout_ms: u32,
    include_body: bool,
) types.EffectResult {
    _ = timeout_ms;

    // Validate URI early before touching the shared client.
    const uri = std.Uri.parse(url) catch |err| {
        return .{ .failure = .{
            .kind = mapHttpClientError(err),
            .ctx = .{ .what = "http", .key = @errorName(err) },
        } };
    };
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return .{ .failure = .{
            .kind = types.ErrorCode.BadRequest,
            .ctx = .{ .what = "http", .key = "UnsupportedUriScheme" },
        } };
    }

    var stack_headers: [16]std.http.Header = undefined;
    var heap_headers: []std.http.Header = &.{};
    const extra_headers: []std.http.Header = if (headers.len == 0)
        &.{}
    else if (headers.len <= stack_headers.len) blk: {
        for (headers, 0..) |h, i| {
            stack_headers[i] = .{ .name = h.name, .value = h.value };
        }
        break :blk stack_headers[0..headers.len];
    } else blk: {
        heap_headers = ctx.allocator.alloc(std.http.Header, headers.len) catch {
            return .{ .failure = .{
                .kind = types.ErrorCode.InternalServerError,
                .ctx = .{ .what = "http", .key = "out_of_memory" },
            } };
        };
        for (headers, 0..) |h, i| {
            heap_headers[i] = .{ .name = h.name, .value = h.value };
        }
        break :blk heap_headers;
    };
    defer if (heap_headers.len > 0) ctx.allocator.free(heap_headers);

    const client = getSharedClient();

    var body_writer = std.Io.Writer.Allocating.init(ctx.allocator);
    errdefer body_writer.deinit();

    const fetch_result = client.fetch(.{
        .location = .{ .uri = uri },
        .method = method,
        .payload = if (body.len > 0) body else null,
        .extra_headers = extra_headers,
        .keep_alive = true,
        .response_writer = if (include_body) &body_writer.writer else null,
    }) catch |err| {
        body_writer.deinit();
        slog.warn("http_effect_failed", &.{
            slog.Attr.string("method", @tagName(method)),
            slog.Attr.string("url", url),
            slog.Attr.string("error", @errorName(err)),
        });
        return .{ .failure = .{
            .kind = mapHttpClientError(err),
            .ctx = .{ .what = "http", .key = @errorName(err) },
        } };
    };

    const status_code: u16 = @intCast(@backingInt(fetch_result.status));
    if (status_code >= 400) {
        body_writer.deinit();
        slog.warn("http_effect_error_status", &.{
            slog.Attr.string("method", @tagName(method)),
            slog.Attr.string("url", url),
            slog.Attr.uint("status", status_code),
        });
        return .{ .failure = .{
            .kind = status_code,
            .ctx = .{ .what = "http", .key = @tagName(fetch_result.status) },
        } };
    }

    if (!include_body) {
        body_writer.deinit();
        const status_bytes = std.fmt.allocPrint(ctx.allocator, "HTTP/1.1 {d} {s}\r\n\r\n", .{
            status_code,
            @tagName(fetch_result.status),
        }) catch {
            return .{ .failure = .{
                .kind = types.ErrorCode.InternalServerError,
                .ctx = .{ .what = "http", .key = "out_of_memory" },
            } };
        };
        return .{ .success = .{
            .bytes = status_bytes,
            .allocator = ctx.allocator,
        } };
    }

    const owned_body = body_writer.toOwnedSlice() catch {
        body_writer.deinit();
        return .{ .failure = .{
            .kind = types.ErrorCode.InternalServerError,
            .ctx = .{ .what = "http", .key = "out_of_memory" },
        } };
    };

    return .{ .success = .{
        .bytes = owned_body,
        .allocator = ctx.allocator,
    } };
}

/// HTTP GET effect handler.
pub fn handleHttpGet(ctx: *effectors.Context, effect: types.HttpGet) effectors.DispatchError!types.EffectResult {
    return performHttpRequest(ctx, .GET, effect.url, "", &.{}, effect.timeout_ms, true);
}

/// HTTP POST effect handler.
pub fn handleHttpPost(ctx: *effectors.Context, effect: types.HttpPost) effectors.DispatchError!types.EffectResult {
    return performHttpRequest(ctx, .POST, effect.url, effect.body, effect.headers, effect.timeout_ms, true);
}

/// HTTP PUT effect handler.
pub fn handleHttpPut(ctx: *effectors.Context, effect: types.HttpPut) effectors.DispatchError!types.EffectResult {
    return performHttpRequest(ctx, .PUT, effect.url, effect.body, effect.headers, effect.timeout_ms, true);
}

/// HTTP DELETE effect handler.
pub fn handleHttpDelete(ctx: *effectors.Context, effect: types.HttpDelete) effectors.DispatchError!types.EffectResult {
    return performHttpRequest(ctx, .DELETE, effect.url, effect.body, effect.headers, effect.timeout_ms, true);
}

/// HTTP PATCH effect handler.
pub fn handleHttpPatch(ctx: *effectors.Context, effect: types.HttpPatch) effectors.DispatchError!types.EffectResult {
    return performHttpRequest(ctx, .PATCH, effect.url, effect.body, effect.headers, effect.timeout_ms, true);
}

/// HTTP HEAD effect handler (headers/status only, no body).
pub fn handleHttpHead(ctx: *effectors.Context, effect: types.HttpHead) effectors.DispatchError!types.EffectResult {
    return performHttpRequest(ctx, .HEAD, effect.url, "", effect.headers, effect.timeout_ms, false);
}

/// HTTP OPTIONS effect handler.
pub fn handleHttpOptions(ctx: *effectors.Context, effect: types.HttpOptions) effectors.DispatchError!types.EffectResult {
    return performHttpRequest(ctx, .OPTIONS, effect.url, "", effect.headers, effect.timeout_ms, true);
}

/// HTTP TRACE effect handler.
pub fn handleHttpTrace(ctx: *effectors.Context, effect: types.HttpTrace) effectors.DispatchError!types.EffectResult {
    return performHttpRequest(ctx, .TRACE, effect.url, "", effect.headers, effect.timeout_ms, true);
}
