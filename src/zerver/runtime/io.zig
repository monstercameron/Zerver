// src/zerver/runtime/io.zig
/// Centralized Zig 0.17 `std.Io` bridge for Zerver's impure runtime.
///
/// Design principle (Zerver thesis):
/// - Pure step code NEVER receives `std.Io` directly and cannot perform ambient I/O.
/// - Impure runtime components (Server, Executor, Reactor, OtelExporter, slog,
///   Zingest, Zupervisor) access `std.Io` through this module or an injected `std.Io`.
const std = @import("std");
const builtin = @import("builtin");

const win_sync = if (builtin.os.tag == .windows) struct {
    const SRWLOCK = extern struct { ptr: ?*anyopaque = null };
    const CONDITION_VARIABLE = extern struct { ptr: ?*anyopaque = null };
    const DWORD = u32;
    const BOOL = i32;
    const INFINITE: DWORD = 0xFFFFFFFF;

    extern "kernel32" fn AcquireSRWLockExclusive(lock: *SRWLOCK) callconv(.winapi) void;
    extern "kernel32" fn TryAcquireSRWLockExclusive(lock: *SRWLOCK) callconv(.winapi) u8;
    extern "kernel32" fn ReleaseSRWLockExclusive(lock: *SRWLOCK) callconv(.winapi) void;
    extern "kernel32" fn SleepConditionVariableSRW(
        cond: *CONDITION_VARIABLE,
        lock: *SRWLOCK,
        dwMilliseconds: DWORD,
        flags: u32,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn WakeConditionVariable(cond: *CONDITION_VARIABLE) callconv(.winapi) void;
    extern "kernel32" fn WakeAllConditionVariable(cond: *CONDITION_VARIABLE) callconv(.winapi) void;
} else struct {};

var custom_io_present = std.atomic.Value(bool).init(false);
var custom_io_value: std.Io = undefined;

/// Register the process-level `std.Io` (typically `init.io` from `pub fn main(init: std.process.Init)`).
pub fn setGlobalIo(new_io: std.Io) void {
    custom_io_value = new_io;
    custom_io_present.store(true, .release);
}

/// Clear any previously registered process-level `std.Io` (falls back to default).
pub fn clearGlobalIo() void {
    custom_io_present.store(false, .release);
}

/// Return the active runtime `std.Io` instance.
/// Falls back to `std.Io.Threaded.global_single_threaded.io()` when no explicit `Io` was registered
/// (e.g. inside standalone unit tests or library consumers).
pub fn io() std.Io {
    if (custom_io_present.load(.acquire)) {
        return custom_io_value;
    }
    return std.Io.Threaded.global_single_threaded.io();
}

/// Current wall-clock timestamp in nanoseconds (Unix epoch).
pub fn nowNs() i128 {
    return std.Io.Timestamp.now(io(), .real).nanoseconds;
}

/// Current wall-clock timestamp in milliseconds (Unix epoch).
pub fn nowMs() i64 {
    return std.Io.Timestamp.now(io(), .real).toMilliseconds();
}

/// Current wall-clock timestamp in microseconds (Unix epoch).
pub fn nowUs() i64 {
    return std.Io.Timestamp.now(io(), .real).toMicroseconds();
}

/// Current wall-clock timestamp in seconds (Unix epoch).
pub fn nowSec() i64 {
    return std.Io.Timestamp.now(io(), .real).toSeconds();
}

/// Monotonic timestamp in nanoseconds (suitable for latency measurement).
pub fn monotonicNs() i128 {
    return std.Io.Timestamp.now(io(), .awake).nanoseconds;
}

/// Monotonic timestamp in milliseconds.
pub fn monotonicMs() i64 {
    return std.Io.Timestamp.now(io(), .awake).toMilliseconds();
}

/// Sleep for `ns` nanoseconds using the runtime `std.Io`.
pub fn sleepNs(ns: u64) void {
    const dur: std.Io.Duration = .{ .nanoseconds = @intCast(ns) };
    std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = dur }, io()) catch {};
}

/// Sleep for `ms` milliseconds using the runtime `std.Io`.
pub fn sleepMs(ms: u64) void {
    sleepNs(ms * std.time.ns_per_ms);
}

/// Ergonomic non-cancelable mutex wrapper.
/// Uses native Windows `SRWLOCK` on Windows and `std.Io.Mutex` on POSIX.
pub const Mutex = if (builtin.os.tag == .windows) struct {
    inner: win_sync.SRWLOCK = .{},

    pub inline fn lock(self: *Mutex) void {
        win_sync.AcquireSRWLockExclusive(&self.inner);
    }

    pub inline fn tryLock(self: *Mutex) bool {
        return win_sync.TryAcquireSRWLockExclusive(&self.inner) != 0;
    }

    pub inline fn unlock(self: *Mutex) void {
        win_sync.ReleaseSRWLockExclusive(&self.inner);
    }
} else struct {
    inner: std.Io.Mutex = .init,

    pub inline fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(io());
    }

    pub inline fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }

    pub inline fn unlock(self: *Mutex) void {
        self.inner.unlock(io());
    }
};

/// Ergonomic condition variable wrapper.
/// Uses native Windows `CONDITION_VARIABLE` on Windows and `std.Io.Condition` on POSIX.
pub const Condition = if (builtin.os.tag == .windows) struct {
    inner: win_sync.CONDITION_VARIABLE = .{},

    pub inline fn wait(self: *Condition, mutex: *Mutex) void {
        _ = win_sync.SleepConditionVariableSRW(&self.inner, &mutex.inner, win_sync.INFINITE, 0);
    }

    pub inline fn timedWait(self: *Condition, mutex: *Mutex, timeout_ns: u64) error{Timeout}!void {
        const ms_u64 = (timeout_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        const ms: win_sync.DWORD = @intCast(@min(ms_u64, win_sync.INFINITE - 1));
        if (win_sync.SleepConditionVariableSRW(&self.inner, &mutex.inner, ms, 0) == 0) {
            return error.Timeout;
        }
    }

    pub inline fn signal(self: *Condition) void {
        win_sync.WakeConditionVariable(&self.inner);
    }

    pub inline fn broadcast(self: *Condition) void {
        win_sync.WakeAllConditionVariable(&self.inner);
    }
} else struct {
    inner: std.Io.Condition = .init,

    pub inline fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(io(), &mutex.inner);
    }

    pub inline fn timedWait(self: *Condition, mutex: *Mutex, timeout_ns: u64) error{Timeout}!void {
        const dur: std.Io.Duration = .{ .nanoseconds = @intCast(timeout_ns) };
        self.inner.waitTimeout(io(), &mutex.inner, .{ .duration = .{ .clock = .awake, .raw = dur } }) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Timeout,
        };
    }

    pub inline fn signal(self: *Condition) void {
        self.inner.signal(io());
    }

    pub inline fn broadcast(self: *Condition) void {
        self.inner.broadcast(io());
    }
};
