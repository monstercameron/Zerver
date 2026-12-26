// src/zerver/routes/router.zig
/// Router: O(segments) zero-alloc path matching with method bucketing,
/// pre-sorted priority order, and :param / *wildcard support.
///
/// Routes are bucketed by HTTP method and kept sorted on registration by:
///   1. literal_count descending
///   2. param_count ascending
///   3. declaration order ascending
/// The first matching route in a method bucket is therefore guaranteed to be
/// the highest-priority match, enabling immediate early exit.
const std = @import("std");
const route_types = @import("types.zig");
const slog = @import("../observability/slog.zig");

const method_bucket_count = @typeInfo(route_types.Method).@"enum".field_names.len;
const max_stack_params = 16;

/// A route pattern broken into segments.
pub const Pattern = struct {
    segments: []const Segment,
    literal_count: usize, // number of non-param segments (for sorting priority)
    param_names: []const []const u8, // declaration order of param names
};

/// A single segment in a route pattern.
pub const Segment = union(enum) {
    literal: []const u8,
    param: []const u8, // parameter name
    wildcard: []const u8, // greedy parameter name
};

/// Stack-friendly parameter capture pair used during zero-alloc matching.
pub const ParamPair = struct {
    name: []const u8,
    value: []const u8,
};

/// Zero-alloc in-place path segment scanner (skips empty segments between '/').
const SegmentIter = struct {
    path: []const u8,
    pos: usize = 0,

    inline fn next(self: *SegmentIter) ?[]const u8 {
        const p = self.path;
        var i = self.pos;
        while (i < p.len and p[i] == '/') : (i += 1) {}
        if (i >= p.len) {
            self.pos = p.len;
            return null;
        }
        const start = i;
        while (i < p.len and p[i] != '/') : (i += 1) {}
        self.pos = i;
        return p[start..i];
    }

    inline fn restRaw(self: *SegmentIter) []const u8 {
        const p = self.path;
        var i = self.pos;
        while (i < p.len and p[i] == '/') : (i += 1) {}
        self.pos = p.len;
        return p[i..];
    }
};

