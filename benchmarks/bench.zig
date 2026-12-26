// benchmarks/bench.zig
/// Reproducible Zerver Benchmark Suite (ReleaseFast via `zig build bench`).
///
/// Benchmarks:
///   1. Router matching (50 routes: literals + :param + wildcards)
///   2. End-to-end Server.handleRequest pipeline (50 routes, CtxView, JSON):
///      trace_mode = .off vs trace_mode = .always (+ exact tracing overhead delta %)
///   3. Concurrent HTTP/1.1 keep-alive TCP loopback (8 clients x 500 reqs = 4,000 reqs)
///   4. Full SQLite effect pipeline (db_put + db_get through Server.handleRequest)

const std = @import("std");
const zerver = @import("zerver");
const runtime_io = zerver.runtime_io;
const db = zerver.sql.db;
const sqlite_driver = zerver.sql.dialects.sqlite.driver;

// ============================================================================
// Counting Allocator Wrapper (measures allocations/op accurately)
// ============================================================================

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    alloc_count: u64 = 0,
    bytes_allocated: u64 = 0,

    fn init(backing: std.mem.Allocator) CountingAllocator {
        return .{ .backing = backing };
    }

    fn reset(self: *CountingAllocator) void {
        self.alloc_count = 0;
        self.bytes_allocated = 0;
    }

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.backing.rawAlloc(len, alignment, ret_addr);
        if (res != null) {
            self.alloc_count += 1;
            self.bytes_allocated += len;
        }
        return res;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

// ============================================================================
// Latency Statistics Helper
// ============================================================================

const LatencyStats = struct {
    min_us: f64,
    p50_us: f64,
    p95_us: f64,
    p99_us: f64,
    max_us: f64,
    avg_ns: f64,

    fn compute(samples_ns: []u64) LatencyStats {
        if (samples_ns.len == 0) {
            return .{ .min_us = 0, .p50_us = 0, .p95_us = 0, .p99_us = 0, .max_us = 0, .avg_ns = 0 };
        }
        std.mem.sort(u64, samples_ns, {}, std.sort.asc(u64));

        var sum: u128 = 0;
        for (samples_ns) |s| sum += s;

        const len = samples_ns.len;
        return .{
            .min_us = @as(f64, @floatFromInt(samples_ns[0])) / 1000.0,
            .p50_us = @as(f64, @floatFromInt(percentile(samples_ns, 50))) / 1000.0,
            .p95_us = @as(f64, @floatFromInt(percentile(samples_ns, 95))) / 1000.0,
            .p99_us = @as(f64, @floatFromInt(percentile(samples_ns, 99))) / 1000.0,
            .max_us = @as(f64, @floatFromInt(samples_ns[len - 1])) / 1000.0,
            .avg_ns = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(len)),
        };
    }

    fn percentile(sorted: []const u64, pct: usize) u64 {
        if (sorted.len == 0) return 0;
        const idx = ((sorted.len - 1) * pct) / 100;
        return sorted[idx];
    }
};

// ============================================================================
// Shared Slot Schema & Pure Pipelines
// ============================================================================

const BenchSlot = enum(u32) {
    ItemId = 1,
    PayloadJson = 2,
    DbWriteAck = 3,
    DbRecordJson = 4,
};

fn BenchSlotType(comptime slot: BenchSlot) type {
    return switch (slot) {
        .ItemId => []const u8,
        .PayloadJson => []const u8,
        .DbWriteAck => []const u8,
        .DbRecordJson => []const u8,
    };
}

const BenchSchema = zerver.SlotSchema(BenchSlot, BenchSlotType);

comptime {
    BenchSchema.verifyExhaustive();
}

const ExtractIdView = zerver.CtxView(.{
    .slotTypeFn = BenchSlotType,
    .reads = &.{},
    .writes = &.{BenchSlot.ItemId},
});

fn stepExtractId(ctx: *ExtractIdView) !zerver.Decision {
    const id = ctx.base.param("id") orelse "static";
    try ctx.put(.ItemId, id);
    return zerver.continue_();
}

const BuildJsonView = zerver.CtxView(.{
    .slotTypeFn = BenchSlotType,
    .reads = &.{BenchSlot.ItemId},
    .writes = &.{BenchSlot.PayloadJson},
});

