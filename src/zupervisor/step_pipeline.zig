// src/zupervisor/step_pipeline.zig
/// Step-based pipeline execution for request handlers
/// Enables composable request processing: [auth] → [validate] → [compute] → [respond]

const std = @import("std");
const zerver = @import("zerver");
const slog = zerver.slog;

/// Result from executing a step
pub const StepResult = enum(c_int) {
    /// Continue to next step in pipeline
    Continue = 0,
    /// Stop pipeline and return current response
    Complete = 1,
    /// Abort pipeline with error
    Error = 2,
};

/// Context passed through the step pipeline
/// Contains request data, response builder, and step-specific state
pub const StepContext = extern struct {
    // Request information
    request: *anyopaque, // RequestContext from DLL perspective

    // Response building
    response: *anyopaque, // ResponseBuilder from DLL perspective

    // Step-specific state (key-value store for inter-step communication)
    state: *anyopaque, // Will be a HashMap or similar

    // Allocator for dynamic allocations within steps
    allocator: *anyopaque,

    // Server adapter for calling response-building functions
    server: *const ServerAdapter,
};

/// Canonical 7-field ServerAdapter from zerver.dll_abi
pub const ServerAdapter = zerver.dll_abi.ServerAdapter;

/// A step function exported by a DLL
/// Takes a StepContext and returns a StepResult
pub const StepFn = *const fn (ctx: *StepContext) callconv(.c) c_int;

/// A pipeline is a sequence of steps to execute
pub const Pipeline = struct {
    steps: []const StepFn,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, steps: []const StepFn) !Pipeline {
        const steps_copy = try allocator.dupe(StepFn, steps);
        return .{
            .steps = steps_copy,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Pipeline) void {
        self.allocator.free(self.steps);
    }

    /// Execute all steps in sequence
    /// Returns true if pipeline completed successfully
    pub fn execute(self: Pipeline, ctx: *StepContext) bool {
        for (self.steps) |step| {
            const result: StepResult = @fromBackingInt(step(ctx));


            switch (result) {
                .Continue => continue,
                .Complete => return true,
                .Error => return false,
            }
        }

        return true; // All steps completed
    }
};

/// Pipeline builder for registering routes with step pipelines
pub const PipelineBuilder = struct {
    allocator: std.mem.Allocator,
    steps: std.ArrayList(StepFn),

    pub fn init(allocator: std.mem.Allocator) PipelineBuilder {
        return .{
            .allocator = allocator,
            .steps = .empty,
        };
    }

    pub fn deinit(self: *PipelineBuilder) void {
        self.steps.deinit(self.allocator);
    }

    pub fn addStep(self: *PipelineBuilder, step: StepFn) !void {
        try self.steps.append(self.allocator, step);
    }

    pub fn build(self: *PipelineBuilder) !Pipeline {
        return Pipeline.init(self.allocator, self.steps.items);
    }
};

// ============================================================================
// Tests
// ============================================================================

test "Pipeline - basic execution" {
    const testing = std.testing;

    // Mock step that continues
    const continueStep = struct {
        fn step(_: *StepContext) callconv(.c) c_int {
            return @backingInt(StepResult.Continue);
        }
    }.step;

    // Mock step that completes
    const completeStep = struct {
        fn step(_: *StepContext) callconv(.c) c_int {
            return @backingInt(StepResult.Complete);
        }
    }.step;

    var builder = PipelineBuilder.init(testing.allocator);
    defer builder.deinit();

    try builder.addStep(continueStep);
    try builder.addStep(completeStep);

    var pipeline = try builder.build();
    defer pipeline.deinit();

    // We can't actually execute without a real context
    // This test just verifies the API compiles
    try testing.expect(pipeline.steps.len == 2);
}
