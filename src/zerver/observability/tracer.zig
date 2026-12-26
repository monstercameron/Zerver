// src/zerver/observability/tracer.zig
/// Tracer: Records step/effect events for observability and exports as JSON.
///
/// Trace captures:
/// - Step start/end with name and outcome
/// - Effect start/end with type, parameters, duration
/// - Overall request timing
/// - Error details if any
///
/// Exported as structured JSON for debugging and analysis.
const std = @import("std");
const runtime_io = @import("../runtime/io.zig");
const types = @import("../core/types.zig");
const slog = @import("slog.zig");

/// Event types recorded during execution.
pub const EventKind = enum {
    request_start,
    step_start,
    step_end,
    effect_start,
    effect_end,
    need_scheduled,
    step_resume,
    request_end,
    effect_job_enqueued,
    effect_job_started,
    effect_job_completed,
    step_job_enqueued,
    step_job_started,
    step_job_completed,
    step_wait,
};

/// A single trace event.
pub const TraceEvent = struct {
    kind: EventKind,
    timestamp_ns: u64 = 0,
    timestamp_ms: u64 = 0,
    step_name: ?[]const u8 = null,
    effect_kind: ?[]const u8 = null,
    status: ?[]const u8 = null, // "Continue", "Done", "Fail", "Need"
    error_msg: ?[]const u8 = null,
    error_msg_owned: bool = false,
    need_sequence: ?usize = null,
    effect_count: ?usize = null,
    resume_ptr: ?usize = null,
    mode: ?[]const u8 = null,
    join: ?[]const u8 = null,
    effect_sequence: ?usize = null,
    job_queue: ?[]const u8 = null,
    job_success: ?bool = null,
    job_ctx: ?usize = null,
    job_worker_index: ?usize = null,
    job_decision: ?[]const u8 = null,
};