fn stepBuildJson(ctx: *BuildJsonView) !zerver.Decision {
    const id = try ctx.require(.ItemId);
    const json = try ctx.base.toJson(.{
        .id = id,
        .status = "ok",
        .framework = "zerver",
    });
    try ctx.put(.PayloadJson, json);
    return zerver.continue_();
}

const RespondJsonView = zerver.CtxView(.{
    .slotTypeFn = BenchSlotType,
    .reads = &.{BenchSlot.PayloadJson},
    .writes = &.{},
});

fn stepRespondJson(ctx: *RespondJsonView) !zerver.Decision {
    const payload = try ctx.require(.PayloadJson);
    return zerver.done(.{
        .status = 200,
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .body = .{ .complete = payload },
    });
}

const json_steps = [_]zerver.Step{
    zerver.step("extract_id", stepExtractId),
    zerver.step("build_json", stepBuildJson),
    zerver.step("respond_json", stepRespondJson),
};

const json_route = zerver.routeChecked(.{ .steps = &json_steps });

// SQLite pipeline steps
const SqlPutView = zerver.CtxView(.{
    .slotTypeFn = BenchSlotType,
    .reads = &.{ BenchSlot.ItemId, BenchSlot.PayloadJson },
    .writes = &.{BenchSlot.DbWriteAck},
});

fn stepSqlPut(ctx: *SqlPutView) !zerver.Decision {
    const id = try ctx.require(.ItemId);
    const payload = try ctx.require(.PayloadJson);
    const key = ctx.base.bufFmt("items/{s}", .{id});
    return ctx.base.runEffects(&.{ctx.dbPut(.DbWriteAck, key, payload)});
}

const SqlGetView = zerver.CtxView(.{
    .slotTypeFn = BenchSlotType,
    .reads = &.{ BenchSlot.ItemId, BenchSlot.DbWriteAck },
    .writes = &.{BenchSlot.DbRecordJson},
});

fn stepSqlGet(ctx: *SqlGetView) !zerver.Decision {
    _ = try ctx.require(.DbWriteAck);
    const id = try ctx.require(.ItemId);
    const key = ctx.base.bufFmt("items/{s}", .{id});
    return ctx.base.runEffects(&.{ctx.dbGet(.DbRecordJson, key)});
}

const SqlRespondView = zerver.CtxView(.{
    .slotTypeFn = BenchSlotType,
    .reads = &.{BenchSlot.DbRecordJson},
    .writes = &.{},
});

fn stepSqlRespond(ctx: *SqlRespondView) !zerver.Decision {
    const record = try ctx.require(.DbRecordJson);
    return zerver.done(.{
        .status = 200,
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .body = .{ .complete = record },
    });
}

const sqlite_crud_steps = [_]zerver.Step{
    zerver.step("extract_id", stepExtractId),
    zerver.step("build_json", stepBuildJson),
    zerver.step("sql_put", stepSqlPut),
    zerver.step("sql_get", stepSqlGet),
    zerver.step("sql_respond", stepSqlRespond),
};

const sqlite_crud_route = zerver.routeChecked(.{ .steps = &sqlite_crud_steps });

// 50 route patterns: 25 literals + 20 :param + 5 wildcards
const route_patterns_50 = [_][]const u8{
    // 25 literals
    "/api/v1/health",
    "/api/v1/status",
    "/api/v1/version",
    "/api/v1/metrics",
    "/api/v1/config",
    "/api/v1/users",
    "/api/v1/users/me",
    "/api/v1/users/active",
    "/api/v1/posts",
    "/api/v1/posts/recent",
    "/api/v1/posts/popular",
    "/api/v1/comments",
    "/api/v1/tags",
    "/api/v1/categories",
    "/api/v1/sessions",
    "/api/v1/tokens",
    "/api/v1/roles",
    "/api/v1/permissions",
    "/api/v1/webhooks",
    "/api/v1/events",
    "/api/v1/jobs",
    "/api/v1/queues",
    "/api/v1/audit",
    "/api/v1/search",
    "/api/v1/export",
    // 20 parameterized
    "/api/v1/users/:id",
    "/api/v1/users/:id/profile",
    "/api/v1/users/:id/posts",
    "/api/v1/users/:id/posts/:post_id",
    "/api/v1/users/:id/settings",
    "/api/v1/posts/:id",
    "/api/v1/posts/:id/comments",
    "/api/v1/posts/:id/comments/:comment_id",
    "/api/v1/posts/:id/likes",
    "/api/v1/posts/:id/tags",
    "/api/v1/items/:id",
    "/api/v1/items/:id/history",
    "/api/v1/orders/:id",
    "/api/v1/orders/:id/items/:item_id",
    "/api/v1/invoices/:id",
    "/api/v1/projects/:id",
    "/api/v1/projects/:id/tasks/:task_id",
    "/api/v1/teams/:id",
    "/api/v1/orgs/:id/members/:member_id",
    "/api/v1/tenants/:id/status",
    // 5 wildcards
    "/static/*path",
    "/assets/images/*path",
    "/assets/scripts/*path",
    "/files/public/*path",
    "/cdn/v1/*path",
};

