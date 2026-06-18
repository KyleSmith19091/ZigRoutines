const std = @import("std");
const Routines = @import("zig_routines").Routines;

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

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    // instantiate a routines context for this thread
    var instance = try Routines.init(allocator, .{});
    defer instance.deinit();
    rt = &instance;

    try rt.spawn(&a);
    try rt.spawn(&b);
    while (rt.yield()) {}
    std.debug.print("done\n", .{});
}
