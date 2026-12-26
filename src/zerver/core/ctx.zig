// src/zerver/core/ctx.zig
/// Request context and CtxView for compile-time access control.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const slog = @import("../observability/slog.zig");
const runtime_io = @import("../runtime/io.zig");
const tracer_module = @import("../observability/tracer.zig");

// Global atomic counter for efficient request ID generation
var request_id_counter = std.atomic.Value(u64).init(1);

/// Number of request slots stored inline inside `CtxBase` without heap allocation.
pub const INLINE_SLOT_COUNT: usize = 64;

/// Comptime-unique runtime type tag used to guard typed slot reads/writes.
pub fn typeId(comptime T: type) usize {
    const H = struct {
        // Bind `T` into the type so every distinct `T` produces a distinct global address.
        const bound_type = T;
        var id: u8 = 0;
    };
    _ = H.bound_type;
    return @intFromPtr(&H.id);
}

/// Type-tagged slot entry used by the lazy overflow slot map (slot IDs >= 64).
pub const SlotEntry = struct {
    ptr: *anyopaque,
    type_id: usize,
};

/// Debug-only bitsets tracking declared vs. actual slot reads and writes.
/// Compiles down to `void` in Release builds (zero runtime cost).
pub const DebugSlotUsage = struct {
    declared_reads: std.StaticBitSet(INLINE_SLOT_COUNT) = .empty,
    declared_writes: std.StaticBitSet(INLINE_SLOT_COUNT) = .empty,
    actual_reads: std.StaticBitSet(INLINE_SLOT_COUNT) = .empty,
    actual_writes: std.StaticBitSet(INLINE_SLOT_COUNT) = .empty,
};

/// Callback type for on-exit hooks.
pub const ExitCallback = *const fn (*CtxBase) void;