const sample_paths = [_][]const u8{
    "/api/v1/health",
    "/api/v1/posts/popular",
    "/api/v1/users/42",
    "/api/v1/users/42/posts/99",
    "/api/v1/items/abc-123",
    "/api/v1/orders/777/items/88",
    "/api/v1/orgs/acme/members/bob",
    "/static/css/app.min.css",
    "/cdn/v1/js/bundle.js",
};

fn onError(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    const code: u16 = if (ctx.last_error) |e| e.kind else 500;
    return ctx.textResponse(code, "error");
}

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
// SQLite Store for Benchmark 4
// ============================================================================

const BenchDb = struct {
    allocator: std.mem.Allocator,
    conn: db.Connection,
    mutex: runtime_io.Mutex = .{},

    fn init(allocator: std.mem.Allocator) !BenchDb {
        var conn = try db.openWithDriver(&sqlite_driver.driver, allocator, .{
            .target = .memory,
            .create_if_missing = true,
            .read_only = false,
            .busy_timeout_ms = 5000,
        });
        errdefer conn.deinit();

        try conn.exec(
            \\CREATE TABLE IF NOT EXISTS bench_items (
            \\  id TEXT PRIMARY KEY,
            \\  json TEXT NOT NULL
            \\)
        );

        return .{ .allocator = allocator, .conn = conn };
    }

    fn deinit(self: *BenchDb) void {
        self.conn.deinit();
    }

    fn put(self: *BenchDb, key: []const u8, val: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var stmt = try self.conn.prepare("INSERT OR REPLACE INTO bench_items (id, json) VALUES (?, ?)");
        defer stmt.deinit();
        try stmt.bind(1, .{ .text = key });
        try stmt.bind(2, .{ .text = val });
        _ = try stmt.step();
    }

    fn get(self: *BenchDb, key: []const u8) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var stmt = try self.conn.prepare("SELECT json FROM bench_items WHERE id = ?");
        defer stmt.deinit();
        try stmt.bind(1, .{ .text = key });
        if ((try stmt.step()) == .row) {
            var col = try stmt.readColumn(0);
            defer col.deinit(self.allocator);
            return switch (col) {
                .text => |t| try self.allocator.dupe(u8, t),
                else => null,
            };
        }
        return null;
    }
};

var g_bench_db: ?*BenchDb = null;

fn benchDbEffectHandler(
    effect: *const zerver.Effect,
    opts: zerver.EffectExecOptions,
) anyerror!zerver.EffectResult {
    _ = opts;
    const store = g_bench_db orelse return .{ .failure = .{
        .kind = 500,
        .ctx = .{ .what = "db", .key = "uninitialized" },
    } };

    return switch (effect.*) {
        .db_put => |p| blk: {
            try store.put(p.key, p.value);
            const ack = try store.allocator.dupe(u8, p.value);
            break :blk .{ .success = .{ .bytes = ack, .allocator = store.allocator } };
        },
        .db_get => |g| blk: {
            const val = (try store.get(g.key)) orelse return .{ .failure = .{
                .kind = 404,
                .ctx = .{ .what = "db", .key = "not_found" },
            } };
            break :blk .{ .success = .{ .bytes = val, .allocator = store.allocator } };
        },
        else => .{ .failure = .{
            .kind = 501,
            .ctx = .{ .what = "effect", .key = @tagName(effect.*) },
        } },
    };
}

// ============================================================================
// Benchmark 1: Router (50 routes)
// ============================================================================

