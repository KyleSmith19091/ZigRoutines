const routine_mod = @import("routines/routine.zig");
const scheduler_mod = @import("routines/scheduler.zig"); 

pub const routines = routine_mod;
pub const Routines = routine_mod.Routines;
pub const Options = routine_mod.Options;
pub const Scheduler = scheduler_mod.Scheduler;

const std = @import("std");
test "init scheduler" {
    var scheduler = try Scheduler.init(std.testing.allocator, std.testing.io, 4);
    try scheduler.deinit();
}