/// CtxBase contains all per-request state and helpers.
pub const CtxBase = struct {
    allocator: std.mem.Allocator,

    // Request data
    method_str: []const u8,
    path_str: []const u8,

    // Header Storage Notes:
    // Current: Single value per header name (last occurrence wins)
    // RFC 9110 §5.2: Should support multiple values per name or combine with comma-separation
    // RFC 9110 §5.5: Header values are field-content = field-vchar [ 1*( SP / HTAB / field-vchar ) ]
    //   field-vchar = VCHAR / obs-text (where obs-text allows bytes 0x80-0xFF for historical reasons)
    // Current limitation: Case-insensitive lookup via header() method uses ASCII toLower
    //   which is safe for header names (must be ASCII) but could mishandle non-ASCII values.
    // Memory Safety: Header values are stored as raw byte slices - non-ASCII bytes are preserved
    //   but case-folding in header() only handles ASCII (0x00-0x7F) correctly.
    // Fix: If non-ASCII header values are needed, use getHeaderRaw() instead of header()
    //   to avoid case-folding, or implement proper UTF-8-aware case-folding for values.
    headers: std.StringHashMap([]const u8),
    params: std.StringHashMap([]const u8), // path parameters like /todos/:id
    query: std.StringHashMap([]const u8),

    // Request Body Framing Note (RFC 9110 §6.4):
    // Current: Body is stored as a complete slice - assumes proper framing by request parser
    // Issue: If chunked transfer encoding is mishandled during parsing, incomplete/extra bytes
    //   could be included, poisoning subsequent pipelined requests on the same connection
    // Mitigation: request_reader.zig validates Transfer-Encoding and Content-Length headers
    //   but does not yet fully implement chunked decoding per RFC 9112 §7.1
    // Risk: Low for HTTP/1.1 without pipelining; medium for pipelined requests
    // Fix: Implement proper chunked decoder in request_reader.zig with strict validation:
    //   - Parse chunk-size, chunk-ext, chunk-data, and trailing CRLF
    //   - Validate final 0-size chunk
    //   - Reject malformed chunks to prevent request smuggling
    body: []const u8,
    client_ip: []const u8,

    // Observability
    request_id: []const u8 = "",
    user_sub: []const u8 = "",
    start_time: i64, // milliseconds
    status_code: u16 = 200,
    request_bytes: usize = 0,

    // Track whether request_id/user_sub need to be freed
    _owns_request_id: bool = false,
    _owns_user_sub: bool = false,

    // Inline, type-checked slot storage (zero heap allocation for slot IDs < 64).
    inline_slots: [INLINE_SLOT_COUNT]?*anyopaque = @splat(null),
    inline_slot_types: [INLINE_SLOT_COUNT]usize = @splat(0),
    // Lazy overflow map for slot IDs >= INLINE_SLOT_COUNT.
    overflow_slots: ?std.AutoHashMap(u32, SlotEntry) = null,

    // Debug-only declared/actual slot usage tracking (zero cost in Release builds).
    debug_slot_usage: if (builtin.mode == .debug) DebugSlotUsage else void = if (builtin.mode == .debug) .{} else {},

    // Exit callbacks (lazy — zero heap allocation when no exit hooks are registered).
    exit_cbs: std.ArrayList(ExitCallback) = .empty,

    // Optional request tracer (owned by the server/runtime, not by CtxBase).
    tracer: ?*tracer_module.Tracer = null,

    // Last error
    last_error: ?types.Error = null,

    pub fn init(allocator: std.mem.Allocator) !CtxBase {
        return CtxBase{
            .allocator = allocator,
            .method_str = "",
            .path_str = "",
            .headers = std.StringHashMap([]const u8).init(allocator),
            .params = std.StringHashMap([]const u8).init(allocator),
            .query = std.StringHashMap([]const u8).init(allocator),
            .body = "",
            .client_ip = "",
            .start_time = runtime_io.nowMs(),
        };
    }

    pub fn deinit(self: *CtxBase) void {
        // Free duped request_id and user_sub if we own them
        if (self._owns_request_id) {
            self.allocator.free(self.request_id);
        }
        if (self._owns_user_sub) {
            self.allocator.free(self.user_sub);
        }
        if (self.overflow_slots) |*overflow| {
            overflow.deinit();
        }
        self.exit_cbs.deinit(self.allocator);
        self.headers.deinit();
        self.params.deinit();
        self.query.deinit();
    }

    /// Format the attached tracer's human-readable request timeline.
    /// Returns `null` when no tracer is attached. Caller owns the returned slice.
    pub fn formatTimeline(self: *const CtxBase, allocator: std.mem.Allocator) !?[]u8 {
        const t = self.tracer orelse return null;
        return try t.formatTimeline(allocator);
    }

    /// Record a declared slot read in Debug builds (no-op in Release builds).
    pub fn recordDeclaredRead(self: *CtxBase, slot_id: u32) void {
        if (builtin.mode == .debug) {
            if (slot_id < INLINE_SLOT_COUNT) {
                self.debug_slot_usage.declared_reads.set(slot_id);
            }
        }
    }

    /// Record a declared slot write in Debug builds (no-op in Release builds).
    pub fn recordDeclaredWrite(self: *CtxBase, slot_id: u32) void {
        if (builtin.mode == .debug) {
            if (slot_id < INLINE_SLOT_COUNT) {
                self.debug_slot_usage.declared_writes.set(slot_id);
            }
        }
    }

    pub fn method(self: *CtxBase) []const u8 {
        return self.method_str;
    }

    pub fn path(self: *CtxBase) []const u8 {
        return self.path_str;
    }

    pub fn header(self: *CtxBase, name: []const u8) ?[]const u8 {
        if (name.len == 0) return null;

        var stack_buf: [64]u8 = undefined;

        if (name.len <= stack_buf.len) {
            for (name, 0..) |ch, idx| {
                stack_buf[idx] = std.ascii.toLower(ch);
            }
            return self.headers.get(stack_buf[0..name.len]);
        }

        const tmp = self.allocator.alloc(u8, name.len) catch return null;
        defer self.allocator.free(tmp);

        for (name, 0..) |ch, idx| {
            tmp[idx] = std.ascii.toLower(ch);
        }

        return self.headers.get(tmp);
    }

    // Performance Note: header() allocates+normalizes on every lookup.
    // Optimization: Normalize header names once during HTTP parsing, store lowercase in map.
    // Benefits: Eliminates per-lookup allocation, ~2-5% faster for header-heavy requests.
    // Implementation: Modify request_reader.zig to lowercase header names before insertion.
    // Tradeoff: Slightly more work during parse, but lookups become simple O(1) map access.
    // Current approach is simpler and headers are typically looked up only 1-2 times per request.

    pub fn param(self: *CtxBase, name: []const u8) ?[]const u8 {
        return self.params.get(name);
    }

    pub fn queryParam(self: *CtxBase, name: []const u8) ?[]const u8 {
        return self.query.get(name);
    }

    pub fn clientIpText(self: *CtxBase) []const u8 {
        return self.client_ip;
    }

    pub fn ensureRequestId(self: *CtxBase) void {
        if (self.request_id.len != 0) return;

        // Use atomic counter for fast ID generation (avoids timestamp formatting overhead)
        const id_num = request_id_counter.fetchAdd(1, .monotonic);
        var buf: [20]u8 = undefined; // u64 max is 20 decimal digits
        const generated = std.fmt.bufPrint(&buf, "{d}", .{id_num}) catch return;
        self.request_id = self.allocator.dupe(u8, generated) catch return;
        self._owns_request_id = true;
    }

    pub fn requestId(self: *CtxBase) []const u8 {
        return self.request_id;
    }

    pub fn setRequestId(self: *CtxBase, id: []const u8) void {
        self.request_id = id;
    }

    pub fn user(self: *CtxBase) []const u8 {
        return self.user_sub;
    }

    pub fn status(self: *CtxBase) u16 {
        return self.status_code;
    }

    pub fn elapsedMs(self: *CtxBase) u64 {
        const now = runtime_io.nowMs();
        const delta = now - self.start_time;
        return if (delta > 0) @intCast(delta) else 0;
    }

    pub fn onExit(self: *CtxBase, cb: ExitCallback) void {
        self.exit_cbs.append(self.allocator, cb) catch {};
    }

    pub fn logDebug(self: *CtxBase, comptime fmt: []const u8, args: anytype) void {
        // Use arena allocator to dynamically size message - no truncation
        const message = std.fmt.allocPrint(self.allocator, fmt, args) catch fmt;

        // Create attributes for structured logging
        var attrs = [_]slog.Attr{
            slog.Attr.string("request_id", self.request_id),
            slog.Attr.string("method", self.method_str),
            slog.Attr.string("path", self.path_str),
        };

        slog.debug(message, &attrs);
        // Note: message is allocated from arena, will be freed when request completes
    }

    pub fn lastError(self: *CtxBase) ?types.Error {
        return self.last_error;
    }

    pub fn roleAllow(self: *CtxBase, roles: []const []const u8, need: []const u8) bool {
        _ = self;
        for (roles) |role| {
            if (std.mem.eql(u8, role, need)) {
                return true;
            }
        }
        return false;
    }

    pub fn setUser(self: *CtxBase, sub: []const u8) void {
        const duped = self.allocator.dupe(u8, sub) catch return;
        self.user_sub = duped;
        self._owns_user_sub = true;
    }

    pub fn runExitCallbacks(self: *CtxBase) void {
        var i = self.exit_cbs.items.len;
        while (i > 0) {
            i -= 1;
            const cb = self.exit_cbs.items[i];
            cb(self);
        }
        self.exit_cbs.clearRetainingCapacity();
    }

    pub fn idempotencyKey(self: *CtxBase) []const u8 {
        return self.header("Idempotency-Key") orelse "";
    }

    /// Format a string using arena allocator (result valid for request lifetime)
    pub fn bufFmt(self: *CtxBase, comptime fmt: []const u8, args: anytype) []const u8 {
        // Use allocPrint directly - no intermediate buffer needed, no truncation
        return std.fmt.allocPrint(self.allocator, fmt, args) catch return "";
    }

    /// Generate a new unique ID (simple timestamp-based for now)
    pub fn newId(self: *CtxBase) []const u8 {
        var buf: [64]u8 = undefined;
        const id = std.fmt.bufPrint(&buf, "{d}", .{runtime_io.nowNs()}) catch return "0";
        return self.allocator.dupe(u8, id) catch "0";
    }

    fn stringifyValue(self: *CtxBase, writer: anytype, value: anytype) !void {
        const T = @TypeOf(value);
        const type_info = @typeInfo(T);

        switch (type_info) {
            .int => try writer.print("{}", .{value}),
            .float => try writer.print("{d}", .{value}),
            .bool => try writer.writeAll(if (value) "true" else "false"),
            .pointer => {
                const ValueType = @TypeOf(value);
                if (ValueType == []const u8 or ValueType == []u8) {
                    try writer.writeAll("\"");
                    try self.escapeJsonString(writer, value);
                    try writer.writeAll("\"");
                } else if (comptime isStringLike(ValueType)) {
                    try writer.writeAll("\"");
                    try self.escapeJsonString(writer, toConstSlice(value));
                    try writer.writeAll("\"");
                } else {
                    try writer.writeAll("null");
                }
            },
            .optional => {
                if (value) |v| {
                    try self.stringifyValue(writer, v);
                } else {
                    try writer.writeAll("null");
                }
            },
            .array => |arr_info| {
                try writer.writeAll("[");
                for (value, 0..) |item, idx| {
                    try self.stringifyValue(writer, item);
                    if (idx < arr_info.len - 1) try writer.writeAll(",");
                }
                try writer.writeAll("]");
            },
            .@"struct" => |struct_info| {
                try writer.writeAll("{");
                inline for (struct_info.field_names, 0..) |field_name, idx| {
                    try writer.print("\"{s}\":", .{field_name});
                    try self.stringifyValue(writer, @field(value, field_name));
                    if (idx < struct_info.field_names.len - 1) try writer.writeAll(",");
                }
                try writer.writeAll("}");
            },
            else => try writer.writeAll("null"),
        }
    }

    pub fn toJson(self: *CtxBase, value: anytype) ![]const u8 {
        var aw = try std.Io.Writer.Allocating.initCapacity(self.allocator, 256);
        errdefer aw.deinit();
        try self.stringifyValue(&aw.writer, value);
        return aw.toOwnedSlice();
    }

    fn escapeJsonString(self: *CtxBase, writer: anytype, str: []const u8) !void {
        _ = self;
        for (str) |ch| {
            switch (ch) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                else => try writer.writeByte(ch),
            }
        }
    }

    /// Store a pre-allocated slot pointer together with its runtime type tag (internal use).
    pub fn _putRawTyped(self: *CtxBase, slot_id: u32, ptr: *anyopaque, type_id: usize) !void {
        if (builtin.mode == .debug) {
            if (slot_id < INLINE_SLOT_COUNT) {
                self.debug_slot_usage.actual_writes.set(slot_id);
            }
        }
        if (slot_id < INLINE_SLOT_COUNT) {
            self.inline_slots[slot_id] = ptr;
            self.inline_slot_types[slot_id] = type_id;
            return;
        }
        if (self.overflow_slots == null) {
            self.overflow_slots = std.AutoHashMap(u32, SlotEntry).init(self.allocator);
        }
        try self.overflow_slots.?.put(slot_id, .{
            .ptr = ptr,
            .type_id = type_id,
        });
    }

    /// Retrieve a raw slot entry together with its stored runtime type tag (internal use).
    pub fn _getRawTyped(self: *const CtxBase, slot_id: u32) ?SlotEntry {
        if (slot_id < INLINE_SLOT_COUNT) {
            const ptr = self.inline_slots[slot_id] orelse return null;
            return .{
                .ptr = ptr,
                .type_id = self.inline_slot_types[slot_id],
            };
        }
        if (self.overflow_slots) |*overflow| {
            return overflow.get(slot_id);
        }
        return null;
    }

    /// Store a value in a slot (internal use; typed access via CtxView).
    pub fn _put(self: *CtxBase, comptime slot_id: u32, value: anytype) !void {
        // Normalize string-like values so reads using []const u8 see the expected slice and type tag.
        if (comptime isStringLike(@TypeOf(value))) {
            const slice = toConstSlice(value);
            const duped = try self.allocator.dupe(u8, slice);
            const slice_ptr = try self.allocator.create([]const u8);
            slice_ptr.* = duped;
            try self._putRawTyped(slot_id, @ptrCast(slice_ptr), typeId([]const u8));
            return;
        }

        const T = @TypeOf(value);
        const value_ptr = try self.allocator.create(T);
        value_ptr.* = value;
        try self._putRawTyped(slot_id, @ptrCast(value_ptr), typeId(T));
    }

    fn isStringLike(comptime T: type) bool {
        const info = @typeInfo(T);
        switch (info) {
            .pointer => |ptr_info| {
                const child_info = @typeInfo(ptr_info.child);
                if (child_info == .array) {
                    return child_info.array.child == u8;
                }
                return false;
            },
            .array => |array_info| {
                return array_info.child == u8;
            },
            else => return false,
        }
    }

    fn toConstSlice(value: anytype) []const u8 {
        const info = @typeInfo(@TypeOf(value));
        switch (info) {
            .pointer => |ptr_info| {
                const child_info = @typeInfo(ptr_info.child);
                if (child_info == .array) {
                    const array_info = child_info.array;
                    return value.*[0..array_info.len];
                }
                unreachable;
            },
            .array => |array_info| return value[0..array_info.len],
            else => unreachable,
        }
    }

    /// Retrieve a value from a slot (internal use; typed access via CtxView).
    /// Returns `error.SlotTypeMismatch` if the stored value was written with a different type.
    pub fn _get(self: *CtxBase, comptime slot_id: u32, comptime T: type) !?T {
        if (builtin.mode == .debug) {
            if (slot_id < INLINE_SLOT_COUNT) {
                self.debug_slot_usage.actual_reads.set(slot_id);
            }
        }
        if (self._getRawTyped(slot_id)) |entry| {
            if (entry.type_id != typeId(T)) {
                return error.SlotTypeMismatch;
            }
            const typed_ptr: *T = @ptrCast(@alignCast(entry.ptr));
            return typed_ptr.*;
        }
        return null;
    }

    /// Store a string value in a slot (runtime token, used by executor for effect results).
    /// Stored with `typeId([]const u8)` so `slotGetString` and `CtxView.require` match.
    pub fn slotPutString(self: *CtxBase, token: u32, value: []const u8) !void {
        const duped_value = try self.allocator.dupe(u8, value);
        const value_ptr = try self.allocator.create([]const u8);
        value_ptr.* = duped_value;
        try self._putRawTyped(token, @ptrCast(value_ptr), typeId([]const u8));
    }

    /// Retrieve a string value from a slot (runtime token).
    /// Returns `error.SlotTypeMismatch` if the stored value is not `[]const u8`.
    pub fn slotGetString(self: *CtxBase, token: u32) !?[]const u8 {
        if (builtin.mode == .debug) {
            if (token < INLINE_SLOT_COUNT) {
                self.debug_slot_usage.actual_reads.set(token);
            }
        }
        if (self._getRawTyped(token)) |entry| {
            if (entry.type_id != typeId([]const u8)) {
                return error.SlotTypeMismatch;
            }
            const typed_ptr: *[]const u8 = @ptrCast(@alignCast(entry.ptr));
            return typed_ptr.*;
        }
        return null;
    }

    /// Parse request body as JSON into the given type.
    ///
    /// Uses `std.json.parseFromSliceLeaky` because `self.allocator` is the
    /// per-request arena: all parsed allocations (including string slices inside
    /// `T`) stay valid for the full lifetime of the request and are reclaimed
    /// automatically when the request arena is torn down.
    pub fn json(self: *CtxBase, comptime T: type) !T {
        return std.json.parseFromSliceLeaky(T, self.allocator, self.body, .{});
    }

    // ========================================================================
    // DX Improvement Helpers - Effect Builders (thin wrappers over Effect.*)
    // ========================================================================

    /// Create a database GET effect.
    pub fn dbGet(self: *CtxBase, token: u32, key: []const u8) types.Effect {
        _ = self;
        return types.Effect.dbGet(token, key);
    }

    /// Create a database PUT effect.
    pub fn dbPut(self: *CtxBase, token: u32, key: []const u8, value: []const u8) types.Effect {
        _ = self;
        return types.Effect.dbPut(token, key, value);
    }

    /// Create a database DELETE effect.
    pub fn dbDel(self: *CtxBase, token: u32, key: []const u8) types.Effect {
        _ = self;
        return types.Effect.dbDel(token, key);
    }

    /// Create an HTTP GET effect.
    pub fn httpGet(self: *CtxBase, token: u32, url: []const u8) types.Effect {
        _ = self;
        return types.Effect.httpGet(token, url);
    }

    /// Create an HTTP POST effect.
    pub fn httpPost(self: *CtxBase, token: u32, url: []const u8, body: []const u8) types.Effect {
        _ = self;
        return types.Effect.httpPost(token, url, body);
    }

    /// Create an HTTP HEAD effect.
    pub fn httpHead(self: *CtxBase, token: u32, url: []const u8) types.Effect {
        _ = self;
        return types.Effect.httpHead(token, url);
    }

    /// Create an HTTP PUT effect.
    pub fn httpPut(self: *CtxBase, token: u32, url: []const u8, body: []const u8) types.Effect {
        _ = self;
        return types.Effect.httpPut(token, url, body);
    }

    /// Create an HTTP DELETE effect.
    pub fn httpDelete(self: *CtxBase, token: u32, url: []const u8) types.Effect {
        _ = self;
        return types.Effect.httpDelete(token, url);
    }

    /// Create an HTTP PATCH effect.
    pub fn httpPatch(self: *CtxBase, token: u32, url: []const u8, body: []const u8) types.Effect {
        _ = self;
        return types.Effect.httpPatch(token, url, body);
    }

    /// Create an HTTP OPTIONS effect.
    pub fn httpOptions(self: *CtxBase, token: u32, url: []const u8) types.Effect {
        _ = self;
        return types.Effect.httpOptions(token, url);
    }

    /// Create a database SCAN effect.
    pub fn dbScan(self: *CtxBase, token: u32, prefix: []const u8) types.Effect {
        _ = self;
        return types.Effect.dbScan(token, prefix);
    }

    /// Create a file JSON read effect.
    pub fn fileJsonRead(self: *CtxBase, token: u32, file_path: []const u8) types.Effect {
        _ = self;
        return types.Effect.fileJsonRead(token, file_path);
    }

    /// Create a file JSON write effect.
    pub fn fileJsonWrite(self: *CtxBase, token: u32, file_path: []const u8, data: []const u8) types.Effect {
        _ = self;
        return types.Effect.fileJsonWrite(token, file_path, data);
    }

    /// Create a compute task effect.
    pub fn computeTask(self: *CtxBase, token: u32, operation: []const u8) types.Effect {
        _ = self;
        return types.Effect.computeTask(token, operation);
    }

    /// Create a KV cache get effect.
    pub fn kvCacheGet(self: *CtxBase, token: u32, key: []const u8) types.Effect {
        _ = self;
        return types.Effect.kvCacheGet(token, key);
    }

    /// Create a KV cache set effect.
    pub fn kvCacheSet(self: *CtxBase, token: u32, key: []const u8, value: []const u8, ttl_ms: u32) types.Effect {
        _ = self;
        return types.Effect.kvCacheSet(token, key, value, ttl_ms);
    }

    /// Create a KV cache delete effect.
    pub fn kvCacheDelete(self: *CtxBase, token: u32, key: []const u8) types.Effect {
        _ = self;
        return types.Effect.kvCacheDelete(token, key);
    }

    // ========================================================================
    // DX Improvement Helpers - Effect Execution
    // ========================================================================

    /// Execute effects sequentially with auto-continuation.
    /// Duplicates `effects` into the request arena so callers can safely pass
    /// stack literals such as `&.{ ctx.dbGet(...) }`.
    pub fn runEffects(self: *CtxBase, effects: []const types.Effect) types.Decision {
        const owned = if (effects.len == 0)
            effects
        else
            self.allocator.dupe(types.Effect, effects) catch effects;
        return .{ .need = .{
            .effects = owned,
            .mode = .Sequential,
            .join = .all,
            .continuation = null, // Auto-continue to next step
        } };
    }

    /// Execute effects in parallel with custom join strategy.
    /// Duplicates `effects` into the request arena so callers can safely pass
    /// stack literals such as `&.{ ctx.dbGet(...), ctx.httpGet(...) }`.
    pub fn runEffectsParallel(self: *CtxBase, join: types.Join, effects: []const types.Effect) types.Decision {
        const owned = if (effects.len == 0)
            effects
        else
            self.allocator.dupe(types.Effect, effects) catch effects;
        return .{ .need = .{
            .effects = owned,
            .mode = .Parallel,
            .join = join,
            .continuation = null, // Auto-continue to next step
        } };
    }

    // ========================================================================
    // DX Improvement Helpers - Response Builders
    // ========================================================================

    /// Build a JSON response (serializes data using toJson)
    /// Eliminates the need for manual Response construction
    pub fn jsonResponse(self: *CtxBase, status_code: u16, data: anytype) !types.Decision {
        const json_str = try self.toJson(data);
        return types.Decision{
            .Done = .{
                .status = status_code,
                .headers = &[_]types.Header{
                    .{ .name = "Content-Type", .value = "application/json" },
                },
                .body = .{ .complete = json_str },
            },
        };
    }

    /// Build a plain text response
    pub fn textResponse(self: *CtxBase, status_code: u16, text: []const u8) types.Decision {
        _ = self;
        return types.Decision{
            .Done = .{
                .status = status_code,
                .headers = &[_]types.Header{
                    .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" },
                },
                .body = .{ .complete = text },
            },
        };
    }

    /// Build an empty response (useful for 204 No Content)
    pub fn emptyResponse(self: *CtxBase, status_code: u16) types.Decision {
        _ = self;
        return types.Decision{
            .Done = .{
                .status = status_code,
                .body = .{ .complete = "" },
            },
        };
    }

    // ========================================================================
    // DX Improvement Helpers - Parameter Extraction
    // ========================================================================

    /// Get a required path parameter or fail with NotFound error
    /// Eliminates the need for manual null checking and error construction
    pub fn paramRequired(self: *CtxBase, name: []const u8, domain: []const u8) ![]const u8 {
        return self.param(name) orelse {
            self.last_error = .{
                .kind = types.ErrorCode.NotFound,
                .ctx = .{ .what = domain, .key = self.bufFmt("missing_{s}", .{name}) },
            };
            return error.MissingParameter;
        };
    }

    /// Get a required header or fail with BadRequest error
    pub fn headerRequired(self: *CtxBase, name: []const u8, domain: []const u8) ![]const u8 {
        return self.header(name) orelse {
            self.last_error = .{
                .kind = types.ErrorCode.BadRequest,
                .ctx = .{ .what = domain, .key = self.bufFmt("missing_header_{s}", .{name}) },
            };
            return error.MissingHeader;
        };
    }
};

