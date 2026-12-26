// src/zerver/runtime/termination.zig
/// Cross-platform termination signal handling for graceful shutdown logging.
const std = @import("std");
const builtin = @import("builtin");
const slog = @import("../observability/slog.zig");

const atomic = std.atomic;

var termination_once = atomic.Value(bool).init(false);

fn handleTermination(signal_name: []const u8) void {
    if (termination_once.swap(true, .seq_cst)) return;

    slog.warn("Termination signal received", &.{
        slog.Attr.string("signal", signal_name),
    });

    // Try to close log file so the entry is flushed.
    slog.closeDefaultLoggerFile();

    // Exit with standard SIGINT status code (130) for Ctrl+C/SIGINT; generic otherwise.
    std.process.exit(130);
}

pub fn installHandlers() !void {
    if (builtin.os.tag == .windows) {
        return installWindowsHandler();
    } else {
        return installPosixHandler();
    }
}

const windows = std.os.windows;

const CTRL_C_EVENT: windows.DWORD = 0;
const CTRL_BREAK_EVENT: windows.DWORD = 1;
const CTRL_CLOSE_EVENT: windows.DWORD = 2;
const CTRL_LOGOFF_EVENT: windows.DWORD = 5;
const CTRL_SHUTDOWN_EVENT: windows.DWORD = 6;

const HandlerRoutine = *const fn (ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL;

extern "kernel32" fn SetConsoleCtrlHandler(
    handler_routine: ?HandlerRoutine,
    add: windows.BOOL,
) callconv(.winapi) windows.BOOL;

fn installWindowsHandler() !void {
    if (SetConsoleCtrlHandler(consoleCtrlHandler, .TRUE) == .FALSE) {
        return error.SetConsoleCtrlHandlerFailed;
    }
}

pub export fn consoleCtrlHandler(ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL {
    switch (ctrl_type) {
        CTRL_C_EVENT => handleTermination("CTRL_C_EVENT"),
        CTRL_BREAK_EVENT => handleTermination("CTRL_BREAK_EVENT"),
        CTRL_CLOSE_EVENT => handleTermination("CTRL_CLOSE_EVENT"),
        CTRL_LOGOFF_EVENT => handleTermination("CTRL_LOGOFF_EVENT"),
        CTRL_SHUTDOWN_EVENT => handleTermination("CTRL_SHUTDOWN_EVENT"),
        else => return .FALSE,
    }

    return .TRUE;
}

fn installPosixHandler() !void {
    const posix = std.posix;

    var action = posix.Sigaction{
        .handler = .{ .handler = posixSignalHandler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };

    posix.sigaction(posix.SIG.INT, &action, null);
    posix.sigaction(posix.SIG.TERM, &action, null);
}

fn posixSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    const signal_name = switch (sig) {
        std.posix.SIG.INT => "SIGINT",
        std.posix.SIG.TERM => "SIGTERM",
        else => "SIGNAL",
    };
    handleTermination(signal_name);
}
