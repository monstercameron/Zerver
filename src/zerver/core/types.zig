// src/zerver/core/types.zig
/// Core type definitions for Zerver: Decision, Effect, Response, Error, etc.
const std = @import("std");
const ctx_module = @import("ctx.zig");
const route_types = @import("../routes/types.zig");
const effect_interface = @import("effect_interface.zig");

// Memory Safety Guidelines for String Slices:
// All structs containing '[]const u8' fields must follow these lifetime rules:
// 1. Static/comptime strings: Safe to reference directly (e.g., string literals)
// 2. Arena-allocated: Lifetime tied to request arena - valid until request completes
// 3. Caller-owned: Must be duplicated if lifetime extends beyond caller's scope
// 4. Return values: Caller must document ownership and cleanup responsibility

/// HTTP method - re-exported from routes/types.zig.
pub const Method = route_types.Method;

// Re-export core effect interface types.
pub const ErrorCode = effect_interface.ErrorCode;
pub const ErrorCtx = effect_interface.ErrorCtx;
pub const Error = effect_interface.Error;
pub const EffectResult = effect_interface.EffectResult;
pub const Retry = effect_interface.Retry;
pub const EffectExecOptions = effect_interface.EffectExecOptions;
pub const EffectHandlerFn = effect_interface.EffectHandlerFn;

// Re-export HTTP effect types.
pub const HttpGet = effect_interface.HttpGet;
pub const HttpPost = effect_interface.HttpPost;
pub const HttpHead = effect_interface.HttpHead;
pub const HttpPut = effect_interface.HttpPut;
pub const HttpDelete = effect_interface.HttpDelete;
pub const HttpOptions = effect_interface.HttpOptions;
pub const HttpTrace = effect_interface.HttpTrace;
pub const HttpPatch = effect_interface.HttpPatch;

// Re-export database effect types.
pub const DbGet = effect_interface.DbGet;
pub const DbPut = effect_interface.DbPut;
pub const DbDel = effect_interface.DbDel;
pub const DbParam = effect_interface.DbParam;
pub const DbQuery = effect_interface.DbQuery;
pub const DbScan = effect_interface.DbScan;

// Re-export file effect types.
pub const FileJsonRead = effect_interface.FileJsonRead;
pub const FileJsonWrite = effect_interface.FileJsonWrite;

// Re-export compute effect types.
pub const ComputeTask = effect_interface.ComputeTask;

// Re-export cache effect types.
pub const KvCacheGet = effect_interface.KvCacheGet;
pub const KvCacheSet = effect_interface.KvCacheSet;
pub const KvCacheDelete = effect_interface.KvCacheDelete;

// Re-export Effect union.
pub const Effect = effect_interface.Effect;

/// A response to send back to the client.
pub const Response = struct {
    status: u16 = 200,
    headers: []const Header = &.{},
    body: ResponseBody = .{ .complete = "" },
};

/// Response body can be either complete or streaming.
pub const ResponseBody = union(enum) {
    complete: []const u8,
    streaming: StreamingBody,
};

/// Streaming response body for SSE and other use cases.
pub const StreamingBody = struct {
    content_type: []const u8 = "text/plain",
    writer: *const fn (*anyopaque, []const u8) anyerror!void,
    context: *anyopaque,
    is_sse: bool = false,
};

/// A header name-value pair - re-exported from routes/types.zig.
pub const Header = route_types.Header;

/// Trigger condition for running compensating actions.
pub const CompensationTrigger = enum {
    on_failure,
    on_cancel,
};

/// Description of a compensating action for saga-style orchestration.
pub const Compensation = struct {
    label: []const u8 = "",
    trigger: CompensationTrigger = .on_failure,
    effect: Effect,
};

/// Mode for executing multiple effects.
pub const Mode = enum {
    Parallel, // May execute concurrently
    Sequential, // Execute in strict order
};

/// Join strategy for waiting on multiple effects.
pub const Join = enum {
    all, // Wait for all effects
    all_required, // Wait for all required; optional may complete in background
    any, // Resume on first completion
    first_success, // Resume on first success
};

/// Callback for continuation after effects complete.
pub const ResumeFn = *const fn (*ctx_module.CtxBase) anyerror!Decision;

/// A Need describes effects requested by a step and how the runtime should run them.
pub const Need = struct {
    effects: []const Effect,
    mode: Mode,
    join: Join,
    continuation: ?ResumeFn = null,
    compensations: []const Compensation = &.{},
};

/// A Decision represents the outcome of a step and tells the engine what to do next.
pub const Decision = union(enum) {
    Continue,
    need: Need,
    Done: Response,
    Fail: Error,
};

/// A Step represents a unit of logic in a pipeline.
pub const Step = struct {
    name: []const u8,
    call: *const fn (*ctx_module.CtxBase) anyerror!Decision, // Typed *CtxBase
    reads: []const u32 = &.{}, // Slot identifiers
    writes: []const u32 = &.{}, // Slot identifiers
};

/// Route specification: before chain and main steps.
pub const RouteSpec = struct {
    before: []const Step = &.{},
    steps: []const Step,
};

/// Flow specification: slug-addressed endpoint.
pub const FlowSpec = struct {
    slug: []const u8,
    before: []const Step = &.{},
    steps: []const Step,
};
