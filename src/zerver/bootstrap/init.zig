// src/zerver/bootstrap/init.zig
/// Server initialization and route setup.
///
/// Wires real health, info, and SQLite-backed KV demo routes using `zerver.step`
/// and the real reactor effect dispatcher (`db_effects` / `http_effects`).
const std = @import("std");
const root = @import("../root.zig");
const slog = @import("../observability/slog.zig");
const runtime_config = @import("../runtime/config.zig");
const runtime_resources = @import("../runtime/resources.zig");
const runtime_global = @import("../runtime/global.zig");
const helpers = @import("helpers.zig");
const effectors = @import("../runtime/reactor/effectors.zig");
const db_effects = @import("../runtime/reactor/db_effects.zig");
const http_effects = @import("../runtime/reactor/http_effects.zig");

const kv_result_token: u32 = 1;

const json_content_type = [_]root.types.Header{
    .{ .name = "Content-Type", .value = "application/json" },
};

/// Default JSON error handler for unhandled pipeline errors.
fn defaultErrorHandler(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const err = ctx.lastError() orelse root.types.Error{
        .kind = root.ErrorCode.InternalServerError,
        .ctx = .{ .what = "server", .key = "internal_error" },
    };

    const body = try std.fmt.allocPrint(
        ctx.allocator,
        "{{\"error\":\"{s}\",\"domain\":\"{s}\",\"status\":{d}}}",
        .{ err.ctx.key, err.ctx.what, err.kind },
    );

    return root.done(.{
        .status = err.kind,
        .headers = &json_content_type,
        .body = .{ .complete = body },
    });
}

/// Fallback effect handler used when the libuv reactor is disabled.
/// Dispatches directly to the real handlers for all 19 `Effect` variants.
fn runtimeEffectHandler(effect: *const root.types.Effect, opts: root.types.EffectExecOptions) anyerror!root.types.EffectResult {
    _ = opts;
    var ctx = effectors.Context{
        .allocator = std.heap.smp_allocator,
        .loop = undefined,
        .jobs = undefined,
    };

    return switch (effect.*) {
        .db_get => |p| try db_effects.handleDbGet(&ctx, p),
        .db_put => |p| try db_effects.handleDbPut(&ctx, p),
        .db_del => |p| try db_effects.handleDbDel(&ctx, p),
        .db_scan => |p| try db_effects.handleDbScan(&ctx, p),
        .db_query => |p| try db_effects.handleDbQuery(&ctx, p),
        .http_get => |p| try http_effects.handleHttpGet(&ctx, p),
        .http_post => |p| try http_effects.handleHttpPost(&ctx, p),
        .http_put => |p| try http_effects.handleHttpPut(&ctx, p),
        .http_delete => |p| try http_effects.handleHttpDelete(&ctx, p),
        .http_patch => |p| try http_effects.handleHttpPatch(&ctx, p),
        .http_head => |p| try http_effects.handleHttpHead(&ctx, p),
        .http_options => |p| try http_effects.handleHttpOptions(&ctx, p),
        .http_trace => |p| try http_effects.handleHttpTrace(&ctx, p),
        .file_json_read => |p| try effectors.handleFileJsonRead(&ctx, p),
        .file_json_write => |p| try effectors.handleFileJsonWrite(&ctx, p),
        .compute_task => |p| try effectors.handleComputeTask(&ctx, p),
        .kv_cache_get => |p| try effectors.handleKvCacheGet(&ctx, p),
        .kv_cache_set => |p| try effectors.handleKvCacheSet(&ctx, p),
        .kv_cache_delete => |p| try effectors.handleKvCacheDelete(&ctx, p),
    };
}

