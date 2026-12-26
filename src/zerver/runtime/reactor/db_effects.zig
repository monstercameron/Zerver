// src/zerver/runtime/reactor/db_effects.zig
/// Database effect handlers backed by the pooled SQLite connection in `runtime_global`.
///
/// KV effects (`db_get`, `db_put`, `db_del`, `db_scan`) operate on a lazily-initialized
/// table `kv(key TEXT PRIMARY KEY, value TEXT)`. When `runtime_global` is not initialized
/// (e.g. standalone unit tests without a database pool), handlers return a structured
/// `EffectResult.failure` instead of panicking or fabricating mock data.

const std = @import("std");
const types = @import("../../core/types.zig");
const effectors = @import("effectors.zig");
const slog = @import("../../observability/slog.zig");
const runtime_global = @import("../global.zig");
const sql = @import("../../sql/mod.zig");

const runtime_io = @import("../io.zig");

const ensure_kv_table_sql = "CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL)";

var kv_initialized = std.atomic.Value(bool).init(false);
var kv_init_mutex: runtime_io.Mutex = .{};

/// Reset lazy `kv` schema initialization flag (useful for tests switching databases).
pub fn resetSchemaInitForTest() void {
    kv_init_mutex.lock();
    defer kv_init_mutex.unlock();
    kv_initialized.store(false, .release);
}

fn acquireDbConnection() !@import("../resources.zig").RuntimeResources.ConnectionLease {
    const runtime_res = runtime_global.maybeGet() orelse return error.RuntimeNotInitialized;
    return runtime_res.acquireConnection();
}

fn ensureKvTable(conn: *sql.db.Connection) !void {
    if (kv_initialized.load(.acquire)) return;
    kv_init_mutex.lock();
    defer kv_init_mutex.unlock();
    if (kv_initialized.load(.monotonic)) return;
    try conn.exec(ensure_kv_table_sql);
    kv_initialized.store(true, .release);
}

fn dbFailure(kind: u16, key: []const u8) types.EffectResult {
    return .{ .failure = .{
        .kind = kind,
        .ctx = .{ .what = "db", .key = key },
    } };
}

fn dbConnectionFailure(op: []const u8, err: anyerror) types.EffectResult {
    if (err == error.RuntimeNotInitialized) {
        slog.warn("db effect called without initialized runtime", &.{
            slog.Attr.string("op", op),
        });
        return dbFailure(types.ErrorCode.ServiceUnavailable, "runtime_not_initialized");
    }
    slog.err("db effect failed to acquire connection", &.{
        slog.Attr.string("op", op),
        slog.Attr.string("error", @errorName(err)),
    });
    return dbFailure(types.ErrorCode.InternalServerError, "connection_failed");
}

