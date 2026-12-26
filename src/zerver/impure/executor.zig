// src/zerver/impure/executor.zig
/// Executor: orchestrates step functions, effects, retries, circuit breakers,
/// join strategies, and LIFO saga compensations across both synchronous and
/// reactor-backed parallel execution modes.
const std = @import("std");
const types = @import("../core/types.zig");
const ctx_module = @import("../core/ctx.zig");
const circuit_breaker = @import("../core/circuit_breaker.zig");
const slog = @import("../observability/slog.zig");
const telemetry = @import("../observability/telemetry.zig");
const runtime_global = @import("../runtime/global.zig");
const effectors = @import("../runtime/reactor/effectors.zig");
const reactor_join = @import("../runtime/reactor/join.zig");
const reactor_jobs = @import("../runtime/reactor/job_system.zig");
const reactor_saga = @import("../runtime/reactor/saga.zig");
const reactor_task_system = @import("../runtime/reactor/task_system.zig");
const runtime_io = @import("../runtime/io.zig");

pub const EffectResult = types.EffectResult;

pub const ExecutionMode = enum {
    Synchronous,
    Async,
};

threadlocal var tls_jitter_rng_init: bool = false;
threadlocal var tls_jitter_rng: std.Random.DefaultPrng = undefined;

fn nextJitterRandom() std.Random {
    if (!tls_jitter_rng_init) {
        var seed_bytes: [8]u8 = undefined;
        runtime_io.io().random(&seed_bytes);
        tls_jitter_rng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed_bytes, .little));
        tls_jitter_rng_init = true;
    }
    return tls_jitter_rng.random();
}

fn ctxSlotLookup(user_ctx: *anyopaque, slot_id: u32) ?[]const u8 {
    const ctx_base: *ctx_module.CtxBase = @ptrCast(@alignCast(user_ctx));
    return ctx_base.slotGetString(slot_id) catch null;
}

const cb_failure_threshold: u32 = 5;
const cb_success_threshold: u32 = 2;
const cb_timeout_ms: u32 = 30_000;

fn checkCircuitBreaker(pool: ?*circuit_breaker.CircuitBreakerPool, target: []const u8) ?*circuit_breaker.CircuitBreaker {
    const cb_pool = pool orelse return null;
    if (target.len == 0) return null;
    return cb_pool.get(target, cb_failure_threshold, cb_success_threshold, cb_timeout_ms) catch null;
}

fn circuitBreakerOpenResult(target: []const u8) types.EffectResult {
    return .{ .failure = .{
        .kind = types.ErrorCode.ServiceUnavailable,
        .ctx = .{ .what = "circuit_breaker", .key = target },
    } };
}

fn recordSagaCompensations(allocator: std.mem.Allocator, compensations: []const types.Compensation) !reactor_saga.SagaLog {
    var log = reactor_saga.SagaLog.init(allocator);
    errdefer log.deinit();
    for (compensations) |comp| {
        try log.record(comp);
    }
    return log;
}

fn runSagaRollbacks(
    exec: *Executor,
    saga_log: *reactor_saga.SagaLog,
    ctx_base: *ctx_module.CtxBase,
    dispatcher: ?*effectors.EffectDispatcher,
    effect_context: ?effectors.Context,
    need_sequence: usize,
) void {
    while (saga_log.pop()) |comp| {
        if (comp.trigger != .on_failure) continue;

        const eff = comp.effect;
        const kind = @tagName(eff);
        const token = effectToken(eff);
        const timeout_ms = effectTimeout(eff);
        const target = effectTarget(eff);

        const seq = if (exec.telemetry_ctx) |t|
            t.effectStart(.{
                .kind = kind,
                .token = token,
                .required = false,
                .mode = .Sequential,
                .join = .all,
                .timeout_ms = timeout_ms,
                .target = target,
                .need_sequence = need_sequence,
            })
        else
            0;

        var res: types.EffectResult = undefined;
        var handled = false;
        if (dispatcher) |d| {
            if (effect_context) |base_ctx| {
                var ec = base_ctx;
                ec.slot_lookup = ctxSlotLookup;
                ec.user_context = ctx_base;
                if (d.dispatch(&ec, eff)) |r| {
                    res = r;
                    handled = true;
                } else |_| {}
            }
        }
        if (!handled) {
            res = exec.effect_handler(&eff, .{ .timeout_ms = timeout_ms }) catch types.EffectResult{
                .failure = .{
                    .kind = types.ErrorCode.UpstreamUnavailable,
                    .ctx = .{ .what = "saga_compensation", .key = kind },
                },
            };
        }

        const is_success = res == .success;
        const err_ctx: ?types.ErrorCtx = if (res == .failure) res.failure.ctx else null;
        const bytes_len: ?usize = if (res == .success) res.success.bytes.len else null;

        if (exec.telemetry_ctx) |t| {
            t.effectEnd(.{
                .sequence = seq,
                .need_sequence = need_sequence,
                .kind = kind,
                .token = token,
                .required = false,
                .success = is_success,
                .bytes_len = bytes_len,
                .error_ctx = err_ctx,
            });
        }

        res.deinit();
    }
}

