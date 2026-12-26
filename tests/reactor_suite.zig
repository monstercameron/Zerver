// tests/reactor_suite.zig
// Consolidated Zerver reactor unit test runner.
test {
    _ = @import("unit/reactor_join.zig");
    _ = @import("unit/reactor_job_system.zig");
    _ = @import("unit/reactor_effectors.zig");
    _ = @import("unit/libuv_unit_test.zig");
    _ = @import("unit/reactor_saga.zig");
    _ = @import("unit/reactor_task_system.zig");
}
