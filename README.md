# Zerver

![Build Status](https://github.com/monstercameron/Zerver/workflows/Build/badge.svg)
![GitHub release (latest SemVer)](https://img.shields.io/github/v/release/monstercameron/Zerver?sort=semver)

**Zerver is a backend framework for Zig 0.17.1 that gives you X-ray vision into your API. It's built on the idea that observability isn't a feature you add later—it's the architecture.**

> **New:** Read the authoritative [**API Reference (`docs/API.md`)**](docs/API.md) for verified signatures across `CtxView`, `SlotSchema`, `Decision`/`Effect`/`Need`, pipeline validation, `Server`, `Reactor`, `Tracer`, `OtelExporter`, `zerver.sql`, `ReqTest`, and hot-reload IPC.

---

### Requirements

- **Zig 0.17.1** (`minimum_zig_version = "0.17.0"` in `build.zig.zon`, enforced at comptime in `build.zig`)
- Supported platforms: Windows, macOS, and Linux (vendored `libuv` and `sqlite3` compile automatically as static libraries)

---

### Ten Reasons Why Zerver

1. **Trace-First Design:** Every request automatically emits a step-by-step timeline (`Tracer.formatTimeline` / `Tracer.toJson`)—no manual instrumentation required.
2. **Pure-Step Pipelines & `std.Io` Separation:** Pure steps never receive `std.Io` and cannot perform ambient I/O; the impure runtime owns all I/O through `zerver.runtime_io`.
3. **Explicit Side Effects:** All I/O is declared via `.need` decisions, making external dependencies transparent and auditable.
4. **Compile-Time Access Control:** `CtxView` enforces declared slot reads/writes at compile time using Zig 0.17.1 `@backingInt`.
5. **Static Pipeline Validation:** `comptimeValidatePipeline` and `validatePipelineDetailed` catch read-before-write (and optional duplicate-writer) bugs before requests run.
6. **Production-Grade Observability:** Built-in `Telemetry`, `OtelExporter` with threshold-based span promotion, and structured logging (`slog`).
7. **Pluggable Orchestration:** Global and route-specific `before` chains compose cleanly without hidden control flow.
8. **Deterministic Error Semantics:** Structured `Error` contexts (`kind`, `what`, `key`) feed the renderer and traces with actionable metadata.
9. **Multi-Process Hot Reload:** `zingest` + `zupervisor` provide crash-isolated ingress, cross-platform IPC (`ZERVER_IPC_ADDR`), `FileWatcher`, and atomic route swaps (`AtomicRouter`).
10. **Focused Developer Experience:** `ReqTest`, vendored SQLite (`zerver.sql`), and end-to-end smoke tests shorten the path from idea to production.

### Feature Status (Honest Snapshot)

| Feature | Status | Key Modules |
| --- | --- | --- |
| Zig 0.17.1 + `std.Io` pure/impure boundary | ✅ Implemented | `src/zerver/runtime/io.zig`, `build.zig.zon` |
| Step-oriented request pipelines & `.need` / `.Continue` / `.Done` / `.Fail` | ✅ Implemented | `src/zerver/core/core.zig`, `src/zerver/core/types.zig` |
| `SlotSchema` & compile-time `CtxView` read/write enforcement | ✅ Implemented | `src/zerver/core/core.zig`, `src/zerver/core/ctx.zig` |
| Static & runtime pipeline validation (`comptimeValidatePipeline`, `validatePipeline`, `validatePipelineDetailed`) | ✅ Implemented | `src/zerver/core/core.zig` |
| Built-in `Tracer` (`formatTimeline` X-ray output + `toJson`) | ✅ Implemented | `src/zerver/observability/tracer.zig` |
| `Telemetry` event bus & `slog` structured logging | ✅ Implemented | `src/zerver/observability/telemetry.zig`, `src/zerver/observability/slog.zig` |
| `OtelExporter` with threshold-based span promotion (`promote_queue_threshold_ms`, `promote_park_threshold_ms`) | ✅ Implemented | `src/zerver/observability/otel.zig` |
| HTTP server, `Router`, `AtomicRouter`, global & route middleware | ✅ Implemented | `src/zerver/impure/server.zig`, `src/zerver/routes/router.zig`, `src/zerver/plugins/atomic_router.zig` |
| `CircuitBreaker` & `CircuitBreakerPool` | ✅ Implemented | `src/zerver/core/circuit_breaker.zig` |
| Reactor building blocks (`libuv_reactor`, `JobSystem`, `TaskSystem`, `JoinState`, `EffectDispatcher`) | ✅ Implemented | `src/zerver/runtime/reactor/` |
| `SagaLog` in-memory LIFO compensation log | ✅ Implemented | `src/zerver/runtime/reactor/saga.zig` |
| Vendored SQLite3 driver & `SelectBuilder` AST/renderer | ✅ Implemented | `src/zerver/sql/` |
| `ReqTest` isolated step testing harness | ✅ Implemented | `src/zerver/core/reqtest.zig` |
| Multi-process hot reload (`zingest`, `zupervisor`, `ZERVER_IPC_ADDR`, 7-field `dll_abi.ServerAdapter`, `FileWatcher`) | ✅ Implemented | `src/zingest/`, `src/zupervisor/`, `src/zerver/ipc/`, `src/zerver/plugins/` |
| Full non-blocking async I/O loop across all effect types (currently bounded worker pool + reactor primitives + pooled HTTP/SQLite/file/cache/compute effectors) | 🚧 Roadmap | `src/zerver/impure/executor.zig` |
| Work-stealing priority scheduler (interactive vs. batch) | 🚧 Roadmap | `docs/SPEC.md` |
| Automatic in-process LIFO saga rollback on failed `.need` (distributed multi-service saga log on roadmap) | ✅ In-process / 🚧 Distributed | `src/zerver/runtime/reactor/saga.zig`, `src/zerver/impure/executor.zig` |
| Bounded concurrent HTTP/1.1 keep-alive server, `routeChecked` comptime validation, `security` URL/SQL validators | ✅ Implemented | `src/zerver/impure/server.zig`, `src/zerver/core/core.zig`, `src/zerver/core/security.zig` |
| Shared-memory zero-copy payload transport for OOP plugins | 🚧 Roadmap | `docs/PLUGINS.md` |
| Deterministic production trace replay tooling | 🚧 Roadmap | `docs/SPEC.md` |

### Architecture Overview

```mermaid
graph LR
    Client["Client Request"] --> Server["HTTP Server / Zingest"]
    Server --> Router["Router / AtomicRouter"]
    Router --> Before["Global / Route Before Steps"]
    Before --> Pipeline["Pure Pipeline Steps<br/>(CtxView, no std.Io)"]
    Pipeline --> Executor["Executor"]
    Executor -->|".need Effects"| Runtime["Impure Runtime (runtime_io)<br/>DB / HTTP / SQLite / Reactor"]
    Executor -->|"Events & Decisions"| Telemetry["Tracer / Telemetry / slog"]
    Telemetry --> OTEL["OtelExporter<br/>(Threshold Span Promotion)"]
```

### Quickstart In Three Commands

```bash
# 1) Build the project (requires Zig 0.17.1)
zig build

# 2) Run the full test suite
zig build test

# 3) Run the flagship blog CRUD example (real SQLite + CtxView + comptime validation)
zig build run_blog
# Or run its non-interactive in-memory SQLite smoke test and print the X-ray timeline:
./zig-out/bin/blog_crud_example --smoke
```

### Exact `zig build` Commands

| Command | Description |
| --- | --- |
| `zig build` | Build Zerver library and all executables |
| `zig build test` | Run all suites (`unit_tests`, `reactor_tests`, `zupervisor_tests`, `integration_tests`) |
| `zig build bench` | Build and run `benchmarks/bench.zig` in `ReleaseFast` (router, server pipeline, trace overhead, concurrent HTTP/1.1 keep-alive, SQLite effects) |
| `zig build unit_tests` | Run core, ctx, router, SQL, reqtest, circuit breaker, and bootstrap unit tests |
| `zig build reactor_tests` | Run `libuv_smoke` and reactor unit tests |
| `zig build zupervisor_tests` | Run zupervisor slot-effect integration tests |
| `zig build integration_tests` | Run RFC 9110, RFC 9112, and router integration tests |
| `zig build run` | Run the main server (`main.zig`) |
| `zig build run_blog` | Run `examples/blog_crud.zig` |
| `zig build run_slot_demo` | Run `examples/slot_effect_simple_demo.zig` |
| `zig build run_zingest` | Run the Zingest HTTP ingest server |
| `zig build run_zupervisor` | Run the Zupervisor process with hot reload |
| `zig build docs` | Emit API autodocs to `zig-out/docs` |
| `zig build fmt` | Format all Zig files across the repository |

### Performance Benchmarks (`zig build bench`, `ReleaseFast`)

Measured with `benchmarks/bench.zig` compiled in `ReleaseFast` (50-route server, `CtxView` typed slots, JSON serialization, real HTTP/1.1 keep-alive TCP loopback, and in-memory SQLite effects):

| Benchmark | Throughput | p50 | p95 | p99 | Allocs/op |
| --- | --- | --- | --- | --- | --- |
| Router match (50 routes, static/param/wildcard) | 1.64M ops/s | 611 ns/op | — | — | 0.78 |
| `Server.handleRequest` (`trace_mode = .off`) | 364k req/s | 2.2 µs | 3.1 µs | 3.7 µs | 4.0 |
| `Server.handleRequest` (`trace_mode = .always`, in-memory) | 260k req/s | 3.3 µs | 4.0 µs | 4.1 µs | 4.0 |
| `Server.handleRequest` (`trace_mode = .always` + `X-Zerver-Trace`) | 177k req/s | 5.0 µs | 5.7 µs | 8.0 µs | 4.0 |
| Concurrent HTTP/1.1 keep-alive TCP (8 clients × 500 reqs) | 68.6k req/s | 81.2 µs | 163.9 µs | 232.2 µs | 0 failures |
| Full SQLite effect pipeline (`db_put` + `db_get`) | 73.8k req/s | 12.5 µs | 14.0 µs | 19.1 µs | 4.0 |

### Flagship Example: `examples/blog_crud.zig`

[`examples/blog_crud.zig`](examples/blog_crud.zig) brings Zerver's core pillars together in one runnable program:

- **Real SQLite persistence** via `zerver.sql.db` and `zerver.sql.dialects.sqlite.driver` behind explicit `db_get`, `db_put`, `db_del`, and `db_scan` effects.
- **Typed Slot Schema & `CtxView`** declaring exact per-step reads/writes checked at compile time.
- **Static pipeline validation** with `comptimeValidatePipeline`.
- **`--smoke` mode** that exercises CRUD end-to-end against in-memory SQLite (no network socket required) and prints the automatic **X-ray request timeline**.
- **Live HTTP mode** persisting to `blog.db` on `http://127.0.0.1:8080`.

### Minimal Example

```zig
const std = @import("std");
const zerver = @import("zerver");

const MySlot = enum(u32) { UserId = 1 };

fn MySlotType(comptime slot: MySlot) type {
    return switch (slot) {
        .UserId => []const u8,
    };
}

const Schema = zerver.SlotSchema(MySlot, MySlotType);
comptime {
    Schema.verifyExhaustive();
}

const WriteUserView = zerver.CtxView(.{
    .slotTypeFn = MySlotType,
    .writes = &.{MySlot.UserId},
});

const ReadUserView = zerver.CtxView(.{
    .slotTypeFn = MySlotType,
    .reads = &.{MySlot.UserId},
});

fn loadUser(ctx: *WriteUserView) !zerver.Decision {
    try ctx.put(.UserId, "u_42");
    return zerver.continue_();
}

fn respondUser(ctx: *ReadUserView) !zerver.Decision {
    const id = try ctx.require(.UserId);
    return ctx.base.textResponse(zerver.HttpStatus.ok, id);
}

const pipeline = [_]zerver.Step{
    zerver.step("load_user", loadUser),
    zerver.step("respond_user", respondUser),
};

comptime {
    zerver.comptimeValidatePipeline(&pipeline);
}
```

### Multi-Process Hot Reload (`zingest` + `zupervisor`)

```bash
# Terminal 1: start Zupervisor (watches ZERVER_FEATURE_DIR, default zig-out/lib)
./zig-out/bin/zupervisor

# Terminal 2: start Zingest (HTTP ingress on PORT, default 8080)
./zig-out/bin/zingest
```

Both processes communicate over cross-platform IPC configured via `ZERVER_IPC_ADDR` (Unix domain sockets on POSIX, TCP loopback on Windows) and load feature DLLs through the canonical 7-field `extern struct` `dll_abi.ServerAdapter` watched by `FileWatcher` (`kqueue` / `inotify` / Windows snapshot polling).

### Documentation Index

- [**`docs/API.md`**](docs/API.md) — Authoritative Zig 0.17.1 API reference
- [`QUICKSTART.md`](QUICKSTART.md) — Step-by-step local setup guide
- [`docs/architecture.md`](docs/architecture.md) — Subsystem architecture and request lifecycle
- [`docs/SLOTS.md`](docs/SLOTS.md) — Slot design notes
- [`docs/SPEC.md`](docs/SPEC.md) — Long-term specification and roadmap
- [`docs/PLUGINS.md`](docs/PLUGINS.md) — Plugin and hot-reload design
- [`docs/dll-interface.md`](docs/dll-interface.md) — C-ABI DLL contract
- [`docs/ipc-protocol.md`](docs/ipc-protocol.md) — Zingest/Zupervisor IPC protocol
- [`docs/otel_conventions.md`](docs/otel_conventions.md) — OpenTelemetry span conventions

### Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on development setup and contributions.
