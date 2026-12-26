// examples/blog_crud.zig
/// Blog CRUD Flagship Example — Real Thesis-Faithful Zerver Demo
///
/// Demonstrates ALL core Zerver architectural pillars:
///   1. Typed Slot Schema (`BlogSlot` enum + `BlogSlotType` + `SlotSchema`)
///   2. Compile-time access control (`zerver.CtxView` with declared reads/writes)
///   3. Pure step pipelines (`zerver.step`) validated via `zerver.routeChecked`
///   4. Real SQLite persistence (`zerver.sql`) isolated behind an explicit `Effect` handler
///      supporting `db_get`, `db_put`, `db_del`, and `db_scan`
///   5. Automatic X-ray timeline tracing printed via `ctx.formatTimeline()` in `--smoke` mode
///
/// Run end-to-end smoke test (in-memory SQLite, no network socket required):
///   zig-out/bin/blog_crud_example --smoke
///
/// Run live HTTP server (persists to blog.db on http://127.0.0.1:8080):
///   zig-out/bin/blog_crud_example
const std = @import("std");
const zerver = @import("zerver");
const slog = zerver.slog;
const runtime_io = zerver.runtime_io;
const db = zerver.sql.db;
const sqlite_driver = zerver.sql.dialects.sqlite.driver;

// ============================================================================
// 1. Domain Types & Slot Schema
// ============================================================================

pub const Post = struct {
    id: []const u8,
    title: []const u8,
    content: []const u8,
    author: []const u8,
    created_at: i64,
    updated_at: i64,
};

pub const PostInput = struct {
    id: ?[]const u8 = null,
    title: []const u8,
    content: []const u8,
    author: []const u8 = "anonymous",
};

pub const ErrorResponse = struct {
    @"error": []const u8,
};

pub const BlogSlot = enum(u32) {
    PostId = 1,
    PostInputJson = 2,
    PostListJson = 3,
    PostRecordJson = 4,
    DbWriteAck = 5,
    DbDeleteAck = 6,
};

pub fn BlogSlotType(comptime slot: BlogSlot) type {
    return switch (slot) {
        .PostId => []const u8,
        .PostInputJson => []const u8,
        .PostListJson => []const u8,
        .PostRecordJson => []const u8,
        .DbWriteAck => []const u8,
        .DbDeleteAck => []const u8,
    };
}

const BlogSlots = zerver.SlotSchema(BlogSlot, BlogSlotType);

// ============================================================================
// 2. Explicit SQLite-Backed Effect Handler (Impure Boundary)
// ============================================================================

