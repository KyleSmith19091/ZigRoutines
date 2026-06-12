const std = @import("std");
const routines = @import("zig_routines").routines;

fn a() void {
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        std.debug.print("a {d}\n", .{i});
        _ = routines.yield();
    }
}

fn b() void {
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        std.debug.print("b {d}\n", .{i});
        _ = routines.yield();
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    routines.init();
    defer routines.deinit(allocator);
    try routines.routine(allocator, &a);
    try routines.routine(allocator, &b);
    while (routines.yield()) {}
    std.debug.print("done\n", .{});
}