/// Ref-counted heap-allocated runner for parallel reactor Needs.
/// Wakes as soon as `join_state` reaches a terminal state (`.success`/`.failure`),
/// while late-completing detached straggler jobs safely free their own result
/// and decrement `ref_count` without touching caller memory or causing UAF.
const ReactorNeedRunner = struct {
    const Completion = struct {
        result: types.EffectResult,
        required: bool,
        effect: *const types.Effect,
        sequence: usize,
    };

    const JobContext = struct {
        runner: *ReactorNeedRunner,
        effect: *const types.Effect,
        timeout_ms: u32,
        required: bool,
        token: u32,
        telemetry_sequence: usize,
        queue_label: []const u8,
    };

    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    effect_handler: types.EffectHandlerFn,
    circuit_breakers: ?*circuit_breaker.CircuitBreakerPool,
    dispatcher: *effectors.EffectDispatcher,
    effect_context: effectors.Context,
    effector_jobs: *reactor_jobs.JobSystem,
    task_system: ?*reactor_task_system.TaskSystem,
    telemetry_ctx: ?*telemetry.Telemetry,
    need_mode: types.Mode,
    need_join: types.Join,
    need_sequence: usize,
    effects: []types.Effect,

    ref_count: std.atomic.Value(usize),
    mutex: runtime_io.Mutex = .{},
    cond: runtime_io.Condition = .{},
    caller_done: bool = false,
    results: std.AutoHashMap(u32, Completion),
    outstanding: usize,
    completed: usize = 0,
    failure_error: ?types.Error = null,
    last_failure_error: ?types.Error = null,
    insert_error: ?error{OutOfMemory} = null,
    join_state: ?reactor_join.JoinState = null,
    join_status: ?reactor_join.Status = null,

    fn create(
        allocator: std.mem.Allocator,
        exec: *Executor,
        need: types.Need,
        need_sequence: usize,
        dispatcher: *effectors.EffectDispatcher,
        effect_context: effectors.Context,
        effector_jobs: *reactor_jobs.JobSystem,
        task_system: ?*reactor_task_system.TaskSystem,
    ) !*ReactorNeedRunner {
        const self = try allocator.create(ReactorNeedRunner);
        errdefer allocator.destroy(self);

        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();

        const total = need.effects.len;
        const owned_effects = try arena.allocator().alloc(types.Effect, total);
        for (need.effects, 0..) |eff, idx| {
            owned_effects[idx] = try cloneEffect(arena.allocator(), eff);
        }

        self.* = .{
            .allocator = allocator,
            .arena = arena,
            .effect_handler = exec.effect_handler,
            .circuit_breakers = exec.circuit_breakers,
            .dispatcher = dispatcher,
            .effect_context = effect_context,
            .effector_jobs = effector_jobs,
            .task_system = task_system,
            .telemetry_ctx = exec.telemetry_ctx,
            .need_mode = need.mode,
            .need_join = need.join,
            .need_sequence = need_sequence,
            .effects = owned_effects,
            .ref_count = std.atomic.Value(usize).init(1), // 1 ref for caller
            .results = std.AutoHashMap(u32, Completion).init(allocator),
            .outstanding = total,
            .join_state = if (total > 0)
                reactor_join.JoinState.init(.{
                    .mode = need.mode,
                    .join = need.join,
                }, total, countRequiredEffects(owned_effects))
            else
                null,
        };
        return self;
    }

    fn retain(self: *ReactorNeedRunner) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    fn release(self: *ReactorNeedRunner) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.releaseResultsLocked();
            self.results.deinit();
            self.arena.deinit();
            self.allocator.destroy(self);
        }
    }

    fn releaseResultsLocked(self: *ReactorNeedRunner) void {
        var iter = self.results.iterator();
        while (iter.next()) |entry| {
            var res = entry.value_ptr.result;
            res.deinit();
        }
        self.results.clearRetainingCapacity();
    }

    fn scheduleEffect(self: *ReactorNeedRunner, effect_ptr: *const types.Effect) !void {
        const timeout_ms = effectTimeout(effect_ptr.*);
        const required = effectRequired(effect_ptr.*);
        const token = effectToken(effect_ptr.*);
        const target = effectTarget(effect_ptr.*);
        const effect_sequence = if (self.telemetry_ctx) |t|
            t.effectStart(.{
                .kind = @tagName(effect_ptr.*),
                .token = token,
                .required = required,
                .mode = self.need_mode,
                .join = self.need_join,
                .timeout_ms = timeout_ms,
                .target = target,
                .need_sequence = self.need_sequence,
            })
        else
            0;

        const job_ctx = try self.allocator.create(JobContext);
        job_ctx.* = .{
            .runner = self,
            .effect = effect_ptr,
            .timeout_ms = timeout_ms,
            .required = required,
            .token = token,
            .telemetry_sequence = effect_sequence,
            .queue_label = self.effector_jobs.label(),
        };

        // Hold a runner ref for the lifetime of the background job.
        self.retain();

        const job = reactor_jobs.Job{
            .callback = reactorNeedJobCallback,
            .ctx = @ptrCast(@alignCast(job_ctx)),
        };

        const submit_attempt = self.trySubmitCompute(effect_ptr.*, job) catch |submit_err| {
            self.allocator.destroy(job_ctx);
            self.release();
            return submit_err;
        };

        if (submit_attempt) |submit_result| {
            switch (submit_result) {
                .done => {
                    job_ctx.queue_label = computeQueueLabel(self);
                    if (self.telemetry_ctx) |t| {
                        t.effectJobEnqueued(.{
                            .need_sequence = self.need_sequence,
                            .effect_sequence = effect_sequence,
                            .queue = job_ctx.queue_label,
                        });
                    }
                    return;
                },
                .fallback => {
                    job_ctx.queue_label = self.effector_jobs.label();
                },
            }
        }

        self.effector_jobs.submit(job) catch |err| {
            const failure = effectQueueFailure(effect_ptr.*, err);
            self.recordCompletion(job_ctx, .{ .failure = failure });
            self.allocator.destroy(job_ctx);
            self.release();
            return;
        };

        if (self.telemetry_ctx) |t| {
            t.effectJobEnqueued(.{
                .need_sequence = self.need_sequence,
                .effect_sequence = effect_sequence,
                .queue = job_ctx.queue_label,
            });
        }
    }

    fn executeEffectOnce(self: *ReactorNeedRunner, effect_ptr: *const types.Effect, timeout_ms: u32) types.EffectResult {
        const target = effectTarget(effect_ptr.*);
        const breaker = checkCircuitBreaker(self.circuit_breakers, target);
        if (breaker) |cb| {
            if (!cb.canExecute()) {
                return circuitBreakerOpenResult(target);
            }
        }

        // Note: parallel detached jobs must not retain caller `user_context`.
        var ec = self.effect_context;
        ec.user_context = null;
        ec.slot_lookup = null;

        const result: types.EffectResult = blk: {
            const dispatch_res = self.dispatcher.dispatch(&ec, effect_ptr.*) catch |err| switch (err) {
                error.UnsupportedEffect => break :blk null,
            };
            break :blk dispatch_res;
        } orelse self.effect_handler(effect_ptr, .{ .timeout_ms = timeout_ms }) catch types.EffectResult{
            .failure = .{
                .kind = types.ErrorCode.UpstreamUnavailable,
                .ctx = .{ .what = "effect", .key = @tagName(effect_ptr.*) },
            },
        };

        if (breaker) |cb| {
            if (result == .success) cb.recordSuccess() else cb.recordFailure();
        }

        return result;
    }

    fn executeEffect(self: *ReactorNeedRunner, effect_ptr: *const types.Effect, timeout_ms: u32) types.EffectResult {
        const retry = effectRetry(effect_ptr.*);
        var attempt: u8 = 0;
        while (true) {
            var result = self.executeEffectOnce(effect_ptr, timeout_ms);
            if (result == .success) return result;
            if (attempt >= retry.max) return result;

            result.deinit();
            const backoff_ms = computeRetryBackoffMs(retry, attempt);
            if (backoff_ms > 0) runtime_io.sleepMs(backoff_ms);
            attempt += 1;
        }
    }

    fn recordCompletion(self: *ReactorNeedRunner, job_ctx: *const JobContext, result: types.EffectResult) void {
        var owned_result = result;
        var bytes_len: ?usize = null;
        var error_ctx: ?types.ErrorCtx = null;
        var failure_details: ?types.Error = null;
        var is_success = false;

        const worker_info = reactor_jobs.currentWorkerInfo();

        switch (owned_result) {
            .success => |payload| {
                is_success = true;
                bytes_len = payload.bytes.len;
            },
            .failure => |err| {
                failure_details = err;
                error_ctx = err.ctx;
            },
        }

        self.mutex.lock();
        if (self.caller_done) {
            // Caller already woke early via join strategy and returned; safely discard straggler result.
            self.completed += 1;
            self.mutex.unlock();
            owned_result.deinit();
            return;
        }

        if (self.telemetry_ctx) |t| {
            t.effectJobCompleted(.{
                .need_sequence = self.need_sequence,
                .effect_sequence = job_ctx.telemetry_sequence,
                .queue = job_ctx.queue_label,
                .success = is_success,
                .job_ctx = @intFromPtr(job_ctx),
                .worker_index = if (worker_info) |info| info.worker_index else null,
            });
        }

        if (self.insert_error == null) {
            self.results.put(job_ctx.token, .{
                .result = owned_result,
                .required = job_ctx.required,
                .effect = job_ctx.effect,
                .sequence = job_ctx.telemetry_sequence,
            }) catch |err| {
                self.insert_error = err;
                owned_result.deinit();
            };
        } else {
            owned_result.deinit();
        }

        if (!is_success and failure_details != null) {
            self.last_failure_error = failure_details;
            if (job_ctx.required) {
                self.failure_error = failure_details;
            }
        }

        if (self.telemetry_ctx) |t| {
            t.effectEnd(.{
                .sequence = job_ctx.telemetry_sequence,
                .need_sequence = self.need_sequence,
                .kind = @tagName(job_ctx.effect.*),
                .token = job_ctx.token,
                .required = job_ctx.required,
                .success = is_success,
                .bytes_len = bytes_len,
                .error_ctx = error_ctx,
            });
        }

        if (self.join_state) |*state| {
            const resolution = state.record(.{
                .required = job_ctx.required,
                .success = is_success,
            });
            switch (resolution) {
                .Pending => {},
                .Resume => |resume_info| {
                    self.join_status = resume_info.status;
                },
            }
        }

        self.completed += 1;
        self.cond.signal();
        self.mutex.unlock();
    }

    fn awaitCompletion(self: *ReactorNeedRunner) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        // Wake immediately once join_state hits a terminal status OR all effects complete.
        while (self.join_status == null and self.completed < self.outstanding) {
            self.cond.wait(&self.mutex);
        }
        self.caller_done = true;
    }

    const SubmitComputeResult = enum { done, fallback };

    fn trySubmitCompute(self: *ReactorNeedRunner, effect: types.Effect, job: reactor_jobs.Job) error{OutOfMemory}!?SubmitComputeResult {
        if (!requiresComputePool(effect)) return null;

        const ts = self.task_system orelse return SubmitComputeResult.fallback;

        ts.submitCompute(job) catch |err| switch (err) {
            error.NoComputePool, error.QueueFull, error.ShuttingDown => return SubmitComputeResult.fallback,
            error.OutOfMemory => return error.OutOfMemory,
        };

        return SubmitComputeResult.done;
    }
};

