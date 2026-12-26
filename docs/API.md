# Zerver API Reference (Zig 0.17.1)

This is the authoritative API reference for Zerver's public surface (`src/zerver/root.zig`). Every symbol, field, and signature in this document is verified against the current Zig 0.17.1 codebase (`minimum_zig_version = "0.17.0"`).

> **Thesis:** *Observability isn't a feature you add later—it's the architecture.*
> Pure steps declare typed `CtxView` slot reads/writes and return explicit `Decision` / `Effect` / `Need` values; the impure runtime owns all I/O and automatically emits traces, timelines, metrics, and OpenTelemetry spans.

---

## Table of Contents

1. [Core Thesis & Pure/Impure Boundary (`std.Io` & `runtime_io`)](#1-core-thesis--pureimpure-boundary)
2. [Slots & Compile-Time Access Control (`SlotSchema`, `CtxView`, `CtxBase`)](#2-slots--compile-time-access-control)
3. [Steps, Decisions, Effects & Static Pipeline Validation](#3-steps-decisions-effects--static-pipeline-validation)
4. [Server, Routing, Executor & Reactor](#4-server-routing-executor--reactor)
5. [Built-In Observability (`Tracer`, `Telemetry`, `OtelExporter`, `slog`)](#5-built-in-observability)
6. [SQL Layer & Step Testing (`zerver.sql`, `ReqTest`)](#6-sql-layer--step-testing)
7. [Multi-Process Hot Reload (`zingest`, `zupervisor`, IPC, `dll_abi`, `FileWatcher`)](#7-multi-process-hot-reload)
8. [Build & Test Commands](#8-build--test-commands)

---

## 1. Core Thesis & Pure/Impure Boundary

Zig 0.17.1 passes I/O capabilities explicitly via `std.Io`. That language design maps directly onto Zerver's architecture:

- **Pure step code** receives `*zerver.CtxBase` or `*zerver.CtxView(...)`. It **never** receives `std.Io` and cannot perform ambient filesystem, clock, network, or database I/O. Every external dependency must be returned explicitly as a `Decision.need`.
- **Impure runtime components** (`Server`, `Executor`, `Reactor`, `Tracer`, `OtelExporter`, `slog`, `FileWatcher`, `zingest`, `zupervisor`) own all I/O through `zerver.runtime_io` (`src/zerver/runtime/io.zig`).

### `zerver.runtime_io` (`src/zerver/runtime/io.zig`)

| Symbol | Signature | Description |
| --- | --- | --- |
| `setGlobalIo` | `fn setGlobalIo(new_io: std.Io) void` | Register the process-level `std.Io` (typically `init.io` from `pub fn main(init: std.process.Init)`). |
| `clearGlobalIo` | `fn clearGlobalIo() void` | Clear the registered `std.Io` and fall back to the default single-threaded backend. |
| `io` | `fn io() std.Io` | Return the active runtime `std.Io`, falling back to `std.Io.Threaded.global_single_threaded.io()`. |
| `nowNs` | `fn nowNs() i128` | Wall-clock Unix epoch timestamp in nanoseconds. |
| `nowUs` | `fn nowUs() i64` | Wall-clock Unix epoch timestamp in microseconds. |
| `nowMs` | `fn nowMs() i64` | Wall-clock Unix epoch timestamp in milliseconds. |
| `nowSec` | `fn nowSec() i64` | Wall-clock Unix epoch timestamp in seconds. |
| `monotonicNs` | `fn monotonicNs() i128` | Monotonic `.awake` timestamp in nanoseconds (for latency measurement). |
| `monotonicMs` | `fn monotonicMs() i64` | Monotonic `.awake` timestamp in milliseconds. |
| `sleepNs` | `fn sleepNs(ns: u64) void` | Sleep using the runtime `std.Io` `.awake` clock. |
| `sleepMs` | `fn sleepMs(ms: u64) void` | Sleep for `ms` milliseconds via `sleepNs`. |
| `Mutex` | `struct` | Non-cancelable mutex backed by `std.Io.Mutex` (`lock()`, `tryLock()`, `unlock()`). |
| `Condition` | `struct` | Condition variable backed by `std.Io.Condition` (`wait(mutex)`, `timedWait(mutex, timeout_ns)`, `signal()`, `broadcast()`). |

```zig
pub fn main(init: std.process.Init) !void {
    zerver.runtime_io.setGlobalIo(init.io);
    const allocator = init.gpa;
    // Construct Server, register routes, listen...
    _ = allocator;
}
```

---

## 2. Slots & Compile-Time Access Control

Per-request state is stored in typed **Slots** keyed by `u32` identifiers derived from a user-defined enum via Zig 0.17.1's `@backingInt` / `@fromBackingInt`.

### `SlotSchema` (`src/zerver/core/core.zig`)

```zig
pub fn SlotSchema(comptime SlotEnum: type, comptime slotTypeFn: anytype) type
```

Binds a slot enum to its type-mapping function (`fn (comptime SlotEnum) type`) and provides:

| Member | Description |
| --- | --- |
| `Slot` | Re-exported `SlotEnum` type. |
| `slotId(comptime slot: SlotEnum) u32` | Converts a slot enum tag into its numeric `u32` ID via `@intCast(@backingInt(slot))`. |
| `TypeOf(comptime slot: SlotEnum) type` | Resolves the Zig type associated with `slot`. |
| `verifyExhaustive() void` | Compile-time check ensuring `slotTypeFn` resolves a valid type for every enum variant (iterating `field_values` and reconstructing tags with `@fromBackingInt`). |

```zig
const BlogSlot = enum(u32) { PostId = 1, PostJson = 2 };

fn BlogSlotType(comptime slot: BlogSlot) type {
    return switch (slot) {
        .PostId => []const u8,
        .PostJson => []const u8,
    };
}

const Schema = zerver.SlotSchema(BlogSlot, BlogSlotType);
comptime {
    Schema.verifyExhaustive();
}
```

### `CtxView` (`src/zerver/core/ctx.zig`)

```zig
pub fn CtxView(comptime spec: anytype) type
```

Generates a compile-time access-controlled wrapper over `*CtxBase`.

| Spec Field | Required | Default | Description |
| --- | --- | --- | --- |
| `slotTypeFn` | Yes | — | `fn (comptime slot_tag) type` mapping each slot enum tag to its Zig type. |
| `reads` | No | `&.{}` | Slice/tuple of slot tags permitted for reads. |
| `writes` | No | `&.{}` | Slice/tuple of slot tags permitted for writes. |
| `allow_write_read` | No | `true` | Whether `require()` may read slots listed only in `.writes`. Set `false` for strict read/write separation. |

Generated struct members:

- `base: *CtxBase` — underlying per-request context.
- `pub const __reads`, `pub const __writes` — metadata inspected by `zerver.step()` for static pipeline validation.
- `require(self, comptime slot_tag) !SlotTypeFn(slot_tag)` — compile-time checked read; returns `error.SlotMissing` if not populated.
- `optional(self, comptime slot_tag) !?SlotTypeFn(slot_tag)` — compile-time checked read (declared in `.reads` or `.writes`); returns `null` if absent.
- `put(self, comptime slot_tag, value: SlotTypeFn(slot_tag)) !void` — compile-time checked write (declared in `.writes`).

Attempting to access an undeclared slot triggers a `@compileError` naming the offending slot tag.

### `CtxBase` (`src/zerver/core/ctx.zig`)

Per-request context holding HTTP metadata, inline 64-slot runtime type-checked storage (`inline_slots` / `inline_slot_types` with lazy `overflow_slots` and `error.SlotTypeMismatch`), exit callbacks, and an optional attached `tracer: ?*Tracer` (`formatTimeline(allocator)`).

**Lifecycle & Metadata:**
- `init(allocator: std.mem.Allocator) !CtxBase` / `deinit(self: *CtxBase) void`
- `method(self) []const u8`, `path(self) []const u8`, `body: []const u8`
- `header(self, name: []const u8) ?[]const u8` (ASCII case-insensitive lookup)
- `param(self, name: []const u8) ?[]const u8`, `queryParam(self, name: []const u8) ?[]const u8`
- `clientIpText(self) []const u8`
- `ensureRequestId(self) void`, `requestId(self) []const u8`, `setRequestId(self, id: []const u8) void`
- `user(self) []const u8`, `setUser(self, sub: []const u8) void`, `roleAllow(self, roles, need) bool`
- `status(self) u16`, `elapsedMs(self) u64`, `lastError(self) ?types.Error`
- `idempotencyKey(self) []const u8` (reads `Idempotency-Key` header)
- `onExit(self, cb: ExitCallback) void`, `runExitCallbacks(self) void` (LIFO)
- `logDebug(self, comptime fmt: []const u8, args: anytype) void`

**Formatting, IDs & JSON:**
- `bufFmt(self, comptime fmt: []const u8, args: anytype) []const u8` (allocates from request allocator)
- `newId(self) []const u8` (timestamp-based ID via `runtime_io.nowNs()`)
- `toJson(self, value: anytype) ![]const u8`
- `json(self, comptime T: type) !T` (parses `self.body` into the request arena using `std.json.parseFromSliceLeaky`, so parsed string slices remain valid for the request lifetime)

**Slot Storage (internal / runtime token):**
- `_put(self, comptime slot_id: u32, value: anytype) !void` (string-like values normalized to `[]const u8`)
- `_get(self, comptime slot_id: u32, comptime T: type) !?T`
- `slotPutString(self, token: u32, value: []const u8) !void` (used by executors to store effect results)

**Effect Builder Helpers:**
- Database: `dbGet(token, key)`, `dbPut(token, key, value)`, `dbDel(token, key)`, `dbScan(token, prefix)`
- HTTP: `httpGet(token, url)`, `httpHead(token, url)`, `httpPost(token, url, body)`, `httpPut(token, url, body)`, `httpDelete(token, url)`, `httpPatch(token, url, body)`, `httpOptions(token, url)`
- Files: `fileJsonRead(token, file_path)`, `fileJsonWrite(token, file_path, data)`
- Compute: `computeTask(token, operation)`
- Cache: `kvCacheGet(token, key)`, `kvCacheSet(token, key, value, ttl_ms)`, `kvCacheDelete(token, key)`

**Execution, Response & Parameter Helpers:**
- `runEffects(self, effects: []const types.Effect) types.Decision` (`.Sequential`, `.all`, auto-continue)
- `runEffectsParallel(self, join: types.Join, effects: []const types.Effect) types.Decision` (`.Parallel`, custom `join`)
- `jsonResponse(self, status_code: u16, data: anytype) !types.Decision`
- `textResponse(self, status_code: u16, text: []const u8) types.Decision`
- `emptyResponse(self, status_code: u16) types.Decision`
- `paramRequired(self, name: []const u8, domain: []const u8) ![]const u8` (sets `last_error` to `NotFound`)
- `headerRequired(self, name: []const u8, domain: []const u8) ![]const u8` (sets `last_error` to `BadRequest`)

---

## 3. Steps, Decisions, Effects & Static Pipeline Validation

### Step & Decision Helpers (`src/zerver/core/core.zig`)

| Function | Signature | Description |
| --- | --- | --- |
| `step` | `fn step(comptime name: []const u8, comptime F: anytype) types.Step` | Wraps `fn (*CtxBase) !Decision` or `fn (*CtxView(...)) !Decision`. For `CtxView`, generates a trampoline and extracts `.reads`/`.writes` slot IDs for validation. |
| `routeChecked` | `fn routeChecked(comptime spec: types.RouteSpec) types.RouteSpec` | Validates `spec.before ++ spec.steps` at compile time via `comptimeValidatePipeline` and returns `spec`. |
| `routeCheckedWithOptions` | `fn routeCheckedWithOptions(comptime spec: types.RouteSpec, comptime options: PipelineValidationOptions) types.RouteSpec` | Compile-time route validator supporting `initial_slots` and `reject_duplicate_writers`. |
| `continue_` | `fn continue_() types.Decision` | Returns `.Continue` to advance to the next step. |
| `need` | `fn need(n: types.Need) types.Decision` | Returns `.{ .need = n }` to request runtime-managed effects. |
| `done` | `fn done(resp: types.Response) types.Decision` | Returns `.{ .Done = resp }` to finish with an HTTP response. |
| `fail` | `fn fail(kind: u16, what: []const u8, key: []const u8) types.Decision` | Returns `.{ .Fail = .{ .kind = kind, .ctx = .{ .what = what, .key = key } } }`. |

> Note: `Decision`'s variant name for effects is lowercase `.need` (`union(enum) { Continue, need: Need, Done: Response, Fail: Error }`).

### Static & Runtime Pipeline Validation (`src/zerver/core/core.zig`)

Verify that every slot read by a step was written by an earlier step (or pre-seeded in `initial_slots`), and optionally forbid duplicate writers.

| Symbol | Description |
| --- | --- |
| `ValidationIssueKind` | `enum { read_before_write, duplicate_writer }` |
| `ValidationIssue` | `{ kind: ValidationIssueKind, step_index: usize, step_name: []const u8, slot_id: u32 }` |
| `PipelineValidationOptions` | `{ initial_slots: []const u32 = &.{}, reject_duplicate_writers: bool = false }` |
| `PipelineValidationError` | `error{ ReadBeforeWrite, DuplicateWriter, OutOfMemory }` |
| `validatePipeline(steps)` | Zero-allocation runtime validator returning `PipelineValidationError!void`. |
| `validatePipelineDetailed(allocator, steps, options)` | Returns all detected `[]ValidationIssue` entries (caller owns slice). |
| `comptimeValidatePipeline(comptime steps)` | Fails compilation via `@compileError` on any read-before-write violation. |
| `comptimeValidatePipelineWithOptions(comptime steps, comptime options)` | Compile-time validator honoring `initial_slots` and `reject_duplicate_writers`. |

### Execution Policy Types (`src/zerver/core/types.zig`, `src/zerver/core/effect_interface.zig`)

- `Mode`: `enum { Parallel, Sequential }`
- `Join`: `enum { all, all_required, any, first_success }`
- `Need`: `{ effects: []const Effect, mode: Mode, join: Join, continuation: ?ResumeFn = null, compensations: []const Compensation = &.{} }`
- `CompensationTrigger`: `enum { on_failure, on_cancel }`
- `Compensation`: `{ label: []const u8 = "", trigger: CompensationTrigger = .on_failure, effect: Effect }` (executed in LIFO order on failure via `SagaLog`)
- `Retry`: `{ max: u8 = 0, initial_backoff_ms: u32 = 10, max_backoff_ms: u32 = 5000, backoff_multiplier: f32 = 1.5, jitter_enabled: bool = false }`
- `EffectExecOptions`: `{ timeout_ms: u32 = 1000 }`
- `EffectHandlerFn`: `*const fn (effect: *const Effect, opts: EffectExecOptions) anyerror!EffectResult`
- `Response`: `{ status: u16 = 200, headers: []const Header = &.{}, body: ResponseBody = .{ .complete = "" } }`
- `ResponseBody`: `union(enum) { complete: []const u8, streaming: StreamingBody }`
- `Error`: `{ kind: u16, ctx: ErrorCtx }` where `ErrorCtx = { what: []const u8, key: []const u8 = "" }`
- `ErrorCode`: RFC 9110 status constants (100–511), plus aliases `InvalidInput`, `InternalError`, `UpstreamUnavailable`, `Timeout`.
- `HttpStatus`: Canonical RFC 9110 status code namespace (`zerver.HttpStatus`).
- `RouteSpec`: `{ before: []const Step = &.{}, steps: []const Step }`
- `FlowSpec`: `{ slug: []const u8, before: []const Step = &.{}, steps: []const Step }`

### `Effect` Variants (`src/zerver/core/effect_interface.zig`)

Every exported `Effect` variant has a real runtime handler in `src/zerver/runtime/reactor/effectors.zig` (zero unimplemented stubs). Static constructors (`Effect.dbGet`, `Effect.dbPut`, `Effect.httpGet`, etc.) and compile-time slot-checked `CtxView` builders (`ctx.dbGet(.Slot, key)`, `ctx.dbPut(.Slot, key, val)`, `ctx.dbDel`, `ctx.dbScan`, `ctx.httpGet`, `ctx.httpPost`) are provided.

| Category | Variants |
| --- | --- |
| **HTTP** | `http_get`, `http_head`, `http_post`, `http_put`, `http_delete`, `http_options`, `http_trace`, `http_patch` (persistent pooled `std.http.Client`) |
| **Database** | `db_get`, `db_put`, `db_del`, `db_query` (uses `DbParam`: `null`, `int`, `float`, `text`, `blob`, `slot`), `db_scan` (SQLite-backed) |
| **File** | `file_json_read`, `file_json_write` (validated JSON via `std.Io.Dir`) |
| **Compute** | `compute_task` (`noop`, `echo`, `sha256`, `uppercase`, `lowercase`) |
| **KV Cache** | `kv_cache_get`, `kv_cache_set`, `kv_cache_delete` (thread-safe in-memory TTL cache) |

---

## 4. Server, Routing, Executor & Reactor

### `Server`, `Config` & `Address` (`src/zerver/impure/server.zig`)

```zig
pub const Address = struct {
    ip: [4]u8,
    port: u16,
};

pub const TraceMode = enum { off, auto, always };

pub const Config = struct {
    addr: Address,
    on_error: *const fn (*ctx_module.CtxBase) anyerror!types.Decision,
    debug: bool = false,
    trace_mode: TraceMode = .auto,
    emit_trace_header: ?bool = null,
    telemetry: telemetry.RequestTelemetryOptions = .{},
    allowed_content_types: ?[]const []const u8 = null,
    allowed_accept_types: ?[]const []const u8 = null,
    max_connections: usize = 256,
    worker_count: usize = 0, // 0 = auto clamp(cpu_count, 2, 16)
    keep_alive_timeout_ms: u32 = 15_000,
    max_header_bytes: usize = 8192,
    max_body_bytes: usize = 1024 * 1024,
};
```

Key `Server` methods:
- `init(allocator, cfg, effect_handler: zerver.EffectHandlerFn) !Server` / `deinit(self) void`
- `use(self, chain: []const types.Step) !void` — register global `before` middleware.
- `addRoute(self, method: types.Method, path: []const u8, spec: types.RouteSpec) !void`
- `addFlow(self, spec: types.FlowSpec) !void`
- `getAllRoutes(self, allocator) ![]Router.RouteInfo`
- `executePipeline(self, ctx_base, telemetry_ctx, before_steps, main_steps) !types.Decision`
- `handleRequest(self, request_text: []const u8, arena: std.mem.Allocator) !ResponseResult`
- `listen(self) !void` — bounded concurrent worker pool with HTTP/1.1 keep-alive and 503 backpressure when saturated.
- `stop(self) void` — graceful cross-platform shutdown (wakes `accept()` cleanly on Windows and POSIX).
- `boundPort(self) u16` — returns OS-assigned port when configured with `port = 0`.
- SSE helpers: `SSEEvent`, `formatSSEEvent(event, arena)`, `createSSEResponse(writer, context)`

### `Router(HandlerType)` (`src/zerver/routes/router.zig`)

`zerver.Router` is `router.Router(types.RouteSpec)`. Supports literal, `:param`, and wildcard segments, sorted longest-literal first, then fewer params, then declaration order.

- `init(allocator) !Self` / `deinit(self) void`
- `addRoute(self, method, path, handler) !void`
- `match(self, method, path, arena) !?RouteMatch`
- `getAllowedMethods(self, path, arena) ![]const u8`

### `AtomicRouter(HandlerType)` (`src/zerver/plugins/atomic_router.zig`)

`zerver.AtomicRouter` is `atomic_router.AtomicRouter(types.RouteSpec)` and `zerver.RouterLifecycle` is its lifecycle manager. Provides lock-free request-time reads with mutex-serialized copy-on-write swaps:

- `init(allocator) !Self` / `deinit(self) void`
- `addRoute(self, method, path, handler) !void`
- `match(self, method, path, arena) !?RouteMatch` (lock-free)
- `getAllowedMethods(self, path, arena) ![]const u8` (lock-free)
- `clone(self) !*RouterImpl`
- `swap(self, new_router: *RouterImpl) *RouterImpl` (returns old router for draining)

### `Executor` (`src/zerver/impure/executor.zig`)

Executes steps, handles `.need` effect batches and continuations, and emits telemetry/trace events. Supports both synchronous MVP execution and reactor-backed execution via `ReactorNeedRunner` when reactor resources are wired through `zerver.runtime_global`.

### `CircuitBreaker` & `CircuitBreakerPool` (`src/zerver/core/circuit_breaker.zig`)

- `CircuitBreakerState`: `enum { Closed, Open, HalfOpen }`
- `CircuitBreakerStats`: `{ state, failure_count, success_count, last_failure_time, last_state_change }`
- `CircuitBreaker.init(allocator, name, failure_threshold, success_threshold, timeout_ms) !CircuitBreaker`
  - `canExecute()`, `canExecuteAt(now)`, `recordSuccess()`, `recordSuccessAt(now)`, `recordFailure()`, `recordFailureAt(now)`, `getState()`, `getStats()`, `deinit()`
- `CircuitBreakerPool.init(allocator)`
  - `get(service_name, failure_threshold, success_threshold, timeout_ms) !*CircuitBreaker`
  - `getExisting(service_name) ?*CircuitBreaker`
  - `deinit()`

### Reactor Subsystems (`src/zerver/runtime/reactor/`)

| Module | Key Types | Role |
| --- | --- | --- |
| `zerver.libuv_reactor` | `Loop`, `Async`, `Timer`, `Work`, `RunMode`, `Error` | Zig wrapper around vendored `libuv` event loop (compiled as static lib `uv`). |
| `zerver.reactor_join` | `JoinState`, `Status` | Tracks effect completion across `all`, `all_required`, `any`, and `first_success`. |
| `zerver.reactor_job_system` | `JobSystem`, `InitOptions`, `Job`, `JobFn`, `WorkerInfo`, `SubmitError` | Bounded/unbounded worker pool backed by `runtime_io.Mutex`/`Condition`. |
| `zerver.reactor_task_system` | `TaskSystem`, `TaskSystemConfig`, `ComputePoolKind`, `TaskSystemError` | Coordinates continuation, compute, and optional async step worker pools. |
| `zerver.reactor_effectors` | `EffectDispatcher`, `Context` | Dispatches typed `Effect` requests onto worker pools. |
| `zerver.reactor_saga` | `SagaLog`, `SagaError` | In-memory LIFO log of `types.Compensation` entries (`init`, `deinit`, `record`, `pop`, `len`, `clear`). |
| `zerver.effector_resources` | `EffectorResources` | Minimal effector-only resource bundle to break circular business-logic deps. |
| `zerver.reactor_resources` | — | Full reactor resource bundle. |

---

## 5. Built-In Observability

### `Tracer` (`src/zerver/observability/tracer.zig`)

Records step/effect/job events with nanosecond precision via `runtime_io.monotonicNs()`. Uses inline stack storage for the first 16 events (zero heap allocations on typical requests) before spilling to heap.

- `init(allocator: std.mem.Allocator) Tracer` / `deinit(self: *Tracer) void`
- Recording methods: `recordRequestStart`, `recordStepStart`, `recordStepEnd`, `recordEffectStart`, `recordEffectEnd`, `recordNeedScheduled`, `recordStepResume`, `recordStepWait`, `recordEffectJobQueued`, `recordEffectJobStarted`, `recordEffectJobCompleted`, `recordStepJobEnqueued`, `recordStepJobStarted`, `recordStepJobCompleted`, `recordError`, `recordRequestEnd`
- Export methods:
  - `formatTimeline(self: *const Tracer, allocator: std.mem.Allocator) ![]u8` — renders a human-readable X-ray timeline showing step timings, outcomes, effect arrows, incomplete markers, and total elapsed latency.
  - `toJson(self: *Tracer, arena: std.mem.Allocator) ![]const u8` — exports compact JSON suitable for the `X-Zerver-Trace` header.

### `Telemetry` (`src/zerver/observability/telemetry.zig`)

Event-bus telemetry layer with a `Subscriber` vtable (`onEvent(*anyopaque, Event)`).

- `StepLayer`: `enum { global_before, route_before, main, continuation, system }`
- `RequestTelemetryOptions`, `InitOptions`, `buildInitOptions`, `RequestOutcome`, `Telemetry`, `stepLayerName`
- Event payloads covering request lifecycle, step lifecycle, need scheduling, effect lifecycle, continuation resumes, executor crashes, job enqueue/start/completed/taken/parked/resumed, and compute budget events.

### `OtelExporter` & `OtelConfig` (`src/zerver/observability/otel.zig`)

Exports OpenTelemetry OTLP JSON traces with **threshold-based span promotion**: internal job events are promoted into dedicated `INTERNAL` spans only when their queue wait or park duration crosses configured thresholds.

```zig
pub const OtelConfig = struct {
    endpoint: []const u8,
    service_name: []const u8 = "zerver",
    service_version: []const u8 = "0.1.0",
    environment: []const u8 = "development",
    headers: []const Header = &.{},
    instrumentation_scope_name: []const u8 = "zerver.telemetry",
    instrumentation_scope_version: []const u8 = "0.1.0",
    promote_queue_threshold_ms: i64 = 5,
    promote_park_threshold_ms: i64 = 5,
};
```

Also exports `Header`, `OtelExporter`, `parseHeaderList`, and `freeHeaderList`.

### `slog` (`src/zerver/observability/slog.zig`)

Thread-safe structured logging inspired by Go's `slog`.

- `Level`: `enum(i8) { Debug = -4, Info = 0, Warn = 4, Error = 8 }`
- `Attr`: constructors `string`, `enumeration`, `int`, `uint`, `float`, `bool`, `duration`
- `Handler`: `union(enum) { text: *TextHandler, json: *JSONHandler }`
- `Logger`, `TextHandler`, `JSONHandler`, `Record`
- Global functions: `setupDefaultLoggerWithFile`, `closeDefaultLoggerFile`, `setDefault`, `default`, `debug`, `info`, `warn`, `err`, `debugf`, `infof`, `warnf`, `errf`

---

## 6. SQL Layer & Step Testing

### `zerver.sql` (`src/zerver/sql/mod.zig`)

Backend-agnostic SQL interface with a vendored SQLite3 driver (`SQLITE_ENABLE_JSON1`, `SQLITE_THREADSAFE=1`):

- `zerver.sql.db`:
  - `Error`: `DriverNotRegistered`, `ConnectionFailed`, `StatementFailed`, `StepFailed`, `BindFailed`, `ColumnOutOfRange`, `TransactionNotSupported`, `InvalidState`, `InvalidParameter`, `Unsupported`
  - `ValueType` (`null`, `integer`, `float`, `text`, `blob`), `Value` (with `deinit(allocator)`), `BindValue`
  - `ConnectTarget` (`path`, `memory`, `uri`), `ConnectOptions` (`target`, `read_only`, `create_if_missing`, `use_uri`, `busy_timeout_ms`)
  - `StepState` (`row`, `done`), `Driver` vtable, `Connection`, `Statement`
- `zerver.sql.core`:
  - `ast`, `builder` (`SelectBuilder`, `BuildResult`), `renderer`
  - `SelectBuilder`: `init(allocator)`, `deinit()`, `from(table)`, `column(name)`, `columnsMany(names)`, `whereRaw(clause)`, `whereColumnEquals(column_name, value)`, `orderBy(column_name, direction)`, `limit(value)`, `build() !BuildResult`
- `zerver.sql.dialects`:
  - `interface` (dialect contract)
  - `sqlite` (`ffi`, `dialect`, `driver` exporting `driver: db.Driver`)

### `ReqTest` (`src/zerver/core/reqtest.zig`)

Isolated step testing harness requiring no HTTP server or socket.

| Method | Signature | Description |
| --- | --- | --- |
| `init` | `fn init(allocator) !ReqTest` | Initializes test arena and fresh `CtxBase`. |
| `deinit` | `fn deinit(self) void` | Frees context and arena. |
| `reset` | `fn reset(self) !void` | Resets context and retains arena capacity for reuse across tests. |
| `setParam` / `setQuery` / `setHeader` | `fn (self, name, value) !void` | Dupes strings into test arena and populates request metadata. |
| `seedSlot` | `fn seedSlot(self, comptime T, token: u32, value: T) !void` | Seeds a typed slot value in the test arena. |
| `seedSlotString` | `fn seedSlotString(self, token: u32, value: []const u8) !void` | Seeds a copied string slot value via `ctx.slotPutString`. |
| `seedSlotStringMove` | `fn seedSlotStringMove(self, token: u32, value: []const u8) !void` | Seeds a string slice without copying bytes (caller guarantees lifetime). |
| `runStep` | `fn runStep(self, step_def: types.Step) !types.Decision` | Executes a `types.Step` produced by `zerver.step(...)`. |
| `callStep` | `fn callStep(self, step_fn) !types.Decision` | Calls a raw step function pointer directly. |
| `assertContinue` | `fn assertContinue(self, decision) !void` | Asserts `.Continue`. |
| `assertNeed` | `fn assertNeed(self, decision) !types.Need` | Asserts `.need` and returns the inner `types.Need`. |
| `assertDone` | `fn assertDone(self, decision, expected_status: u16) !void` | Asserts `.Done` with matching HTTP status. |
| `assertFail` | `fn assertFail(self, decision, expected_kind: u16) !void` | Asserts `.Fail` with matching error code. |

---

## 7. Multi-Process Hot Reload

Zerver ships two cooperating executables for crash-isolated, zero-downtime hot reload:

- **`zingest`** (`src/zingest/main.zig`): Lightweight HTTP ingest server (`PORT`, default `8080`) that forwards requests over IPC to `zupervisor`.
- **`zupervisor`** (`src/zupervisor/main.zig`): Supervisor process that watches `ZERVER_FEATURE_DIR` (default `zig-out/lib`), dynamically loads feature DLLs, swaps routes atomically via `AtomicRouter`, and isolates feature crashes from HTTP ingress.

### Cross-Platform IPC (`ZERVER_IPC_ADDR`)

Both `zingest` and `zupervisor` read the IPC endpoint from:
1. `ZERVER_IPC_ADDR` (preferred cross-platform env var)
2. `ZERVER_IPC_SOCKET` (legacy fallback)
3. Platform default (`defaultEndpoint()` — Unix domain socket on POSIX, TCP loopback on Windows)

Shared protocol types live in `zerver.ipc_types` (`src/zerver/ipc/types.zig`): `HttpMethod`, `Header`, `IPCRequest`, `IPCResponse`, `IPCError`, `ErrorCode`.

### Canonical `dll_abi.ServerAdapter` (`src/zerver/ipc/dll_abi.zig`)

`extern struct` with compile-time assertions guaranteeing exact size (`7 * @sizeOf(*anyopaque)`) and pointer alignment across 32-bit and 64-bit targets:

```zig
pub const ServerAdapter = extern struct {
    router: *anyopaque,
    runtime_resources: *anyopaque,
    addRoute: AddRouteFn,
    setStatus: SetStatusFn,
    setHeader: SetHeaderFn,
    setBody: SetBodyFn,
    getPath: GetPathFn,
};
```

Also exports `Method` (`enum(c_int)`), `RequestContext` (opaque), `ResponseBuilder` (opaque), `HandlerFn`, `SetStatusFn`, `SetHeaderFn`, `SetBodyFn`, `GetPathFn`, `AddRouteFn`, `FeatureInitFn`, `FeatureShutdownFn`, and `FeatureVersionFn`.

### Cross-Platform `FileWatcher` (`src/zerver/plugins/file_watcher.zig`)

Watches a directory for dynamic library updates using:
- **macOS / BSD:** `kqueue`
- **Linux:** `inotify`
- **Windows:** directory snapshot polling

Methods: `init(allocator, watch_path) !FileWatcher`, `deinit()`, `poll() !?[]const u8`, `wait(timeout_ms: u32) !?[]const u8`.

---

## 8. Build & Test Commands

All commands below match `build.zig` exactly:

| Command | Description |
| --- | --- |
| `zig build` | Compile all libraries and executables (`zerver`, `zerver_example`, `blog_crud_example`, `slot_effect_demo`, `zingest`, `zupervisor`). |
| `zig build test` | Run all test suites (`unit_tests`, `reactor_tests`, `zupervisor_tests`, `integration_tests`). |
| `zig build bench` | Build and run `benchmarks/bench.zig` in `ReleaseFast` (router, server pipeline, trace overhead, concurrent HTTP/1.1 keep-alive TCP, SQLite effects). |
| `zig build unit_tests` | Run core, ctx, router, SQL, reqtest, circuit breaker, error renderer, and bootstrap unit tests. |
| `zig build reactor_tests` | Run libuv smoke test + join, job system, effectors, libuv, saga, and task system tests. |
| `zig build zupervisor_tests` | Run zupervisor slot-effect integration tests. |
| `zig build integration_tests` | Run RFC 9110, RFC 9112, and router functionality integration tests. |
| `zig build libuv_smoke` | Run only the libuv smoke test. |
| `zig build run` | Run the main Zerver server (`main.zig`). |
| `zig build run_blog` | Run the flagship blog CRUD example (`examples/blog_crud.zig`, supports `--smoke`). |
| `zig build run_slot_demo` | Run the slot-effect pipeline demo (`examples/slot_effect_simple_demo.zig`). |
| `zig build run_zingest` | Run the Zingest HTTP ingest server. |
| `zig build run_zupervisor` | Run the Zupervisor process with hot reload. |
| `zig build docs` | Generate Zig autodocs into `zig-out/docs`. |
| `zig build fmt` | Format `build.zig`, `main.zig`, `src`, `examples`, `tests`, and `tools`. |