/// Ensure the reactor dispatcher uses the real effect handlers.
fn registerReactorHandlers(resources: *runtime_resources.RuntimeResources) void {
    if (resources.reactorEffectDispatcher()) |dispatcher| {
        dispatcher.setDbGetHandler(db_effects.handleDbGet);
        dispatcher.setDbPutHandler(db_effects.handleDbPut);
        dispatcher.setDbDelHandler(db_effects.handleDbDel);
        dispatcher.setDbQueryHandler(db_effects.handleDbQuery);
        dispatcher.setDbScanHandler(db_effects.handleDbScan);
        dispatcher.setHttpGetHandler(http_effects.handleHttpGet);
        dispatcher.setHttpPostHandler(http_effects.handleHttpPost);
        dispatcher.setHttpPutHandler(http_effects.handleHttpPut);
        dispatcher.setHttpDeleteHandler(http_effects.handleHttpDelete);
        dispatcher.setHttpPatchHandler(http_effects.handleHttpPatch);
        dispatcher.setHttpHeadHandler(http_effects.handleHttpHead);
        dispatcher.setHttpOptionsHandler(http_effects.handleHttpOptions);
        dispatcher.setHttpTraceHandler(http_effects.handleHttpTrace);
        dispatcher.setFileJsonReadHandler(effectors.handleFileJsonRead);
        dispatcher.setFileJsonWriteHandler(effectors.handleFileJsonWrite);
        dispatcher.setComputeTaskHandler(effectors.handleComputeTask);
        dispatcher.setKvCacheGetHandler(effectors.handleKvCacheGet);
        dispatcher.setKvCacheSetHandler(effectors.handleKvCacheSet);
        dispatcher.setKvCacheDeleteHandler(effectors.handleKvCacheDelete);
    }
}

// ============================================================================
// Built-in pure step handlers (health, info, KV demo backed by real SQLite)
// ============================================================================

fn healthStep(_: *root.CtxBase) anyerror!root.types.Decision {
    return root.done(.{
        .status = root.HttpStatus.ok,
        .headers = &json_content_type,
        .body = .{ .complete = "{\"status\":\"ok\"}" },
    });
}

fn infoStep(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const reactor_enabled = if (runtime_global.maybeGet()) |res| res.reactorEnabled() else false;
    const body = try std.fmt.allocPrint(
        ctx.allocator,
        "{{\"framework\":\"zerver\",\"zig\":\"0.17.1\",\"reactor_enabled\":{s}}}",
        .{if (reactor_enabled) "true" else "false"},
    );
    return root.done(.{
        .status = root.HttpStatus.ok,
        .headers = &json_content_type,
        .body = .{ .complete = body },
    });
}

fn kvGetStep(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const key = ctx.param("key") orelse {
        return root.fail(root.ErrorCode.BadRequest, "kv", "missing_key");
    };

    const effects = try ctx.allocator.alloc(root.types.Effect, 1);
    effects[0] = .{ .db_get = .{
        .key = key,
        .token = kv_result_token,
    } };

    return .{ .need = .{
        .effects = effects,
        .mode = .Sequential,
        .join = .all_required,
        .continuation = kvGetDone,
    } };
}

fn kvGetDone(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const key = ctx.param("key") orelse "";
    const value = (try ctx._get(kv_result_token, []const u8)) orelse {
        return root.fail(root.ErrorCode.NotFound, "kv", key);
    };

    const body = try std.fmt.allocPrint(
        ctx.allocator,
        "{{\"key\":\"{s}\",\"value\":\"{s}\"}}",
        .{ key, value },
    );
    return root.done(.{
        .status = root.HttpStatus.ok,
        .headers = &json_content_type,
        .body = .{ .complete = body },
    });
}

fn kvPutStep(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const key = ctx.param("key") orelse {
        return root.fail(root.ErrorCode.BadRequest, "kv", "missing_key");
    };

    const effects = try ctx.allocator.alloc(root.types.Effect, 1);
    effects[0] = .{ .db_put = .{
        .key = key,
        .value = ctx.body,
        .token = kv_result_token,
    } };

    return .{ .need = .{
        .effects = effects,
        .mode = .Sequential,
        .join = .all_required,
        .continuation = kvPutDone,
    } };
}

fn kvPutDone(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const key = ctx.param("key") orelse "";
    const body = try std.fmt.allocPrint(
        ctx.allocator,
        "{{\"status\":\"ok\",\"key\":\"{s}\"}}",
        .{key},
    );
    return root.done(.{
        .status = root.HttpStatus.ok,
        .headers = &json_content_type,
        .body = .{ .complete = body },
    });
}

