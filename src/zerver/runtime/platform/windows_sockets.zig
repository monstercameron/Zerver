// src/zerver/runtime/platform/windows_sockets.zig
/// Windows-specific socket operations using raw Winsock calls
///
/// This module provides low-level socket I/O operations for Windows with explicit
/// `select()` receive timeouts.
const std = @import("std");
const builtin = @import("builtin");

/// Error set for Windows recv operations
pub const RecvError = if (builtin.os.tag == .windows) error{
    ConnectionResetByPeer,
    SocketNotConnected,
    SocketNotBound,
    MessageTooBig,
    NetworkSubsystemFailed,
    OperationAborted,
    WouldBlock,
    TimedOut,
    Unexpected,
} else error{};

/// Error set for Windows send operations
pub const SendError = if (builtin.os.tag == .windows) error{
    ConnectionResetByPeer,
    SocketNotConnected,
    SocketNotBound,
    MessageTooBig,
    NetworkSubsystemFailed,
    SystemResources,
    OperationAborted,
    WouldBlock,
    TimedOut,
    Unexpected,
} else error{};

const FD_SETSIZE = 64;
const SOCKET_ERROR: c_int = -1;

const WSAEINTR: c_int = 10004;
const WSAEINVAL: c_int = 10022;
const WSAEWOULDBLOCK: c_int = 10035;
const WSAEMSGSIZE: c_int = 10040;
const WSAENOTSOCK: c_int = 10038;
const WSAENETDOWN: c_int = 10050;
const WSAENETRESET: c_int = 10052;
const WSAECONNABORTED: c_int = 10053;
const WSAECONNRESET: c_int = 10054;
const WSAENOBUFS: c_int = 10055;
const WSAENOTCONN: c_int = 10057;
const WSAESHUTDOWN: c_int = 10058;
const WSAETIMEDOUT: c_int = 10060;
const WSA_OPERATION_ABORTED: c_int = 995;

const FdSet = extern struct {
    fd_count: u32,
    fd_array: [FD_SETSIZE]std.Io.net.Socket.Handle,
};

const TimeVal = extern struct {
    sec: i32,
    usec: i32,
};

extern "ws2_32" fn select(
    nfds: c_int,
    readfds: ?*FdSet,
    writefds: ?*FdSet,
    exceptfds: ?*FdSet,
    timeout: ?*const TimeVal,
) callconv(.winapi) c_int;

extern "ws2_32" fn recv(
    s: std.Io.net.Socket.Handle,
    buf: [*]u8,
    len: c_int,
    flags: c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn send(
    s: std.Io.net.Socket.Handle,
    buf: [*]const u8,
    len: c_int,
    flags: c_int,
) callconv(.winapi) c_int;

extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;

/// Receive data from a socket handle with timeout using raw Winsock
pub fn recvWithTimeout(handle: std.Io.net.Socket.Handle, buffer: []u8, timeout_ms: u32) RecvError!usize {
    if (builtin.os.tag != .windows) {
        unreachable;
    }

    if (buffer.len == 0) return 0;

    var readfds: FdSet = undefined;
    readfds.fd_count = 1;
    readfds.fd_array[0] = handle;

    const timeout_sec = timeout_ms / 1000;
    const timeout_usec = (timeout_ms % 1000) * 1000;
    const timeout = TimeVal{
        .sec = @as(i32, @intCast(timeout_sec)),
        .usec = @as(i32, @intCast(timeout_usec)),
    };

    const select_result = select(
        0, // ignored on Windows
        &readfds,
        null,
        null,
        &timeout,
    );

    if (select_result == SOCKET_ERROR) {
        const wsa_err = WSAGetLastError();
        return switch (wsa_err) {
            WSAECONNRESET, WSAENETRESET, WSAECONNABORTED => error.ConnectionResetByPeer,
            WSAETIMEDOUT => error.TimedOut,
            WSAENETDOWN => error.NetworkSubsystemFailed,
            WSA_OPERATION_ABORTED, WSAEINTR => error.OperationAborted,
            WSAENOTCONN, WSAESHUTDOWN => error.SocketNotConnected,
            WSAENOTSOCK, WSAEINVAL => error.SocketNotBound,
            else => error.Unexpected,
        };
    }

    if (select_result == 0) {
        return error.TimedOut;
    }

    const max_chunk = @as(usize, @intCast(std.math.maxInt(i32)));
    const to_read = if (buffer.len > max_chunk) max_chunk else buffer.len;

    const rc = recv(
        handle,
        buffer.ptr,
        @as(i32, @intCast(to_read)),
        0,
    );

    if (rc == SOCKET_ERROR) {
        const wsa_err = WSAGetLastError();
        return switch (wsa_err) {
            WSAECONNRESET, WSAENETRESET, WSAECONNABORTED => error.ConnectionResetByPeer,
            WSAETIMEDOUT => error.TimedOut,
            WSAENETDOWN => error.NetworkSubsystemFailed,
            WSA_OPERATION_ABORTED, WSAEINTR => error.OperationAborted,
            WSAENOTCONN, WSAESHUTDOWN => error.SocketNotConnected,
            WSAENOTSOCK, WSAEINVAL => error.SocketNotBound,
            WSAEMSGSIZE => error.MessageTooBig,
            WSAEWOULDBLOCK => error.WouldBlock,
            else => error.Unexpected,
        };
    }

    return @as(usize, @intCast(rc));
}

/// Send all data to a socket handle using raw Winsock
pub fn sendAll(handle: std.Io.net.Socket.Handle, data: []const u8) SendError!void {
    if (builtin.os.tag != .windows) {
        unreachable;
    }

    const max_chunk = @as(usize, @intCast(std.math.maxInt(i32)));
    var sent_total: usize = 0;

    while (sent_total < data.len) {
        const remaining = data.len - sent_total;
        const chunk = if (remaining > max_chunk) max_chunk else remaining;

        const rc = send(
            handle,
            data[sent_total .. sent_total + chunk].ptr,
            @as(i32, @intCast(chunk)),
            0,
        );

        if (rc == SOCKET_ERROR) {
            const wsa_err = WSAGetLastError();
            return switch (wsa_err) {
                WSAECONNRESET, WSAECONNABORTED, WSAENETRESET => error.ConnectionResetByPeer,
                WSAETIMEDOUT => error.TimedOut,
                WSAENETDOWN => error.NetworkSubsystemFailed,
                WSA_OPERATION_ABORTED, WSAEINTR => error.OperationAborted,
                WSAENOTCONN, WSAESHUTDOWN => error.SocketNotConnected,
                WSAENOTSOCK, WSAEINVAL => error.SocketNotBound,
                WSAEMSGSIZE => error.MessageTooBig,
                WSAENOBUFS => error.SystemResources,
                WSAEWOULDBLOCK => error.WouldBlock,
                else => error.Unexpected,
            };
        }

        sent_total += @as(usize, @intCast(rc));
    }
}

/// Check if we're on Windows
pub inline fn isWindows() bool {
    return builtin.os.tag == .windows;
}