/// DB Get effect handler backed by SQLite `kv` table.
pub fn handleDbGet(ctx: *effectors.Context, effect: types.DbGet) effectors.DispatchError!types.EffectResult {
    var lease = acquireDbConnection() catch |err| {
        return dbConnectionFailure("db_get", err);
    };
    defer lease.release();

    const conn = lease.connection();
    ensureKvTable(conn) catch |err| {
        slog.err("db_get: failed to ensure kv table", &.{
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "schema_init_failed");
    };

    var stmt = conn.prepare("SELECT value FROM kv WHERE key = ?") catch |err| {
        slog.err("db_get: SQL prepare failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_prepare_failed");
    };
    defer stmt.deinit();

    stmt.bind(1, .{ .text = effect.key }) catch |err| {
        slog.err("db_get: bind failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "param_bind_failed");
    };

    const state = stmt.step() catch |err| {
        slog.err("db_get: step failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_execution_failed");
    };

    if (state != .row) {
        slog.debug("db_get: not found", &.{
            slog.Attr.string("key", effect.key),
        });
        return dbFailure(types.ErrorCode.NotFound, effect.key);
    }

    var col_value = stmt.readColumn(0) catch |err| {
        slog.err("db_get: read column failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "column_read_failed");
    };
    defer col_value.deinit(stmt.allocator);

    const out_bytes = switch (col_value) {
        .text => |val| ctx.allocator.dupe(u8, val) catch return dbFailure(types.ErrorCode.InternalServerError, "out_of_memory"),
        .blob => |val| ctx.allocator.dupe(u8, val) catch return dbFailure(types.ErrorCode.InternalServerError, "out_of_memory"),
        .integer => |val| std.fmt.allocPrint(ctx.allocator, "{d}", .{val}) catch return dbFailure(types.ErrorCode.InternalServerError, "out_of_memory"),
        .float => |val| std.fmt.allocPrint(ctx.allocator, "{d}", .{val}) catch return dbFailure(types.ErrorCode.InternalServerError, "out_of_memory"),
        .null => return .{ .success = .{ .bytes = @constCast(""), .allocator = null } },
    };

    slog.debug("db_get: success", &.{
        slog.Attr.string("key", effect.key),
        slog.Attr.uint("value_len", @intCast(out_bytes.len)),
    });

    return .{ .success = .{
        .bytes = out_bytes,
        .allocator = ctx.allocator,
    } };
}

/// DB Put effect handler backed by SQLite `kv` table (upsert).
pub fn handleDbPut(ctx: *effectors.Context, effect: types.DbPut) effectors.DispatchError!types.EffectResult {
    _ = ctx;
    var lease = acquireDbConnection() catch |err| {
        return dbConnectionFailure("db_put", err);
    };
    defer lease.release();

    const conn = lease.connection();
    ensureKvTable(conn) catch |err| {
        slog.err("db_put: failed to ensure kv table", &.{
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "schema_init_failed");
    };

    var stmt = conn.prepare(
        "INSERT INTO kv (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
    ) catch |err| {
        slog.err("db_put: SQL prepare failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_prepare_failed");
    };
    defer stmt.deinit();

    stmt.bind(1, .{ .text = effect.key }) catch |err| {
        slog.err("db_put: key bind failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "param_bind_failed");
    };
    stmt.bind(2, .{ .text = effect.value }) catch |err| {
        slog.err("db_put: value bind failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "param_bind_failed");
    };

    _ = stmt.step() catch |err| {
        slog.err("db_put: step failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_execution_failed");
    };

    slog.debug("db_put: success", &.{
        slog.Attr.string("key", effect.key),
        slog.Attr.uint("value_len", @intCast(effect.value.len)),
    });

    return .{ .success = .{ .bytes = @constCast("ok"), .allocator = null } };
}

/// DB Del effect handler backed by SQLite `kv` table.
pub fn handleDbDel(ctx: *effectors.Context, effect: types.DbDel) effectors.DispatchError!types.EffectResult {
    _ = ctx;
    var lease = acquireDbConnection() catch |err| {
        return dbConnectionFailure("db_del", err);
    };
    defer lease.release();

    const conn = lease.connection();
    ensureKvTable(conn) catch |err| {
        slog.err("db_del: failed to ensure kv table", &.{
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "schema_init_failed");
    };

    var stmt = conn.prepare("DELETE FROM kv WHERE key = ?") catch |err| {
        slog.err("db_del: SQL prepare failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_prepare_failed");
    };
    defer stmt.deinit();

    stmt.bind(1, .{ .text = effect.key }) catch |err| {
        slog.err("db_del: bind failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "param_bind_failed");
    };

    _ = stmt.step() catch |err| {
        slog.err("db_del: step failed", &.{
            slog.Attr.string("key", effect.key),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_execution_failed");
    };

    slog.debug("db_del: success", &.{
        slog.Attr.string("key", effect.key),
    });

    return .{ .success = .{ .bytes = @constCast("deleted"), .allocator = null } };
}

/// DB Scan effect handler backed by SQLite `kv` table, returning a JSON array of `{key,value}` entries.
pub fn handleDbScan(ctx: *effectors.Context, effect: types.DbScan) effectors.DispatchError!types.EffectResult {
    var lease = acquireDbConnection() catch |err| {
        return dbConnectionFailure("db_scan", err);
    };
    defer lease.release();

    const conn = lease.connection();
    ensureKvTable(conn) catch |err| {
        slog.err("db_scan: failed to ensure kv table", &.{
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "schema_init_failed");
    };

    var stmt = conn.prepare(
        "SELECT key, value FROM kv WHERE (? = '' OR substr(key, 1, length(?)) = ?) ORDER BY key ASC",
    ) catch |err| {
        slog.err("db_scan: SQL prepare failed", &.{
            slog.Attr.string("prefix", effect.prefix),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_prepare_failed");
    };
    defer stmt.deinit();

    inline for (.{ 1, 2, 3 }) |idx| {
        stmt.bind(idx, .{ .text = effect.prefix }) catch |err| {
            slog.err("db_scan: bind failed", &.{
                slog.Attr.string("prefix", effect.prefix),
                slog.Attr.uint("param_index", idx),
                slog.Attr.string("error", @errorName(err)),
            });
            return dbFailure(types.ErrorCode.InternalServerError, "param_bind_failed");
        };
    }

    const json_result = executeAndSerialize(ctx.allocator, &stmt) catch |err| {
        slog.err("db_scan: execution failed", &.{
            slog.Attr.string("prefix", effect.prefix),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_execution_failed");
    };

    slog.debug("db_scan: success", &.{
        slog.Attr.string("prefix", effect.prefix),
        slog.Attr.uint("result_len", @intCast(json_result.len)),
    });

    return .{ .success = .{
        .bytes = json_result,
        .allocator = ctx.allocator,
    } };
}

/// DB Query effect handler - executes parameterized SQL and returns JSON.
pub fn handleDbQuery(ctx: *effectors.Context, effect: types.DbQuery) effectors.DispatchError!types.EffectResult {
    var lease = acquireDbConnection() catch |err| {
        return dbConnectionFailure("db_query", err);
    };
    defer lease.release();

    const conn = lease.connection();

    var stmt = conn.prepare(effect.sql) catch |err| {
        slog.err("db_query: SQL prepare failed", &.{
            slog.Attr.string("sql", effect.sql),
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_prepare_failed");
    };
    defer stmt.deinit();

    for (effect.params, 0..) |param, i| {
        const bind_value = resolveParam(ctx, param) catch |err| {
            slog.err("db_query: param resolution failed", &.{
                slog.Attr.uint("param_index", @intCast(i)),
                slog.Attr.string("error", @errorName(err)),
            });
            return dbFailure(types.ErrorCode.InternalServerError, "param_resolution_failed");
        };
        stmt.bind(@intCast(i + 1), bind_value) catch |err| {
            slog.err("db_query: param bind failed", &.{
                slog.Attr.uint("param_index", @intCast(i)),
                slog.Attr.string("error", @errorName(err)),
            });
            return dbFailure(types.ErrorCode.InternalServerError, "param_bind_failed");
        };
    }

    const json_result = executeAndSerialize(ctx.allocator, &stmt) catch |err| {
        slog.err("db_query: execution failed", &.{
            slog.Attr.string("error", @errorName(err)),
        });
        return dbFailure(types.ErrorCode.InternalServerError, "sql_execution_failed");
    };

    slog.debug("db_query: success", &.{
        slog.Attr.string("sql", effect.sql),
        slog.Attr.uint("result_len", @intCast(json_result.len)),
    });

    return .{ .success = .{
        .bytes = json_result,
        .allocator = ctx.allocator,
    } };
}

fn resolveParam(ctx: *effectors.Context, param: types.DbParam) !sql.db.BindValue {
    return switch (param) {
        .null => .null,
        .int => |v| .{ .integer = v },
        .float => |v| .{ .float = v },
        .text => |v| .{ .text = v },
        .blob => |v| .{ .blob = v },
        .slot => |slot_id| blk: {
            const lookup = ctx.slot_lookup orelse return error.SlotNotFound;
            const user_ctx = ctx.user_context orelse return error.SlotNotFound;
            const value = lookup(user_ctx, slot_id) orelse return error.SlotNotFound;
            break :blk .{ .text = value };
        },
    };
}

fn writeJsonString(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x08 => try writer.writeAll("\\b"),
            0x0C => try writer.writeAll("\\f"),
            0x00...0x07, 0x0B, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{ch}),
            else => try writer.writeByte(ch),
        }
    }
    try writer.writeByte('"');
}

fn executeAndSerialize(allocator: std.mem.Allocator, stmt: *sql.db.Statement) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeByte('[');
    var first = true;

    while (try stmt.step() == .row) {
        if (!first) try writer.writeByte(',');
        first = false;

        try writer.writeByte('{');
        const col_count = stmt.columnCount();

        for (0..col_count) |i| {
            if (i > 0) try writer.writeByte(',');

            const col_name = stmt.columnName(@intCast(i)) catch "unknown";
            try writeJsonString(writer, col_name);
            try writer.writeByte(':');

            var col_value = try stmt.readColumn(@intCast(i));
            defer col_value.deinit(stmt.allocator);

            switch (col_value) {
                .null => try writer.writeAll("null"),
                .integer => |val| try writer.print("{d}", .{val}),
                .float => |val| try writer.print("{d}", .{val}),
                .text => |val| try writeJsonString(writer, val),
                .blob => |val| try writer.print("\"<blob:{d} bytes>\"", .{val.len}),
            }
        }
        try writer.writeByte('}');
    }

    try writer.writeByte(']');
    return out.toOwnedSlice();
}
