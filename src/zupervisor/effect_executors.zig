// src/zupervisor/effect_executors.zig
/// Real effect executors for HTTP, database, and compute operations.
/// Operates directly on canonical `zerver` types (`CtxBase`, `Effect`, `EffectResult`, `security`).

const std = @import("std");
const zerver = @import("zerver");
const slog = zerver.slog;
const security = zerver.security;
const db = zerver.sql.db;
const sqlite_driver_mod = zerver.sql.dialects.sqlite.driver;

const DEFAULT_DB_NAMESPACE = "default";

/// HTTP effect executor using standard library HTTP client with SSRF protection.
pub const HttpEffectExecutor = struct {
    allocator: std.mem.Allocator,
    client: std.http.Client,
    security_policy: security.HttpSecurityPolicy,

    pub fn init(allocator: std.mem.Allocator) HttpEffectExecutor {
        return .{
            .allocator = allocator,
            .client = std.http.Client{
                .allocator = allocator,
                .io = zerver.runtime_io.io(),
            },
            .security_policy = .{},
        };
    }

    pub fn deinit(self: *HttpEffectExecutor) void {
        self.client.deinit();
    }

    pub fn fetch(
        self: *HttpEffectExecutor,
        allocator: std.mem.Allocator,
        method: std.http.Method,
        url: []const u8,
        headers: []const zerver.Header,
        payload: ?[]const u8,
    ) ![]u8 {
        try security.validateHttpUrl(url, self.security_policy);

        const uri = try std.Uri.parse(url);

        const extra_headers = try self.allocator.alloc(std.http.Header, headers.len);
        defer self.allocator.free(extra_headers);
        for (headers, 0..) |h, i| {
            extra_headers[i] = .{ .name = h.name, .value = h.value };
        }

        var body_writer = std.Io.Writer.Allocating.init(allocator);
        errdefer body_writer.deinit();

        _ = try self.client.fetch(.{
            .location = .{ .uri = uri },
            .method = method,
            .payload = payload,
            .extra_headers = extra_headers,
            .response_writer = &body_writer.writer,
        });

        const bytes = try body_writer.toOwnedSlice();
        errdefer allocator.free(bytes);

        if (bytes.len > self.security_policy.max_response_size) {
            return error.ResponseTooLarge;
        }
        return bytes;
    }

    pub fn executeToCtx(
        self: *HttpEffectExecutor,
        ctx: *zerver.CtxBase,
        method: std.http.Method,
        url: []const u8,
        headers: []const zerver.Header,
        payload: ?[]const u8,
        token: u32,
    ) !void {
        const body = try self.fetch(ctx.allocator, method, url, headers, payload);
        try ctx.slotPutString(token, body);
    }
};

