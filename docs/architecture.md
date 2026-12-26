# Zerver Architecture

This document explains how Zerver is structured on **Zig 0.17.1**, how requests flow through pure steps and the impure runtime, and where each subsystem lives. For exact signatures and types, see [**`docs/API.md`**](API.md).

---

## Core Thesis: Observability as Architecture

Zerver separates **pure business logic** from **impure runtime operations**:

1. **Pure Steps** operate on `*CtxBase` or a compile-time access-controlled `*CtxView(...)`. They **never** receive Zig 0.17.1's `std.Io` handle and cannot perform ambient filesystem, clock, network, or database I/O.
2. **Explicit Decisions** (`Continue`, `need`, `Done`, `Fail`) tell the runtime exactly what happens next. Side effects are data (`Effect` values inside `Decision.need`), not hidden calls.
3. **Impure Runtime** (`zerver.runtime_io`) owns `std.Io`, clocks, mutexes/conditions, HTTP transport, SQLite/libuv execution, structured logging, tracing, and OpenTelemetry export.

Because every step transition and every effect flows through the runtime, **traces, X-ray timelines, and OpenTelemetry spans emerge automatically from execution**.

---

## Module Map

| Area | Responsibility | Key Files |
| --- | --- | --- |
| **Public API Entry** | Re-exports all stable modules and types consumed by applications. | `src/zerver/root.zig` |
| **Core (Pure)** | `CtxBase`, `CtxView`, `SlotSchema`, `step`, `Decision`, `Effect`, `Need`, `Retry`, `Timeout`, `AdvancedRetryPolicy`, `Compensation`, static/runtime pipeline validation, `CircuitBreaker`, `ErrorRenderer`, `ReqTest`. | `src/zerver/core/` |
| **Routing** | Generic `Router(HandlerType)` supporting literal, `:param`, and wildcard segments with priority ordering. | `src/zerver/routes/router.zig`, `src/zerver/routes/types.zig` |
| **Impure Server & Executor** | HTTP request parsing, pipeline orchestration, SSE helpers, effect execution, and `X-Zerver-Trace` export. | `src/zerver/impure/server.zig`, `src/zerver/impure/executor.zig` |
| **Runtime I/O Bridge** | Centralized Zig 0.17.1 `std.Io` bridge (`setGlobalIo`, `io`, clocks, sleep, `Mutex`, `Condition`). | `src/zerver/runtime/io.zig` |
| **Reactor** | Vendored `libuv` bindings, `JoinState`, `JobSystem`, `TaskSystem`, `EffectDispatcher`, `SagaLog`, resource bundles. | `src/zerver/runtime/reactor/` |
| **Observability** | `Tracer` (`formatTimeline`, `toJson`), `Telemetry` event bus, `OtelExporter` with threshold-based span promotion, `slog`. | `src/zerver/observability/` |
| **SQL** | Backend-agnostic `db.Driver`/`Connection`/`Statement`, `SelectBuilder` AST/renderer, vendored SQLite3 driver (`SQLITE_ENABLE_JSON1`, `SQLITE_THREADSAFE=1`). | `src/zerver/sql/` |
| **Plugins & Hot Reload** | `AtomicRouter`, `RouterLifecycle`, `DLL` loader, version draining, cross-platform `FileWatcher` (`kqueue` / `inotify` / Windows snapshot polling). | `src/zerver/plugins/` |
| **Multi-Process IPC** | `IPCRequest` / `IPCResponse` / `IPCError`, canonical 7-field `dll_abi.ServerAdapter`, `zingest`, and `zupervisor`. | `src/zerver/ipc/`, `src/zingest/`, `src/zupervisor/` |

---

## Core Concepts

### Slots, `SlotSchema` & `CtxView`

- Per-request state is stored in `CtxBase.slots` (`std.AutoHashMap(u32, *anyopaque)`).
- `SlotSchema(SlotEnum, slotTypeFn)` binds a slot enum to its type mapping function, converts tags to `u32` via `@backingInt`, and verifies exhaustiveness at compile time via `@fromBackingInt`.
- `CtxView(.{ .slotTypeFn, .reads, .writes, .allow_write_read = true })` enforces read/write permissions at compile time:
  - Calling `require()`, `optional()`, or `put()` on an undeclared slot is a `@compileError`.
  - Setting `allow_write_read = false` strictly separates `.reads` from `.writes`.
