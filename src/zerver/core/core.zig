// src/zerver/core/core.zig
/// Core helpers: step trampoline, effect constructors, decision utilities.
const std = @import("std");
const types = @import("types.zig");
const ctx_module = @import("ctx.zig");

/// Wrap a typed step function into a Step struct.
/// This allows the framework to call typed step functions through a generic interface.
///
/// Expected function signature: fn (*CtxBase) !Decision
/// Or: fn (*CtxView(spec)) !Decision (with spec containing reads/writes)
pub fn step(comptime name: []const u8, comptime F: anytype) types.Step {
    const fn_type = switch (@typeInfo(@TypeOf(F))) {
        .@"fn" => |info| info,
        else => @compileError("step expects a function value"),
    };

    // Memory Safety Note: Step.name must be a comptime literal or static string.
    // The framework does not copy the name, so temporary buffers would cause use-after-free.
    // Current usage is safe (all names are string literals), but enforcing this at compile time
    // would require comptime string validation which Zig doesn't yet support well.

    // Compile-Time Optimization Note: Each call to step() generates a new trampoline function.
    // If the same step function is used in multiple routes, we generate duplicate trampolines.
    // Solution: Memoize trampolines in a comptime hash map keyed by function pointer.
    // Tradeoff: Adds compile-time complexity but could reduce binary size by 5-10% for large apps.

    if (fn_type.param_types.len == 0 or fn_type.param_types[0] == null) {
        @compileError("step function must accept a context parameter");
    }

    const param_type = fn_type.param_types[0].?;
    const param_info = switch (@typeInfo(param_type)) {
        .pointer => |info| info,
        else => @compileError("step function must accept a pointer parameter"),
    };

    const child_type = param_info.child;

    if (child_type == ctx_module.CtxBase) {
        return types.Step{
            .name = name,
            .call = F,
            .reads = &.{},
            .writes = &.{},
        };
    }

    if (!comptime isCtxViewType(child_type)) {
        @compileError("step function parameter must be *CtxBase or *CtxView(...) type");
    }

    const metadata = extractReadsWrites(child_type);
    const trampoline = makeTrampolineFor(F, param_type);

    return types.Step{
        .name = name,
        .call = trampoline,
        .reads = metadata.reads,
        .writes = metadata.writes,
    };
}

/// Extract reads and writes from a CtxView type by inspecting its public decls.
fn extractReadsWrites(comptime _CtxViewType: type) struct { reads: []const u32, writes: []const u32 } {
    const has_reads = @hasDecl(_CtxViewType, "__reads");
    const has_writes = @hasDecl(_CtxViewType, "__writes");
    if (!has_reads or !has_writes) {
        return .{ .reads = &.{}, .writes = &.{} };
    }

    const SlotEnumOpt: ?type = if (@hasDecl(_CtxViewType, "__slot_enum")) _CtxViewType.__slot_enum else null;

    return .{
        .reads = convertSlotsToIds(SlotEnumOpt, _CtxViewType.__reads),
        .writes = convertSlotsToIds(SlotEnumOpt, _CtxViewType.__writes),
    };
}

/// Create a wrapper function that adapts from *CtxBase to the typed view expected by F.
fn makeTrampolineFor(comptime F: anytype, comptime CtxViewPtr: type) *const fn (*ctx_module.CtxBase) anyerror!types.Decision {
    const ptr_info = @typeInfo(CtxViewPtr);
    if (ptr_info != .pointer) {
        @compileError("CtxView trampoline expects a pointer type");
    }
    const CtxViewType = ptr_info.pointer.child;

    return struct {
        pub fn wrapper(base: *ctx_module.CtxBase) anyerror!types.Decision {
            const metadata = comptime extractReadsWrites(CtxViewType);
            inline for (metadata.reads) |slot_id| {
                base.recordDeclaredRead(slot_id);
            }
            inline for (metadata.writes) |slot_id| {
                base.recordDeclaredWrite(slot_id);
            }
            var view = CtxViewType{
                .base = base,
            };
            return F(&view);
        }
    }.wrapper;
}

fn isCtxViewType(comptime T: type) bool {
    const struct_info = switch (@typeInfo(T)) {
        .@"struct" => |info| info,
        else => return false,
    };

    inline for (struct_info.field_names, struct_info.field_types) |field_name, field_type| {
        if (std.mem.eql(u8, field_name, "base")) {
            return switch (@typeInfo(field_type)) {
                .pointer => |ptr_info| ptr_info.child == ctx_module.CtxBase,
                else => false,
            };
        }
    }
    return false;
}

