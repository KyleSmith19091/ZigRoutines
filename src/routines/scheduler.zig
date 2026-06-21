const std = @import("std");
const channel = @import("channel.zig");
const routines = @import("routine.zig");

const ThreadSendFn = *const fn () void;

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
        var producer = self.fnChannel.channel().producer;
        try producer.push(sendFn);
    }

    pub fn run(self: *Self) !void {
        self.routineRuntime = try routines.Routines.init(self.allocator, .{
            .max_routines = routines.DEFAULT_MAX_ROUTINES,
        });

        self.threadHandle = try std.Thread.spawn(.{}, runInner, .{
            &self.routineRuntime.?,
            self.stopChannel.channel().consumer,
            self.fnChannel.channel().consumer,
        });
    }

    fn runInner(routineRuntime: *routines.Routines, stopChannel: channel.Consumer(bool), consumer: channel.Consumer(ThreadSendFn)) !void {
        defer routineRuntime.deinit();

        // popIf takes a mutable pointer, so keep local mutable copies of the
        // (cheap, by-value) consumer handles.
        var stopCons = stopChannel;
        var cons = consumer;

        while (true) {
            // honour a stop request between batches
            if (stopRequested(&stopCons)) return;

            // block until at least one function is queued (thread sleeps
            // while idle thanks to the channel's condition variable).
            const first = cons.pop() catch |err| switch (err) {
                error.ChannelClosed => return,
                else => return err,
            };
            routineRuntime.spawn(first) catch {};

            // opportunistically drain any other functions already queued so
            // this thread manages a *set* of routines, not just one at a time.
            while (true) {
                const maybe = cons.popIf() catch |err| switch (err) {
                    error.ChannelClosed => return,
                    else => return err,
                };
                const next = maybe orelse break;
                routineRuntime.spawn(next) catch break;
            }

            // cooperatively run every spawned routine to completion
            while (routineRuntime.yield()) {
                if (stopRequested(&stopCons)) return;
            }
        }
    }

    /// Non-blocking check for a stop signal. stop() closes the channel, so a
    /// closed channel means "stop". Returns true if the thread should exit.
    fn stopRequested(stopCons: *channel.Consumer(bool)) bool {
        _ = stopCons.popIf() catch return true;
        return false;
    }

    // stop thread and its executing routines (waits till routines finish executing)
    pub fn stop(self: *Self) !void {
        try self.stopChannel.close();
    }

    /// Best-effort count of outstanding routines on this thread. Read without
    /// synchronisation from the scheduler thread, so it is only a load hint.
    pub fn numRunningRoutines(self: *Self) usize {
        if (self.routineRuntime == null) {
            return 0;
        }
        return self.routineRuntime.?.numActive();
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
        const count = if (numLogicalProcessors == 0) 1 else numLogicalProcessors;

        // prepare threads on the heap so interior pointers (channels, runtimes)
        // captured by spawned OS threads remain valid after init() returns.
        const threads = try allocator.alloc(Thread, count);
        errdefer allocator.free(threads);
        for (threads) |*thread| {
            thread.* = Thread.init(allocator, io);
            try thread.run();
        }
        return .{
            .allocator = allocator,
            .numLogicalProcessors = count,
            .threads = threads,
        };
    }

    pub fn deinit(self: *Self) !void {
        for (self.threads) |*thread| {
            try thread.deinit();
        }
        self.allocator.free(self.threads);
    }

    /// schedule sends the function to a chosen thread queue. The chosen thread
    /// will consume the function and execute it as a routine. Queues are
    /// unbounded, so scheduling never fails for lack of capacity; excess work
    /// simply waits in a thread's queue until that thread is ready for it.
    ///
    /// Threads are picked with a round-robin cursor as the starting point so
    /// bursts of work spread across all OS threads. The cursor only biases the
    /// search start; among the threads inspected we still prefer a less-loaded
    /// one when the load hint is available.
    pub fn schedule(self: *Self, sendFn: ThreadSendFn) !void {
        const n = self.threads.len;

        // advance the round-robin cursor first so consecutive calls fan out
        // even when every thread currently reports the same (often zero) load.
        const start = self.lastThreadIdx;
        self.lastThreadIdx = (self.lastThreadIdx + 1) % n;

        var bestIdx = start;
        var bestLoad: usize = std.math.maxInt(usize);
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const idx = (start + k) % n;
            const load = self.threads[idx].numRunningRoutines();
            // a genuinely idle thread starting from the cursor is good enough;
            // take it immediately to keep scheduling cheap.
            if (load == 0) {
                bestIdx = idx;
                break;
            }
            if (load < bestLoad) {
                bestLoad = load;
                bestIdx = idx;
            }
        }

        try self.threads[bestIdx].scheduleFn(sendFn);
    }
};
