# zig-routines

Cooperative routines (stackful coroutines) for Zig, plus a `Scheduler` that
spreads routines across multiple OS threads.

Requires Zig `0.16.0` or newer.

## Running the examples

```sh
zig build run
```

This runs two demos from `src/main.zig`: cooperative routines interleaving on a
single thread, and the scheduler dispatching jobs across all CPU threads.

Run the tests with:

```sh
zig build test
```

## Using the library

### Cooperative routines on one thread

```zig
const std = @import("std");
const Routines = @import("zig_routines").Routines;

var rt: *Routines = undefined;

fn task() void {
    std.debug.print("hello from a routine\n", .{});
    _ = rt.yield(); // hand control to the next ready routine
}

pub fn main() !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};
    const allocator = gpa.allocator();

    var instance = try Routines.init(allocator, .{});
    defer instance.deinit();
    rt = &instance;

    try rt.spawn(&task);
    while (rt.yield()) {} // drive routines until all finish
}
```

### Scheduling work across threads

```zig
const std = @import("std");
const Scheduler = @import("zig_routines").Scheduler;

fn job() void {
    std.debug.print("ran on thread {d}\n", .{std.Thread.getCurrentId()});
}

pub fn main() !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};
    const allocator = gpa.allocator();

    // The scheduler runs work on real OS threads, so give it a threaded Io.
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();

    const num_threads = std.Thread.getCpuCount() catch 4;
    var scheduler = try Scheduler.init(allocator, threaded.io(), num_threads);
    defer scheduler.deinit() catch {};

    try scheduler.schedule(&job);
    // ... wait for your work to complete before deinit tears threads down.
}
```

Add it to your `build.zig.zon` dependencies, then in `build.zig`:

```zig
const dep = b.dependency("zig_routines", .{});
exe.root_module.addImport("zig_routines", dep.module("zig_routines"));
```
