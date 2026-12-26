// main.zig
/// Main entry point - orchestrates server startup and initialization
const std = @import("std");
const server_init = @import("src/zerver/bootstrap/init.zig");
const slog = @import("src/zerver/observability/slog.zig");
const termination = @import("src/zerver/runtime/termination.zig");
const runtime_io = @import("src/zerver/runtime/io.zig");
const http_effects = @import("src/zerver/runtime/reactor/http_effects.zig");
const effectors = @import("src/zerver/runtime/reactor/effectors.zig");

pub fn main(init: std.process.Init) !void {
    runtime_io.setGlobalIo(init.io);
    defer runtime_io.clearGlobalIo();
    defer http_effects.deinitSharedClient();
    defer effectors.deinitGlobalKvCache();

    try slog.setupDefaultLoggerWithFile("logs/server.log");
    defer slog.closeDefaultLoggerFile();
    slog.info("Logging configured", &.{
        slog.Attr.string("file", "logs/server.log"),
    });

    termination.installHandlers() catch |err| {
        slog.warn("Failed to install termination handlers", &.{
            slog.Attr.string("error", @errorName(err)),
        });
    };

    const allocator = init.gpa;

    // Initialize server with routes
    var init_bundle = try server_init.initializeServer(allocator);
    defer init_bundle.deinit(allocator);

    // Print demo information
    server_init.printDemoInfo(init_bundle.resources.configPtr());

    // Start listening and serving
    try init_bundle.server.listen();
}