/// Generic Router over handler type - breaks circular dependency.
/// HandlerType can be RouteSpec (business logic) or any other type (e.g., DLL function pointer).
pub fn Router(comptime HandlerType: type) type {
    return struct {
        const Self = @This();

        /// A compiled route pattern with segments.
        pub const CompiledRoute = struct {
            method: route_types.Method,
            pattern: Pattern,
            handler: HandlerType,
            order: usize,
        };

        /// RouteMatch represents a successful match with extracted params.
        pub const RouteMatch = struct {
            handler: HandlerType,
            params: std.StringHashMap([]const u8), // param_name -> path_segment_value
        };

        /// Route information for introspection.
        pub const RouteInfo = struct {
            method: []const u8,
            path: []const u8,
        };

        allocator: std.mem.Allocator,
        method_routes: [method_bucket_count]std.ArrayList(CompiledRoute),
        next_order: usize,

        pub fn init(allocator: std.mem.Allocator) !Self {
            var buckets: [method_bucket_count]std.ArrayList(CompiledRoute) = undefined;
            for (&buckets) |*b| {
                b.* = .empty;
            }
            return .{
                .allocator = allocator,
                .method_routes = buckets,
                .next_order = 0,
            };
        }

        pub fn deinit(self: *Self) void {
            for (&self.method_routes) |*bucket| {
                for (bucket.items) |route| {
                    for (route.pattern.segments) |seg| {
                        switch (seg) {
                            .literal => |lit| self.allocator.free(lit),
                            .param => |param| self.allocator.free(param),
                            .wildcard => |param| self.allocator.free(param),
                        }
                    }
                    self.allocator.free(route.pattern.segments);
                    self.allocator.free(route.pattern.param_names);
                }
                bucket.deinit(self.allocator);
            }
        }

        inline fn bucketIndex(method: route_types.Method) usize {
            return @intCast(@backingInt(method));
        }

        /// Add a route: method + path pattern -> handler.
        /// Keeps the method bucket sorted by priority (literal_count desc, param_count asc, order asc).
        pub fn addRoute(
            self: *Self,
            method: route_types.Method,
            path: []const u8,
            handler: HandlerType,
        ) !void {
            const pattern = try self.compilePattern(path);
            const bucket = &self.method_routes[bucketIndex(method)];

            const new_route = CompiledRoute{
                .method = method,
                .pattern = pattern,
                .handler = handler,
                .order = self.next_order,
            };
            self.next_order += 1;

            // Insert at sorted position to maintain priority invariant.
            var insert_idx: usize = bucket.items.len;
            for (bucket.items, 0..) |existing, i| {
                if (compareRoutes({}, new_route, existing)) {
                    insert_idx = i;
                    break;
                }
            }
            try bucket.insert(self.allocator, insert_idx, new_route);
        }

        /// Zero-allocation route match helper for fast path checks and Allow header synthesis.
        /// Stores up to 16 captured parameter slices in `out_params` when provided.
        pub fn matchNoAlloc(
            self: *const Self,
            method: route_types.Method,
            path: []const u8,
            out_params: ?*[max_stack_params]ParamPair,
            out_count: ?*usize,
        ) ?HandlerType {
            const bucket = &self.method_routes[bucketIndex(method)];
            var stack_params: [max_stack_params]ParamPair = undefined;
            const target = out_params orelse &stack_params;

            for (bucket.items) |*route| {
                var param_count: usize = 0;
                if (matchCompiledNoAlloc(route, path, target, &param_count)) {
                    if (out_count) |cnt| cnt.* = param_count;
                    return route.handler;
                }
            }
            if (out_count) |cnt| cnt.* = 0;
            return null;
        }

        /// Match a request (method + path) against registered routes.
        /// Uses zero-alloc in-place segment scanning and a stack param buffer;
        /// allocates `RouteMatch.params` entries only after a route wins.
        pub fn match(
            self: *Self,
            method: route_types.Method,
            path: []const u8,
            arena: std.mem.Allocator,
        ) !?RouteMatch {
            const bucket = &self.method_routes[bucketIndex(method)];
            var stack_params: [max_stack_params]ParamPair = undefined;

            for (bucket.items) |*route| {
                var param_count: usize = 0;
                var overflow = false;
                if (!matchCompiled(route, path, &stack_params, &param_count, &overflow)) {
                    continue;
                }

                var params = std.StringHashMap([]const u8).init(arena);
                if (overflow) {
                    errdefer params.deinit();
                    try populateParamsFromMatch(route, path, &params, arena);
                } else if (param_count > 0) {
                    errdefer params.deinit();
                    try params.ensureTotalCapacity(@intCast(param_count));
                    for (stack_params[0..param_count]) |pair| {
                        const value = if (needsWildcardNormalize(pair.value))
                            try normalizeWildcard(arena, pair.value)
                        else
                            pair.value;
                        params.putAssumeCapacity(pair.name, value);
                    }
                }

                return RouteMatch{
                    .handler = route.handler,
                    .params = params,
                };
            }

            return null;
        }

        /// Get allowed methods for a given path (RFC 9110 Section 9.3.7).
        /// Uses `matchNoAlloc` so 404/405/OPTIONS checks allocate zero HashMaps.
        pub fn getAllowedMethods(self: *Self, path: []const u8, arena: std.mem.Allocator) ![]const u8 {
            var allowed = try std.ArrayList(u8).initCapacity(arena, 64);

            const methods = [_]route_types.Method{ .GET, .HEAD, .POST, .PUT, .DELETE, .PATCH, .OPTIONS };
            for (methods) |method| {
                var found = self.matchNoAlloc(method, path, null, null) != null;
                if (!found and method == .HEAD) {
                    found = self.matchNoAlloc(.GET, path, null, null) != null;
                }

                if (found) {
                    if (allowed.items.len > 0) try allowed.appendSlice(arena, ", ");
                    try allowed.appendSlice(arena, methodToName(method));
                }
            }

            if (allowed.items.len == 0) {
                try allowed.appendSlice(arena, "OPTIONS");
            } else if (!std.mem.containsAtLeast(u8, allowed.items, 1, "OPTIONS")) {
                try allowed.appendSlice(arena, ", OPTIONS");
            }

            return allowed.items;
        }

        /// Total number of registered routes across all HTTP methods.
        pub fn routeCount(self: *const Self) usize {
            var total: usize = 0;
            for (&self.method_routes) |*bucket| {
                total += bucket.items.len;
            }
            return total;
        }

        /// Get all registered routes (for introspection/debugging).
        pub fn getAllRoutes(self: *Self, allocator: std.mem.Allocator) ![]RouteInfo {
            const total = self.routeCount();

            var result = try std.ArrayList(RouteInfo).initCapacity(allocator, total);
            errdefer result.deinit(allocator);

            for (&self.method_routes) |*bucket| {
                for (bucket.items) |route| {
                    const path = try self.reconstructPath(route.pattern, allocator);
                    try result.append(allocator, .{
                        .method = methodToName(route.method),
                        .path = path,
                    });
                }
            }

            return result.toOwnedSlice(allocator);
        }

        fn reconstructPath(_: *Self, pattern: Pattern, allocator: std.mem.Allocator) ![]const u8 {
            var result = try std.ArrayList(u8).initCapacity(allocator, 128);
            errdefer result.deinit(allocator);

            try result.append(allocator, '/');
            for (pattern.segments, 0..) |segment, i| {
                if (i > 0) try result.append(allocator, '/');
                switch (segment) {
                    .literal => |lit| try result.appendSlice(allocator, lit),
                    .param => |param| {
                        try result.append(allocator, ':');
                        try result.appendSlice(allocator, param);
                    },
                    .wildcard => |param| {
                        try result.append(allocator, '*');
                        try result.appendSlice(allocator, param);
                    },
                }
            }

            return result.toOwnedSlice(allocator);
        }

        fn compilePattern(self: *Self, path: []const u8) !Pattern {
            var segments = try std.ArrayList(Segment).initCapacity(self.allocator, 16);
            defer segments.deinit(self.allocator);

            var param_names = try std.ArrayList([]const u8).initCapacity(self.allocator, 8);
            defer param_names.deinit(self.allocator);

            var literal_count: usize = 0;
            var wildcard_seen = false;
            var it = std.mem.splitScalar(u8, path, '/');
            while (it.next()) |seg| {
                if (seg.len == 0) continue;
                if (wildcard_seen) return error.InvalidRoutePattern;

                if (seg[0] == ':') {
                    const param_dup = try self.allocator.dupe(u8, seg[1..]);
                    try segments.append(self.allocator, .{ .param = param_dup });
                    try param_names.append(self.allocator, param_dup);
                } else if (seg[0] == '*') {
                    const param_name = seg[1..];
                    if (param_name.len == 0) return error.InvalidRoutePattern;
                    const param_dup = try self.allocator.dupe(u8, param_name);
                    try segments.append(self.allocator, .{ .wildcard = param_dup });
                    try param_names.append(self.allocator, param_dup);
                    wildcard_seen = true;
                } else {
                    const lit_dup = try self.allocator.dupe(u8, seg);
                    try segments.append(self.allocator, .{ .literal = lit_dup });
                    literal_count += 1;
                }
            }

            const segments_copy = try self.allocator.dupe(Segment, segments.items);
            const param_names_copy = try self.allocator.dupe([]const u8, param_names.items);

            return Pattern{
                .segments = segments_copy,
                .literal_count = literal_count,
                .param_names = param_names_copy,
            };
        }

        fn matchCompiledNoAlloc(
            route: *const CompiledRoute,
            path: []const u8,
            out_params: *[max_stack_params]ParamPair,
            out_count: *usize,
        ) bool {
            var overflow = false;
            return matchCompiled(route, path, out_params, out_count, &overflow);
        }

        fn matchCompiled(
            route: *const CompiledRoute,
            path: []const u8,
            out_params: *[max_stack_params]ParamPair,
            out_count: *usize,
            overflow: *bool,
        ) bool {
            var iter = SegmentIter{ .path = path };
            var count: usize = 0;
            const segs = route.pattern.segments;

            for (segs, 0..) |segment, seg_index| {
                switch (segment) {
                    .literal => |lit| {
                        const actual = iter.next() orelse return false;
                        if (!std.mem.eql(u8, lit, actual)) return false;
                    },
                    .param => |param_name| {
                        const actual = iter.next() orelse return false;
                        if (count < max_stack_params) {
                            out_params[count] = .{ .name = param_name, .value = actual };
                        } else {
                            overflow.* = true;
                        }
                        count += 1;
                    },
                    .wildcard => |param_name| {
                        if (seg_index != segs.len - 1) return false;
                        const rest = iter.restRaw();
                        if (count < max_stack_params) {
                            out_params[count] = .{ .name = param_name, .value = rest };
                        } else {
                            overflow.* = true;
                        }
                        count += 1;
                        out_count.* = count;
                        return true;
                    },
                }
            }

            // Ensure no unmatched trailing segments remain in path.
            if (iter.next() != null) return false;
            out_count.* = count;
            return true;
        }

        fn populateParamsFromMatch(
            route: *const CompiledRoute,
            path: []const u8,
            params: *std.StringHashMap([]const u8),
            arena: std.mem.Allocator,
        ) !void {
            var iter = SegmentIter{ .path = path };
            for (route.pattern.segments) |segment| {
                switch (segment) {
                    .literal => {
                        _ = iter.next();
                    },
                    .param => |param_name| {
                        const actual = iter.next().?;
                        try params.put(param_name, actual);
                    },
                    .wildcard => |param_name| {
                        const rest = iter.restRaw();
                        const value = if (needsWildcardNormalize(rest))
                            try normalizeWildcard(arena, rest)
                        else
                            rest;
                        try params.put(param_name, value);
                        return;
                    },
                }
            }
        }

        inline fn needsWildcardNormalize(rest: []const u8) bool {
            if (rest.len == 0) return false;
            if (rest[rest.len - 1] == '/') return true;
            return std.mem.indexOf(u8, rest, "//") != null;
        }

        fn normalizeWildcard(arena: std.mem.Allocator, rest: []const u8) ![]const u8 {
            var buf = try std.ArrayList(u8).initCapacity(arena, rest.len);
            var it = std.mem.splitScalar(u8, rest, '/');
            var first = true;
            while (it.next()) |seg| {
                if (seg.len == 0) continue;
                if (!first) buf.appendAssumeCapacity('/');
                first = false;
                buf.appendSliceAssumeCapacity(seg);
            }
            return buf.items;
        }

        fn compareRoutes(_: void, a: CompiledRoute, b: CompiledRoute) bool {
            if (a.pattern.literal_count != b.pattern.literal_count) {
                return a.pattern.literal_count > b.pattern.literal_count;
            }
            const a_params = a.pattern.segments.len - a.pattern.literal_count;
            const b_params = b.pattern.segments.len - b.pattern.literal_count;
            if (a_params != b_params) {
                return a_params < b_params;
            }
            return a.order < b.order;
        }

        fn methodToName(method: route_types.Method) []const u8 {
            return switch (method) {
                .GET => "GET",
                .HEAD => "HEAD",
                .POST => "POST",
                .PUT => "PUT",
                .DELETE => "DELETE",
                .PATCH => "PATCH",
                .OPTIONS => "OPTIONS",
                .TRACE => "TRACE",
                .CONNECT => "CONNECT",
            };
        }
    };
}