/// Request tracer: records events during request execution with nanosecond precision.
/// Uses inline stack storage for the first 16 events (zero heap allocations on typical
/// requests) and spills to a heap `ArrayList` only for deeper pipelines.
/// Static/comptime string slices (step names, effect kinds, outcomes) are stored directly
/// without per-event heap duplication.
pub const Tracer = struct {
    pub const INLINE_CAPACITY = 16;

    allocator: std.mem.Allocator,
    inline_events: [INLINE_CAPACITY]TraceEvent = undefined,
    inline_len: usize = 0,
    events: std.ArrayList(TraceEvent) = .empty,
    start_time_ns: i128,

    pub fn init(allocator: std.mem.Allocator) Tracer {
        return .{
            .allocator = allocator,
            .inline_events = undefined,
            .inline_len = 0,
            .events = .empty,
            .start_time_ns = runtime_io.monotonicNs(),
        };
    }

    pub fn deinit(self: *Tracer) void {
        for (self.inline_events[0..self.inline_len]) |*event| {
            if (event.error_msg_owned and event.error_msg != null) {
                self.allocator.free(event.error_msg.?);
            }
        }
        for (self.events.items) |*event| {
            if (event.error_msg_owned and event.error_msg != null) {
                self.allocator.free(event.error_msg.?);
            }
        }
        self.events.deinit(self.allocator);
    }

    /// Total number of recorded events (inline + overflow).
    pub inline fn eventCount(self: *const Tracer) usize {
        return self.inline_len + self.events.items.len;
    }

    /// Return the i-th recorded event across inline and overflow storage.
    pub inline fn eventAt(self: *const Tracer, index: usize) TraceEvent {
        if (index < self.inline_len) return self.inline_events[index];
        return self.events.items[index - self.inline_len];
    }

    /// Record request start.
    pub fn recordRequestStart(self: *Tracer) void {
        self.recordEvent(.{
            .kind = .request_start,
        });
    }

    /// Record step start (step_name must outlive Tracer or be static/arena-backed).
    pub fn recordStepStart(self: *Tracer, step_name: []const u8) void {
        self.recordEvent(.{
            .kind = .step_start,
            .step_name = step_name,
        });
    }

    /// Record step end with outcome (slices must outlive Tracer or be static/arena-backed).
    pub fn recordStepEnd(
        self: *Tracer,
        step_name: []const u8,
        outcome: []const u8,
    ) void {
        self.recordEvent(.{
            .kind = .step_end,
            .step_name = step_name,
            .status = outcome,
        });
    }

    /// Record effect start (effect_kind must outlive Tracer or be static/arena-backed).
    pub fn recordEffectStart(
        self: *Tracer,
        effect_kind: []const u8,
    ) void {
        self.recordEvent(.{
            .kind = .effect_start,
            .effect_kind = effect_kind,
        });
    }

    /// Record effect end.
    pub fn recordEffectEnd(
        self: *Tracer,
        effect_kind: []const u8,
        success: bool,
    ) void {
        self.recordEvent(.{
            .kind = .effect_end,
            .effect_kind = effect_kind,
            .status = if (success) "success" else "failure",
        });
    }

    /// Record need scheduling event.
    pub fn recordNeedScheduled(
        self: *Tracer,
        need_sequence: usize,
        effect_count: usize,
        mode: []const u8,
        join: []const u8,
    ) void {
        self.recordEvent(.{
            .kind = .need_scheduled,
            .need_sequence = need_sequence,
            .effect_count = effect_count,
            .mode = mode,
            .join = join,
        });
    }

    /// Record continuation resume event.
    pub fn recordStepResume(
        self: *Tracer,
        need_sequence: usize,
        resume_ptr: usize,
        mode: []const u8,
        join: []const u8,
    ) void {
        self.recordEvent(.{
            .kind = .step_resume,
            .need_sequence = need_sequence,
            .resume_ptr = resume_ptr,
            .mode = mode,
            .join = join,
        });
    }

    /// Record request end.
    pub fn recordRequestEnd(self: *Tracer) void {
        const elapsed_ns = self.elapsedNs();
        self.recordEvent(.{
            .kind = .request_end,
            .timestamp_ns = elapsed_ns,
            .timestamp_ms = elapsed_ns / std.time.ns_per_ms,
        });
    }

    pub fn recordEffectJobQueued(self: *Tracer, need_sequence: usize, effect_sequence: usize, queue: []const u8) void {
        self.recordEvent(.{
            .kind = .effect_job_enqueued,
            .need_sequence = need_sequence,
            .effect_sequence = effect_sequence,
            .job_queue = queue,
        });
    }

    pub fn recordEffectJobStarted(
        self: *Tracer,
        need_sequence: usize,
        effect_sequence: usize,
        queue: []const u8,
        job_ctx: ?usize,
        worker_index: ?usize,
    ) void {
        self.recordEvent(.{
            .kind = .effect_job_started,
            .need_sequence = need_sequence,
            .effect_sequence = effect_sequence,
            .job_queue = queue,
            .job_ctx = job_ctx,
            .job_worker_index = worker_index,
        });
    }

    pub fn recordEffectJobCompleted(
        self: *Tracer,
        need_sequence: usize,
        effect_sequence: usize,
        queue: []const u8,
        success: bool,
        job_ctx: ?usize,
        worker_index: ?usize,
    ) void {
        self.recordEvent(.{
            .kind = .effect_job_completed,
            .need_sequence = need_sequence,
            .effect_sequence = effect_sequence,
            .job_queue = queue,
            .job_success = success,
            .job_ctx = job_ctx,
            .job_worker_index = worker_index,
            .status = if (success) "success" else "failure",
        });
    }

    pub fn recordStepJobEnqueued(self: *Tracer, need_sequence: usize, job_ctx: usize, queue: []const u8) void {
        self.recordEvent(.{
            .kind = .step_job_enqueued,
            .need_sequence = need_sequence,
            .job_ctx = job_ctx,
            .job_queue = queue,
        });
    }

    pub fn recordStepJobStarted(
        self: *Tracer,
        need_sequence: usize,
        job_ctx: usize,
        queue: []const u8,
        worker_index: ?usize,
    ) void {
        self.recordEvent(.{
            .kind = .step_job_started,
            .need_sequence = need_sequence,
            .job_ctx = job_ctx,
            .job_queue = queue,
            .job_worker_index = worker_index,
        });
    }

    pub fn recordStepJobCompleted(
        self: *Tracer,
        need_sequence: usize,
        job_ctx: usize,
        queue: []const u8,
        worker_index: ?usize,
        decision: []const u8,
    ) void {
        self.recordEvent(.{
            .kind = .step_job_completed,
            .need_sequence = need_sequence,
            .job_ctx = job_ctx,
            .job_queue = queue,
            .job_worker_index = worker_index,
            .job_decision = decision,
        });
    }

    pub fn recordStepWait(self: *Tracer, need_sequence: usize) void {
        self.recordEvent(.{
            .kind = .step_wait,
            .need_sequence = need_sequence,
        });
    }

    /// Record an error (duplicates msg so transient error buffers are safe).
    pub fn recordError(self: *Tracer, msg: []const u8) void {
        const duped_msg = self.allocator.dupe(u8, msg) catch return;
        self.recordEvent(.{
            .kind = .request_end,
            .error_msg = duped_msg,
            .error_msg_owned = true,
        });
    }

    fn elapsedNs(self: *const Tracer) u64 {
        const now = runtime_io.monotonicNs();
        if (now <= self.start_time_ns) return 0;
        return @intCast(now - self.start_time_ns);
    }

    fn recordEvent(self: *Tracer, event: TraceEvent) void {
        var e = event;
        if (e.timestamp_ns == 0 and e.kind != .request_start) {
            e.timestamp_ns = self.elapsedNs();
        }
        e.timestamp_ms = e.timestamp_ns / std.time.ns_per_ms;
        if (self.inline_len < INLINE_CAPACITY) {
            self.inline_events[self.inline_len] = e;
            self.inline_len += 1;
        } else {
            self.events.append(self.allocator, e) catch {};
        }
    }

    fn formatDurationBuf(buf: []u8, ns: u64) []const u8 {
        if (ns < std.time.ns_per_us) {
            return std.fmt.bufPrint(buf, "{d}ns", .{ns}) catch "0ns";
        }
        if (ns < std.time.ns_per_ms) {
            return std.fmt.bufPrint(buf, "{d}us", .{ns / std.time.ns_per_us}) catch "0us";
        }
        const whole_ms = ns / std.time.ns_per_ms;
        const frac_hundredths = (ns % std.time.ns_per_ms) / (std.time.ns_per_ms / 100);
        return std.fmt.bufPrint(buf, "{d}.{d:0>2}ms", .{ whole_ms, frac_hundredths }) catch "0.00ms";
    }

    fn formatTotalMsBuf(buf: []u8, ns: u64) []const u8 {
        const whole_ms = ns / std.time.ns_per_ms;
        const frac_hundredths = (ns % std.time.ns_per_ms) / (std.time.ns_per_ms / 100);
        return std.fmt.bufPrint(buf, "{d}.{d:0>2}ms", .{ whole_ms, frac_hundredths }) catch "0.00ms";
    }

    /// Render a human-readable X-ray request timeline showing sub-millisecond step timings,
    /// outcomes, effect arrows, and total elapsed latency.
    pub fn formatTimeline(self: *const Tracer, allocator: std.mem.Allocator) ![]u8 {
        var out = try std.Io.Writer.Allocating.initCapacity(allocator, 512);
        errdefer out.deinit();
        const writer = &out.writer;

        const count = self.eventCount();
        const total_ns: u64 = if (count > 0)
            self.eventAt(count - 1).timestamp_ns
        else
            0;

        var total_buf: [32]u8 = undefined;
        var off_buf: [32]u8 = undefined;
        var dur_buf: [32]u8 = undefined;

        try writer.print("Request Timeline (total: {s}, {d} events)\n", .{
            formatTotalMsBuf(&total_buf, total_ns),
            count,
        });

        const OpenEffect = struct {
            kind: []const u8,
            start_ns: u64,
        };

        var open_steps = std.StringHashMap(u64).init(allocator);
        defer open_steps.deinit();

        var open_effects: std.ArrayList(OpenEffect) = .empty;
        defer open_effects.deinit(allocator);

        for (0..count) |ev_idx| {
            const event = self.eventAt(ev_idx);
            const off_str = formatDurationBuf(&off_buf, event.timestamp_ns);
            switch (event.kind) {
                .request_start => {
                    try writer.print("  +{s:>8}  [start]\n", .{off_str});
                },
                .step_start => {
                    const name = event.step_name orelse "unknown";
                    open_steps.put(name, event.timestamp_ns) catch {};
                },
                .step_end => {
                    const name = event.step_name orelse "unknown";
                    const outcome = event.status orelse "Unknown";
                    const start_ns = if (open_steps.fetchRemove(name)) |kv| kv.value else event.timestamp_ns;
                    const dur_ns = if (event.timestamp_ns >= start_ns) event.timestamp_ns - start_ns else 0;
                    try writer.print("  +{s:>8}  step   {s:<24} -> {s} ({s})\n", .{
                        formatDurationBuf(&off_buf, start_ns),
                        name,
                        outcome,
                        formatDurationBuf(&dur_buf, dur_ns),
                    });
                },
                .effect_start => {
                    const kind = event.effect_kind orelse "unknown";
                    open_effects.append(allocator, .{ .kind = kind, .start_ns = event.timestamp_ns }) catch {};
                },
                .effect_end => {
                    const kind = event.effect_kind orelse "unknown";
                    const status = event.status orelse "unknown";
                    var start_ns = event.timestamp_ns;
                    for (open_effects.items, 0..) |entry, idx| {
                        if (std.mem.eql(u8, entry.kind, kind)) {
                            start_ns = entry.start_ns;
                            _ = open_effects.orderedRemove(idx);
                            break;
                        }
                    }
                    const dur_ns = if (event.timestamp_ns >= start_ns) event.timestamp_ns - start_ns else 0;
                    try writer.print("  +{s:>8}    -> effect {s:<20} [{s}] ({s})\n", .{
                        formatDurationBuf(&off_buf, start_ns),
                        kind,
                        status,
                        formatDurationBuf(&dur_buf, dur_ns),
                    });
                },
                .need_scheduled => {
                    try writer.print("  +{s:>8}  need   seq={?d} count={?d} mode={s} join={s}\n", .{
                        off_str,
                        event.need_sequence,
                        event.effect_count,
                        event.mode orelse "?",
                        event.join orelse "?",
                    });
                },
                .step_resume => {
                    try writer.print("  +{s:>8}  resume seq={?d} mode={s} join={s}\n", .{
                        off_str,
                        event.need_sequence,
                        event.mode orelse "?",
                        event.join orelse "?",
                    });
                },
                .step_wait => {
                    try writer.print("  +{s:>8}  wait   seq={?d}\n", .{
                        off_str,
                        event.need_sequence,
                    });
                },
                .effect_job_enqueued, .effect_job_started, .effect_job_completed,
                .step_job_enqueued, .step_job_started, .step_job_completed => {
                    try writer.print("  +{s:>8}  {s:<22} queue={s}", .{
                        off_str,
                        @tagName(event.kind),
                        event.job_queue orelse "?",
                    });
                    if (event.status) |s| try writer.print(" status={s}", .{s});
                    if (event.job_decision) |d| try writer.print(" decision={s}", .{d});
                    try writer.writeByte('\n');
                },
                .request_end => {
                    if (event.error_msg) |msg| {
                        try writer.print("  +{s:>8}  [error] {s}\n", .{ off_str, msg });
                    } else {
                        try writer.print("  +{s:>8}  [done]  total={s}\n", .{
                            off_str,
                            formatTotalMsBuf(&total_buf, event.timestamp_ns),
                        });
                    }
                },
            }
        }

        // Report any unclosed steps/effects for crash debugging.
        var step_it = open_steps.iterator();
        while (step_it.next()) |entry| {
            try writer.print("  +{s:>8}  step   {s:<24} -> <incomplete>\n", .{
                formatDurationBuf(&off_buf, entry.value_ptr.*),
                entry.key_ptr.*,
            });
        }
        for (open_effects.items) |entry| {
            try writer.print("  +{s:>8}    -> effect {s:<20} [<incomplete>]\n", .{
                formatDurationBuf(&off_buf, entry.start_ns),
                entry.kind,
            });
        }

        return out.toOwnedSlice();
    }

    /// Export trace as compact JSON suitable for header transmission.
    pub fn toJson(self: *Tracer, arena: std.mem.Allocator) ![]const u8 {
        var out = try std.Io.Writer.Allocating.initCapacity(arena, 512);
        const writer = &out.writer;

        try writer.writeAll("{\"events\":[");

        const count = self.eventCount();
        for (0..count) |idx| {
            const event = self.eventAt(idx);
            if (idx != 0) {
                try writer.writeByte(',');
            }

            try writer.writeByte('{');

            try writer.writeAll("\"kind\":");
            try writeJsonString(writer, @tagName(event.kind));

            try writer.writeByte(',');
            try writer.writeAll("\"timestamp_ms\":");
            try writer.print("{}", .{event.timestamp_ms});

            try writer.writeByte(',');
            try writer.writeAll("\"timestamp_ns\":");
            try writer.print("{}", .{event.timestamp_ns});

            if (event.step_name) |name| {
                try writer.writeByte(',');
                try writer.writeAll("\"step_name\":");
                try writeJsonString(writer, name);
            }

            if (event.effect_kind) |kind| {
                try writer.writeByte(',');
                try writer.writeAll("\"effect_kind\":");
                try writeJsonString(writer, kind);
            }

            if (event.status) |status| {
                try writer.writeByte(',');
                try writer.writeAll("\"status\":");
                try writeJsonString(writer, status);
            } else if (event.error_msg) |msg| {
                try writer.writeByte(',');
                try writer.writeAll("\"error\":");
                try writeJsonString(writer, msg);
            }

            if (event.need_sequence) |need_sequence| {
                try writer.writeByte(',');
                try writer.writeAll("\"need_sequence\":");
                try writer.print("{}", .{need_sequence});
            }

            if (event.effect_count) |effect_count| {
                try writer.writeByte(',');
                try writer.writeAll("\"effect_count\":");
                try writer.print("{}", .{effect_count});
            }

            if (event.resume_ptr) |resume_ptr| {
                try writer.writeByte(',');
                try writer.writeAll("\"resume_ptr\":");
                try writer.print("{}", .{resume_ptr});
            }

            if (event.mode) |mode| {
                try writer.writeByte(',');
                try writer.writeAll("\"mode\":");
                try writeJsonString(writer, mode);
            }

            if (event.join) |join| {
                try writer.writeByte(',');
                try writer.writeAll("\"join\":");
                try writeJsonString(writer, join);
            }

            if (event.effect_sequence) |effect_sequence| {
                try writer.writeByte(',');
                try writer.writeAll("\"effect_sequence\":");
                try writer.print("{}", .{effect_sequence});
            }

            if (event.job_queue) |queue| {
                try writer.writeByte(',');
                try writer.writeAll("\"job_queue\":");
                try writeJsonString(writer, queue);
            }

            if (event.job_success) |success| {
                try writer.writeByte(',');
                try writer.writeAll("\"job_success\":");
                try writer.writeAll(if (success) "true" else "false");
            }

            if (event.job_ctx) |job_context| {
                try writer.writeByte(',');
                try writer.writeAll("\"job_ctx\":");
                try writer.print("{}", .{job_context});
            }

            if (event.job_worker_index) |worker_idx| {
                try writer.writeByte(',');
                try writer.writeAll("\"job_worker_index\":");
                try writer.print("{}", .{worker_idx});
            }

            if (event.job_decision) |job_decision| {
                try writer.writeByte(',');
                try writer.writeAll("\"job_decision\":");
                try writeJsonString(writer, job_decision);
            }

            try writer.writeByte('}');
        }

        try writer.writeByte(']');
        try writer.writeByte('}');

        return out.written();
    }
};