/// Database effect executor (SQLite-backed) with SQL safety policy enforcement.
pub const DbEffectExecutor = struct {
    allocator: std.mem.Allocator,
    connection: db.Connection,
    security_policy: security.SqlSecurityPolicy,
    mutex: zerver.runtime_io.Mutex = .{},

    pub fn init(allocator: std.mem.Allocator, db_path: []const u8) !DbEffectExecutor {
        const target: db.ConnectTarget = if (std.mem.eql(u8, db_path, ":memory:"))
            .memory
        else
            .{ .path = db_path };

        var connection = try db.openWithDriver(&sqlite_driver_mod.driver, allocator, .{
            .target = target,
            .create_if_missing = true,
            .read_only = false,
            .busy_timeout_ms = 5000,
        });
        errdefer connection.deinit();

        try connection.exec(
            \\CREATE TABLE IF NOT EXISTS kv (
            \\  database TEXT NOT NULL,
            \\  key TEXT NOT NULL,
            \\  value TEXT,
            \\  PRIMARY KEY (database, key)
            \\)
        );

        return .{
            .allocator = allocator,
            .connection = connection,
            .security_policy = .{},
        };
    }

    pub fn deinit(self: *DbEffectExecutor) void {
        self.connection.deinit();
    }

    pub fn executeGetValue(self: *DbEffectExecutor, key: []const u8) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var stmt = try self.connection.prepare(
            "SELECT value FROM kv WHERE database = ? AND key = ?",
        );
        defer stmt.deinit();

        try stmt.bind(1, .{ .text = DEFAULT_DB_NAMESPACE });
        try stmt.bind(2, .{ .text = key });

        if ((try stmt.step()) == .row) {
            var value = try stmt.readColumn(0);
            defer value.deinit(self.allocator);
            return switch (value) {
                .text => |t| try self.allocator.dupe(u8, t),
                .null => try self.allocator.dupe(u8, ""),
                else => try std.fmt.allocPrint(self.allocator, "{any}", .{value}),
            };
        }
        return null;
    }

    pub fn executePutValue(self: *DbEffectExecutor, key: []const u8, value: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var stmt = try self.connection.prepare(
            "INSERT OR REPLACE INTO kv (database, key, value) VALUES (?, ?, ?)",
        );
        defer stmt.deinit();

        try stmt.bind(1, .{ .text = DEFAULT_DB_NAMESPACE });
        try stmt.bind(2, .{ .text = key });
        try stmt.bind(3, .{ .text = value });
        _ = try stmt.step();
    }

    pub fn executeDeleteValue(self: *DbEffectExecutor, key: []const u8) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        var check = try self.connection.prepare(
            "SELECT 1 FROM kv WHERE database = ? AND key = ?",
        );
        defer check.deinit();
        try check.bind(1, .{ .text = DEFAULT_DB_NAMESPACE });
        try check.bind(2, .{ .text = key });
        if ((try check.step()) != .row) {
            return false;
        }

        var stmt = try self.connection.prepare(
            "DELETE FROM kv WHERE database = ? AND key = ?",
        );
        defer stmt.deinit();
        try stmt.bind(1, .{ .text = DEFAULT_DB_NAMESPACE });
        try stmt.bind(2, .{ .text = key });
        _ = try stmt.step();
        return true;
    }

    pub fn executeScanValues(self: *DbEffectExecutor, prefix: []const u8) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const like_pattern = try std.fmt.allocPrint(self.allocator, "{s}%", .{prefix});
        defer self.allocator.free(like_pattern);

        var stmt = try self.connection.prepare(
            "SELECT key, value FROM kv WHERE database = ? AND key LIKE ? ORDER BY key ASC",
        );
        defer stmt.deinit();
        try stmt.bind(1, .{ .text = DEFAULT_DB_NAMESPACE });
        try stmt.bind(2, .{ .text = like_pattern });

        var out = std.Io.Writer.Allocating.init(self.allocator);
        errdefer out.deinit();
        try out.writer.writeByte('[');

        var first = true;
        while ((try stmt.step()) == .row) {
            var val_col = try stmt.readColumn(1);
            defer val_col.deinit(self.allocator);
            const text = switch (val_col) {
                .text => |t| t,
                else => continue,
            };
            if (!first) try out.writer.writeByte(',');
            first = false;
            try out.writer.writeAll(text);
        }

        try out.writer.writeByte(']');
        return try out.toOwnedSlice();
    }

    pub fn executeQueryJson(
        self: *DbEffectExecutor,
        allocator: std.mem.Allocator,
        effect: zerver.types.DbQuery,
    ) ![]u8 {
        try security.validateSqlQuery(effect.sql, effect.params.len, self.security_policy);

        self.mutex.lock();
        defer self.mutex.unlock();

        var stmt = try self.connection.prepare(effect.sql);
        defer stmt.deinit();

        if (effect.params.len > 0) {
            const bind_values = try allocator.alloc(db.BindValue, effect.params.len);
            defer allocator.free(bind_values);

            for (effect.params, 0..) |param, i| {
                bind_values[i] = switch (param) {
                    .text => |s| .{ .text = s },
                    .int => |n| .{ .integer = n },
                    .float => |f| .{ .float = f },
                    .blob => |b| .{ .blob = b },
                    .null => .{ .null = {} },
                    .slot => .{ .null = {} },
                };
            }

            try stmt.bindAll(bind_values);
        }

        var out = std.Io.Writer.Allocating.init(allocator);
        errdefer out.deinit();
        try out.writer.writeByte('[');

        var first_row = true;
        var iter = stmt.iterator();
        while (try iter.next()) |row_values| {
            defer db.deinitRow(self.allocator, row_values);

            if (!first_row) try out.writer.writeByte(',');
            first_row = false;
            try out.writer.writeByte('{');

            const col_count = stmt.columnCount();
            for (0..col_count) |col_idx| {
                if (col_idx > 0) try out.writer.writeByte(',');
                const col_name = try stmt.columnName(col_idx);
                try writeJsonString(&out.writer, col_name);
                try out.writer.writeByte(':');
                switch (row_values[col_idx]) {
                    .null => try out.writer.writeAll("null"),
                    .integer => |n| try out.writer.print("{d}", .{n}),
                    .float => |f| try out.writer.print("{d}", .{f}),
                    .text => |t| try writeJsonString(&out.writer, t),
                    .blob => |b| try writeJsonString(&out.writer, b),
                }
            }
            try out.writer.writeByte('}');
        }

        try out.writer.writeByte(']');
        return try out.toOwnedSlice();
    }

    pub fn executeQuery(
        self: *DbEffectExecutor,
        ctx: *zerver.CtxBase,
        effect: zerver.types.DbQuery,
    ) !void {
        const json = try self.executeQueryJson(ctx.allocator, effect);
        try ctx.slotPutString(effect.token, json);
    }

    pub fn executeGet(
        self: *DbEffectExecutor,
        ctx: *zerver.CtxBase,
        effect: zerver.types.DbGet,
    ) !void {
        const maybe = try self.executeGetValue(effect.key);
        defer if (maybe) |v| self.allocator.free(v);
        try ctx.slotPutString(effect.token, maybe orelse "");
    }

    pub fn executePut(
        self: *DbEffectExecutor,
        ctx: *zerver.CtxBase,
        effect: zerver.types.DbPut,
    ) !void {
        try self.executePutValue(effect.key, effect.value);
        try ctx.slotPutString(effect.token, effect.value);
    }

    pub fn executeDelete(
        self: *DbEffectExecutor,
        ctx: *zerver.CtxBase,
        effect: zerver.types.DbDel,
    ) !void {
        const deleted = try self.executeDeleteValue(effect.key);
        try ctx.slotPutString(effect.token, if (deleted) "deleted" else "not_found");
    }

    pub fn executeScan(
        self: *DbEffectExecutor,
        ctx: *zerver.CtxBase,
        effect: zerver.types.DbScan,
    ) !void {
        const list_json = try self.executeScanValues(effect.prefix);
        defer self.allocator.free(list_json);
        try ctx.slotPutString(effect.token, list_json);
    }
};

