// src/zerver/runtime/reactor/saga.zig
const std = @import("std");
const types = @import("../../core/types.zig");

/// Errors produced when recording saga compensation entries.
/// `Unimplemented` is retained for API compatibility with existing callers/tests.
pub const SagaError = error{
    Unimplemented,
    OutOfMemory,
};

/// In-memory LIFO log of compensating actions for saga-style rollback.
/// Compensations are recorded in forward execution order and popped in reverse (LIFO) order.
pub const SagaLog = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(types.Compensation),

    pub fn init(allocator: std.mem.Allocator) SagaLog {
        return .{
            .allocator = allocator,
            .entries = .empty,
        };
    }

    pub fn deinit(self: *SagaLog) void {
        self.entries.deinit(self.allocator);
        self.entries = .empty;
    }

    pub fn record(self: *SagaLog, compensation: types.Compensation) SagaError!void {
        self.entries.append(self.allocator, compensation) catch return SagaError.OutOfMemory;
    }

    pub fn pop(self: *SagaLog) ?types.Compensation {
        return self.entries.pop();
    }

    pub fn len(self: *const SagaLog) usize {
        return self.entries.items.len;
    }

    pub fn clear(self: *SagaLog) void {
        self.entries.clearRetainingCapacity();
    }
};

// Covered by unit test: tests/unit/reactor_saga.zig