const BlogStore = struct {
    allocator: std.mem.Allocator,
    conn: db.Connection,
    mutex: runtime_io.Mutex = .{},

    fn init(allocator: std.mem.Allocator, db_path: []const u8) !BlogStore {
        const target: db.ConnectTarget = if (std.mem.eql(u8, db_path, ":memory:"))
            .memory
        else
            .{ .path = db_path };

        var conn = try db.openWithDriver(&sqlite_driver.driver, allocator, .{
            .target = target,
            .create_if_missing = true,
            .read_only = false,
            .busy_timeout_ms = 5000,
        });
        errdefer conn.deinit();

        try conn.exec(
            \\CREATE TABLE IF NOT EXISTS posts (
            \\  id TEXT PRIMARY KEY,
            \\  json TEXT NOT NULL,
            \\  created_at INTEGER NOT NULL
            \\)
        );

        return .{
            .allocator = allocator,
            .conn = conn,
        };
    }

    fn deinit(self: *BlogStore) void {
        self.conn.deinit();
    }

    fn get(self: *BlogStore, key: []const u8) !?[]u8 {
        const id = stripPostPrefix(key);
        self.mutex.lock();
        defer self.mutex.unlock();

        var stmt = try self.conn.prepare("SELECT json FROM posts WHERE id = ?");
        defer stmt.deinit();
        try stmt.bind(1, .{ .text = id });

        if ((try stmt.step()) == .row) {
            var val = try stmt.readColumn(0);
            defer val.deinit(self.allocator);
            return switch (val) {
                .text => |t| try self.allocator.dupe(u8, t),
                else => null,
            };
        }
        return null;
    }

    fn put(self: *BlogStore, key: []const u8, value: []const u8) !void {
        const id = stripPostPrefix(key);
        const now = runtime_io.nowSec();
        self.mutex.lock();
        defer self.mutex.unlock();

        var stmt = try self.conn.prepare(
            "INSERT OR REPLACE INTO posts (id, json, created_at) VALUES (?, ?, ?)",
        );
        defer stmt.deinit();
        try stmt.bind(1, .{ .text = id });
        try stmt.bind(2, .{ .text = value });
        try stmt.bind(3, .{ .integer = now });
        _ = try stmt.step();
    }

    fn del(self: *BlogStore, key: []const u8) !bool {
        const id = stripPostPrefix(key);
        self.mutex.lock();
        defer self.mutex.unlock();

        var check = try self.conn.prepare("SELECT 1 FROM posts WHERE id = ?");
        defer check.deinit();
        try check.bind(1, .{ .text = id });
        if ((try check.step()) != .row) {
            return false;
        }

        var stmt = try self.conn.prepare("DELETE FROM posts WHERE id = ?");
        defer stmt.deinit();
        try stmt.bind(1, .{ .text = id });
        _ = try stmt.step();
        return true;
    }

    fn scan(self: *BlogStore, prefix: []const u8) ![]u8 {
        _ = prefix;
        self.mutex.lock();
        defer self.mutex.unlock();

        var stmt = try self.conn.prepare("SELECT json FROM posts ORDER BY created_at ASC, id ASC");
        defer stmt.deinit();

        var out = std.Io.Writer.Allocating.init(self.allocator);
        errdefer out.deinit();
        try out.writer.writeByte('[');

        var first = true;
        while ((try stmt.step()) == .row) {
            var val = try stmt.readColumn(0);
            defer val.deinit(self.allocator);
            const json_text = switch (val) {
                .text => |t| t,
                else => continue,
            };
            if (!first) try out.writer.writeByte(',');
            first = false;
            try out.writer.writeAll(json_text);
        }

        try out.writer.writeByte(']');
        return try out.toOwnedSlice();
    }

    fn stripPostPrefix(key: []const u8) []const u8 {
        return if (std.mem.startsWith(u8, key, "posts/")) key["posts/".len..] else key;
    }
};

var g_store: ?*BlogStore = null;

fn effectHandler(effect: *const zerver.Effect, opts: zerver.EffectExecOptions) anyerror!zerver.EffectResult {
    _ = opts;
    const store = g_store orelse return .{ .failure = .{
        .kind = 500,
        .ctx = .{ .what = "db", .key = "store_not_initialized" },
    } };

    slog.debugf("Effect dispatch: type={s}", .{@tagName(effect.*)});

    return switch (effect.*) {
        .db_get => |db_get| blk: {
            const maybe_json = try store.get(db_get.key);
            if (maybe_json) |bytes| {
                break :blk .{ .success = .{ .bytes = bytes, .allocator = store.allocator } };
            }
            break :blk .{ .failure = .{
                .kind = 404,
                .ctx = .{ .what = "post", .key = "not_found" },
            } };
        },
        .db_put => |db_put| blk: {
            try store.put(db_put.key, db_put.value);
            const ack = try store.allocator.dupe(u8, db_put.value);
            break :blk .{ .success = .{ .bytes = ack, .allocator = store.allocator } };
        },
        .db_del => |db_del| blk: {
            const deleted = try store.del(db_del.key);
            if (!deleted) {
                break :blk .{ .failure = .{
                    .kind = 404,
                    .ctx = .{ .what = "post", .key = "not_found" },
                } };
            }
            const ack = try store.allocator.dupe(u8, "deleted");
            break :blk .{ .success = .{ .bytes = ack, .allocator = store.allocator } };
        },
        .db_scan => |db_scan| blk: {
            const list_json = try store.scan(db_scan.prefix);
            break :blk .{ .success = .{ .bytes = list_json, .allocator = store.allocator } };
        },
        else => .{ .failure = .{
            .kind = 500,
            .ctx = .{ .what = "effect", .key = "unsupported_effect" },
        } },
    };
}

// ============================================================================
// 3. Error Handler & X-Ray Timeline Output
// ============================================================================

fn attachXrayTimeline(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    ctx.onExit(printTraceTimeline);
    return zerver.continue_();
}

const xray_before = [_]zerver.Step{
    zerver.step("attach_xray", attachXrayTimeline),
};