- `zerver.step(name, F)` accepts either `fn (*CtxBase) !Decision` or `fn (*CtxView(...)) !Decision`, generating a typed trampoline and exporting `__reads` / `__writes` slot IDs onto `types.Step`.

### Static & Runtime Pipeline Validation

Because `Step` carries its declared `reads` and `writes` slot IDs, Zerver validates pipelines **before traffic ever hits them**:

- `comptimeValidatePipeline(&steps)` / `comptimeValidatePipelineWithOptions(&steps, opts)` reject read-before-write (and optional duplicate-writer) mistakes at compile time.
- `validatePipeline(steps)` checks ordering with zero heap allocations at runtime.
- `validatePipelineDetailed(allocator, steps, opts)` returns the full list of `ValidationIssue` records.

### Decisions, Effects & Continuations

Every step returns a `Decision`:
- `.Continue` — advance to the next step.
- `.need(Need)` — ask the runtime to execute `effects` under `mode` (`.Sequential` or `.Parallel`) and `join` (`.all`, `.all_required`, `.any`, `.first_success`), optionally attaching `compensations` and a `continuation` callback.
- `.Done(Response)` — short-circuit with a complete or streaming HTTP response.
- `.Fail(Error)` — fail with structured `{ kind, ctx: { what, key } }` handed to `config.on_error`.

`Effect` covers HTTP (all 9 methods), TCP, gRPC, WebSocket, database (`db_get`, `db_put`, `db_del`, `db_query`, `db_scan`), JSON file I/O, compute/accelerator tasks, and KV cache operations.

---

## Request Lifecycle

```mermaid
flowchart LR
    Req["HTTP Request"] --> Parse["Parse & Normalize"]
    Parse --> Route["Router / AtomicRouter Match"]
    Route --> Ctx["Init CtxBase + Tracer / Telemetry"]
    Ctx --> GlobalBefore["Global before Steps"]
    GlobalBefore --> RouteBefore["Route before Steps"]
    RouteBefore --> Main["Main Steps"]
    Main --> Exec{"Decision"}
    Exec -->|".need"| Effects["Effect Handler / Reactor"]
    Effects --> Cont["Continuation Step"]
    Cont --> Exec
    Exec -->|".Done / .Fail"| Resp["Format Response + X-Zerver-Trace"]
    Resp --> Emit["Emit Telemetry / OTLP Spans"]
```

1. **Parse & Route:** `Server.handleRequest` parses the HTTP request, normalizes headers, and resolves the route (or flow) via `Router`.
2. **Context & Observability Setup:** Creates per-request `CtxBase`, initializes `Tracer` and `Telemetry`, and records `requestStart`.
3. **Pipeline Execution:** Runs `global_before`, route `before`, and route `steps` sequentially through `Executor`.
4. **Effects & Continuations:** When a step returns `.need`, `Executor` runs the declared effects (storing results via `CtxBase.slotPutString` or recording `last_error`), applies join semantics, and resumes the continuation step if provided.
5. **Response & Trace Export:** `.Done` formats the HTTP response; `.Fail` invokes `config.on_error`. `Tracer.toJson` encodes the captured trace into `X-Zerver-Trace`, and `Tracer.formatTimeline` renders the human-readable X-ray timeline.

---

## Built-In Observability

- **`slog`** (`src/zerver/observability/slog.zig`): Thread-safe structured logger supporting `TextHandler` and `JSONHandler`.
- **`Tracer`** (`src/zerver/observability/tracer.zig`): Captures request, step, effect, need, continuation, and job lifecycle events using `runtime_io.monotonicMs()`, exporting both compact JSON (`toJson`) and human-readable X-ray timelines (`formatTimeline`).
- **`Telemetry`** (`src/zerver/observability/telemetry.zig`): Pub/sub event bus with a `Subscriber` vtable decoupling producers from exporters.
- **`OtelExporter`** (`src/zerver/observability/otel.zig`): Exports OTLP JSON spans and promotes internal job wait/park episodes into dedicated `INTERNAL` spans only when they exceed `promote_queue_threshold_ms` or `promote_park_threshold_ms` (both default `5ms`).

