// src/zerver/runtime/reactor/effectors.zig
/// Effect dispatcher and real built-in effect handlers for all 19 supported `Effect` variants:
/// - HTTP (8): get, head, post, put, delete, options, trace, patch (via `http_effects.zig`)
/// - DB (5): get, put, del, query, scan (via `db_effects.zig`)
/// - File JSON (2): file_json_read, file_json_write (via `std.Io.Dir` + `runtime_io.io()`)
/// - Compute (1): compute_task (built-in sha256/uppercase/lowercase/echo/noop)
/// - KV Cache (3): kv_cache_get, kv_cache_set, kv_cache_delete (thread-safe in-memory TTL cache)

const std = @import("std");
const effect_interface = @import("../../core/effect_interface.zig");
const libuv = @import("libuv.zig");
const job = @import("job_system.zig");
const task_system = @import("task_system.zig");
const db_effects = @import("db_effects.zig");
const http_effects = @import("http_effects.zig");
const runtime_io = @import("../io.zig");

pub const DispatchError = error{
    UnsupportedEffect,
};

/// Completion callback for async effects
pub const EffectCompletionCallback = *const fn (
    ctx: *anyopaque,
    token: u32,
    result: effect_interface.EffectResult,
    required: bool,
) void;

/// Optional callback used by `db_effects` to resolve `DbParam.slot` references from request context.
pub const SlotLookupFn = *const fn (user_context: *anyopaque, slot_id: u32) ?[]const u8;

/// Thread-safe in-memory TTL KV cache backing `kv_cache_get`, `kv_cache_set`, `kv_cache_delete`.
pub const InMemoryKvCache = struct {
    const Entry = struct {
        value: []u8,
        expires_at_ms: ?i64,
    };

    allocator: std.mem.Allocator,
    mutex: runtime_io.Mutex = .{},
    map: std.StringHashMap(Entry),

    pub fn init(allocator: std.mem.Allocator) InMemoryKvCache {
        return .{
            .allocator = allocator,
            .map = std.StringHashMap(Entry).init(allocator),
        };
    }

    pub fn deinit(self: *InMemoryKvCache) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.value);
        }
        self.map.deinit();
    }

    pub fn get(self: *InMemoryKvCache, out_allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        const now = runtime_io.monotonicMs();
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.map.get(key) orelse return null;
        if (entry.expires_at_ms) |exp| {
            if (now >= exp) {
                if (self.map.fetchRemove(key)) |removed| {
                    self.allocator.free(removed.key);
                    self.allocator.free(removed.value.value);
                }
                return null;
            }
        }
        return try out_allocator.dupe(u8, entry.value);
    }

    pub fn set(self: *InMemoryKvCache, key: []const u8, value: []const u8, ttl_ms: u32) !void {
        const expires_at: ?i64 = if (ttl_ms > 0)
            runtime_io.monotonicMs() + @as(i64, ttl_ms)
        else
            null;

        const val_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(val_copy);

        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.map.getPtr(key)) |existing| {
            self.allocator.free(existing.value);
            existing.* = .{ .value = val_copy, .expires_at_ms = expires_at };
            return;
        }

        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        try self.map.put(key_copy, .{ .value = val_copy, .expires_at_ms = expires_at });
    }

    pub fn delete(self: *InMemoryKvCache, key: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.map.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.value);
            return true;
        }
        return false;
    }
};

var default_kv_mutex: runtime_io.Mutex = .{};
var default_kv_initialized: bool = false;
var default_kv_cache: InMemoryKvCache = undefined;

pub fn globalKvCache() *InMemoryKvCache {
    default_kv_mutex.lock();
    defer default_kv_mutex.unlock();
    if (!default_kv_initialized) {
        default_kv_cache = InMemoryKvCache.init(std.heap.smp_allocator);
        default_kv_initialized = true;
    }
    return &default_kv_cache;
}

pub fn deinitGlobalKvCache() void {
    default_kv_mutex.lock();
    defer default_kv_mutex.unlock();
    if (default_kv_initialized) {
        default_kv_cache.deinit();
        default_kv_initialized = false;
    }
}