pub fn onError(ctx: *zerver.CtxBase) anyerror!zerver.Decision {
    if (ctx.last_error) |err| {
        const error_msg = if (std.mem.eql(u8, err.ctx.key, "missing_id"))
            "Missing post ID"
        else if (std.mem.eql(u8, err.ctx.key, "not_found"))
            "Post not found"
        else if (std.mem.eql(u8, err.ctx.key, "invalid_json"))
            "Invalid JSON payload"
        else if (std.mem.eql(u8, err.ctx.key, "missing_title"))
            "Field 'title' is required"
        else
            err.ctx.key;

        return try ctx.jsonResponse(@intCast(err.kind), ErrorResponse{ .@"error" = error_msg });
    }

    return try ctx.jsonResponse(500, ErrorResponse{ .@"error" = "Internal server error" });
}

fn printTraceTimeline(ctx: *zerver.CtxBase) void {
    const maybe_timeline = ctx.formatTimeline(ctx.allocator) catch return;
    const timeline = maybe_timeline orelse return;
    defer ctx.allocator.free(timeline);
    std.debug.print("  [X-Ray] {s} {s}\n{s}\n", .{
        ctx.method_str,
        ctx.path_str,
        timeline,
    });
}

// ============================================================================
// 4. Pure Pipeline Steps with Typed CtxView Permissions
// ============================================================================

const ScanPostsView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{},
    .writes = &.{BlogSlot.PostListJson},
});

fn step_scan_posts(ctx: *ScanPostsView) !zerver.Decision {
    return ctx.base.runEffects(&.{ctx.dbScan(.PostListJson, "posts/")});
}

const RenderListView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{BlogSlot.PostListJson},
    .writes = &.{},
});

fn step_render_post_list(ctx: *RenderListView) !zerver.Decision {
    const json_list = try ctx.require(.PostListJson);
    return zerver.done(.{
        .status = 200,
        .headers = &[_]zerver.Header{
            .{ .name = "Content-Type", .value = "application/json" },
        },
        .body = .{ .complete = json_list },
    });
}

const FetchPostView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{},
    .writes = &.{BlogSlot.PostRecordJson},
});

fn step_fetch_post(ctx: *FetchPostView) !zerver.Decision {
    const id = try ctx.base.paramRequired("id", "post");
    const key = ctx.base.bufFmt("posts/{s}", .{id});
    return ctx.base.runEffects(&.{ctx.dbGet(.PostRecordJson, key)});
}

const RenderPostView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{BlogSlot.PostRecordJson},
    .writes = &.{},
});

fn step_render_post(ctx: *RenderPostView) !zerver.Decision {
    const post_json = try ctx.require(.PostRecordJson);
    return zerver.done(.{
        .status = 200,
        .headers = &[_]zerver.Header{
            .{ .name = "Content-Type", .value = "application/json" },
        },
        .body = .{ .complete = post_json },
    });
}

const ParsePostView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{},
    .writes = &.{ BlogSlot.PostId, BlogSlot.PostInputJson },
});

fn step_parse_post(ctx: *ParsePostView) !zerver.Decision {
    const input = ctx.base.json(PostInput) catch {
        return zerver.fail(400, "post", "invalid_json");
    };
    if (input.title.len == 0) {
        return zerver.fail(400, "post", "missing_title");
    }

    const id = if (input.id) |explicit_id| explicit_id else ctx.base.newId();
    // Pure step: derive timestamp from request start_time rather than calling ambient clock I/O.
    const now: i64 = @divTrunc(ctx.base.start_time, 1000);
    const post = Post{
        .id = id,
        .title = input.title,
        .content = input.content,
        .author = input.author,
        .created_at = now,
        .updated_at = now,
    };
    const post_json = try ctx.base.toJson(post);

    try ctx.put(.PostId, id);
    try ctx.put(.PostInputJson, post_json);
    return zerver.continue_();
}

const SavePostView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{ BlogSlot.PostId, BlogSlot.PostInputJson },
    .writes = &.{BlogSlot.DbWriteAck},
});

fn step_save_post(ctx: *SavePostView) !zerver.Decision {
    const id = try ctx.require(.PostId);
    const post_json = try ctx.require(.PostInputJson);
    const key = ctx.base.bufFmt("posts/{s}", .{id});
    return ctx.base.runEffects(&.{ctx.dbPut(.DbWriteAck, key, post_json)});
}