fn benchRouter(allocator: std.mem.Allocator) !void {
    const iterations: usize = 50_000;

    var router = try zerver.Router.init(allocator);
    defer router.deinit();

    for (route_patterns_50) |pattern| {
        try router.addRoute(.GET, pattern, json_route);
    }

    var counting = CountingAllocator.init(allocator);
    const tracked = counting.allocator();

    // Warmup
    for (0..1_000) |i| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const path = sample_paths[i % sample_paths.len];
        const m = try router.match(.GET, path, arena.allocator());
        std.mem.doNotOptimizeAway(m);
    }

    counting.reset();
    const start_ns = runtime_io.monotonicNs();
    var matched: usize = 0;
    for (0..iterations) |i| {
        var arena = std.heap.ArenaAllocator.init(tracked);
        defer arena.deinit();
        const path = sample_paths[i % sample_paths.len];
        if (try router.match(.GET, path, arena.allocator())) |m| {
            matched += 1;
            std.mem.doNotOptimizeAway(m);
        }
    }
    const elapsed_ns: u64 = @intCast(runtime_io.monotonicNs() - start_ns);
    const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
    const ops_per_sec = @as(f64, @floatFromInt(iterations)) / elapsed_s;
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(iterations));
    const allocs_per_op = @as(f64, @floatFromInt(counting.alloc_count)) / @as(f64, @floatFromInt(iterations));

    if (matched != iterations) {
        std.debug.print("  [WARN] Router matched {d}/{d}\n", .{ matched, iterations });
    }

    std.debug.print(
        \\[1] Router Benchmark (50 routes: 25 literal, 20 :param, 5 wildcard)
        \\    Iterations : {d}
        \\    Throughput : {d:.0} ops/s
        \\    Latency    : {d:.1} ns/op
        \\    Allocs/op  : {d:.2}
        \\
        \\
    , .{ iterations, ops_per_sec, ns_per_op, allocs_per_op });
}

// ============================================================================
// Benchmark 2: End-to-End Server.handleRequest (trace off vs trace always)
// ============================================================================

const PipelineResult = struct {
    req_per_sec: f64,
    allocs_per_req: f64,
    stats: LatencyStats,
};

fn runHandleRequestBench(
    allocator: std.mem.Allocator,
    trace_mode: @TypeOf((zerver.Config{ .addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .on_error = onError }).trace_mode),
    emit_trace_header: ?bool,
    iterations: usize,
) !PipelineResult {
    var srv = try zerver.Server.init(allocator, .{
        .addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .on_error = onError,
        .trace_mode = trace_mode,
        .emit_trace_header = emit_trace_header,
    }, noopEffectHandler);
    defer srv.deinit();

    for (route_patterns_50) |pattern| {
        try srv.addRoute(.GET, pattern, json_route);
    }

    const raw_req = "GET /api/v1/users/42/posts/99 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";

    // Warmup
    for (0..200) |_| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const res = try srv.handleRequest(raw_req, arena.allocator());
        std.mem.doNotOptimizeAway(res);
    }

    const samples = try allocator.alloc(u64, iterations);
    defer allocator.free(samples);

    var counting = CountingAllocator.init(allocator);
    const tracked = counting.allocator();

    const wall_start = runtime_io.monotonicNs();
    for (0..iterations) |i| {
        var arena = std.heap.ArenaAllocator.init(tracked);
        defer arena.deinit();
        const t0 = runtime_io.monotonicNs();
        const res = try srv.handleRequest(raw_req, arena.allocator());
        const t1 = runtime_io.monotonicNs();
        samples[i] = @intCast(@max(0, t1 - t0));
        switch (res) {
            .complete => |bytes| {
                if (!std.mem.startsWith(u8, bytes, "HTTP/1.1 200")) return error.UnexpectedStatus;
            },
            .streaming => return error.UnexpectedStreaming,
        }
    }
    const wall_ns: u64 = @intCast(runtime_io.monotonicNs() - wall_start);
    const wall_s = @as(f64, @floatFromInt(wall_ns)) / 1e9;

    return .{
        .req_per_sec = @as(f64, @floatFromInt(iterations)) / wall_s,
        .allocs_per_req = @as(f64, @floatFromInt(counting.alloc_count)) / @as(f64, @floatFromInt(iterations)),
        .stats = LatencyStats.compute(samples),
    };
}