/// CtxView(spec) creates a typed view that enforces read/write permissions at compile time.
///
/// The spec should contain:
///   - slotTypeFn: fn(comptime slot_tag) type - maps slot enum to type
///   - reads: array of slot tags that can be read
///   - writes: array of slot tags that can be written
///   - allow_write_read: optional bool (default true) controlling whether `require()`
///     may read slots listed only in `.writes`
///
/// Usage:
///   const MyView = CtxView(.{
///       .slotTypeFn = MySlotType,
///       .reads = &.{ .TodoId, .TodoItem },
///       .writes = &.{ .TodoItem },
///   });
///
/// Then use:
///   var value = try ctx.require(.TodoItem);     // Read (error if not populated)
///   var opt_value = try ctx.optional(.TodoId);  // Optional read
///   try ctx.put(.TodoItem, my_value);           // Write
pub fn CtxView(comptime spec: anytype) type {
    // Extract from spec
    const SlotTypeFn = spec.slotTypeFn;
    const reads = if (@hasField(@TypeOf(spec), "reads")) spec.reads else &.{};
    const writes = if (@hasField(@TypeOf(spec), "writes")) spec.writes else &.{};
    const allow_write_read = if (@hasField(@TypeOf(spec), "allow_write_read")) spec.allow_write_read else true;

    const SlotEnum = @typeInfo(@TypeOf(SlotTypeFn)).@"fn".param_types[0].?;

    return struct {
        base: *CtxBase,
        pub const __reads = reads;
        pub const __writes = writes;
        pub const __slot_enum = SlotEnum;

        /// Require a slot to be populated (checks `.reads`, and `.writes` when `allow_write_read` is true).
        /// Returns error.SlotMissing if the slot was not previously written.
        pub fn require(self: @This(), comptime slot_tag: anytype) !SlotTypeFn(slot_tag) {
            const typed_tag: SlotEnum = slot_tag;
            const slot_id = comptime blk: {
                for (reads) |s| {
                    if (@as(SlotEnum, s) == typed_tag) break :blk @as(u32, @intCast(@backingInt(typed_tag)));
                }
                if (allow_write_read) {
                    for (writes) |s| {
                        if (@as(SlotEnum, s) == typed_tag) break :blk @as(u32, @intCast(@backingInt(typed_tag)));
                    }
                }
                const reason = if (allow_write_read)
                    "is not declared in .reads (or .writes)"
                else
                    "is not declared in .reads (strict mode: allow_write_read = false)";
                @compileError("CtxView.require(): slot '." ++ @tagName(typed_tag) ++ "' " ++ reason ++ " for this CtxView");
            };

            const T = SlotTypeFn(typed_tag);
            return (try self.base._get(slot_id, T)) orelse error.SlotMissing;
        }

        /// Optionally read a slot (returns null if not set).
        /// Must be declared in `.reads` or `.writes`.
        pub fn optional(self: @This(), comptime slot_tag: anytype) !?SlotTypeFn(slot_tag) {
            const typed_tag: SlotEnum = slot_tag;
            const slot_id = comptime blk: {
                for (reads) |s| {
                    if (@as(SlotEnum, s) == typed_tag) break :blk @as(u32, @intCast(@backingInt(typed_tag)));
                }
                for (writes) |s| {
                    if (@as(SlotEnum, s) == typed_tag) break :blk @as(u32, @intCast(@backingInt(typed_tag)));
                }
                @compileError("CtxView.optional(): slot '." ++ @tagName(typed_tag) ++ "' is not declared in .reads or .writes for this CtxView");
            };

            const T = SlotTypeFn(typed_tag);
            return try self.base._get(slot_id, T);
        }

        /// Write a value to a slot (must be declared in `.writes`).
        pub fn put(self: @This(), comptime slot_tag: anytype, value: SlotTypeFn(slot_tag)) !void {
            const typed_tag: SlotEnum = slot_tag;
            const slot_id = comptime blk: {
                for (writes) |s| {
                    if (@as(SlotEnum, s) == typed_tag) break :blk @as(u32, @intCast(@backingInt(typed_tag)));
                }
                @compileError("CtxView.put(): slot '." ++ @tagName(typed_tag) ++ "' is not declared in .writes for this CtxView");
            };

            try self.base._put(slot_id, value);
        }

        fn requireWritableStringSlot(comptime fn_name: []const u8, comptime slot_tag: anytype) u32 {
            const typed_tag: SlotEnum = slot_tag;
            const in_writes = comptime blk: {
                for (writes) |s| {
                    if (@as(SlotEnum, s) == typed_tag) break :blk true;
                }
                break :blk false;
            };
            if (!in_writes) {
                @compileError("CtxView." ++ fn_name ++ "(): slot '." ++ @tagName(typed_tag) ++ "' is not declared in .writes for this CtxView");
            }
            if (SlotTypeFn(typed_tag) != []const u8) {
                @compileError("CtxView." ++ fn_name ++ "(): slot '." ++ @tagName(typed_tag) ++ "' must have type []const u8, got " ++ @typeName(SlotTypeFn(typed_tag)));
            }
            return @intCast(@backingInt(typed_tag));
        }

        /// Construct a database GET effect targeting a writable `[]const u8` slot.
        pub fn dbGet(self: @This(), comptime slot_tag: anytype, key: []const u8) types.Effect {
            _ = self;
            const slot_id = comptime requireWritableStringSlot("dbGet", slot_tag);
            return types.Effect.dbGet(slot_id, key);
        }

        /// Construct a database PUT effect targeting a writable `[]const u8` slot.
        pub fn dbPut(self: @This(), comptime slot_tag: anytype, key: []const u8, value: []const u8) types.Effect {
            _ = self;
            const slot_id = comptime requireWritableStringSlot("dbPut", slot_tag);
            return types.Effect.dbPut(slot_id, key, value);
        }

        /// Construct a database DELETE effect targeting a writable `[]const u8` slot.
        pub fn dbDel(self: @This(), comptime slot_tag: anytype, key: []const u8) types.Effect {
            _ = self;
            const slot_id = comptime requireWritableStringSlot("dbDel", slot_tag);
            return types.Effect.dbDel(slot_id, key);
        }

        /// Construct a database SCAN effect targeting a writable `[]const u8` slot.
        pub fn dbScan(self: @This(), comptime slot_tag: anytype, prefix: []const u8) types.Effect {
            _ = self;
            const slot_id = comptime requireWritableStringSlot("dbScan", slot_tag);
            return types.Effect.dbScan(slot_id, prefix);
        }

        /// Construct an HTTP GET effect targeting a writable `[]const u8` slot.
        pub fn httpGet(self: @This(), comptime slot_tag: anytype, url: []const u8) types.Effect {
            _ = self;
            const slot_id = comptime requireWritableStringSlot("httpGet", slot_tag);
            return types.Effect.httpGet(slot_id, url);
        }

        /// Construct an HTTP POST effect targeting a writable `[]const u8` slot.
        pub fn httpPost(self: @This(), comptime slot_tag: anytype, url: []const u8, body: []const u8) types.Effect {
            _ = self;
            const slot_id = comptime requireWritableStringSlot("httpPost", slot_tag);
            return types.Effect.httpPost(slot_id, url, body);
        }
    };
}

