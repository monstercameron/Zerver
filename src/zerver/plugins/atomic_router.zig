// src/zerver/plugins/atomic_router.zig
/// Atomic router swap for zero-downtime hot reload
/// Provides lock-free reads with atomic pointer swap

const std = @import("std");
const runtime_io = @import("../runtime/io.zig");
const slog = @import("../observability/slog.zig");
const router_mod = @import("../routes/router.zig");
const route_types = @import("../routes/types.zig");

/// Generic atomic router over handler type - breaks circular dependency
/// HandlerType can be RouteSpec (business logic) or any other type
pub fn AtomicRouter(comptime HandlerType: type) type {
    const RouterImpl = router_mod.Router(HandlerType);
    const RouteMatch = RouterImpl.RouteMatch;

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        current: std.atomic.Value(?*RouterImpl),
        mutex: runtime_io.Mutex, // Only for swaps, not reads

        pub fn init(allocator: std.mem.Allocator) !Self {
            const router = try allocator.create(RouterImpl);
            router.* = try RouterImpl.init(allocator);

        return .{
            .allocator = allocator,
            .current = std.atomic.Value(?*RouterImpl).init(router),
            .mutex = .{},
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.current.load(.acquire)) |router| {
            router.deinit();
            self.allocator.destroy(router);
        }
    }

    /// Get the current router for read-only operations (lock-free)
    /// IMPORTANT: Do not hold onto this pointer across atomic swaps!
    /// Only safe for immediate use within a single request context.
    fn getCurrent(self: *const Self) *RouterImpl {
        const router = self.current.load(.acquire) orelse unreachable;
        return router;
    }

    /// Add a route to the current router (requires lock)
    pub fn addRoute(
        self: *Self,
        method: route_types.Method,
        path: []const u8,
        handler: HandlerType,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const router = self.getCurrent();
        try router.addRoute(method, path, handler);
    }

    /// Match a request against current routes (lock-free read)
    pub fn match(
        self: *const Self,
        method: route_types.Method,
        path: []const u8,
        arena: std.mem.Allocator,
    ) !?RouteMatch {
        const router = self.getCurrent();
        return try router.match(method, path, arena);
    }

    /// Get allowed methods for a path (lock-free read)
    pub fn getAllowedMethods(
        self: *const Self,
        path: []const u8,
        arena: std.mem.Allocator,
    ) ![]const u8 {
        const router = self.getCurrent();
        return try router.getAllowedMethods(path, arena);
    }

    /// Clone the current router for building a new route table
    pub fn clone(self: *Self) !*RouterImpl {
        self.mutex.lock();
        defer self.mutex.unlock();

        const old_router = self.getCurrent();
        const new_router = try self.allocator.create(RouterImpl);
        errdefer self.allocator.destroy(new_router);

        new_router.* = try RouterImpl.init(self.allocator);
        errdefer new_router.deinit();

        // Copy all routes from old router to new router
        for (&old_router.method_routes) |*bucket| {
            for (bucket.items) |route| {
                const path = try self.reconstructPath(route);
                defer self.allocator.free(path);
                try new_router.addRoute(route.method, path, route.handler);
            }
        }

        return new_router;
    }

    /// Atomically swap in a new router
    /// The old router is returned for cleanup after draining
    pub fn swap(self: *Self, new_router: *RouterImpl) *RouterImpl {
        self.mutex.lock();
        defer self.mutex.unlock();

        const old_router = self.current.swap(new_router, .acq_rel) orelse unreachable;

        slog.info("Router swapped", &.{
            slog.Attr.int("old_routes", @intCast(old_router.routeCount())),
            slog.Attr.int("new_routes", @intCast(new_router.routeCount())),
        });

        return old_router;
    }

    /// Replace all routes with a new set (convenience method)
    /// Returns old router for cleanup after draining
    pub fn replaceRoutes(self: *Self) !*RouterImpl {
        const new_router = try self.allocator.create(RouterImpl);
        new_router.* = try RouterImpl.init(self.allocator);

        return self.swap(new_router);
    }

    /// Build a new router from scratch and swap it in
    /// Used during DLL reload - returns old router for draining
    pub fn rebuild(
        self: *Self,
        comptime buildFn: fn (router: *RouterImpl) anyerror!void,
    ) !*RouterImpl {
        const new_router = try self.allocator.create(RouterImpl);
        errdefer self.allocator.destroy(new_router);

        new_router.* = try RouterImpl.init(self.allocator);
        errdefer new_router.deinit();

        // Build routes using provided function
        try buildFn(new_router);

        // Atomic swap
        return self.swap(new_router);
    }

    /// Reconstruct path string from compiled route (for cloning)
    fn reconstructPath(self: *Self, route: RouterImpl.CompiledRoute) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);

        for (route.pattern.segments) |segment| {
            try buf.append(self.allocator, '/');
            switch (segment) {
                .literal => |lit| try buf.appendSlice(self.allocator, lit),
                .param => |name| {
                    try buf.append(self.allocator, ':');
                    try buf.appendSlice(self.allocator, name);
                },
                .wildcard => |name| {
                    try buf.append(self.allocator, '*');
                    try buf.appendSlice(self.allocator, name);
                },
            }
        }

        return try buf.toOwnedSlice(self.allocator);
    }

    /// Get current route count (for monitoring)
    pub fn getRouteCount(self: *const Self) usize {
        const router = self.getCurrent();
        return router.routeCount();
    }
};
}