fn resolveKvCache(ctx: *Context) *InMemoryKvCache {
    if (ctx.kv_cache) |ptr| {
        return @ptrCast(@alignCast(ptr));
    }
    return globalKvCache();
}

pub const Context = struct {
    allocator: std.mem.Allocator,
    loop: *libuv.Loop,
    jobs: *job.JobSystem,
    compute_jobs: ?*job.JobSystem = null,
    kv_cache: ?*anyopaque = null,
    task_system: ?*task_system.TaskSystem = null,
    slot_lookup: ?SlotLookupFn = null,

    // Async execution / caller context support
    completion_callback: ?EffectCompletionCallback = null,
    user_context: ?*anyopaque = null,
};

pub const HttpGetHandler = *const fn (*Context, effect_interface.HttpGet) DispatchError!effect_interface.EffectResult;
pub const HttpHeadHandler = *const fn (*Context, effect_interface.HttpHead) DispatchError!effect_interface.EffectResult;
pub const HttpPostHandler = *const fn (*Context, effect_interface.HttpPost) DispatchError!effect_interface.EffectResult;
pub const HttpPutHandler = *const fn (*Context, effect_interface.HttpPut) DispatchError!effect_interface.EffectResult;
pub const HttpDeleteHandler = *const fn (*Context, effect_interface.HttpDelete) DispatchError!effect_interface.EffectResult;
pub const HttpOptionsHandler = *const fn (*Context, effect_interface.HttpOptions) DispatchError!effect_interface.EffectResult;
pub const HttpTraceHandler = *const fn (*Context, effect_interface.HttpTrace) DispatchError!effect_interface.EffectResult;
pub const HttpPatchHandler = *const fn (*Context, effect_interface.HttpPatch) DispatchError!effect_interface.EffectResult;
pub const DbGetHandler = *const fn (*Context, effect_interface.DbGet) DispatchError!effect_interface.EffectResult;
pub const DbPutHandler = *const fn (*Context, effect_interface.DbPut) DispatchError!effect_interface.EffectResult;
pub const DbDelHandler = *const fn (*Context, effect_interface.DbDel) DispatchError!effect_interface.EffectResult;
pub const DbQueryHandler = *const fn (*Context, effect_interface.DbQuery) DispatchError!effect_interface.EffectResult;
pub const DbScanHandler = *const fn (*Context, effect_interface.DbScan) DispatchError!effect_interface.EffectResult;
pub const FileJsonReadHandler = *const fn (*Context, effect_interface.FileJsonRead) DispatchError!effect_interface.EffectResult;
pub const FileJsonWriteHandler = *const fn (*Context, effect_interface.FileJsonWrite) DispatchError!effect_interface.EffectResult;
pub const ComputeTaskHandler = *const fn (*Context, effect_interface.ComputeTask) DispatchError!effect_interface.EffectResult;
pub const KvCacheGetHandler = *const fn (*Context, effect_interface.KvCacheGet) DispatchError!effect_interface.EffectResult;
pub const KvCacheSetHandler = *const fn (*Context, effect_interface.KvCacheSet) DispatchError!effect_interface.EffectResult;
pub const KvCacheDeleteHandler = *const fn (*Context, effect_interface.KvCacheDelete) DispatchError!effect_interface.EffectResult;

pub const EffectHandlers = struct {
    http_get: HttpGetHandler = http_effects.handleHttpGet,
    http_head: HttpHeadHandler = http_effects.handleHttpHead,
    http_post: HttpPostHandler = http_effects.handleHttpPost,
    http_put: HttpPutHandler = http_effects.handleHttpPut,
    http_delete: HttpDeleteHandler = http_effects.handleHttpDelete,
    http_options: HttpOptionsHandler = http_effects.handleHttpOptions,
    http_trace: HttpTraceHandler = http_effects.handleHttpTrace,
    http_patch: HttpPatchHandler = http_effects.handleHttpPatch,
    db_get: DbGetHandler = db_effects.handleDbGet,
    db_put: DbPutHandler = db_effects.handleDbPut,
    db_del: DbDelHandler = db_effects.handleDbDel,
    db_query: DbQueryHandler = db_effects.handleDbQuery,
    db_scan: DbScanHandler = db_effects.handleDbScan,
    file_json_read: FileJsonReadHandler = handleFileJsonRead,
    file_json_write: FileJsonWriteHandler = handleFileJsonWrite,
    compute_task: ComputeTaskHandler = handleComputeTask,
    kv_cache_get: KvCacheGetHandler = handleKvCacheGet,
    kv_cache_set: KvCacheSetHandler = handleKvCacheSet,
    kv_cache_delete: KvCacheDeleteHandler = handleKvCacheDelete,
};