const RenderCreatedView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{BlogSlot.DbWriteAck},
    .writes = &.{},
});

fn step_render_created_post(ctx: *RenderCreatedView) !zerver.Decision {
    const created_json = try ctx.require(.DbWriteAck);
    return zerver.done(.{
        .status = 201,
        .headers = &[_]zerver.Header{
            .{ .name = "Content-Type", .value = "application/json" },
        },
        .body = .{ .complete = created_json },
    });
}

const DeletePostView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{},
    .writes = &.{BlogSlot.DbDeleteAck},
});

fn step_delete_post(ctx: *DeletePostView) !zerver.Decision {
    const id = try ctx.base.paramRequired("id", "post");
    const key = ctx.base.bufFmt("posts/{s}", .{id});
    return ctx.base.runEffects(&.{ctx.dbDel(.DbDeleteAck, key)});
}

const RenderDeletedView = zerver.CtxView(.{
    .slotTypeFn = BlogSlotType,
    .reads = &.{BlogSlot.DbDeleteAck},
    .writes = &.{},
});

fn step_render_deleted(ctx: *RenderDeletedView) !zerver.Decision {
    _ = try ctx.require(.DbDeleteAck);
    return ctx.base.emptyResponse(204);
}

fn helloStep(_: *zerver.CtxBase) !zerver.Decision {
    return zerver.done(.{
        .status = 200,
        .headers = &[_]zerver.Header{
            .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" },
        },
        .body = .{ .complete = "Zerver Blog CRUD API (SQLite-backed)\n\n" ++
            "Endpoints:\n" ++
            "  GET    /blog/posts       - List all posts\n" ++
            "  POST   /blog/posts       - Create post\n" ++
            "  GET    /blog/posts/:id   - Get single post\n" ++
            "  DELETE /blog/posts/:id   - Delete post\n" },
    });
}

// ============================================================================
// 5. Comptime-Validated Route Pipelines
// ============================================================================

const list_posts_steps = [_]zerver.Step{
    zerver.step("scan_posts", step_scan_posts),
    zerver.step("render_post_list", step_render_post_list),
};

const get_post_steps = [_]zerver.Step{
    zerver.step("fetch_post", step_fetch_post),
    zerver.step("render_post", step_render_post),
};

const create_post_steps = [_]zerver.Step{
    zerver.step("parse_post", step_parse_post),
    zerver.step("save_post", step_save_post),
    zerver.step("render_created_post", step_render_created_post),
};

const delete_post_steps = [_]zerver.Step{
    zerver.step("delete_post", step_delete_post),
    zerver.step("render_deleted", step_render_deleted),
};

const hello_steps = [_]zerver.Step{
    zerver.step("hello", helloStep),
};

comptime {
    BlogSlots.verifyExhaustive();
}

pub fn registerRoutes(srv: *zerver.Server) !void {
    try srv.addRoute(.GET, "/", zerver.routeChecked(.{ .steps = &hello_steps }));
    try srv.addRoute(.GET, "/blog/posts", zerver.routeChecked(.{ .steps = &list_posts_steps }));
    try srv.addRoute(.POST, "/blog/posts", zerver.routeChecked(.{ .steps = &create_post_steps }));
    try srv.addRoute(.GET, "/blog/posts/:id", zerver.routeChecked(.{ .steps = &get_post_steps }));
    try srv.addRoute(.DELETE, "/blog/posts/:id", zerver.routeChecked(.{ .steps = &delete_post_steps }));
}

// ============================================================================
// 6. Smoke Test Runner (--smoke)
// ============================================================================

fn dispatchRaw(srv: *zerver.Server, allocator: std.mem.Allocator, raw_request: []const u8) ![]const u8 {
    const result = try srv.handleRequest(raw_request, allocator);
    return switch (result) {
        .complete => |bytes| bytes,
        .streaming => error.UnexpectedStreamingResponse,
    };
}

fn expectStatusAndBody(response: []const u8, expected_status: []const u8, expected_substr: ?[]const u8) !void {
    if (!std.mem.startsWith(u8, response, expected_status)) {
        std.debug.print("ASSERTION FAILED: expected prefix '{s}', got:\n{s}\n", .{ expected_status, response });
        return error.UnexpectedHttpStatus;
    }
    if (expected_substr) |needle| {
        if (std.mem.indexOf(u8, response, needle) == null) {
            std.debug.print("ASSERTION FAILED: expected body to contain '{s}', got:\n{s}\n", .{ needle, response });
            return error.UnexpectedHttpBody;
        }
    }
}

