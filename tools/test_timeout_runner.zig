// tools/test_timeout_runner.zig
const std = @import("std");

const timeout_ns: i96 = 3 * std.time.ns_per_min;
const timeout_seconds: u64 = 3 * 60;
const poll_interval_ns: i96 = 50 * std.time.ns_per_ms;

const Watchdog = struct {
    io: std.Io,
    child: *std.process.Child,
    mutex: std.Io.Mutex = .init,
    done: bool = false,
    timed_out: bool = false,
};

fn watchdogMain(ctx: *Watchdog) void {
    var elapsed: i96 = 0;
    while (elapsed < timeout_ns) {
        const remaining = timeout_ns - elapsed;
        const step = if (remaining < poll_interval_ns) remaining else poll_interval_ns;
        std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .{ .nanoseconds = step } }, ctx.io) catch {};

        ctx.mutex.lockUncancelable(ctx.io);
        const finished = ctx.done;
        ctx.mutex.unlock(ctx.io);

        if (finished) return;
        elapsed += step;
    }

    ctx.mutex.lockUncancelable(ctx.io);
    if (ctx.done) {
        ctx.mutex.unlock(ctx.io);
        return;
    }
    ctx.timed_out = true;
    ctx.mutex.unlock(ctx.io);

    ctx.child.kill(ctx.io);
}

fn usage() noreturn {
    std.log.err("usage: test_timeout_runner <command> [args...]", .{});
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) usage();

    var child = try std.process.spawn(io, .{
        .argv = args[1..],
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });

    var watchdog = Watchdog{ .io = io, .child = &child };
    const watchdog_thread = try std.Thread.spawn(.{}, watchdogMain, .{&watchdog});

    const term = child.wait(io) catch |err| {
        watchdog.mutex.lockUncancelable(io);
        watchdog.done = true;
        const was_timeout = watchdog.timed_out;
        watchdog.mutex.unlock(io);
        watchdog_thread.join();
        if (was_timeout) {
            std.log.err("process timed out after {d} seconds", .{timeout_seconds});
            std.process.exit(124);
        }
        return err;
    };

    watchdog.mutex.lockUncancelable(io);
    watchdog.done = true;
    const timed_out = watchdog.timed_out;
    watchdog.mutex.unlock(io);
    watchdog_thread.join();

    if (timed_out) {
        std.log.err("process timed out after {d} seconds", .{timeout_seconds});
        std.process.exit(124);
    }

    _ = allocator;

    switch (term) {
        .exited => |code| {
            std.process.exit(code);
        },
        .signal => |sig| {
            std.log.err("process terminated by signal {d}", .{@backingInt(sig)});
            std.process.exit(1);
        },
        .stopped => |sig| {
            std.log.err("process stopped by signal {d}", .{@backingInt(sig)});
            std.process.exit(1);
        },
        .unknown => |value| {
            std.log.err("process terminated with unknown status {d}", .{value});
            std.process.exit(1);
        },
    }
}