pub const EffectDispatcher = struct {
    handlers: EffectHandlers,

    pub fn init() EffectDispatcher {
        return .{ .handlers = .{} };
    }

    pub fn setHttpGetHandler(self: *EffectDispatcher, handler: HttpGetHandler) void {
        self.handlers.http_get = handler;
    }

    pub fn setHttpHeadHandler(self: *EffectDispatcher, handler: HttpHeadHandler) void {
        self.handlers.http_head = handler;
    }

    pub fn setHttpPostHandler(self: *EffectDispatcher, handler: HttpPostHandler) void {
        self.handlers.http_post = handler;
    }

    pub fn setHttpPutHandler(self: *EffectDispatcher, handler: HttpPutHandler) void {
        self.handlers.http_put = handler;
    }

    pub fn setHttpDeleteHandler(self: *EffectDispatcher, handler: HttpDeleteHandler) void {
        self.handlers.http_delete = handler;
    }

    pub fn setHttpOptionsHandler(self: *EffectDispatcher, handler: HttpOptionsHandler) void {
        self.handlers.http_options = handler;
    }

    pub fn setHttpTraceHandler(self: *EffectDispatcher, handler: HttpTraceHandler) void {
        self.handlers.http_trace = handler;
    }

    pub fn setHttpPatchHandler(self: *EffectDispatcher, handler: HttpPatchHandler) void {
        self.handlers.http_patch = handler;
    }

    pub fn setDbGetHandler(self: *EffectDispatcher, handler: DbGetHandler) void {
        self.handlers.db_get = handler;
    }

    pub fn setDbPutHandler(self: *EffectDispatcher, handler: DbPutHandler) void {
        self.handlers.db_put = handler;
    }

    pub fn setDbDelHandler(self: *EffectDispatcher, handler: DbDelHandler) void {
        self.handlers.db_del = handler;
    }

    pub fn setDbQueryHandler(self: *EffectDispatcher, handler: DbQueryHandler) void {
        self.handlers.db_query = handler;
    }

    pub fn setDbScanHandler(self: *EffectDispatcher, handler: DbScanHandler) void {
        self.handlers.db_scan = handler;
    }

    pub fn setFileJsonReadHandler(self: *EffectDispatcher, handler: FileJsonReadHandler) void {
        self.handlers.file_json_read = handler;
    }

    pub fn setFileJsonWriteHandler(self: *EffectDispatcher, handler: FileJsonWriteHandler) void {
        self.handlers.file_json_write = handler;
    }

    pub fn setComputeTaskHandler(self: *EffectDispatcher, handler: ComputeTaskHandler) void {
        self.handlers.compute_task = handler;
    }

    pub fn setKvCacheGetHandler(self: *EffectDispatcher, handler: KvCacheGetHandler) void {
        self.handlers.kv_cache_get = handler;
    }

    pub fn setKvCacheSetHandler(self: *EffectDispatcher, handler: KvCacheSetHandler) void {
        self.handlers.kv_cache_set = handler;
    }

    pub fn setKvCacheDeleteHandler(self: *EffectDispatcher, handler: KvCacheDeleteHandler) void {
        self.handlers.kv_cache_delete = handler;
    }

    pub fn dispatch(self: *EffectDispatcher, ctx: *Context, effect: effect_interface.Effect) DispatchError!effect_interface.EffectResult {
        return switch (effect) {
            .http_get => |payload| try self.handlers.http_get(ctx, payload),
            .http_head => |payload| try self.handlers.http_head(ctx, payload),
            .http_post => |payload| try self.handlers.http_post(ctx, payload),
            .http_put => |payload| try self.handlers.http_put(ctx, payload),
            .http_delete => |payload| try self.handlers.http_delete(ctx, payload),
            .http_options => |payload| try self.handlers.http_options(ctx, payload),
            .http_trace => |payload| try self.handlers.http_trace(ctx, payload),
            .http_patch => |payload| try self.handlers.http_patch(ctx, payload),
            .db_get => |payload| try self.handlers.db_get(ctx, payload),
            .db_put => |payload| try self.handlers.db_put(ctx, payload),
            .db_del => |payload| try self.handlers.db_del(ctx, payload),
            .db_query => |payload| try self.handlers.db_query(ctx, payload),
            .db_scan => |payload| try self.handlers.db_scan(ctx, payload),
            .file_json_read => |payload| try self.handlers.file_json_read(ctx, payload),
            .file_json_write => |payload| try self.handlers.file_json_write(ctx, payload),
            .compute_task => |payload| try self.handlers.compute_task(ctx, payload),
            .kv_cache_get => |payload| try self.handlers.kv_cache_get(ctx, payload),
            .kv_cache_set => |payload| try self.handlers.kv_cache_set(ctx, payload),
            .kv_cache_delete => |payload| try self.handlers.kv_cache_delete(ctx, payload),
        };
    }
};