/// Router lifecycle manager for hot reload
/// Coordinates router swaps with DLL version lifecycle
pub fn RouterLifecycle(comptime HandlerType: type) type {
    const AtomicRouterImpl = AtomicRouter(HandlerType);
    const RouterImpl = router_mod.Router(HandlerType);

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        atomic_router: *AtomicRouterImpl,
        draining_router: ?*RouterImpl,
        mutex: runtime_io.Mutex,

        pub fn init(allocator: std.mem.Allocator, atomic_router: *AtomicRouterImpl) Self {
            return .{
                .allocator = allocator,
                .atomic_router = atomic_router,
                .draining_router = null,
                .mutex = .{},
            };
        }

    pub fn deinit(self: *Self) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.draining_router) |router| {
            router.deinit();
            self.allocator.destroy(router);
            self.draining_router = null;
        }
    }

    /// Begin hot reload: swap in new router, return old for draining
    pub fn beginReload(self: *Self, new_router: *RouterImpl) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        // Clean up any previous draining router
        if (self.draining_router) |old_draining| {
            slog.warn("Replacing still-draining router", &.{
                slog.Attr.int("routes", @intCast(old_draining.routeCount())),
            });
            old_draining.deinit();
            self.allocator.destroy(old_draining);
        }

        // Swap and save old router for draining
        self.draining_router = self.atomic_router.swap(new_router);

        slog.info("Hot reload began", &.{
            slog.Attr.int("active_routes", @intCast(new_router.routeCount())),
            slog.Attr.int("draining_routes", @intCast(self.draining_router.?.routeCount())),
        });
    }

    /// Complete hot reload: cleanup draining router once version is retired
    pub fn completeReload(self: *Self) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.draining_router) |router| {
            router.deinit();
            self.allocator.destroy(router);
            self.draining_router = null;

            slog.info("Hot reload completed", &.{});
        }
    }

    /// Check if a reload is in progress
    pub fn isReloadInProgress(self: *Self) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.draining_router != null;
    }
};
}

// ============================================================================
// Tests
// ============================================================================

test "AtomicRouter - basic init and deinit" {
    const testing = std.testing;

    // Use a simple test handler type (just an integer)
    const TestAtomicRouter = AtomicRouter(u32);
    var atomic = try TestAtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    try testing.expect(atomic.getRouteCount() == 0);
}

test "AtomicRouter - add route and match" {
    const testing = std.testing;

    const TestAtomicRouter = AtomicRouter(u32);
    var atomic = try TestAtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    const handler: u32 = 42;
    try atomic.addRoute(.GET, "/test", handler);

    try testing.expect(atomic.getRouteCount() == 1);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const match = try atomic.match(.GET, "/test", arena.allocator());
    try testing.expect(match != null);
    try testing.expect(match.?.handler == 42);
}

test "AtomicRouter - swap operation" {
    const testing = std.testing;

    const TestAtomicRouter = AtomicRouter(u32);
    const TestRouter = router_mod.Router(u32);

    var atomic = try TestAtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    // Add route to initial router
    const handler1: u32 = 1;
    try atomic.addRoute(.GET, "/old", handler1);
    try testing.expect(atomic.getRouteCount() == 1);

    // Create new router with different route
    var new_router = try testing.allocator.create(TestRouter);
    new_router.* = try TestRouter.init(testing.allocator);
    const handler2: u32 = 2;
    try new_router.addRoute(.GET, "/new", handler2);

    // Swap
    const old_router = atomic.swap(new_router);
    defer {
        old_router.deinit();
        testing.allocator.destroy(old_router);
    }

    // New router should be active
    try testing.expect(atomic.getRouteCount() == 1);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const match_new = try atomic.match(.GET, "/new", arena.allocator());
    try testing.expect(match_new != null);
    try testing.expect(match_new.?.handler == 2);
}

test "RouterLifecycle - reload flow" {
    const testing = std.testing;

    const TestAtomicRouter = AtomicRouter(u32);
    const TestRouter = router_mod.Router(u32);
    const TestLifecycle = RouterLifecycle(u32);

    var atomic = try TestAtomicRouter.init(testing.allocator);
    defer atomic.deinit();

    var lifecycle = TestLifecycle.init(testing.allocator, &atomic);
    defer lifecycle.deinit();

    try testing.expect(!lifecycle.isReloadInProgress());

    // Create new router for reload
    const new_router = try testing.allocator.create(TestRouter);
    new_router.* = try TestRouter.init(testing.allocator);

    try lifecycle.beginReload(new_router);
    try testing.expect(lifecycle.isReloadInProgress());

    lifecycle.completeReload();
    try testing.expect(!lifecycle.isReloadInProgress());
}