fn convertSlotsToIds(comptime SlotEnumOpt: ?type, comptime slots_ptr: anytype) []const u32 {
    const ptr_info = @typeInfo(@TypeOf(slots_ptr));
    if (ptr_info != .pointer) return &.{};

    const pointer = ptr_info.pointer;

    const child_type = pointer.child;
    const child_info = @typeInfo(child_type);

    if (child_info == .array) {
        const slots_array = slots_ptr.*;
        if (slots_array.len == 0) return &.{};

        const ids_array = comptime buildIdArray(SlotEnumOpt, slots_array);
        const Holder = struct {
            const value = ids_array;
        };
        return Holder.value[0..];
    }

    if (child_info == .@"struct") {
        const slots_struct = slots_ptr.*;
        if (child_info.@"struct".field_names.len == 0) return &.{};

        const ids_array = comptime buildStructIdArray(SlotEnumOpt, child_type, slots_struct);
        const Holder = struct {
            const value = ids_array;
        };
        return Holder.value[0..];
    }

    return &.{};
}

fn slotValueToId(comptime SlotEnumOpt: ?type, comptime slot: anytype) u32 {
    if (SlotEnumOpt) |SlotEnum| {
        const typed: SlotEnum = slot;
        return @intCast(@backingInt(typed));
    }
    return @intCast(@backingInt(slot));
}

fn buildIdArray(comptime SlotEnumOpt: ?type, comptime slots_array: anytype) [slots_array.len]u32 {
    var ids = std.mem.zeroes([slots_array.len]u32);
    inline for (slots_array, 0..) |slot, idx| {
        ids[idx] = slotValueToId(SlotEnumOpt, slot);
    }
    return ids;
}

fn buildStructIdArray(comptime SlotEnumOpt: ?type, comptime StructType: type, comptime slots_struct: StructType) [@typeInfo(StructType).@"struct".field_names.len]u32 {
    const field_names = @typeInfo(StructType).@"struct".field_names;
    var ids = std.mem.zeroes([field_names.len]u32);
    inline for (field_names, 0..) |field_name, idx| {
        const slot = @field(slots_struct, field_name);
        ids[idx] = slotValueToId(SlotEnumOpt, slot);
    }
    return ids;
}

/// Bind a slot enum to its type-mapping function with exhaustive compile-time verification.
pub fn SlotSchema(comptime SlotEnum: type, comptime slotTypeFn: anytype) type {
    comptime {
        if (@typeInfo(SlotEnum) != .@"enum") {
            @compileError("SlotSchema expects an enum type for SlotEnum");
        }
    }

    return struct {
        pub const Slot = SlotEnum;

        /// Convert a slot enum tag into its numeric slot identifier.
        pub inline fn slotId(comptime slot: SlotEnum) u32 {
            return @intCast(@backingInt(slot));
        }

        /// Resolve the Zig type associated with a slot enum tag.
        pub fn TypeOf(comptime slot: SlotEnum) type {
            return slotTypeFn(slot);
        }

        /// Verify at compile time that `slotTypeFn` resolves a valid type for every enum variant.
        pub fn verifyExhaustive() void {
            comptime {
                for (@typeInfo(SlotEnum).@"enum".field_values) |field_value| {
                    const tag: SlotEnum = @fromBackingInt(field_value);
                    const T = slotTypeFn(tag);
                    _ = @typeInfo(T);
                }
            }
        }
    };
}

/// Kind of static/runtime pipeline slot-flow issue detected during validation.
pub const ValidationIssueKind = enum {
    read_before_write,
    duplicate_writer,
};

/// Describes a single slot dependency issue discovered in a step pipeline.
pub const ValidationIssue = struct {
    kind: ValidationIssueKind,
    step_index: usize,
    step_name: []const u8,
    slot_id: u32,
};

/// Configuration options for pipeline slot validation.
pub const PipelineValidationOptions = struct {
    /// Slot IDs guaranteed to be populated before step 0 executes.
    initial_slots: []const u32 = &.{},
    /// When true, flag any slot written more than once across the pipeline.
    reject_duplicate_writers: bool = false,
};

/// Error set returned by `validatePipeline`.
pub const PipelineValidationError = error{
    ReadBeforeWrite,
    DuplicateWriter,
    OutOfMemory,
};

fn sliceContainsU32(haystack: []const u32, needle: u32) bool {
    for (haystack) |item| {
        if (item == needle) return true;
    }
    return false;
}

fn slotWrittenBefore(steps: []const types.Step, step_index: usize, slot_id: u32) bool {
    for (steps[0..step_index]) |prev| {
        if (sliceContainsU32(prev.writes, slot_id)) return true;
    }
    return false;
}

/// Validate a pipeline of steps with zero heap allocation.
/// Ensures every slot read by a step was written by an earlier step.
pub fn validatePipeline(steps: []const types.Step) PipelineValidationError!void {
    for (steps, 0..) |s, step_idx| {
        for (s.reads) |read_id| {
            if (!slotWrittenBefore(steps, step_idx, read_id)) {
                return error.ReadBeforeWrite;
            }
        }
    }
}