/// Tests for generic Router using core types.RouteSpec
pub fn testRouter() !void {
    const core_types = @import("../core/types.zig");
    const TestRouter = Router(core_types.RouteSpec);

    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var router = try TestRouter.init(allocator);
    defer router.deinit();

    const spec1 = core_types.RouteSpec{ .steps = &.{} };
    const spec2 = core_types.RouteSpec{ .steps = &.{} };
    const spec3 = core_types.RouteSpec{ .steps = &.{} };

    try router.addRoute(.GET, "/todos", spec1);
    try router.addRoute(.GET, "/todos/:id", spec2);
    try router.addRoute(.GET, "/todos/:id/items/:item_id", spec3);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    if (try router.match(.GET, "/todos", arena.allocator())) |_| {
        slog.info("Router test: matched /todos", &.{});
    }

    if (try router.match(.GET, "/todos/123", arena.allocator())) |m| {
        slog.info("Router test: matched /todos/:id", &.{
            slog.Attr.string("id", m.params.get("id").?),
        });
    }

    if (try router.match(.GET, "/todos/123/items/456", arena.allocator())) |m| {
        slog.info("Router test: matched /todos/:id/items/:item_id", &.{
            slog.Attr.string("id", m.params.get("id").?),
            slog.Attr.string("item_id", m.params.get("item_id").?),
        });
    }

    if (try router.match(.GET, "/unknown", arena.allocator())) |_| {
        slog.err("Router test: unexpectedly matched /unknown", &.{});
    } else {
        slog.info("Router test: correctly rejected /unknown", &.{});
    }

    slog.info("Router tests completed successfully", &.{});
}