/// Compute effect executor for CPU-intensive tasks (SHA-256 hash, ChaCha20-Poly1305 AEAD).
pub const ComputeEffectExecutor = struct {
    allocator: std.mem.Allocator,
    encryption_key: [32]u8,

    pub fn init(allocator: std.mem.Allocator) ComputeEffectExecutor {
        var key: [32]u8 = undefined;
        @memset(&key, 0xAA);
        return .{
            .allocator = allocator,
            .encryption_key = key,
        };
    }

    pub fn deinit(self: *ComputeEffectExecutor) void {
        _ = self;
    }

    pub fn executeOperation(
        self: *ComputeEffectExecutor,
        allocator: std.mem.Allocator,
        operation: []const u8,
    ) ![]u8 {
        if (std.mem.startsWith(u8, operation, "hash:")) {
            return try self.executeHash(allocator, operation["hash:".len..]);
        } else if (std.mem.startsWith(u8, operation, "encrypt:")) {
            return try self.executeEncrypt(allocator, operation["encrypt:".len..]);
        } else if (std.mem.startsWith(u8, operation, "decrypt:")) {
            return try self.executeDecrypt(allocator, operation["decrypt:".len..]);
        } else if (std.mem.startsWith(u8, operation, "compress:")) {
            return try std.fmt.allocPrint(allocator, "compress({s})", .{operation["compress:".len..]});
        } else if (std.mem.startsWith(u8, operation, "decompress:")) {
            return try std.fmt.allocPrint(allocator, "decompress({s})", .{operation["decompress:".len..]});
        }
        return try self.executeHash(allocator, operation);
    }

    pub fn execute(
        self: *ComputeEffectExecutor,
        ctx: *zerver.CtxBase,
        effect: zerver.types.ComputeTask,
    ) !void {
        const result = try self.executeOperation(ctx.allocator, effect.operation);
        try ctx.slotPutString(effect.token, result);
    }

    fn executeHash(self: *ComputeEffectExecutor, allocator: std.mem.Allocator, data: []const u8) ![]u8 {
        _ = self;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(data);
        var hash: [32]u8 = undefined;
        hasher.final(&hash);

        const hex_hash = try allocator.alloc(u8, 64);
        _ = try std.fmt.bufPrint(hex_hash, "{x}", .{hash});
        return hex_hash;
    }

    fn executeEncrypt(self: *ComputeEffectExecutor, allocator: std.mem.Allocator, plaintext: []const u8) ![]u8 {
        if (plaintext.len == 0) return try allocator.dupe(u8, "");

        const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;

        var nonce: [12]u8 = undefined;
        zerver.runtime_io.io().random(&nonce);

        const encrypted_len = 12 + plaintext.len + 16;
        const encrypted = try allocator.alloc(u8, encrypted_len);
        defer allocator.free(encrypted);

        @memcpy(encrypted[0..12], &nonce);

        var tag: [16]u8 = undefined;
        ChaCha20Poly1305.encrypt(
            encrypted[12..][0..plaintext.len],
            &tag,
            plaintext,
            "",
            nonce,
            self.encryption_key,
        );

        @memcpy(encrypted[12 + plaintext.len ..][0..16], &tag);

        const encoded_len = std.base64.standard.Encoder.calcSize(encrypted_len);
        const encoded = try allocator.alloc(u8, encoded_len);
        _ = std.base64.standard.Encoder.encode(encoded, encrypted);
        return encoded;
    }

    fn executeDecrypt(self: *ComputeEffectExecutor, allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
        if (encoded.len == 0) return try allocator.dupe(u8, "");

        const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;

        const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
        const encrypted = try allocator.alloc(u8, decoded_len);
        defer allocator.free(encrypted);

        try std.base64.standard.Decoder.decode(encrypted, encoded);
        if (encrypted.len < 28) return error.InvalidCiphertext;

        const nonce = encrypted[0..12];
        const ciphertext_len = encrypted.len - 12 - 16;
        const ciphertext = encrypted[12..][0..ciphertext_len];
        const tag = encrypted[12 + ciphertext_len ..][0..16];

        const plaintext = try allocator.alloc(u8, ciphertext_len);
        errdefer allocator.free(plaintext);

        ChaCha20Poly1305.decrypt(
            plaintext,
            ciphertext,
            tag.*,
            "",
            nonce.*,
            self.encryption_key,
        ) catch return error.DecryptionFailed;

        return plaintext;
    }
};

