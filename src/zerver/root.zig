// src/zerver/root.zig
/// Zerver: A backend framework for Zig centered on observability as architecture.
///
/// Pure steps declare typed `CtxView` slot reads/writes and return explicit
/// `Decision`/`Effect`/`Need` values; the impure runtime owns all I/O.

// ============================================================================
// Core Types & Context
// ============================================================================

/// Request-scoped context storing headers, params, inline type-checked slots, and callbacks.
pub const CtxBase = ctx_module.CtxBase;
/// Compile-time-checked typed view over `CtxBase` slots.
pub const CtxView = ctx_module.CtxView;
/// Exhaustive compile-time slot schema tying a slot enum to its type mapping function.
pub const SlotSchema = core.SlotSchema;

/// Explicit outcome returned by every step (`Continue`, `need`, `Done`, `Fail`).
pub const Decision = types.Decision;
/// Effect request descriptor paired with execution mode, join strategy, and compensations.
pub const Need = types.Need;
/// Execution mode for multiple effects (`Parallel`, `Sequential`).
pub const Mode = types.Mode;
/// Join strategy for waiting on multiple effects.
pub const Join = types.Join;

/// Declarative description of runtime-managed I/O requested by a step.
pub const Effect = types.Effect;
/// Result returned by executing an `Effect`.
pub const EffectResult = types.EffectResult;
/// Execution options passed to custom effect handlers.
pub const EffectExecOptions = types.EffectExecOptions;
/// Function pointer signature for custom or mock effect handlers.
pub const EffectHandlerFn = types.EffectHandlerFn;

/// HTTP response value (complete or streaming body).
pub const Response = types.Response;
/// Response body union (`complete` or `streaming`).
pub const ResponseBody = types.ResponseBody;
/// Streaming response body descriptor for SSE and chunked output.
pub const StreamingBody = types.StreamingBody;
/// HTTP header name/value pair.
pub const Header = types.Header;
/// HTTP method enum (RFC 9110).
pub const Method = types.Method;
/// Canonical HTTP status code namespace.
pub const HttpStatus = http_status.HttpStatus;

/// Structured error with HTTP-compatible kind code and diagnostic context.
pub const Error = types.Error;
/// Canonical HTTP error code constants.
pub const ErrorCode = types.ErrorCode;
/// Diagnostic domain/key context attached to an `Error`.
pub const ErrorCtx = types.ErrorCtx;
/// Basic retry policy for outbound effects.
pub const Retry = types.Retry;
/// Compensating action descriptor for saga-style rollback.
pub const Compensation = types.Compensation;
/// Trigger condition for executing a compensating action.
pub const CompensationTrigger = types.CompensationTrigger;

/// Pipeline step unit with name, trampoline function, and slot read/write metadata.
pub const Step = types.Step;
/// Route definition pairing optional `before` hooks with main `steps`.
pub const RouteSpec = types.RouteSpec;
/// Slug-addressed flow endpoint specification.
pub const FlowSpec = types.FlowSpec;

// ============================================================================
// Step, Decision & Pipeline Validation Helpers
// ============================================================================

/// Wrap a typed `*CtxBase` or `*CtxView(...)` function into a `Step`.
pub const step = core.step;
/// Return `Decision.Continue` to advance to the next step.
pub const continue_ = core.continue_;
/// Return `Decision.Done` with an HTTP response.
pub const done = core.done;
/// Return `Decision.Fail` with an error code and diagnostic context.
pub const fail = core.fail;
/// Return `Decision.need` to request runtime-managed I/O effects.
pub const need = core.need;

/// Construct a `RouteSpec` and validate `spec.before ++ spec.steps` at compile time.
pub const routeChecked = core.routeChecked;
/// Construct a `RouteSpec` and validate `spec.before ++ spec.steps` at compile time with options.
pub const routeCheckedWithOptions = core.routeCheckedWithOptions;
/// Zero-allocation runtime validator ensuring read-after-write slot ordering.
pub const validatePipeline = core.validatePipeline;
/// Detailed runtime validator returning all detected `ValidationIssue` entries.
pub const validatePipelineDetailed = core.validatePipelineDetailed;
/// Compile-time validator ensuring read-after-write slot ordering.
pub const comptimeValidatePipeline = core.comptimeValidatePipeline;
/// Compile-time validator with custom pre-seeded slots and duplicate-writer checks.
pub const comptimeValidatePipelineWithOptions = core.comptimeValidatePipelineWithOptions;

/// Kind of slot dependency issue detected by pipeline validation.
pub const ValidationIssueKind = core.ValidationIssueKind;
/// Single slot dependency issue found while validating a step pipeline.
pub const ValidationIssue = core.ValidationIssue;
/// Configuration for pipeline slot validation (initial slots, duplicate writer checks).
pub const PipelineValidationOptions = core.PipelineValidationOptions;
/// Error set returned by `validatePipeline`.
pub const PipelineValidationError = core.PipelineValidationError;

// ============================================================================
// Server, Routing, Fault-Tolerance & Security
// ============================================================================

/// HTTP server instance type.
pub const Server = server.Server;
/// Server configuration struct.
pub const Config = server.Config;
/// Network address type used by `Server`.
pub const Address = server.Address;
/// Default `Router` instantiated with `RouteSpec`.
pub const Router = router.Router(types.RouteSpec);
/// Lock-free swappable `AtomicRouter` instantiated with `RouteSpec`.
pub const AtomicRouter = plugins.atomic_router.AtomicRouter(types.RouteSpec);
/// Lifecycle manager for `AtomicRouter`.
pub const RouterLifecycle = plugins.atomic_router.RouterLifecycle(types.RouteSpec);
/// Effect execution engine.
pub const Executor = executor.Executor;
/// Circuit breaker for protecting outbound dependencies.
pub const CircuitBreaker = circuit_breaker.CircuitBreaker;
/// Pool of named circuit breakers.
pub const CircuitBreakerPool = circuit_breaker.CircuitBreakerPool;
/// Saga compensation log recording compensating actions during orchestration.
pub const SagaLog = runtime.reactor.saga.SagaLog;
/// Shared outbound HTTP and SQL security policies and validators.
pub const security = @import("core/security.zig");