---

## Multi-Process Hot Reload Architecture

```mermaid
flowchart LR
    Client["HTTP Client"] --> Zingest["zingest<br/>(HTTP Ingress)"]
    Zingest <-->|"IPC (ZERVER_IPC_ADDR)<br/>UDS on POSIX / TCP on Windows"| Zupervisor["zupervisor<br/>(Supervisor + AtomicRouter)"]
    Watcher["FileWatcher<br/>(kqueue / inotify / Win poll)"] --> Zupervisor
    Zupervisor -->|"7-field extern struct<br/>dll_abi.ServerAdapter"| DLL["Feature DLLs"]
```

- **`zingest`** owns public HTTP sockets so a crash inside feature code cannot drop ingress.
- **`zupervisor`** watches `ZERVER_FEATURE_DIR` (default `zig-out/lib`) via `FileWatcher`, loads updated shared libraries against the ABI-checked 7-field `dll_abi.ServerAdapter`, and performs lock-free route swaps with `AtomicRouter`.
- **Cross-platform IPC** uses `ZERVER_IPC_ADDR` (with `ZERVER_IPC_SOCKET` fallback): Unix domain sockets on POSIX and TCP loopback on Windows.

---

## Implemented vs. Roadmap

| Subsystem | Current State |
| --- | --- |
| Zig 0.17.1 migration & `std.Io` isolation (`runtime_io`) | ✅ Implemented |
| `SlotSchema`, compile-time `CtxView`, `comptimeValidatePipeline`, `validatePipelineDetailed` | ✅ Implemented |
| `Tracer` (`formatTimeline` + `toJson`), `Telemetry`, `OtelExporter` span promotion, `slog` | ✅ Implemented |
| `Router`, `AtomicRouter`, `Server`, `CircuitBreaker`, `ReqTest` | ✅ Implemented |
| Vendored `sqlite3` driver + `SelectBuilder` + `examples/blog_crud.zig` (`--smoke` + live server) | ✅ Implemented |
| Reactor primitives (`libuv_reactor`, `JobSystem`, `TaskSystem`, `JoinState`, `EffectDispatcher`, `SagaLog`) | ✅ Implemented |
| Multi-process hot reload (`zingest`, `zupervisor`, `ZERVER_IPC_ADDR`, `dll_abi`, `FileWatcher`) | ✅ Implemented |
| Full non-blocking async event loop across all effect executors | 🚧 Roadmap |
| Priority-based work-stealing scheduler | 🚧 Roadmap |
| Automatic end-to-end saga rollback orchestration | 🚧 Roadmap |
| Zero-copy shared memory transport for OOP plugins | 🚧 Roadmap |
| Deterministic production trace replay | 🚧 Roadmap |

---

## How to Navigate the Codebase

1. Start with [`src/zerver/root.zig`](../src/zerver/root.zig) and [`docs/API.md`](API.md).
2. Read [`examples/blog_crud.zig`](../examples/blog_crud.zig) to see real SQLite + `CtxView` + `comptimeValidatePipeline` + X-ray timeline tracing in action.
3. Inspect [`src/zerver/core/core.zig`](../src/zerver/core/core.zig) and [`src/zerver/core/ctx.zig`](../src/zerver/core/ctx.zig) for `SlotSchema`, `CtxView`, `step`, and validation.
4. Trace a request through [`src/zerver/impure/server.zig`](../src/zerver/impure/server.zig) and [`src/zerver/impure/executor.zig`](../src/zerver/impure/executor.zig).
5. Explore [`src/zerver/ipc/dll_abi.zig`](../src/zerver/ipc/dll_abi.zig), [`src/zingest/main.zig`](../src/zingest/main.zig), and [`src/zupervisor/main.zig`](../src/zupervisor/main.zig) for multi-process hot reload.