test "CtxBase.json allocates into request arena without UAF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ctx = try CtxBase.init(arena.allocator());
    defer ctx.deinit();
    ctx.body = "{\"name\":\"zerver\",\"count\":7}";

    const Payload = struct {
        name: []const u8,
        count: u32,
    };
    const parsed = try ctx.json(Payload);
    try std.testing.expectEqualStrings("zerver", parsed.name);
    try std.testing.expectEqual(@as(u32, 7), parsed.count);
}

test "CtxBase inline and overflow slots enforce runtime type tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var ctx = try CtxBase.init(arena.allocator());
    defer ctx.deinit();

    // Inline slot (< 64)
    try ctx._put(2, @as(u64, 99));
    try std.testing.expect(ctx.overflow_slots == null);
    try std.testing.expectEqual(@as(?u64, 99), try ctx._get(2, u64));
    try std.testing.expectError(error.SlotTypeMismatch, ctx._get(2, []const u8));

    // String tag compatibility between slotPutString, slotGetString, and _get([], u8)
    try ctx.slotPutString(5, "hello");
    try std.testing.expectEqualStrings("hello", (try ctx.slotGetString(5)).?);
    try std.testing.expectEqualStrings("hello", (try ctx._get(5, []const u8)).?);
    try std.testing.expectError(error.SlotTypeMismatch, ctx._get(5, u64));

    // Overflow slot (>= 64)
    try ctx.slotPutString(72, "overflow");
    try std.testing.expect(ctx.overflow_slots != null);
    try std.testing.expectEqualStrings("overflow", (try ctx.slotGetString(72)).?);
    try std.testing.expectError(error.SlotTypeMismatch, ctx._get(72, u32));
}

