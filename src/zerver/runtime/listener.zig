// src/zerver/runtime/listener.zig
/// Thin compatibility wrapper around `Server.listen()`.
///
/// The single authoritative concurrent HTTP/1.1 listener implementation lives
/// in `src/zerver/impure/server.zig`.
const std = @import("std");
const root = @import("../root.zig");

/// Listen for incoming connections and serve HTTP requests using `srv`'s
/// bounded concurrent worker pool.
pub fn listenAndServe(
    srv: *root.Server,
    allocator: std.mem.Allocator,
) !void {
    _ = allocator;
    return srv.listen();
}