fn benchEndToEndPipeline(allocator: std.mem.Allocator) !void {
    const iterations: usize = 10_000;

    const off = try runHandleRequestBench(allocator, .off, false, iterations);
    const in_mem = try runHandleRequestBench(allocator, .always, false, iterations);
    const with_hdr = try runHandleRequestBench(allocator, .always, true, iterations);

    const mem_overhead_pct = if (off.stats.avg_ns > 0)
        ((in_mem.stats.avg_ns - off.stats.avg_ns) / off.stats.avg_ns) * 100.0
    else
        0.0;
    const hdr_overhead_pct = if (off.stats.avg_ns > 0)
        ((with_hdr.stats.avg_ns - off.stats.avg_ns) / off.stats.avg_ns) * 100.0
    else
        0.0;

    const mem_sign: []const u8 = if (mem_overhead_pct >= 0) "+" else "";
    const hdr_sign: []const u8 = if (hdr_overhead_pct >= 0) "+" else "";
    std.debug.print(
        \\[2] End-to-End Server.handleRequest (50 routes, CtxView, JSON, {d} reqs)
        \\    trace_mode = .off              : {d:>9.0} req/s | p50={d:>6.2}us p95={d:>6.2}us p99={d:>6.2}us | allocs/req={d:.1}
        \\    trace_mode = .always (in-mem)  : {d:>9.0} req/s | p50={d:>6.2}us p95={d:>6.2}us p99={d:>6.2}us | allocs/req={d:.1} ({s}{d:.2}%)
        \\    trace_mode = .always (+header) : {d:>9.0} req/s | p50={d:>6.2}us p95={d:>6.2}us p99={d:>6.2}us | allocs/req={d:.1} ({s}{d:.2}%)
        \\
        \\
    , .{
        iterations,
        off.req_per_sec,
        off.stats.p50_us,
        off.stats.p95_us,
        off.stats.p99_us,
        off.allocs_per_req,
        in_mem.req_per_sec,
        in_mem.stats.p50_us,
        in_mem.stats.p95_us,
        in_mem.stats.p99_us,
        in_mem.allocs_per_req,
        mem_sign,
        mem_overhead_pct,
        with_hdr.req_per_sec,
        with_hdr.stats.p50_us,
        with_hdr.stats.p95_us,
        with_hdr.stats.p99_us,
        with_hdr.allocs_per_req,
        hdr_sign,
        hdr_overhead_pct,
    });
}

// ============================================================================
// Benchmark 3: Concurrent HTTP/1.1 Keep-Alive TCP Loopback
// ============================================================================

const CLIENT_THREADS: usize = 8;
const REQS_PER_CLIENT: usize = 500;

const TcpClientCtx = struct {
    port: u16,
    latencies: []u64,
    succeeded: usize = 0,
    failed: usize = 0,
};

fn readHttpResponse(reader: *std.Io.Reader, carry: *std.ArrayList(u8), allocator: std.mem.Allocator) !u16 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    if (carry.items.len > 0) {
        try buf.appendSlice(allocator, carry.items);
        carry.clearRetainingCapacity();
    }

    var header_end: ?usize = if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |idx| idx + 4 else null;
    while (header_end == null) {
        const avail = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return error.UnexpectedEOF,
            else => return err,
        };
        try buf.appendSlice(allocator, avail);
        reader.toss(avail.len);
        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |idx| {
            header_end = idx + 4;
            break;
        }
    }

    const body_start = header_end.?;
    const headers_slice = buf.items[0..body_start];
    if (headers_slice.len < 12 or !std.mem.startsWith(u8, headers_slice, "HTTP/1.")) {
        return error.InvalidResponse;
    }
    const status = try std.fmt.parseInt(u16, headers_slice[9..12], 10);

    var content_length: usize = 0;
    var lines = std.mem.splitSequence(u8, headers_slice[0 .. body_start - 2], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            content_length = try std.fmt.parseInt(usize, val, 10);
            break;
        }
    }

    const target_len = body_start + content_length;
    if (buf.items.len < target_len) {
        const old_len = buf.items.len;
        try buf.resize(allocator, target_len);
        try reader.readSliceAll(buf.items[old_len..target_len]);
    } else if (buf.items.len > target_len) {
        try carry.appendSlice(allocator, buf.items[target_len..]);
    }

    return status;
}