/// Unified effect executor dispatching canonical `zerver.Effect` values.
pub const UnifiedEffectExecutor = struct {
    allocator: std.mem.Allocator,
    http_executor: HttpEffectExecutor,
    db_executor: DbEffectExecutor,
    compute_executor: ComputeEffectExecutor,

    pub fn init(allocator: std.mem.Allocator, db_path: []const u8) !UnifiedEffectExecutor {
        return .{
            .allocator = allocator,
            .http_executor = HttpEffectExecutor.init(allocator),
            .db_executor = try DbEffectExecutor.init(allocator, db_path),
            .compute_executor = ComputeEffectExecutor.init(allocator),
        };
    }

    pub fn deinit(self: *UnifiedEffectExecutor) void {
        self.http_executor.deinit();
        self.db_executor.deinit();
        self.compute_executor.deinit();
    }

    /// Execute a canonical `zerver.Effect` and store the result into `ctx`.
    pub fn execute(
        self: *UnifiedEffectExecutor,
        ctx: *zerver.CtxBase,
        effect: zerver.Effect,
    ) !void {
        return switch (effect) {
            .http_get => |h| try self.http_executor.executeToCtx(ctx, .GET, h.url, &.{}, null, h.token),
            .http_head => |h| try self.http_executor.executeToCtx(ctx, .HEAD, h.url, h.headers, null, h.token),
            .http_post => |h| try self.http_executor.executeToCtx(ctx, .POST, h.url, h.headers, h.body, h.token),
            .http_put => |h| try self.http_executor.executeToCtx(ctx, .PUT, h.url, h.headers, h.body, h.token),
            .http_delete => |h| try self.http_executor.executeToCtx(ctx, .DELETE, h.url, h.headers, if (h.body.len > 0) h.body else null, h.token),
            .http_patch => |h| try self.http_executor.executeToCtx(ctx, .PATCH, h.url, h.headers, h.body, h.token),
            .http_options => |h| try self.http_executor.executeToCtx(ctx, .OPTIONS, h.url, h.headers, null, h.token),
            .db_query => |query| try self.db_executor.executeQuery(ctx, query),
            .db_get => |get| try self.db_executor.executeGet(ctx, get),
            .db_put => |put| try self.db_executor.executePut(ctx, put),
            .db_del => |del| try self.db_executor.executeDelete(ctx, del),
            .db_scan => |scan| try self.db_executor.executeScan(ctx, scan),
            .compute_task => |compute| try self.compute_executor.execute(ctx, compute),
            else => {
                slog.warn("Unsupported effect in Zupervisor UnifiedEffectExecutor", &.{
                    slog.Attr.string("effect", @tagName(effect)),
                });
                return error.UnsupportedEffect;
            },
        };
    }

    /// Execute a canonical `zerver.Effect` and return a `zerver.EffectResult`
    /// compatible with `zerver.Executor`'s `EffectHandlerFn`.
    pub fn executeForZerver(
        self: *UnifiedEffectExecutor,
        effect: *const zerver.Effect,
    ) anyerror!zerver.EffectResult {
        return switch (effect.*) {
            .db_get => |get| blk: {
                const maybe = try self.db_executor.executeGetValue(get.key);
                if (maybe) |bytes| {
                    break :blk .{ .success = .{ .bytes = bytes, .allocator = self.allocator } };
                }
                break :blk .{ .failure = .{
                    .kind = zerver.ErrorCode.NotFound,
                    .ctx = .{ .what = "db", .key = "not_found" },
                } };
            },
            .db_put => |put| blk: {
                try self.db_executor.executePutValue(put.key, put.value);
                const ack = try self.allocator.dupe(u8, put.value);
                break :blk .{ .success = .{ .bytes = ack, .allocator = self.allocator } };
            },
            .db_del => |del| blk: {
                const deleted = try self.db_executor.executeDeleteValue(del.key);
                if (!deleted) {
                    break :blk .{ .failure = .{
                        .kind = zerver.ErrorCode.NotFound,
                        .ctx = .{ .what = "db", .key = "not_found" },
                    } };
                }
                const ack = try self.allocator.dupe(u8, "deleted");
                break :blk .{ .success = .{ .bytes = ack, .allocator = self.allocator } };
            },
            .db_scan => |scan| blk: {
                const bytes = try self.db_executor.executeScanValues(scan.prefix);
                break :blk .{ .success = .{ .bytes = bytes, .allocator = self.allocator } };
            },
            .db_query => |query| blk: {
                const bytes = try self.db_executor.executeQueryJson(self.allocator, query);
                break :blk .{ .success = .{ .bytes = bytes, .allocator = self.allocator } };
            },
            .http_get => |h| blk: {
                const bytes = try self.http_executor.fetch(self.allocator, .GET, h.url, &.{}, null);
                break :blk .{ .success = .{ .bytes = bytes, .allocator = self.allocator } };
            },
            .http_post => |h| blk: {
                const bytes = try self.http_executor.fetch(self.allocator, .POST, h.url, h.headers, h.body);
                break :blk .{ .success = .{ .bytes = bytes, .allocator = self.allocator } };
            },
            .compute_task => |compute| blk: {
                const bytes = try self.compute_executor.executeOperation(self.allocator, compute.operation);
                break :blk .{ .success = .{ .bytes = bytes, .allocator = self.allocator } };
            },
            else => .{ .failure = .{
                .kind = zerver.ErrorCode.NotImplemented,
                .ctx = .{ .what = "effect", .key = @tagName(effect.*) },
            } },
        };
    }
};

fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x08 => try writer.writeAll("\\b"),
            0x0C => try writer.writeAll("\\f"),
            0x00...0x07, 0x0B, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{c}),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}

// ============================================================================
// Tests
// ============================================================================

test "HttpEffectExecutor - initialization and configuration" {
    const testing = std.testing;
    var executor = HttpEffectExecutor.init(testing.allocator);
    defer executor.deinit();
    try testing.expect(executor.security_policy.max_response_size > 0);
}

test "DbEffectExecutor - query execution" {
    const testing = std.testing;

    var executor = try DbEffectExecutor.init(testing.allocator, ":memory:");
    defer executor.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    const effect = zerver.types.DbQuery{
        .sql = "SELECT 1 as value",
        .params = &.{},
        .token = 100,
    };

    try executor.executeQuery(&ctx, effect);
    const result = try ctx._get(100, []const u8);
    try testing.expect(result != null);
    try testing.expectEqualStrings("[{\"value\":1}]", result.?);
}

test "ComputeEffectExecutor - hash, encrypt, decrypt" {
    const testing = std.testing;

    var executor = ComputeEffectExecutor.init(testing.allocator);
    defer executor.deinit();

    const hash = try executor.executeOperation(testing.allocator, "hash:hello world");
    defer testing.allocator.free(hash);
    try testing.expectEqual(@as(usize, 64), hash.len);

    const plaintext = "sensitive data";
    const encrypted = try executor.executeEncrypt(testing.allocator, plaintext);
    defer testing.allocator.free(encrypted);
    try testing.expect(!std.mem.eql(u8, encrypted, plaintext));

    const decrypted = try executor.executeDecrypt(testing.allocator, encrypted);
    defer testing.allocator.free(decrypted);
    try testing.expectEqualStrings(plaintext, decrypted);
}

test "UnifiedEffectExecutor - database put/get/scan/del" {
    const testing = std.testing;

    var executor = try UnifiedEffectExecutor.init(testing.allocator, ":memory:");
    defer executor.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var ctx = try zerver.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    try executor.execute(&ctx, .{ .db_put = .{ .key = "posts/1", .value = "{\"id\":1}", .token = 10 } });
    try executor.execute(&ctx, .{ .db_get = .{ .key = "posts/1", .token = 11 } });
    try executor.execute(&ctx, .{ .db_scan = .{ .prefix = "posts/", .token = 12 } });
    try executor.execute(&ctx, .{ .db_del = .{ .key = "posts/1", .token = 13 } });

    const got = (try ctx._get(11, []const u8)).?;
    try testing.expectEqualStrings("{\"id\":1}", got);

    const scanned = (try ctx._get(12, []const u8)).?;
    try testing.expectEqualStrings("[{\"id\":1}]", scanned);

    const deleted = (try ctx._get(13, []const u8)).?;
    try testing.expectEqualStrings("deleted", deleted);
}