// ============================================================================
// Observability
// ============================================================================

/// Request tracer type.
pub const Tracer = tracer_module.Tracer;
/// Telemetry event hub type.
pub const Telemetry = telemetry.Telemetry;
/// OpenTelemetry span/metrics exporter.
pub const OtelExporter = otel.OtelExporter;
/// OpenTelemetry exporter configuration.
pub const OtelConfig = otel.OtelConfig;
/// Structured logging module.
pub const slog = @import("observability/slog.zig");

// ============================================================================
// SQL & Testing
// ============================================================================

/// Backend-agnostic SQL interface, query builder AST, renderer, and SQLite dialect/driver.
pub const sql = @import("sql/mod.zig");
/// Isolated step testing harness type.
pub const ReqTest = reqtest_module.ReqTest;

// ============================================================================
// Grouped Sub-Namespaces
// ============================================================================

/// Runtime I/O, configuration, resource bundles, and reactor internals.
pub const runtime = struct {
    /// Centralized Zig 0.17 `std.Io` bridge for Zerver's impure runtime.
    pub const io = @import("runtime/io.zig");
    /// Runtime configuration module.
    pub const config = @import("runtime/config.zig");
    /// Explicit runtime resource bundle module.
    pub const resources = @import("runtime/resources.zig");
    /// Process-wide runtime global state.
    pub const global = @import("runtime/global.zig");

    /// Reactor scheduling, join combinators, effectors, and saga orchestration.
    pub const reactor = struct {
        /// libuv-backed reactor implementation.
        pub const libuv = @import("runtime/reactor/libuv.zig");
        /// Reactor join combinators.
        pub const join = @import("runtime/reactor/join.zig");
        /// Reactor job scheduling system.
        pub const job_system = @import("runtime/reactor/job_system.zig");
        /// Reactor effector dispatch table.
        pub const effectors = @import("runtime/reactor/effectors.zig");
        /// Minimal effector-only reactor resources (avoids circular business-logic deps).
        pub const effector_resources = @import("runtime/reactor/effector_resources.zig");
        /// Reactor saga compensation orchestration.
        pub const saga = @import("runtime/reactor/saga.zig");
        /// Reactor task system.
        pub const task_system = @import("runtime/reactor/task_system.zig");
        /// Full reactor resource bundle.
        pub const resources = @import("runtime/reactor/resources.zig");
    };
};

/// Hot-reload plugins, atomic routing, DLL ABI, and IPC protocol types.
pub const plugins = struct {
    /// Filesystem watcher for hot-reload plugins.
    pub const file_watcher = @import("plugins/file_watcher.zig");
    /// Dynamic library loader for hot-reload plugins.
    pub const dll_loader = @import("plugins/dll_loader.zig");
    /// Dynamic library version tracking and draining.
    pub const dll_version = @import("plugins/dll_version.zig");
    /// Lock-free swappable router for hot-reload plugins.
    pub const atomic_router = @import("plugins/atomic_router.zig");
    /// Versioned C-ABI boundary for hot-reload plugin DLLs.
    pub const dll_abi = @import("ipc/dll_abi.zig");
    /// IPC protocol types shared between Zingest and Zupervisor.
    pub const ipc_types = @import("ipc/types.zig");
};

// ============================================================================
// Compatibility aliases
// ============================================================================

pub const core = @import("core/core.zig");
pub const types = @import("core/types.zig");
pub const ctx_module = @import("core/ctx.zig");
pub const error_renderer_module = @import("core/error_renderer.zig");
pub const http_status = @import("core/http_status.zig");
pub const ErrorRenderer = error_renderer_module.ErrorRenderer;
pub const circuit_breaker = @import("core/circuit_breaker.zig");
pub const reqtest_module = @import("core/reqtest.zig");
pub const util_helpers = @import("util/helpers.zig");

pub const server = @import("impure/server.zig");
pub const router = @import("routes/router.zig");
pub const routes = struct {
    pub const types = @import("routes/types.zig");
};
pub const executor = @import("impure/executor.zig");

pub const tracer_module = @import("observability/tracer.zig");
pub const telemetry = @import("observability/telemetry.zig");
pub const otel = @import("observability/otel.zig");

pub const runtime_io = runtime.io;
pub const runtime_config = runtime.config;
pub const runtime_global = runtime.global;
pub const RuntimeResources = runtime.resources.RuntimeResources;

pub const libuv_reactor = runtime.reactor.libuv;
pub const reactor_join = runtime.reactor.join;
pub const reactor_job_system = runtime.reactor.job_system;
pub const reactor_effectors = runtime.reactor.effectors;
pub const reactor_saga = runtime.reactor.saga;
pub const reactor_task_system = runtime.reactor.task_system;
pub const reactor_resources = runtime.reactor.resources;
pub const effector_resources = runtime.reactor.effector_resources;
pub const EffectorResources = runtime.reactor.effector_resources.EffectorResources;

pub const file_watcher = plugins.file_watcher;
pub const dll_loader = plugins.dll_loader;
pub const dll_version = plugins.dll_version;
pub const atomic_router = plugins.atomic_router;
pub const dll_abi = plugins.dll_abi;
pub const ipc_types = plugins.ipc_types;