fn tcpClientWorker(ctx: *TcpClientCtx) void {
    const io = runtime_io.io();
    const allocator = std.heap.page_allocator;

    const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", ctx.port) catch |err| {
        std.debug.print("    [tcp client err parseIp4]: {s}\n", .{@errorName(err)});
        ctx.failed = REQS_PER_CLIENT;
        return;
    };
    const stream = addr.connect(io, .{ .mode = .stream }) catch |err| {
        std.debug.print("    [tcp client err connect]: {s}\n", .{@errorName(err)});
        ctx.failed = REQS_PER_CLIENT;
        return;
    };
    defer stream.close(io);

    var read_buf: [4096]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);

    var carry: std.ArrayList(u8) = .empty;
    defer carry.deinit(allocator);

    const req_keep_alive = "GET /api/v1/items/bench-1 HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n";
    const req_close = "GET /api/v1/items/bench-1 HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    var logged_err = false;

    for (0..REQS_PER_CLIENT) |i| {
        const req = if (i + 1 == REQS_PER_CLIENT) req_close else req_keep_alive;
        const t0 = runtime_io.monotonicNs();

        writer.interface.writeAll(req) catch |err| {
            if (!logged_err) {
                std.debug.print("    [tcp client err write]: {s}\n", .{@errorName(err)});
                logged_err = true;
            }
            ctx.failed += 1;
            continue;
        };
        writer.interface.flush() catch |err| {
            if (!logged_err) {
                std.debug.print("    [tcp client err flush]: {s}\n", .{@errorName(err)});
                logged_err = true;
            }
            ctx.failed += 1;
            continue;
        };
        const status = readHttpResponse(&reader.interface, &carry, allocator) catch |err| {
            if (!logged_err) {
                std.debug.print("    [tcp client err read]: {s}\n", .{@errorName(err)});
                logged_err = true;
            }
            ctx.failed += 1;
            continue;
        };
        const t1 = runtime_io.monotonicNs();
        ctx.latencies[i] = @intCast(@max(0, t1 - t0));

        if (status == 200) {
            ctx.succeeded += 1;
        } else {
            ctx.failed += 1;
        }
    }
}

fn benchTcpKeepAlive(allocator: std.mem.Allocator) !void {
    var srv = try zerver.Server.init(allocator, .{
        .addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .on_error = onError,
        .trace_mode = .off,
        .max_connections = 64,
        .worker_count = CLIENT_THREADS,
        .keep_alive_timeout_ms = 30_000,
    }, noopEffectHandler);
    defer srv.deinit();

    try srv.addRoute(.GET, "/api/v1/items/:id", json_route);

    const ServerThreadCtx = struct {
        srv: *zerver.Server,
        fn run(c: *@This()) void {
            c.srv.listen() catch {};
        }
    };
    var srv_ctx = ServerThreadCtx{ .srv = &srv };
    const srv_thread = try std.Thread.spawn(.{}, ServerThreadCtx.run, .{&srv_ctx});

    // Wait for server socket to bind on ephemeral port
    var port: u16 = 0;
    for (0..2000) |_| {
        port = srv.boundPort();
        if (port != 0) break;
        runtime_io.sleepMs(1);
    }
    if (port == 0) {
        srv.stop();
        srv_thread.join();
        return error.ServerFailedToBind;
    }

    const total_reqs = CLIENT_THREADS * REQS_PER_CLIENT;
    const all_latencies = try allocator.alloc(u64, total_reqs);
    defer allocator.free(all_latencies);
    @memset(all_latencies, 0);

    var client_ctxs: [CLIENT_THREADS]TcpClientCtx = undefined;
    var threads: [CLIENT_THREADS]std.Thread = undefined;

    const wall_start = runtime_io.monotonicNs();
    for (0..CLIENT_THREADS) |i| {
        client_ctxs[i] = .{
            .port = port,
            .latencies = all_latencies[i * REQS_PER_CLIENT .. (i + 1) * REQS_PER_CLIENT],
        };
        threads[i] = try std.Thread.spawn(.{}, tcpClientWorker, .{&client_ctxs[i]});
    }

    var total_ok: usize = 0;
    var total_fail: usize = 0;
    for (0..CLIENT_THREADS) |i| {
        threads[i].join();
        total_ok += client_ctxs[i].succeeded;
        total_fail += client_ctxs[i].failed;
    }
    const wall_ns: u64 = @intCast(runtime_io.monotonicNs() - wall_start);

    srv.stop();
    srv_thread.join();

    const wall_s = @as(f64, @floatFromInt(wall_ns)) / 1e9;
    const rps = @as(f64, @floatFromInt(total_ok)) / wall_s;
    const stats = LatencyStats.compute(all_latencies);

    std.debug.print(
        \\[3] Concurrent HTTP/1.1 Keep-Alive TCP Loopback ({d} clients x {d} reqs = {d})
        \\    Succeeded  : {d} / {d} (failed: {d})
        \\    Wall Time  : {d:.2} ms
        \\    Throughput : {d:.0} req/s
        \\    Latency    : p50={d:.2}us p95={d:.2}us p99={d:.2}us max={d:.2}us
        \\
        \\
    , .{
        CLIENT_THREADS,
        REQS_PER_CLIENT,
        total_reqs,
        total_ok,
        total_reqs,
        total_fail,
        wall_s * 1000.0,
        rps,
        stats.p50_us,
        stats.p95_us,
        stats.p99_us,
        stats.max_us,
    });

    if (total_fail != 0) return error.TcpBenchmarkFailures;
}