fn kvDelStep(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const key = ctx.param("key") orelse {
        return root.fail(root.ErrorCode.BadRequest, "kv", "missing_key");
    };

    const effects = try ctx.allocator.alloc(root.types.Effect, 1);
    effects[0] = .{ .db_del = .{
        .key = key,
        .token = kv_result_token,
    } };

    return .{ .need = .{
        .effects = effects,
        .mode = .Sequential,
        .join = .all_required,
        .continuation = kvDelDone,
    } };
}

fn kvDelDone(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const key = ctx.param("key") orelse "";
    const body = try std.fmt.allocPrint(
        ctx.allocator,
        "{{\"status\":\"deleted\",\"key\":\"{s}\"}}",
        .{key},
    );
    return root.done(.{
        .status = root.HttpStatus.ok,
        .headers = &json_content_type,
        .body = .{ .complete = body },
    });
}

fn kvScanStep(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const prefix = ctx.queryParam("prefix") orelse "";

    const effects = try ctx.allocator.alloc(root.types.Effect, 1);
    effects[0] = .{ .db_scan = .{
        .prefix = prefix,
        .token = kv_result_token,
    } };

    return .{ .need = .{
        .effects = effects,
        .mode = .Sequential,
        .join = .all_required,
        .continuation = kvScanDone,
    } };
}

fn kvScanDone(ctx: *root.CtxBase) anyerror!root.types.Decision {
    const json_items = (try ctx._get(kv_result_token, []const u8)) orelse "[]";
    return root.done(.{
        .status = root.HttpStatus.ok,
        .headers = &json_content_type,
        .body = .{ .complete = json_items },
    });
}

pub const Initialization = struct {
    server: root.Server,
    resources: *runtime_resources.RuntimeResources,
    otel_exporter: ?*root.otel.OtelExporter = null,

    pub fn deinit(self: *Initialization, allocator: std.mem.Allocator) void {
        self.server.deinit();
        self.resources.deinit();
        allocator.destroy(self.resources);
        if (self.otel_exporter) |exporter| {
            exporter.deinit();
            allocator.destroy(exporter);
        }
        runtime_global.clear();
    }
};