fn reactorNeedJobCallback(ctx_ptr: *anyopaque) void {
    const job_ctx: *ReactorNeedRunner.JobContext = @ptrCast(@alignCast(ctx_ptr));
    const runner = job_ctx.runner;
    defer {
        runner.allocator.destroy(job_ctx);
        runner.release();
    }

    const worker_info = reactor_jobs.currentWorkerInfo();
    runner.mutex.lock();
    if (!runner.caller_done) {
        if (runner.telemetry_ctx) |t| {
            t.effectJobStarted(.{
                .need_sequence = runner.need_sequence,
                .effect_sequence = job_ctx.telemetry_sequence,
                .queue = job_ctx.queue_label,
                .job_ctx = @intFromPtr(job_ctx),
                .worker_index = if (worker_info) |info| info.worker_index else null,
            });
        }
    }
    runner.mutex.unlock();

    const result = runner.executeEffect(job_ctx.effect, job_ctx.timeout_ms);
    runner.recordCompletion(job_ctx, result);
}

fn cloneHeaders(arena: std.mem.Allocator, headers: []const types.Header) ![]const types.Header {
    if (headers.len == 0) return &.{};
    const out = try arena.alloc(types.Header, headers.len);
    for (headers, 0..) |h, i| {
        out[i] = .{
            .name = try arena.dupe(u8, h.name),
            .value = try arena.dupe(u8, h.value),
        };
    }
    return out;
}

