const std = @import("std");
const context = @import("context.zig");

// config
pub const DEFAULT_MAX_ROUTINES = 10;
pub const DEFAULT_STACK_SIZE = 128 * 1024; // 128kB
// Note: routines run real code (including std.debug.print, whose Io flush path
// is fairly stack-hungry), so the per-routine stack must be comfortably large.
// There is no guard page, so an overflow silently corrupts adjacent memory.

pub const RoutineState = enum {
    UNUSED,
    RUNNING,
    READY,
};

pub const Routine = struct {
    context: context.Context,
    state: RoutineState,
};

pub const Options = struct {
    max_routines: usize = DEFAULT_MAX_ROUTINES,
    stack_size: usize = DEFAULT_STACK_SIZE,
};

/// `current` points at the `Routines` instance that is currently driving the
/// active thread. It is consulted by the `stop` trampoline (which has no way
/// to receive a context pointer) so it can mark the finished routine as
/// UNUSED and yield to a sibling on the same instance.
///
/// This means only one `Routines` instance can be active per OS thread at a
/// time, which is the intended model: one routines context per thread.
threadlocal var current: ?*Routines = null;

pub const Routines = struct {
    allocator: std.mem.Allocator,
    routine_table: []Routine,
    allocated_stacks: []?[]u8,
    current_routine: *Routine,
    stack_size: usize,

    /// Initialise a routines context bound to `allocator`. The caller owns the
    /// returned struct and must call `deinit` on it.
    pub fn init(allocator: std.mem.Allocator, options: Options) !Routines {
        const table = try allocator.alloc(Routine, options.max_routines);
        errdefer allocator.free(table);

        const stacks = try allocator.alloc(?[]u8, options.max_routines);
        errdefer allocator.free(stacks);

        for (table) |*r| r.* = .{ .context = .{}, .state = .UNUSED };
        for (stacks) |*s| s.* = null;

        // first slot acts as the bootstrap thread
        table[0] = .{ .context = .{}, .state = .RUNNING };

        return .{
            .allocator = allocator,
            .routine_table = table,
            .allocated_stacks = stacks,
            .current_routine = &table[0],
            .stack_size = options.stack_size,
        };
    }

    pub fn deinit(self: *Routines) void {
        for (self.allocated_stacks) |*s| {
            if (s.*) |stack| self.allocator.free(stack);
            s.* = null;
        }
        self.allocator.free(self.allocated_stacks);
        self.allocator.free(self.routine_table);
        self.* = undefined;
    }

    pub fn numRunning(self: *const Routines) usize {
        var num: usize = 0;
        for (self.routine_table) |r| {
            if (r.state == .RUNNING) num += 1;
        }
        return num;
    }

    /// Number of routines that still have work to do (spawned-but-not-finished
    /// and currently-running), excluding the bootstrap slot 0. Used by the
    /// scheduler as a (best-effort) load metric to spread work across threads.
    pub fn numActive(self: *const Routines) usize {
        var num: usize = 0;
        for (self.routine_table, 0..) |r, idx| {
            if (idx == 0) continue; // bootstrap slot is always RUNNING
            if (r.state != .UNUSED) num += 1;
        }
        return num;
    }

    /// Hand execution to the next ready routine. Returns false if there is
    /// no other ready routine to switch to.
    pub fn yield(self: *Routines) bool {
        const table_ptr = @intFromPtr(self.routine_table.ptr);
        const start = (@intFromPtr(self.current_routine) - table_ptr) / @sizeOf(Routine);
        const len = self.routine_table.len;

        var i = (start + 1) % len;
        while (i != start) : (i = (i + 1) % len) {
            if (self.routine_table[i].state == .READY) break;
        } else return false;

        const prev = self.current_routine;
        if (prev.state == .RUNNING) prev.state = .READY;

        const next = &self.routine_table[i];
        next.state = .RUNNING;
        self.current_routine = next;

        // ensure the threadlocal points at us before context switching so
        // the `stop` trampoline can find this instance when a routine exits.
        const prev_current = current;
        current = self;
        defer current = prev_current;

        _ = context.contextSwitch(&.{ .old = &prev.context, .new = &next.context });
        return true;
    }

    /// Spawn a new routine on this context.
    pub fn spawn(self: *Routines, f: *const fn () void) !void {
        var index: usize = 0;
        var slot: ?*Routine = null;
        for (self.routine_table) |*r| {
            if (r.state == .UNUSED) {
                slot = r;
                break;
            }
            index += 1;
        }

        const r = slot orelse return error.TooManyRoutines;

        const stack = try self.allocator.alloc(u8, self.stack_size);
        errdefer self.allocator.free(stack);

        r.* = .{ .context = .{}, .state = .READY };
        self.allocated_stacks[index] = stack;

        context.prepare(&r.context, stack, @intFromPtr(f), @intFromPtr(&stopTrampoline));
    }
};

/// Called when a spawned routine returns. Reads the active `Routines`
/// instance from the threadlocal `current` set up by `yield`, marks the
/// finished routine as UNUSED, and yields back to the bootstrap routine.
fn stopTrampoline() callconv(.c) void {
    const rt = current orelse @panic("routine returned with no active Routines context");
    rt.current_routine.state = .UNUSED;
    _ = rt.yield();
}

/// tests
const expect = std.testing.expect;

test "simple" {
    var rt = try Routines.init(std.testing.allocator, .{});
    defer rt.deinit();
    try expect(rt.routine_table.len == DEFAULT_MAX_ROUTINES);
    try expect(rt.routine_table[0].state == .RUNNING);
    try expect(rt.current_routine == &rt.routine_table[0]);
}

var testLog: [16]u8 = undefined;
var testLen: usize = 0;
var testRt: *Routines = undefined;

fn record(c: u8) void {
    testLog[testLen] = c;
    testLen += 1;
}

fn taskA() void {
    record('a');
    _ = testRt.yield();
    record('A');
    _ = testRt.yield();
    record('1');
}

fn taskB() void {
    record('b');
    _ = testRt.yield();
    record('B');
}

test "routines run and interleave" {
    testLen = 0;
    var rt = try Routines.init(std.testing.allocator, .{});
    defer rt.deinit();
    testRt = &rt;

    try rt.spawn(&taskA);
    try rt.spawn(&taskB);

    try expect(rt.routine_table[1].state == .READY);
    try expect(rt.routine_table[2].state == .READY);

    while (rt.yield()) {}

    try expect(std.mem.eql(u8, testLog[0..testLen], "abAB1"));
    try expect(rt.current_routine == &rt.routine_table[0]);
    try expect(rt.routine_table[1].state == .UNUSED);
    try expect(rt.routine_table[2].state == .UNUSED);
}

test "two contexts are independent" {
    var rt1 = try Routines.init(std.testing.allocator, .{});
    defer rt1.deinit();
    var rt2 = try Routines.init(std.testing.allocator, .{ .max_routines = 4 });
    defer rt2.deinit();

    try expect(rt1.routine_table.len == DEFAULT_MAX_ROUTINES);
    try expect(rt2.routine_table.len == 4);
    try expect(rt1.routine_table.ptr != rt2.routine_table.ptr);
}