/// Initialize and configure the server.
pub fn initializeServer(allocator: std.mem.Allocator) !Initialization {
    var app_config = try runtime_config.load(allocator, "config.json");
    const server_host = app_config.server.host;
    const server_port = app_config.server.port;
    const server_ip = try helpers.parseIpv4Host(server_host);

    slog.info("Zerver Server Starting", &[_]slog.Attr{
        slog.Attr.string("version", "0.17.1"),
        slog.Attr.string("host", server_host),
        slog.Attr.int("port", @as(i64, @intCast(server_port))),
    });

    const reactor_cfg = app_config.reactor;
    slog.info("reactor_config", &[_]slog.Attr{
        slog.Attr.bool("enabled", reactor_cfg.enabled),
        slog.Attr.uint("continuation_workers", reactor_cfg.continuation_pool.size),
        slog.Attr.uint("continuation_queue", reactor_cfg.continuation_pool.queue_capacity),
        slog.Attr.uint("effector_workers", reactor_cfg.effector_pool.size),
        slog.Attr.uint("effector_queue", reactor_cfg.effector_pool.queue_capacity),
        slog.Attr.string("compute_kind", @tagName(reactor_cfg.compute_pool.kind)),
        slog.Attr.uint("compute_workers", reactor_cfg.compute_pool.size),
        slog.Attr.uint("compute_queue", reactor_cfg.compute_pool.queue_capacity),
    });

    if (app_config.observability.otlp_endpoint.len == 0) {
        if (try helpers.detectTempoEndpoint(allocator, &app_config.observability)) |detected_endpoint| {
            slog.info("tempo_auto_configured", &.{
                slog.Attr.string("endpoint", detected_endpoint),
            });
            app_config.observability.otlp_endpoint = detected_endpoint;
        } else {
            slog.debug("tempo_autodetect_skipped", &.{});
        }
    }

    var resources = runtime_resources.create(allocator, app_config) catch |err| {
        app_config.deinit(allocator);
        return err;
    };
    errdefer {
        runtime_global.clear();
        resources.deinit();
        allocator.destroy(resources);
    }
    // app_config ownership transferred to runtime resources
    runtime_global.set(resources);

    // Register real DB & HTTP effect handlers with the reactor dispatcher
    registerReactorHandlers(resources);

    var config = root.Config{
        .addr = .{
            .ip = server_ip,
            .port = server_port,
        },
        .on_error = defaultErrorHandler,
    };

    var otel_exporter: ?*root.otel.OtelExporter = null;
    const observability = resources.configPtr().observability;
    if (observability.otlp_endpoint.len != 0) {
        var header_storage: ?[]root.otel.Header = null;
        var header_slice: []const root.otel.Header = &.{};
        if (observability.otlp_headers.len != 0) {
            const parsed = try root.otel.parseHeaderList(allocator, observability.otlp_headers);
            header_storage = parsed;
            header_slice = parsed;
        }
        defer if (header_storage) |storage| root.otel.freeHeaderList(allocator, storage);

        const otel_config = root.otel.OtelConfig{
            .endpoint = observability.otlp_endpoint,
            .service_name = observability.service_name,
            .service_version = observability.service_version,
            .environment = observability.environment,
            .headers = header_slice,
            .instrumentation_scope_name = observability.scope_name,
            .instrumentation_scope_version = observability.scope_version,
        };

        otel_exporter = blk: {
            const exporter = root.otel.OtelExporter.create(allocator, otel_config) catch |err| {
                slog.warn("otel_exporter_init_failed", &.{
                    slog.Attr.string("error", @errorName(err)),
                    slog.Attr.string("endpoint", observability.otlp_endpoint),
                });
                break :blk null;
            };
            break :blk exporter;
        };

        if (otel_exporter) |exporter| {
            config.telemetry.subscriber = exporter.subscriber();
        }
    }

    var srv = try root.Server.init(allocator, config, runtimeEffectHandler);

    // Register built-in health, info, and SQLite KV demo routes
    try srv.addRoute(.GET, "/health", .{
        .steps = &.{root.step("health", healthStep)},
    });
    try srv.addRoute(.GET, "/info", .{
        .steps = &.{root.step("info", infoStep)},
    });
    try srv.addRoute(.GET, "/kv", .{
        .steps = &.{root.step("kv_scan", kvScanStep)},
    });
    try srv.addRoute(.GET, "/kv/:key", .{
        .steps = &.{root.step("kv_get", kvGetStep)},
    });
    try srv.addRoute(.PUT, "/kv/:key", .{
        .steps = &.{root.step("kv_put", kvPutStep)},
    });
    try srv.addRoute(.DELETE, "/kv/:key", .{
        .steps = &.{root.step("kv_del", kvDelStep)},
    });

    // Print available routes
    printRoutes(&srv, allocator) catch |err| {
        slog.err("failed to print routes", &.{
            slog.Attr.string("error", @errorName(err)),
        });
    };

    return Initialization{
        .server = srv,
        .resources = resources,
        .otel_exporter = otel_exporter,
    };
}

/// Print available routes for documentation.
fn printRoutes(srv: *root.Server, allocator: std.mem.Allocator) !void {
    const routes = try srv.getAllRoutes(allocator);
    defer {
        for (routes) |route| {
            allocator.free(route.path);
        }
        allocator.free(routes);
    }

    slog.info("Routes registered", &.{
        slog.Attr.uint("count", @as(u64, @intCast(routes.len))),
    });

    for (routes) |route| {
        slog.info("route", &.{
            slog.Attr.string("method", route.method),
            slog.Attr.string("path", route.path),
        });
    }
}

/// Print server startup summary information.
pub fn printDemoInfo(app_config: *const runtime_config.AppConfig) void {
    slog.info("Server ready for HTTP requests", &[_]slog.Attr{
        slog.Attr.string("host", app_config.server.host),
        slog.Attr.int("port", @as(i64, @intCast(app_config.server.port))),
        slog.Attr.string("status", "running"),
    });

    slog.info("Built-in routes active", &[_]slog.Attr{
        slog.Attr.string("routes", "GET /health, GET /info, GET /kv, GET /kv/:key, PUT /kv/:key, DELETE /kv/:key"),
    });
}
// Covered by unit test: tests/unit/bootstrap_init_test.zig