fn writeJsonString(writer: anytype, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{@as(u16, c)});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

/// Tests
pub fn testTracer() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var tracer = Tracer.init(allocator);
    defer tracer.deinit();

    tracer.recordRequestStart();
    tracer.recordStepStart("auth_check");
    tracer.recordStepEnd("auth_check", "Continue");
    tracer.recordEffectStart("db_get");
    tracer.recordEffectEnd("db_get", true);
    tracer.recordStepStart("process");
    tracer.recordStepEnd("process", "Done");
    tracer.recordRequestEnd();

    var trace_arena = std.heap.ArenaAllocator.init(allocator);
    defer trace_arena.deinit();

    const json = try tracer.toJson(trace_arena.allocator());
    slog.info("Tracer test completed", &.{
        slog.Attr.string("trace_json", json),
    });
}

test "Tracer toJson and formatTimeline" {
    const allocator = std.testing.allocator;
    var tracer = Tracer.init(allocator);
    defer tracer.deinit();

    tracer.recordRequestStart();
    tracer.recordStepStart("auth_check");
    tracer.recordStepEnd("auth_check", "Continue");
    tracer.recordEffectStart("db_get");
    tracer.recordEffectEnd("db_get", true);
    tracer.recordStepStart("process");
    tracer.recordStepEnd("process", "Done");
    tracer.recordRequestEnd();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const json = try tracer.toJson(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, json, "\"step_name\":\"auth_check\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"effect_kind\":\"db_get\"") != null);

    const timeline = try tracer.formatTimeline(allocator);
    defer allocator.free(timeline);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "Request Timeline") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "auth_check") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "Continue") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "effect db_get") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "[success]") != null);
    try std.testing.expect(std.mem.indexOf(u8, timeline, "[done]") != null);
}