// ============================================================================
// Real built-in handlers for file_json_*, compute_task, and kv_cache_*
// ============================================================================

const max_json_file_bytes: usize = 16 * 1024 * 1024;

pub fn handleFileJsonRead(ctx: *Context, effect: effect_interface.FileJsonRead) DispatchError!effect_interface.EffectResult {
    const io = runtime_io.io();
    const data = std.Io.Dir.cwd().readFileAlloc(io, effect.path, ctx.allocator, .limited(max_json_file_bytes)) catch |err| {
        const status: u16 = switch (err) {
            error.FileNotFound => effect_interface.ErrorCode.NotFound,
            error.AccessDenied => effect_interface.ErrorCode.Forbidden,
            error.StreamTooLong => effect_interface.ErrorCode.PayloadTooLarge,
            error.OutOfMemory => effect_interface.ErrorCode.InternalServerError,
            else => effect_interface.ErrorCode.InternalServerError,
        };
        return .{ .failure = .{
            .kind = status,
            .ctx = .{ .what = "file_json_read", .key = @errorName(err) },
        } };
    };

    const valid = std.json.validate(ctx.allocator, data) catch false;
    if (!valid) {
        ctx.allocator.free(data);
        return .{ .failure = .{
            .kind = effect_interface.ErrorCode.BadRequest,
            .ctx = .{ .what = "file_json_read", .key = "invalid_json" },
        } };
    }

    return .{ .success = .{
        .bytes = data,
        .allocator = ctx.allocator,
    } };
}

pub fn handleFileJsonWrite(ctx: *Context, effect: effect_interface.FileJsonWrite) DispatchError!effect_interface.EffectResult {
    const valid = std.json.validate(ctx.allocator, effect.data) catch false;
    if (!valid) {
        return .{ .failure = .{
            .kind = effect_interface.ErrorCode.BadRequest,
            .ctx = .{ .what = "file_json_write", .key = "invalid_json" },
        } };
    }

    const io = runtime_io.io();
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(effect.path)) |dir| {
        if (dir.len > 0) {
            cwd.createDirPath(io, dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return .{ .failure = .{
                    .kind = effect_interface.ErrorCode.InternalServerError,
                    .ctx = .{ .what = "file_json_write", .key = @errorName(err) },
                } },
            };
        }
    }

    const file = cwd.createFile(io, effect.path, .{ .truncate = true }) catch |err| {
        return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "file_json_write", .key = @errorName(err) },
        } };
    };
    defer file.close(io);

    file.writeStreamingAll(io, effect.data) catch |err| {
        return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "file_json_write", .key = @errorName(err) },
        } };
    };

    return .{ .success = .{ .bytes = @constCast("ok"), .allocator = null } };
}