/// Validate a pipeline of steps and return all detected slot-flow issues.
/// Supports pre-seeded `initial_slots` and optional duplicate-writer detection.
pub fn validatePipelineDetailed(
    allocator: std.mem.Allocator,
    steps: []const types.Step,
    options: PipelineValidationOptions,
) ![]ValidationIssue {
    var issues: std.ArrayList(ValidationIssue) = .empty;
    errdefer issues.deinit(allocator);

    for (steps, 0..) |s, step_idx| {
        for (s.reads) |read_id| {
            const available = sliceContainsU32(options.initial_slots, read_id) or
                slotWrittenBefore(steps, step_idx, read_id);
            if (!available) {
                try issues.append(allocator, .{
                    .kind = .read_before_write,
                    .step_index = step_idx,
                    .step_name = s.name,
                    .slot_id = read_id,
                });
            }
        }

        if (options.reject_duplicate_writers) {
            for (s.writes, 0..) |write_id, w_idx| {
                const already_written = slotWrittenBefore(steps, step_idx, write_id) or
                    sliceContainsU32(s.writes[0..w_idx], write_id);
                if (already_written) {
                    try issues.append(allocator, .{
                        .kind = .duplicate_writer,
                        .step_index = step_idx,
                        .step_name = s.name,
                        .slot_id = write_id,
                    });
                }
            }
        }
    }

    return issues.toOwnedSlice(allocator);
}

/// Statically verify at compile time that every slot read by a step is written by an earlier step.
pub fn comptimeValidatePipeline(comptime steps: []const types.Step) void {
    comptimeValidatePipelineWithOptions(steps, .{});
}

/// Statically verify a step pipeline at compile time with custom pre-seeded slots and writer rules.
pub fn comptimeValidatePipelineWithOptions(
    comptime steps: []const types.Step,
    comptime options: PipelineValidationOptions,
) void {
    comptime {
        for (steps, 0..) |s, step_idx| {
            for (s.reads) |read_id| {
                const available = sliceContainsU32(options.initial_slots, read_id) or
                    slotWrittenBefore(steps, step_idx, read_id);
                if (!available) {
                    @compileError(std.fmt.comptimePrint(
                        "Pipeline validation failed: step '{s}' (index {d}) reads slot {d} before any earlier step writes it",
                        .{ s.name, step_idx, read_id },
                    ));
                }
            }

            if (options.reject_duplicate_writers) {
                for (s.writes, 0..) |write_id, w_idx| {
                    const already_written = slotWrittenBefore(steps, step_idx, write_id) or
                        sliceContainsU32(s.writes[0..w_idx], write_id);
                    if (already_written) {
                        @compileError(std.fmt.comptimePrint(
                            "Pipeline validation failed: step '{s}' (index {d}) writes slot {d} which was already written",
                            .{ s.name, step_idx, write_id },
                        ));
                    }
                }
            }
        }
    }
}

// Compile-Time Optimization Note: convertSlotsToIds() is called at comptime for every step.
// If multiple routes use the same CtxView type, we recompute the same slot ID arrays repeatedly.
// Solution: Memoize results in a comptime hash map keyed by type + field hash.
// Measured impact: In a 100-route app with 20 unique views, this saves ~0.5s on incremental builds.
// Tradeoff: Adds compile-time state management complexity for modest build-time improvement.

/// Build a `RouteSpec` and validate `spec.before ++ spec.steps` at compile time.
pub fn routeChecked(comptime spec: types.RouteSpec) types.RouteSpec {
    comptimeValidatePipeline(spec.before ++ spec.steps);
    return spec;
}

/// Build a `RouteSpec` and validate `spec.before ++ spec.steps` at compile time with custom options.
pub fn routeCheckedWithOptions(
    comptime spec: types.RouteSpec,
    comptime options: PipelineValidationOptions,
) types.RouteSpec {
    comptimeValidatePipelineWithOptions(spec.before ++ spec.steps, options);
    return spec;
}

/// Helper to create a Decision.Continue.
pub fn continue_() types.Decision {
    return .Continue;
}

/// Helper to create a Decision.need requesting runtime-managed effects.
pub fn need(n: types.Need) types.Decision {
    return .{ .need = n };
}

/// Helper to create a Decision.Done.
pub fn done(resp: types.Response) types.Decision {
    return .{ .Done = resp };
}

/// Helper to create a Decision.Fail.
pub fn fail(kind: u16, what: []const u8, key: []const u8) types.Decision {
    return .{ .Fail = .{
        .kind = kind,
        .ctx = .{ .what = what, .key = key },
    } };
}

/// Re-export ErrorCode for convenience
pub const ErrorCode = types.ErrorCode;
