// tests/unit_suite.zig
// Consolidated Zerver unit test runner.
// Compiles `zerver` once and executes all unit test modules together for fast, deterministic CI runs.
test {
    _ = @import("reqtest_runner.zig");
    _ = @import("unit_tests.zig");
    _ = @import("hot_reload_smoke_test.zig");
    _ = @import("html_renderer_tests.zig");
    _ = @import("unit/util_helpers_test.zig");
    _ = @import("unit/root_test.zig");
    _ = @import("unit/circuit_breaker_test.zig");
    _ = @import("unit/core_core_test.zig");
    _ = @import("unit/ctx_test.zig");
    _ = @import("unit/reqtest_test.zig");
    _ = @import("unit/http_status_test.zig");
    _ = @import("unit/router_test.zig");
    _ = @import("unit/sql_ast_test.zig");
    _ = @import("unit/sql_builder_renderer_test.zig");
    _ = @import("unit/sql_db_driver_test.zig");
    _ = @import("unit/sql_modules_test.zig");
    _ = @import("unit/types_test.zig");
    _ = @import("unit/error_renderer_test.zig");
    _ = @import("unit/continuation_tests.zig");
}
