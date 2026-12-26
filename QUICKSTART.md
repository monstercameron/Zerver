# Quickstart: Running Zerver Locally

Get up and running with Zerver on **Zig 0.17.1** in a few minutes.

> For full signatures and module details, see [**`docs/API.md`**](docs/API.md).

## Prerequisites

- **Zig 0.17.1** (`minimum_zig_version = "0.17.0"` in `build.zig.zon`) — [Download from ziglang.org](https://ziglang.org/download/)
- **Git**
- No separate C library installs needed: `libuv` and `sqlite3` are vendored and built automatically as static libraries.

Verify your Zig version:

```bash
zig version
```

## 1. Clone & Build

```bash
git clone https://github.com/monstercameron/Zerver.git
cd Zerver
zig build
```

This builds `zerver`, `zerver_example`, `blog_crud_example`, `slot_effect_demo`, `zingest`, and `zupervisor`.

## 2. Run the Tests

```bash
# Run all test suites
zig build test

# Or run individual suites:
zig build unit_tests
zig build reactor_tests
zig build zupervisor_tests
zig build integration_tests
```

## 3. Run the Flagship Example (`blog_crud.zig`)

`examples/blog_crud.zig` demonstrates Zerver's full thesis: real SQLite persistence behind explicit `.need` effects, typed `SlotSchema` + compile-time `CtxView` access control, `comptimeValidatePipeline`, and automatic X-ray tracing.

### Option A: Instant smoke test (in-memory SQLite + X-ray timeline)

```bash
./zig-out/bin/blog_crud_example --smoke
```

On Windows PowerShell:

```powershell
.\zig-out\bin\blog_crud_example.exe --smoke
```

### Option B: Live HTTP server (`blog.db` on `http://127.0.0.1:8080`)

```bash
zig build run_blog
```

Then hit the endpoints:

```bash
# List posts
curl -i http://127.0.0.1:8080/blog/posts

# Create a post
curl -X POST http://127.0.0.1:8080/blog/posts \
  -H "Content-Type: application/json" \
  -d '{"title":"Hello Zerver","content":"Observability as architecture","author":"dev"}'
```

## 4. Other Runnable Targets

```bash
# Main server (main.zig)
zig build run

# Slot-effect pipeline demo
zig build run_slot_demo

# Multi-process hot reload (run in separate terminals)
zig build run_zupervisor   # watches ZERVER_FEATURE_DIR (default: zig-out/lib)
zig build run_zingest      # HTTP ingress on PORT (default: 8080)

# Generate autodocs into zig-out/docs
zig build docs

# Format all Zig source files
zig build fmt
```

Both `zingest` and `zupervisor` read `ZERVER_IPC_ADDR` to configure their cross-platform IPC endpoint (Unix domain sockets on POSIX, TCP loopback on Windows).

## 5. Write Your First Type-Safe Step Pipeline

In Zig 0.17.1, the impure runtime initializes `std.Io` once via `zerver.runtime_io.setGlobalIo(init.io)`. Pure step functions never receive `std.Io` and communicate solely via typed slots and explicit `Decision` values:

```zig
const std = @import("std");
const zerver = @import("zerver");

const GreetingSlot = enum(u32) {
    Name = 1,
};

fn GreetingSlotType(comptime slot: GreetingSlot) type {
    return switch (slot) {
        .Name => []const u8,
    };
}

const Schema = zerver.SlotSchema(GreetingSlot, GreetingSlotType);
comptime {
    Schema.verifyExhaustive();
}

const ParseView = zerver.CtxView(.{
    .slotTypeFn = GreetingSlotType,
    .writes = &.{GreetingSlot.Name},
});

const RenderView = zerver.CtxView(.{
    .slotTypeFn = GreetingSlotType,
    .reads = &.{GreetingSlot.Name},
});

fn parseName(ctx: *ParseView) !zerver.Decision {
    const name = ctx.base.queryParam("name") orelse "World";
    try ctx.put(.Name, name);
    return zerver.continue_();
}

fn renderGreeting(ctx: *RenderView) !zerver.Decision {
    const name = try ctx.require(.Name);
    const body = ctx.base.bufFmt("Hello, {s}!", .{name});
    return ctx.base.textResponse(zerver.HttpStatus.ok, body);
}

const greet_pipeline = [_]zerver.Step{
    zerver.step("parse_name", parseName),
    zerver.step("render_greeting", renderGreeting),
};

comptime {
    zerver.comptimeValidatePipeline(&greet_pipeline);
}

fn onError(_: *zerver.CtxBase) !zerver.Decision {
    return zerver.done(.{
        .status = zerver.HttpStatus.internal_server_error,
        .body = .{ .complete = "Internal Server Error" },
    });
}

fn effectHandler(_: *const zerver.Effect, _: u32) !zerver.types.EffectResult {
    return .{ .failure = .{
        .kind = zerver.ErrorCode.NotImplemented,
        .ctx = .{ .what = "effect", .key = "unhandled" },
    } };
}

pub fn main(init: std.process.Init) !void {
    zerver.runtime_io.setGlobalIo(init.io);
    const allocator = init.gpa;

    var server = try zerver.Server.init(allocator, .{
        .addr = .{ .ip = .{ 127, 0, 0, 1 }, .port = 8080 },
        .on_error = onError,
    }, effectHandler);
    defer server.deinit();

    try server.addRoute(.GET, "/hello", .{ .steps = &greet_pipeline });
    try server.listen();
}
```

## 6. Next Steps

- **API Reference:** Read [`docs/API.md`](docs/API.md) for every public type and helper.
- **Architecture:** Read [`docs/architecture.md`](docs/architecture.md) for how requests flow through pure steps, runtime I/O, and observability.
- **Examples:** Browse [`examples/`](examples/) for core, state, middleware, and advanced patterns.
- **Unit testing steps:** Use `zerver.ReqTest` (`seedSlot`, `runStep`, `assertContinue` / `assertNeed` / `assertDone` / `assertFail`) to test steps with zero network setup.

## 7. Common Issues

- **Zig version error at compile time:** `build.zig` enforces Zig `>= 0.17.0`. Run `zig version` and install Zig 0.17.1 if older.
- **Port already in use:** Change `.addr.port` in your `zerver.Config` or set `PORT` for `zingest`.
- **Pipeline compile error:** If `comptimeValidatePipeline` fails, a step reads a slot that no earlier step writes. Add the missing writer step or pass `initial_slots` via `comptimeValidatePipelineWithOptions`.
- **Memory leaks in tests:** Use `std.testing.allocator` or `std.heap.DebugAllocator(.{}){}` (replaces `GeneralPurposeAllocator` in Zig 0.17.1).