fn runSmokeTest(srv: *zerver.Server, allocator: std.mem.Allocator) !void {
    std.debug.print("\n=== Zerver Blog CRUD Smoke Test (:memory: SQLite) ===\n\n", .{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Create post (POST /blog/posts -> 201)
    const create_body =
        \\{"id":"hello-zerver","title":"Hello Zerver","content":"Pure steps + SQLite effects","author":"helium"}
    ;
    const post_req = try std.fmt.allocPrint(
        a,
        "POST /blog/posts HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ create_body.len, create_body },
    );
    const create_resp = try dispatchRaw(srv, a, post_req);
    try expectStatusAndBody(create_resp, "HTTP/1.1 201", "\"id\":\"hello-zerver\"");
    try expectStatusAndBody(create_resp, "HTTP/1.1 201", "\"title\":\"Hello Zerver\"");
    std.debug.print("[PASS] POST /blog/posts -> 201 Created\n\n", .{});

    // 2. List posts (GET /blog/posts -> 200)
    const list_resp = try dispatchRaw(srv, a, "GET /blog/posts HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    try expectStatusAndBody(list_resp, "HTTP/1.1 200", "\"hello-zerver\"");
    std.debug.print("[PASS] GET /blog/posts -> 200 OK\n\n", .{});

    // 3. Get single post (GET /blog/posts/hello-zerver -> 200)
    const get_resp = try dispatchRaw(srv, a, "GET /blog/posts/hello-zerver HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    try expectStatusAndBody(get_resp, "HTTP/1.1 200", "\"author\":\"helium\"");
    std.debug.print("[PASS] GET /blog/posts/hello-zerver -> 200 OK\n\n", .{});

    // 4. Delete post (DELETE /blog/posts/hello-zerver -> 204)
    const del_resp = try dispatchRaw(srv, a, "DELETE /blog/posts/hello-zerver HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    try expectStatusAndBody(del_resp, "HTTP/1.1 204", null);
    std.debug.print("[PASS] DELETE /blog/posts/hello-zerver -> 204 No Content\n\n", .{});

    // 5. Verify deletion (GET /blog/posts/hello-zerver -> 404)
    const missing_resp = try dispatchRaw(srv, a, "GET /blog/posts/hello-zerver HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    try expectStatusAndBody(missing_resp, "HTTP/1.1 404", "Post not found");
    std.debug.print("[PASS] GET /blog/posts/hello-zerver -> 404 Not Found\n\n", .{});

    std.debug.print("=== Smoke Test Passed (5/5) ===\n\n", .{});
}

// ============================================================================
// 7. Entry Point
// ============================================================================

pub fn main(init: std.process.Init) !void {
    runtime_io.setGlobalIo(init.io);
    const allocator = init.gpa;

    var smoke_mode = false;
    var args_iter = try init.minimal.args.iterateAllocator(allocator);
    defer args_iter.deinit();
    _ = args_iter.next(); // program name
    while (args_iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) {
            smoke_mode = true;
        }
    }

    const db_path = if (smoke_mode) ":memory:" else (init.environ_map.get("BLOG_DB_PATH") orelse "blog.db");
    var store = try BlogStore.init(allocator, db_path);
    defer store.deinit();
    g_store = &store;
    defer g_store = null;

    const config = zerver.Config{
        .addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 8080 },
        .on_error = onError,
        .trace_mode = if (smoke_mode) .always else .auto,
    };

    var srv = try zerver.Server.init(allocator, config, effectHandler);
    defer srv.deinit();
    try registerRoutes(&srv);

    if (smoke_mode) {
        try srv.use(&xray_before);
        try runSmokeTest(&srv, allocator);
        return;
    }

    slog.infof("Blog CRUD server starting on http://127.0.0.1:8080 (db={s})", .{db_path});
    slog.infof("Endpoints: GET/POST /blog/posts, GET/DELETE /blog/posts/:id", .{});
    srv.listen() catch |err| {
        slog.errf("Server error: {}", .{err});
    };
}
