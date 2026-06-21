const std = @import("std");
const zig_routines = @import("zig_routines");
const Routines = zig_routines.Routines;
const Scheduler = zig_routines.Scheduler;

// ---------------------------------------------------------------------------
// Example 1: cooperative routines on a single thread
//
// Two routines interleave by handing control back and forth with `yield`.
// ---------------------------------------------------------------------------

var rt: *Routines = undefined;

fn a() void {
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        std.debug.print("a {d}\n", .{i});
        _ = rt.yield();
    }
}

fn b() void {
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        std.debug.print("b {d}\n", .{i});
        _ = rt.yield();
    }
}

fn singleThreadExample(allocator: std.mem.Allocator) !void {
    std.debug.print("--- cooperative routines (single thread) ---\n", .{});

    var instance = try Routines.init(allocator, .{});
    defer instance.deinit();
    rt = &instance;

    try rt.spawn(&a);
    try rt.spawn(&b);
    while (rt.yield()) {}

    std.debug.print("single-thread example done\n\n", .{});
}

// ---------------------------------------------------------------------------
// Example 2: scheduler spreading work across multiple OS threads
//
// The scheduler owns a pool of OS threads; each thread runs a set of routines
// in its own cooperative context. `schedule` dispatches a unit of work to the
// least-loaded thread.
// ---------------------------------------------------------------------------

const total_jobs = 12;
var completed: std.atomic.Value(usize) = .{ .raw = 0 };

fn job() void {
    // do a little (fake) work
    var sum: u64 = 0;
    var i: u64 = 0;
    while (i < 1000) : (i += 1) sum +%= i;
    std.mem.doNotOptimizeAway(sum);

    std.debug.print("job ran on OS thread {d}\n", .{std.Thread.getCurrentId()});
    _ = completed.fetchAdd(1, .monotonic);
}

fn schedulerExample(allocator: std.mem.Allocator, io: std.Io) !void {
    std.debug.print("--- scheduler across multiple threads ---\n", .{});

    const num_threads = std.Thread.getCpuCount() catch 4;
    std.debug.print("starting scheduler with {d} threads for {d} jobs\n", .{ num_threads, total_jobs });

    var scheduler = try Scheduler.init(allocator, io, num_threads);
    defer scheduler.deinit() catch {};

    var n: usize = 0;
    while (n < total_jobs) : (n += 1) {
        try scheduler.schedule(&job);
    }

    // wait for every job to finish before tearing the scheduler down,
    // otherwise deinit would stop the worker threads mid-flight.
    while (completed.load(.monotonic) < total_jobs) {}

    std.debug.print("all {d} jobs completed\n", .{completed.load(.monotonic)});
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    try singleThreadExample(allocator);

    // The scheduler runs work on real OS threads (std.Thread), so it needs an
    // Io implementation whose synchronisation primitives block real threads.
    // `std.Io.Threaded` provides exactly that; the default `init.io` may use a
    // single-threaded fiber backend that does not synchronise raw OS threads.
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();

    try schedulerExample(allocator, threaded.io());

    std.debug.print("\ndone\n", .{});
}
