// tests/hot_reload_smoke_test.zig
/// Smoke tests for hot reload infrastructure (Zig 0.17.1)
/// Validates that all components initialize and integrate cleanly via `zerver`.

const std = @import("std");
const testing = std.testing;
const zerver = @import("zerver");

const FileWatcher = zerver.file_watcher.FileWatcher;
const DLL = zerver.dll_loader.DLL;
const VersionManager = zerver.dll_version.VersionManager;
const AtomicRouter = zerver.AtomicRouter;
const RouterLifecycle = zerver.RouterLifecycle;
const Router = zerver.Router;
const runtime_io = zerver.runtime_io;
const types = zerver.types;

test "FileWatcher - basic initialization" {
    const io = runtime_io.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var watcher = try FileWatcher.init(testing.allocator, tmp_path);
    defer watcher.deinit();

    const changed = try watcher.poll();
    try testing.expect(changed == null);
}

test "DLL - error handling for missing library" {
    const missing_path = switch (@import("builtin").os.tag) {
        .windows => "C:\\nonexistent\\zerver_missing_plugin.dll",
        else => "/nonexistent/zerver_missing_plugin.so",
    };

    try testing.expectError(error.DLLLoadFailed, DLL.load(testing.allocator, missing_path));
}

test "VersionManager - initialization and lifecycle" {
    var manager = VersionManager.init(testing.allocator);
    defer manager.deinit();

    // Should start with no active or draining versions
    try testing.expect(manager.active == null);
    try testing.expect(manager.draining == null);

    const status = manager.getStatus();
    try testing.expect(status.active_version == null);
    try testing.expect(status.draining_version == null);
    try testing.expectEqual(@as(u32, 0), status.active_in_flight);
    try testing.expectEqual(@as(u32, 0), status.draining_in_flight);
}

test "AtomicRouter - initialization and basic operations" {
    var atomic = try AtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    // Should start with empty route table
    try testing.expectEqual(@as(usize, 0), atomic.getRouteCount());
}

test "RouterLifecycle - reload flow" {
    var atomic = try AtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    var lifecycle = RouterLifecycle.init(testing.allocator, &atomic);
    defer lifecycle.deinit();

    // Should not be in reload state initially
    try testing.expect(!lifecycle.isReloadInProgress());

    const new_router = try testing.allocator.create(Router);
    new_router.* = try Router.init(testing.allocator);

    try lifecycle.beginReload(new_router);
    try testing.expect(lifecycle.isReloadInProgress());

    lifecycle.completeReload();
    try testing.expect(!lifecycle.isReloadInProgress());
}

test "AtomicRouter - route addition and matching" {
    var atomic = try AtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    // Add a test route
    const spec = types.RouteSpec{ .steps = &.{} };
    try atomic.addRoute(.GET, "/test", spec);

    try testing.expectEqual(@as(usize, 1), atomic.getRouteCount());

    // Test route matching
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const match = try atomic.match(.GET, "/test", arena.allocator());
    try testing.expect(match != null);
}

test "AtomicRouter - atomic swap operation" {
    var atomic = try AtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    // Add route to initial router
    const spec1 = types.RouteSpec{ .steps = &.{} };
    try atomic.addRoute(.GET, "/old", spec1);
    try testing.expectEqual(@as(usize, 1), atomic.getRouteCount());

    // Create new router with different route
    var new_router = try testing.allocator.create(Router);
    errdefer testing.allocator.destroy(new_router);
    new_router.* = try Router.init(testing.allocator);
    errdefer new_router.deinit();

    const spec2 = types.RouteSpec{ .steps = &.{} };
    try new_router.addRoute(.GET, "/new", spec2);

    // Perform atomic swap
    const old_router = atomic.swap(new_router);
    defer {
        old_router.deinit();
        testing.allocator.destroy(old_router);
    }

    // New router should be active
    try testing.expectEqual(@as(usize, 1), atomic.getRouteCount());

    // Verify new route is matched and old route is gone
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const match_new = try atomic.match(.GET, "/new", arena.allocator());
    try testing.expect(match_new != null);

    const match_old = try atomic.match(.GET, "/old", arena.allocator());
    try testing.expect(match_old == null);
}

test "Multi-process architecture - component integration" {
    const io = runtime_io.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    // Validate that all components can coexist cleanly with zero leaks
    var manager = VersionManager.init(testing.allocator);
    defer manager.deinit();

    var atomic = try AtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    var lifecycle = RouterLifecycle.init(testing.allocator, &atomic);
    defer lifecycle.deinit();

    var watcher = try FileWatcher.init(testing.allocator, tmp_path);
    defer watcher.deinit();

    try testing.expectEqual(@as(usize, 0), atomic.getRouteCount());
    try testing.expect(!lifecycle.isReloadInProgress());
    try testing.expect(manager.active == null);
}
