const std = @import("std");
const channel = @import("channel.zig");
const routines = @import("routine.zig");
const config = @import("config");

const ThreadSendFn = *fn () void;

/// Thread is a wrapper around an OS-level thread
pub const Thread = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    fnChannel: channel.UnboundedSPSCChannel(ThreadSendFn),
    stopChannel: channel.UnboundedSPSCChannel(bool),
    routineRuntime: ?routines.Routines = null,
    threadHandle: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
        return .{
            .allocator = allocator,
            .io = io,
            .fnChannel = channel.UnboundedSPSCChannel(ThreadSendFn).init(allocator, io),
            .stopChannel = channel.UnboundedSPSCChannel(bool).init(allocator, io),
        };
    }

    pub fn deinit(self: *Self) !void {
        try self.stopChannel.deinit();
        try self.fnChannel.deinit();
        self.threadHandle.?.join();
    }

    pub fn scheduleFn(self: *Self, sendFn: ThreadSendFn) !void {
        // non-blocking check for a stop signal; stop() closes the channel,
        // so a closed stopChannel means "don't schedule".
        var stopConsumer = self.stopChannel.channel().consumer;
        _ = stopConsumer.popIf() catch |err| switch (err) {
            error.ChannelClosed => return,
            else => return err,
        };

        // send function
        try self.fnChannel.channel().producer.push(sendFn);
    }

    pub fn run(self: *Self) !void {
        self.routineRuntime = try routines.Routines.init(self.allocator, .{
            .max_routines = 10,
        });

        self.threadHandle = try std.Thread.spawn(.{}, runInner, .{
            &self.routineRuntime.?,
            self.stopChannel.channel().consumer,
            self.fnChannel.channel().consumer,
        });
    }

    fn runInner(routineRuntime: *routines.Routines, _: channel.Consumer(bool), consumer: channel.Consumer(ThreadSendFn)) !void {
        defer routineRuntime.deinit();
        const fnToRun = consumer.pop() catch |err| switch(err) {
           error.ChannelClosed => {
                return;
            },
            else => {
                return err;
            }
        };

        // add routine to routine pool
        try routineRuntime.spawn(fnToRun);

        // switch execution context till each routine has run
        while (routineRuntime.yield()) {}
    }

    // stop thread and its executing routines (waits till routines finish executing)
    pub fn stop(self: *Self) !void {
        try self.stopChannel.close();
    }

    pub fn numRunningRoutines(self: *Self) usize {
        if (self.routineRuntime == null) {
            return 0;
        }
        return self.routineRuntime.?.numRunning();
    }
};

/// Scheduler is responsible for managing OS Threads
/// It serves as the dispatcher for a given routine
/// to a specific thread which in turn will manage a set of routines
/// in a single execution context
pub const Scheduler = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    numLogicalProcessors: usize,
    lastThreadIdx: usize = 0,
    threads: []Thread,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, numLogicalProcessors: usize) !Self {
        // prepare threads on the heap so interior pointers (channels, runtimes)
        // captured by spawned OS threads remain valid after init() returns.
        const threads = try allocator.alloc(Thread, config.cpu_count);
        errdefer allocator.free(threads);
        for (threads) |*thread| {
            thread.* = Thread.init(allocator, io);
            try thread.run();
        }
        return .{
            .allocator = allocator,
            .numLogicalProcessors = numLogicalProcessors,
            .threads = threads,
        };
    }

    pub fn deinit(self: *Self) !void {
        for (self.threads) |*thread| {
            try thread.deinit();
        }
        self.allocator.free(self.threads);
    }

    /// schedule sends the function to a chosen thread queue
    /// the thread will consume the function and execute it
    pub fn schedule(self: *Self, sendFn: ThreadSendFn) !void {
        // if the length of allocated threads is less than
        // the number of logical processors we can allocate
        // more OS threads
        if (self.threads.len < self.numLogicalProcessors) {}

        // find open threads
        var minNumberOfRoutines = routines.DEFAULT_MAX_ROUTINES;
        var threadIdx = 0;
        for (self.threads, 0..) |*thread, idx| {
            // if a thread with no running routines is found
            // prioritise using it. This ensures we
            // spread work across as many OS threads as possible
            const numRoutinesRunning = thread.numRunningRoutines();
            if (numRoutinesRunning == 0) {
                try thread.scheduleFn(sendFn);
                return;
            }
            if (numRoutinesRunning < minNumberOfRoutines) {
                minNumberOfRoutines = numRoutinesRunning;
                threadIdx = idx;
            }
        }

        // if the minimum number of routines is equal to the max_routines
        // it means we could not find a thread with place to schedule the routine
        // this might not always be true so implementing a retry mechanism
        // could be useful here
        if (minNumberOfRoutines == routines.DEFAULT_MAX_ROUTINES) {
            return error.ThreadsFull;
        }

        try self.threads[threadIdx].scheduleFn(sendFn);
    }
};