// ============================================================================
// Benchmark 4: Full SQLite Effect Pipeline (db_put + db_get)
// ============================================================================

fn benchSqlitePipeline(allocator: std.mem.Allocator) !void {
    const iterations: usize = 2_000;

    var store = try BenchDb.init(allocator);
    defer store.deinit();
    g_bench_db = &store;
    defer g_bench_db = null;

    var srv = try zerver.Server.init(allocator, .{
        .addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 },
        .on_error = onError,
        .trace_mode = .off,
    }, benchDbEffectHandler);
    defer srv.deinit();

    try srv.addRoute(.GET, "/db/items/:id", sqlite_crud_route);

    const raw_req = "GET /db/items/bench-item-1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";

    // Warmup
    for (0..50) |_| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const res = try srv.handleRequest(raw_req, arena.allocator());
        std.mem.doNotOptimizeAway(res);
    }

    const samples = try allocator.alloc(u64, iterations);
    defer allocator.free(samples);

    var counting = CountingAllocator.init(allocator);
    const tracked = counting.allocator();

    const wall_start = runtime_io.monotonicNs();
    for (0..iterations) |i| {
        var arena = std.heap.ArenaAllocator.init(tracked);
        defer arena.deinit();
        const t0 = runtime_io.monotonicNs();
        const res = try srv.handleRequest(raw_req, arena.allocator());
        const t1 = runtime_io.monotonicNs();
        samples[i] = @intCast(@max(0, t1 - t0));
        switch (res) {
            .complete => |bytes| {
                if (!std.mem.startsWith(u8, bytes, "HTTP/1.1 200")) return error.UnexpectedStatus;
            },
            .streaming => return error.UnexpectedStreaming,
        }
    }
    const wall_ns: u64 = @intCast(runtime_io.monotonicNs() - wall_start);
    const wall_s = @as(f64, @floatFromInt(wall_ns)) / 1e9;
    const stats = LatencyStats.compute(samples);

    std.debug.print(
        \\[4] Full SQLite Effect Pipeline (db_put + db_get, :memory:, {d} reqs)
        \\    Throughput : {d:.0} req/s
        \\    Latency    : p50={d:.2}us p95={d:.2}us p99={d:.2}us max={d:.2}us
        \\    Allocs/req : {d:.1}
        \\
    , .{
        iterations,
        @as(f64, @floatFromInt(iterations)) / wall_s,
        stats.p50_us,
        stats.p95_us,
        stats.p99_us,
        stats.max_us,
        @as(f64, @floatFromInt(counting.alloc_count)) / @as(f64, @floatFromInt(iterations)),
    });
}

// ============================================================================
// Entry Point
// ============================================================================

pub fn main(init: std.process.Init) !void {
    runtime_io.setGlobalIo(init.io);
    const allocator = init.gpa;

    std.debug.print(
        \\
        \\========================================================================
        \\  Zerver Benchmark Suite (Zig 0.17.1, optimize={s})
        \\========================================================================
        \\
        \\
    , .{@tagName(@import("builtin").mode)});

    try benchRouter(allocator);
    try benchEndToEndPipeline(allocator);
    try benchTcpKeepAlive(allocator);
    try benchSqlitePipeline(allocator);

    std.debug.print("\n========================================================================\n\n", .{});
}