test "CtxView slot-checked effect helpers validate writes and []const u8 type" {
    const Slot = enum(u32) { raw_item = 1, count = 2 };
    const slotType = struct {
        fn of(comptime s: Slot) type {
            return switch (s) {
                .raw_item => []const u8,
                .count => u32,
            };
        }
    }.of;

    const View = CtxView(.{
        .slotTypeFn = slotType,
        .reads = &.{},
        .writes = &.{.raw_item},
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = try CtxBase.init(arena.allocator());
    defer ctx.deinit();

    const view = View{ .base = &ctx };
    const eff_get = view.dbGet(.raw_item, "todo:1");
    try std.testing.expectEqual(@as(u32, 1), eff_get.db_get.token);
    const eff_post = view.httpPost(.raw_item, "https://example.com", "{}");
    try std.testing.expectEqual(@as(u32, 1), eff_post.http_post.token);
}

test "CtxBase.formatTimeline delegates to attached tracer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = try CtxBase.init(arena.allocator());
    defer ctx.deinit();

    try std.testing.expect((try ctx.formatTimeline(std.testing.allocator)) == null);

    var tracer = tracer_module.Tracer.init(std.testing.allocator);
    defer tracer.deinit();
    tracer.recordRequestStart();
    tracer.recordStepStart("load");
    tracer.recordStepEnd("load", "Continue");
    tracer.recordRequestEnd();

    ctx.tracer = &tracer;
    const timeline = (try ctx.formatTimeline(std.testing.allocator)).?;
    defer std.testing.allocator.free(timeline);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "load") != null);
}