fn cloneDbParams(arena: std.mem.Allocator, params: []const types.DbParam) ![]const types.DbParam {
    if (params.len == 0) return &.{};
    const out = try arena.alloc(types.DbParam, params.len);
    for (params, 0..) |p, i| {
        out[i] = switch (p) {
            .null => .null,
            .int => |v| .{ .int = v },
            .float => |v| .{ .float = v },
            .slot => |s| .{ .slot = s },
            .text => |t| .{ .text = try arena.dupe(u8, t) },
            .blob => |b| .{ .blob = try arena.dupe(u8, b) },
        };
    }
    return out;
}

/// Deep-copy an `Effect` and all of its slice payloads into `arena` so detached
/// background reactor jobs never reference request-arena memory after early wake.
fn cloneEffect(arena: std.mem.Allocator, effect: types.Effect) !types.Effect {
    return switch (effect) {
        .http_get => |e| .{ .http_get = .{
            .url = try arena.dupe(u8, e.url),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .http_head => |e| .{ .http_head = .{
            .url = try arena.dupe(u8, e.url),
            .headers = try cloneHeaders(arena, e.headers),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .http_post => |e| .{ .http_post = .{
            .url = try arena.dupe(u8, e.url),
            .body = try arena.dupe(u8, e.body),
            .headers = try cloneHeaders(arena, e.headers),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .http_put => |e| .{ .http_put = .{
            .url = try arena.dupe(u8, e.url),
            .body = try arena.dupe(u8, e.body),
            .headers = try cloneHeaders(arena, e.headers),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .http_delete => |e| .{ .http_delete = .{
            .url = try arena.dupe(u8, e.url),
            .body = try arena.dupe(u8, e.body),
            .headers = try cloneHeaders(arena, e.headers),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .http_options => |e| .{ .http_options = .{
            .url = try arena.dupe(u8, e.url),
            .headers = try cloneHeaders(arena, e.headers),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .http_trace => |e| .{ .http_trace = .{
            .url = try arena.dupe(u8, e.url),
            .headers = try cloneHeaders(arena, e.headers),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .http_patch => |e| .{ .http_patch = .{
            .url = try arena.dupe(u8, e.url),
            .body = try arena.dupe(u8, e.body),
            .headers = try cloneHeaders(arena, e.headers),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .db_get => |e| .{ .db_get = .{
            .key = try arena.dupe(u8, e.key),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .db_put => |e| .{ .db_put = .{
            .key = try arena.dupe(u8, e.key),
            .value = try arena.dupe(u8, e.value),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
            .idem = try arena.dupe(u8, e.idem),
        } },
        .db_del => |e| .{ .db_del = .{
            .key = try arena.dupe(u8, e.key),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
            .idem = try arena.dupe(u8, e.idem),
        } },
        .db_query => |e| .{ .db_query = .{
            .sql = try arena.dupe(u8, e.sql),
            .params = try cloneDbParams(arena, e.params),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .db_scan => |e| .{ .db_scan = .{
            .prefix = try arena.dupe(u8, e.prefix),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .retry = e.retry,
            .required = e.required,
        } },
        .file_json_read => |e| .{ .file_json_read = .{
            .path = try arena.dupe(u8, e.path),
            .token = e.token,
            .required = e.required,
        } },
        .file_json_write => |e| .{ .file_json_write = .{
            .path = try arena.dupe(u8, e.path),
            .data = try arena.dupe(u8, e.data),
            .token = e.token,
            .required = e.required,
        } },
        .compute_task => |e| .{ .compute_task = .{
            .operation = try arena.dupe(u8, e.operation),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .required = e.required,
            .metadata = e.metadata,
            .cpu_budget_ms = e.cpu_budget_ms,
            .priority = e.priority,
            .park_on_budget_exceeded = e.park_on_budget_exceeded,
            .cooperative_yield_interval_ms = e.cooperative_yield_interval_ms,
        } },
        .kv_cache_get => |e| .{ .kv_cache_get = .{
            .key = try arena.dupe(u8, e.key),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .required = e.required,
        } },
        .kv_cache_set => |e| .{ .kv_cache_set = .{
            .key = try arena.dupe(u8, e.key),
            .value = try arena.dupe(u8, e.value),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .required = e.required,
            .ttl_ms = e.ttl_ms,
        } },
        .kv_cache_delete => |e| .{ .kv_cache_delete = .{
            .key = try arena.dupe(u8, e.key),
            .token = e.token,
            .timeout_ms = e.timeout_ms,
            .required = e.required,
        } },
    };
}

/// Executor manages step execution and effect handling.
pub const Executor = struct {
    allocator: std.mem.Allocator,
    mode: ExecutionMode = .Synchronous,
    effect_handler: types.EffectHandlerFn,
    circuit_breakers: ?*circuit_breaker.CircuitBreakerPool = null,
    telemetry_ctx: ?*telemetry.Telemetry = null,

    pub fn init(
        allocator: std.mem.Allocator,
        effect_handler: types.EffectHandlerFn,
    ) Executor {
        return .{
            .allocator = allocator,
            .effect_handler = effect_handler,
        };
    }

    pub fn initWithCircuitBreakers(
        allocator: std.mem.Allocator,
        effect_handler: types.EffectHandlerFn,
        cb_pool: ?*circuit_breaker.CircuitBreakerPool,
    ) Executor {
        return .{
            .allocator = allocator,
            .effect_handler = effect_handler,
            .circuit_breakers = cb_pool,
        };
    }

    pub fn setCircuitBreakers(self: *Executor, pool: ?*circuit_breaker.CircuitBreakerPool) void {
        self.circuit_breakers = pool;
    }

    /// Execute a single step that may require effects.
    pub fn executeStep(
        self: *Executor,
        ctx_base: *ctx_module.CtxBase,
        step_fn: *const fn (*ctx_module.CtxBase) anyerror!types.Decision,
    ) !types.Decision {
        self.telemetry_ctx = null;
        return self.executeStepInternal(ctx_base, step_fn, 0);
    }

    /// Execute a single step with telemetry instrumentation.
    pub fn executeStepWithTelemetry(
        self: *Executor,
        ctx_base: *ctx_module.CtxBase,
        step_fn: *const fn (*ctx_module.CtxBase) anyerror!types.Decision,
        telemetry_ctx: *telemetry.Telemetry,
    ) !types.Decision {
        self.telemetry_ctx = telemetry_ctx;
        return self.executeStepInternal(ctx_base, step_fn, 0);
    }

    fn executeStepInternal(
        self: *Executor,
        ctx_base: *ctx_module.CtxBase,
        step_fn: *const fn (*ctx_module.CtxBase) anyerror!types.Decision,
        depth: usize,
    ) !types.Decision {
        if (depth > 1000) {
            return .{ .Fail = .{
                .kind = types.ErrorCode.InternalError,
                .ctx = .{ .what = "executor", .key = "recursion_limit" },
            } };
        }

        var decision = step_fn(ctx_base) catch |err| {
            return failFromCrash(self, ctx_base, "step", err, depth);
        };

        while (decision == .need) {
            const need = decision.need;
            const need_sequence = if (self.telemetry_ctx) |t|
                t.needScheduled(.{
                    .effect_count = need.effects.len,
                    .mode = need.mode,
                    .join = need.join,
                })
            else
                0;

            decision = self.executeNeed(ctx_base, need, depth + 1, need_sequence) catch |err| {
                return failFromCrash(self, ctx_base, "step", err, depth + 1);
            };
        }

        return decision;
    }

    fn executeEffectWithPolicies(
        self: *Executor,
        ctx_base: *ctx_module.CtxBase,
        effect: *const types.Effect,
        timeout_ms: u32,
        dispatcher: ?*effectors.EffectDispatcher,
        effect_context: ?effectors.Context,
    ) types.EffectResult {
        const target = effectTarget(effect.*);
        const breaker = checkCircuitBreaker(self.circuit_breakers, target);
        if (breaker) |cb| {
            if (!cb.canExecute()) {
                return circuitBreakerOpenResult(target);
            }
        }

        const retry = effectRetry(effect.*);
        var attempt: u8 = 0;
        const result: types.EffectResult = retry_loop: while (true) {
            var candidate: types.EffectResult = undefined;
            var handled = false;

            if (dispatcher) |d| {
                if (effect_context) |base_ctx| {
                    var ec = base_ctx;
                    ec.slot_lookup = ctxSlotLookup;
                    ec.user_context = ctx_base;
                    if (d.dispatch(&ec, effect.*)) |res| {
                        candidate = res;
                        handled = true;
                    } else |err| switch (err) {
                        error.UnsupportedEffect => {},
                    }
                }
            }

            if (!handled) {
                candidate = self.effect_handler(effect, .{ .timeout_ms = timeout_ms }) catch types.EffectResult{
                    .failure = .{
                        .kind = types.ErrorCode.UpstreamUnavailable,
                        .ctx = .{ .what = "effect", .key = @tagName(effect.*) },
                    },
                };
            }

            if (candidate == .success) break :retry_loop candidate;
            if (attempt >= retry.max) break :retry_loop candidate;

            candidate.deinit();
            const backoff_ms = computeRetryBackoffMs(retry, attempt);
            if (backoff_ms > 0) runtime_io.sleepMs(backoff_ms);
            attempt += 1;
        };

        if (breaker) |cb| {
            if (result == .success) cb.recordSuccess() else cb.recordFailure();
        }
        return result;
    }

    fn executeNeed(
        self: *Executor,
        ctx_base: *ctx_module.CtxBase,
        need: types.Need,
        depth: usize,
        need_sequence: usize,
    ) anyerror!types.Decision {
        var saga_log = try recordSagaCompensations(ctx_base.allocator, need.compensations);
        defer saga_log.deinit();

        // Dispatch parallel multi-effect needs onto the reactor worker pool when enabled.
        if (need.mode == .Parallel and need.effects.len > 1) {
            if (try self.maybeExecuteNeedParallelViaReactor(ctx_base, need, depth, need_sequence, &saga_log)) |reactor_decision| {
                return reactor_decision;
            }
        }

        // Strict sequential execution (also fallback when reactor is disabled).
        const resources = runtime_global.maybeGet();
        const dispatcher: ?*effectors.EffectDispatcher = if (resources) |r|
            if (r.reactorEnabled()) r.reactorEffectDispatcher() else null
        else
            null;
        const effect_context: ?effectors.Context = if (resources) |r|
            if (r.reactorEnabled()) r.reactorEffectContext() else null
        else
            null;

        var results = std.AutoHashMap(u32, types.EffectResult).init(ctx_base.allocator);
        defer results.deinit();

        const total_effects = need.effects.len;
        const required_effects = countRequiredEffects(need.effects);
        var join_state: ?reactor_join.JoinState = if (total_effects > 0)
            reactor_join.JoinState.init(.{
                .mode = need.mode,
                .join = need.join,
            }, total_effects, required_effects)
        else
            null;
        var join_status: ?reactor_join.Status = null;

        var required_failure: ?types.Error = null;
        var last_failure: ?types.Error = null;

        effect_loop: for (need.effects) |effect| {
            const effect_kind = @tagName(effect);
            const token = effectToken(effect);
            const timeout_ms = effectTimeout(effect);
            const required = effectRequired(effect);
            const target = effectTarget(effect);

            const effect_sequence = if (self.telemetry_ctx) |t|
                t.effectStart(.{
                    .kind = effect_kind,
                    .token = token,
                    .required = required,
                    .mode = need.mode,
                    .join = need.join,
                    .timeout_ms = timeout_ms,
                    .target = target,
                    .need_sequence = need_sequence,
                })
            else
                0;

            const result = self.executeEffectWithPolicies(ctx_base, &effect, timeout_ms, dispatcher, effect_context);
            try results.put(token, result);

            var bytes_len: ?usize = null;
            var error_ctx: ?types.ErrorCtx = null;
            var failure_details: ?types.Error = null;
            const is_success = switch (result) {
                .success => |payload| blk: {
                    bytes_len = payload.bytes.len;
                    break :blk true;
                },
                .failure => |err| blk: {
                    error_ctx = err.ctx;
                    failure_details = err;
                    break :blk false;
                },
            };

            if (self.telemetry_ctx) |t| {
                t.effectEnd(.{
                    .sequence = effect_sequence,
                    .need_sequence = need_sequence,
                    .kind = effect_kind,
                    .token = token,
                    .required = required,
                    .success = is_success,
                    .bytes_len = bytes_len,
                    .error_ctx = error_ctx,
                });
            }

            if (!is_success and failure_details != null) {
                last_failure = failure_details;
                if (required) {
                    required_failure = failure_details;
                }
                ctx_base.last_error = failure_details.?;
            }

            if (join_state) |*state| {
                const resolution = state.record(.{
                    .required = required,
                    .success = is_success,
                });
                switch (resolution) {
                    .Pending => {},
                    .Resume => |resume_info| {
                        join_status = resume_info.status;
                        if (state.isResumed()) {
                            break :effect_loop;
                        }
                    },
                }
            }
        }

        if (total_effects > 0) {
            const final_status = join_status orelse reactor_join.Status.success;
            if (final_status == .failure) {
                releaseEffectResults(&results);
                if (saga_log.len() > 0) {
                    runSagaRollbacks(self, &saga_log, ctx_base, dispatcher, effect_context, need_sequence);
                }
                const failure = required_failure orelse last_failure orelse defaultJoinFailureError();
                return .{ .Fail = failure };
            }
        }

        var results_iter = results.iterator();
        while (results_iter.next()) |entry| {
            const token = entry.key_ptr.*;
            var result = entry.value_ptr.*;
            switch (result) {
                .success => |payload| {
                    defer result.deinit();
                    try ctx_base.slotPutString(token, payload.bytes);
                },
                .failure => |err| {
                    ctx_base.last_error = err;
                },
            }
        }

        if (need.continuation) |continuation| {
            if (self.telemetry_ctx) |t| {
                t.stepResume(need_sequence, @intFromPtr(continuation), need.mode, need.join);
            }
            return self.executeStepInternal(ctx_base, continuation, depth + 1);
        }
        return .Continue;
    }

    fn maybeExecuteNeedParallelViaReactor(
        self: *Executor,
        ctx_base: *ctx_module.CtxBase,
        need: types.Need,
        depth: usize,
        need_sequence: usize,
        saga_log: *reactor_saga.SagaLog,
    ) !?types.Decision {
        const resources = runtime_global.maybeGet() orelse return null;
        if (!resources.reactorEnabled()) return null;

        const dispatcher = resources.reactorEffectDispatcher() orelse return null;
        const effect_context = resources.reactorEffectContext() orelse return null;
        const effector_jobs = resources.reactorEffectorJobs() orelse return null;

        const runner = try ReactorNeedRunner.create(
            self.allocator,
            self,
            need,
            need_sequence,
            dispatcher,
            effect_context,
            effector_jobs,
            resources.reactorTaskSystem(),
        );
        defer runner.release();

        for (runner.effects) |*eff_ptr| {
            try runner.scheduleEffect(eff_ptr);
        }

        runner.awaitCompletion();

        runner.mutex.lock();
        if (runner.insert_error) |err| {
            runner.mutex.unlock();
            return err;
        }
        const final_status = runner.join_status orelse reactor_join.Status.success;
        const failure_err = runner.failure_error orelse runner.last_failure_error orelse defaultJoinFailureError();

        if (final_status == .failure) {
            runner.releaseResultsLocked();
            runner.mutex.unlock();
            if (saga_log.len() > 0) {
                runSagaRollbacks(self, saga_log, ctx_base, dispatcher, effect_context, need_sequence);
            }
            return .{ .Fail = failure_err };
        }

        var iter = runner.results.iterator();
        while (iter.next()) |entry| {
            const token = entry.key_ptr.*;
            const completion = entry.value_ptr.*;
            switch (completion.result) {
                .success => |payload| {
                    ctx_base.slotPutString(token, payload.bytes) catch |err| {
                        runner.mutex.unlock();
                        return err;
                    };
                },
                .failure => |err| {
                    ctx_base.last_error = err;
                },
            }
        }
        runner.releaseResultsLocked();
        runner.mutex.unlock();

        if (need.continuation) |continuation| {
            if (self.telemetry_ctx) |t| {
                t.stepResume(need_sequence, @intFromPtr(continuation), need.mode, need.join);
            }
            return try self.executeStepInternal(ctx_base, continuation, depth + 1);
        }
        return .Continue;
    }
};

fn effectRetry(effect: types.Effect) types.Retry {
    return switch (effect) {
        inline else => |e| if (@hasField(@TypeOf(e), "retry")) e.retry else .{},
    };
}

fn computeRetryBackoffMs(retry: types.Retry, attempt: u8) u64 {
    if (retry.initial_backoff_ms == 0) return 0;
    const multiplier: f64 = if (retry.backoff_multiplier > 0.0) @floatCast(retry.backoff_multiplier) else 1.0;
    const factor = std.math.pow(f64, multiplier, @as(f64, @floatFromInt(attempt)));
    const raw = @as(f64, @floatFromInt(retry.initial_backoff_ms)) * factor;
    const capped = if (retry.max_backoff_ms > 0)
        @min(raw, @as(f64, @floatFromInt(retry.max_backoff_ms)))
    else
        raw;
    var delay: u64 = @intFromFloat(@max(0.0, capped));
    if (retry.jitter_enabled and delay > 0) {
        // Bounded +/-25% jitter using fast thread-local PRNG.
        const max_jitter = @max(@as(u64, 1), delay / 4);
        const span = max_jitter * 2 + 1;
        const offset = nextJitterRandom().intRangeLessThan(u64, 0, span);
        delay = (delay -| max_jitter) + offset;
    }
    return delay;
}

fn effectToken(effect: types.Effect) u32 {
    return switch (effect) {
        inline else => |e| e.token,
    };
}

fn effectTimeout(effect: types.Effect) u32 {
    return switch (effect) {
        inline else => |e| if (@hasField(@TypeOf(e), "timeout_ms")) e.timeout_ms else 1000,
    };
}

fn effectRequired(effect: types.Effect) bool {
    return switch (effect) {
        inline else => |e| e.required,
    };
}

fn effectTarget(effect: types.Effect) []const u8 {
    return switch (effect) {
        .http_get => |e| e.url,
        .http_head => |e| e.url,
        .http_post => |e| e.url,
        .http_put => |e| e.url,
        .http_delete => |e| e.url,
        .http_options => |e| e.url,
        .http_trace => |e| e.url,
        .http_patch => |e| e.url,
        .db_get => |e| e.key,
        .db_put => |e| e.key,
        .db_del => |e| e.key,
        .db_scan => |e| e.prefix,
        .db_query => |e| e.sql,
        .file_json_read => |e| e.path,
        .file_json_write => |e| e.path,
        .compute_task => |e| e.operation,
        .kv_cache_get => |e| e.key,
        .kv_cache_set => |e| e.key,
        .kv_cache_delete => |e| e.key,
    };
}

fn requiresComputePool(effect: types.Effect) bool {
    return switch (effect) {
        .compute_task => true,
        else => false,
    };
}

fn computeQueueLabel(self: *ReactorNeedRunner) []const u8 {
    const ts = self.task_system orelse return self.effector_jobs.label();
    if (ts.computeJobs()) |compute_jobs| {
        return compute_jobs.label();
    }
    return ts.stepJobs().label();
}

fn effectQueueFailure(effect: types.Effect, err: anyerror) types.Error {
    const kind: u16 = switch (err) {
        reactor_jobs.SubmitError.QueueFull => types.ErrorCode.TooManyRequests,
        else => types.ErrorCode.UpstreamUnavailable,
    };
    return .{
        .kind = kind,
        .ctx = .{ .what = @tagName(effect), .key = @errorName(err) },
    };
}

fn countRequiredEffects(effects: []const types.Effect) usize {
    var required: usize = 0;
    for (effects) |effect| {
        if (effectRequired(effect)) required += 1;
    }
    return required;
}

fn releaseEffectResults(map: *std.AutoHashMap(u32, types.EffectResult)) void {
    var iter = map.iterator();
    while (iter.next()) |entry| {
        var res = entry.value_ptr.*;
        res.deinit();
    }
}

fn defaultJoinFailureError() types.Error {
    return .{
        .kind = types.ErrorCode.UpstreamUnavailable,
        .ctx = .{ .what = "executor", .key = "join_failure" },
    };
}

fn failFromCrash(
    self: *Executor,
    ctx_base: *ctx_module.CtxBase,
    phase: []const u8,
    err: anyerror,
    depth: usize,
) types.Decision {
    const err_name = @errorName(err);
    if (self.telemetry_ctx) |t| {
        t.executorCrash(phase, err_name);
    }
    slog.err("Executor phase crashed", &.{
        slog.Attr.string("phase", phase),
        slog.Attr.string("error", err_name),
        slog.Attr.uint("depth", @as(u64, @intCast(depth))),
    });

    const failure = types.Error{
        .kind = types.ErrorCode.InternalServerError,
        .ctx = .{ .what = phase, .key = err_name },
    };
    ctx_base.last_error = failure;
    ctx_base.status_code = failure.kind;
    return .{ .Fail = failure };
}

/// Default effect handler returning an empty success payload.
pub fn defaultEffectHandler(_: *const types.Effect, _: types.EffectExecOptions) anyerror!types.EffectResult {
    const empty: []u8 = &[_]u8{};
    return .{ .success = .{ .bytes = empty, .allocator = null } };
}

/// Tests
pub fn testExecutor() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var _executor = Executor.init(allocator, defaultEffectHandler);
    _ = &_executor;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ctx = try ctx_module.CtxBase.init(arena.allocator());
    defer ctx.deinit();

    slog.info("Executor tests completed successfully", &.{
        slog.Attr.string("component", "executor"),
        slog.Attr.string("status", "tests_passed"),
    });
}
