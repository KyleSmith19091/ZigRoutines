const std = @import("std");
const context = @import("context.zig");

// config
const MAX_ROUTINES = 10;
const STACK_SIZE = 16 * 1024;

// global state
var routineTable: [MAX_ROUTINES]Routine = undefined;
var currentRoutine: *Routine = undefined;
var allocatedStacks: [MAX_ROUTINES]?[]u8 = undefined;

// data type
pub const Routine = struct {
    context: context.Context,
    state: RoutineState,
};

pub const RoutineState = enum {
    UNUSED,
    RUNNING,
    READY,
};

pub fn init() void {
    // initialise state
    for (&routineTable) |*r| r.* = .{ .context = .{}, .state = .UNUSED };
    for (&allocatedStacks) |*s| s.* = null;

    // acts as bootstrap thread
    routineTable[0] = .{ .context = .{}, .state = .RUNNING };

    currentRoutine = &routineTable[0];
}

pub fn deinit(allocator: std.mem.Allocator) void {
    // deallocate the stack used by the green threads
    for (&allocatedStacks) |*s| {
        if (s.*) |stack| allocator.free(stack);
        s.* = null;
    }
}

pub fn ret(_: usize) void {
    // mark the current routine as unused
    currentRoutine.state = .UNUSED;

    // hand over execution to another thread
    _ = yield();
}

// set as the last element in the green thread call stack
pub fn stop() void {
    ret(0);
}

// start    curr
// v         v
// 1 2 3 4 5 6 7 8
// 0 1 2 3 4 5 6 7  
pub fn yield() bool {
    // determine the index of the currently executing routine 
    const start = (@intFromPtr(currentRoutine) - @intFromPtr(&routineTable)) / @sizeOf(Routine);

    // routine after the current one (mod to wrap around)
    var i = (start + 1) % MAX_ROUTINES;

    // find routine that is in ready state 
    while (i != start) : (i = (i + 1) % MAX_ROUTINES) {
        if (routineTable[i].state == .READY) break;
    } else return false; // else return false

    // reset state of previous routine
    const prev = currentRoutine;
    if (prev.state == .RUNNING) prev.state = .READY;

    // mark next routine
    const next = &routineTable[i];
    next.state = .RUNNING;
    currentRoutine = next;

    // perform context switch
    _ = context.contextSwitch(&.{ .old = &prev.context, .new = &next.context });
    return true;
}

/// routine spawns a new routine to be executed
///     - allocator is used to allocate the stack for the thread
///     - f is a pointer to the function that we need to execute
pub fn routine(allocator: std.mem.Allocator, f: *const fn () void) !void {
    var slot: ?*Routine = null;
    var index: usize = 0;

    // find slot for routine in table
    for (&routineTable) |*r| {
        // find unused slot
        if (r.state == .UNUSED) {
            slot = r;
            break;
        }
        index += 1;
    }

    const r = slot orelse return error.TooManyRoutines;

    // allocate new stack
    const stack = try allocator.alloc(u8, STACK_SIZE);

    // initialise
    r.* = .{ .context = .{}, .state = .READY };

    // store pointer to stack so we can deallocate
    allocatedStacks[index] = stack;

    // prepare stack with calls to stop function and f
    context.prepare(&r.context, stack, @intFromPtr(f), @intFromPtr(&stop));
}

/// tests
const expect = std.testing.expect;
test "simple" {
    init();
    try expect(routineTable.len == MAX_ROUTINES);
    try expect(routineTable[0].state == RoutineState.RUNNING);
    try expect(currentRoutine == &routineTable[0]);
}

var testLog: [16]u8 = undefined;
var testLen: usize = 0;

fn record(c: u8) void {
    testLog[testLen] = c;
    testLen += 1;
}

fn taskA() void {
    record('a');
    _ = yield();
    record('A');
    _ = yield();
    record('1');
}

fn taskB() void {
    record('b');
    _ = yield();
    record('B');
}

test "routines run and interleave" {
    testLen = 0;
    const allocator = std.testing.allocator;
    init();
    defer deinit(allocator);
    try routine(allocator, &taskA);
    try routine(allocator, &taskB);

    try expect(routineTable[1].state == .READY);
    try expect(routineTable[2].state == .READY);

    while (yield()) {}

    try expect(std.mem.eql(u8, testLog[0..testLen], "abAB1"));
    try expect(currentRoutine == &routineTable[0]);
    try expect(routineTable[1].state == .UNUSED);
    try expect(routineTable[2].state == .UNUSED);
}