pub fn handleComputeTask(ctx: *Context, effect: effect_interface.ComputeTask) DispatchError!effect_interface.EffectResult {
    const op = effect.operation;

    if (std.mem.eql(u8, op, "noop")) {
        return .{ .success = .{ .bytes = @constCast(""), .allocator = null } };
    }

    if (std.mem.eql(u8, op, "echo")) {
        const dup = ctx.allocator.dupe(u8, op) catch return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "compute_task", .key = "out_of_memory" },
        } };
        return .{ .success = .{ .bytes = dup, .allocator = ctx.allocator } };
    }

    if (std.mem.startsWith(u8, op, "echo:")) {
        const payload = op["echo:".len..];
        const dup = ctx.allocator.dupe(u8, payload) catch return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "compute_task", .key = "out_of_memory" },
        } };
        return .{ .success = .{ .bytes = dup, .allocator = ctx.allocator } };
    }

    if (std.mem.eql(u8, op, "sha256") or std.mem.startsWith(u8, op, "sha256:")) {
        const payload = if (op.len > "sha256:".len) op["sha256:".len..] else "";
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
        const hex_digits = "0123456789abcdef";
        const out = ctx.allocator.alloc(u8, 64) catch return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "compute_task", .key = "out_of_memory" },
        } };
        for (digest, 0..) |b, i| {
            out[i * 2] = hex_digits[b >> 4];
            out[i * 2 + 1] = hex_digits[b & 0x0f];
        }
        return .{ .success = .{ .bytes = out, .allocator = ctx.allocator } };
    }

    if (std.mem.startsWith(u8, op, "uppercase:")) {
        const payload = op["uppercase:".len..];
        const out = ctx.allocator.alloc(u8, payload.len) catch return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "compute_task", .key = "out_of_memory" },
        } };
        for (payload, 0..) |c, i| {
            out[i] = std.ascii.toUpper(c);
        }
        return .{ .success = .{ .bytes = out, .allocator = ctx.allocator } };
    }

    if (std.mem.startsWith(u8, op, "lowercase:")) {
        const payload = op["lowercase:".len..];
        const out = ctx.allocator.alloc(u8, payload.len) catch return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "compute_task", .key = "out_of_memory" },
        } };
        for (payload, 0..) |c, i| {
            out[i] = std.ascii.toLower(c);
        }
        return .{ .success = .{ .bytes = out, .allocator = ctx.allocator } };
    }

    return .{ .failure = .{
        .kind = effect_interface.ErrorCode.NotImplemented,
        .ctx = .{ .what = "compute_task", .key = op },
    } };
}

pub fn handleKvCacheGet(ctx: *Context, effect: effect_interface.KvCacheGet) DispatchError!effect_interface.EffectResult {
    const cache = resolveKvCache(ctx);
    const val_opt = cache.get(ctx.allocator, effect.key) catch {
        return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "kv_cache", .key = "out_of_memory" },
        } };
    };
    const val = val_opt orelse {
        return .{ .failure = .{
            .kind = effect_interface.ErrorCode.NotFound,
            .ctx = .{ .what = "kv_cache", .key = effect.key },
        } };
    };
    return .{ .success = .{
        .bytes = val,
        .allocator = ctx.allocator,
    } };
}

pub fn handleKvCacheSet(ctx: *Context, effect: effect_interface.KvCacheSet) DispatchError!effect_interface.EffectResult {
    const cache = resolveKvCache(ctx);
    cache.set(effect.key, effect.value, effect.ttl_ms) catch {
        return .{ .failure = .{
            .kind = effect_interface.ErrorCode.InternalServerError,
            .ctx = .{ .what = "kv_cache", .key = "out_of_memory" },
        } };
    };
    return .{ .success = .{ .bytes = @constCast("ok"), .allocator = null } };
}

pub fn handleKvCacheDelete(ctx: *Context, effect: effect_interface.KvCacheDelete) DispatchError!effect_interface.EffectResult {
    const cache = resolveKvCache(ctx);
    const removed = cache.delete(effect.key);
    return .{ .success = .{
        .bytes = if (removed) @constCast("deleted") else @constCast("missing"),
        .allocator = null,
    } };
}
