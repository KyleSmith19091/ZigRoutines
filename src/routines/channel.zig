pub const std = @import("std");

pub fn UnboundedSPSCChannel(comptime T: type) type {
    return struct {
        const Self = @This();

        // runtime
        allocator: std.mem.Allocator,
        io: std.Io,

        // just pointer to a first and last node
        queue: std.DoublyLinkedList,
        // mutex to protect queue
        mu: std.Io.Mutex,
        // condition variable to wake consumer
        notEmpty: std.Io.Condition,
        // closed
        closed: std.atomic.Value(bool),

        pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
            return .{
                .allocator = allocator,
                .io = io,
                .queue = .{},
                .mu = std.Io.Mutex.init,
                .notEmpty = std.Io.Condition.init,
                .closed = .{
                    .raw = false,
                },
            };
        }

        /// channel constructs the handles for the producer and consumer for the channel
        pub fn channel(self: *Self) struct { producer: Producer(T), consumer: Consumer(T) } {
            return .{
                .producer = .{
                    .io = self.io,
                    .channelHandle = self,
                },
                .consumer = .{
                    .io = self.io,
                    .channelHandle = self,
                },
            };
        }

        /// close will close the queue and block all push and pop operations
        /// NOTE: use with caution
        pub fn close(self: *Self) !void {
            self.closed.store(true, .release);
            // wake any consumer threads so they can see the channel is closed
            self.notEmpty.signal(self.io);
        }

        // clear out underlying queue
        pub fn deinit(self: *Self) !void {
            try self.close();

            try self.mu.lock(self.io);
            defer self.mu.unlock(self.io);

            if (self.queue.len() == 0) {
                return;
            }

            // walk list and deallocate it
            while (self.queue.pop()) |node| {
                const parent: *ChannelEntry(T) = @fieldParentPtr("node", node);
                self.allocator.destroy(parent);
            }
        }
    };
}

pub fn Producer(comptime T: type) type {
    return struct {
        const Self = @This();

        channelHandle: *UnboundedSPSCChannel(T),
        // io runtime interaction needed to interact with the mutex and condition variable
        io: std.Io,

        pub fn push(self: *Self, data: T) !void {
            // check if channel is still open
            // if (self.channelHandle.closed.load(.acquire)) {
            //     return;
            // }

            // initialise entry
            const entry = try ChannelEntry(T).init(self.channelHandle.allocator, data);

            // add node
            try self.channelHandle.mu.lock(self.io);
            defer self.channelHandle.mu.unlock(self.io);
            // check if channel is still open
            if (self.channelHandle.closed.load(.acquire)) {
                return;
            }
            self.channelHandle.queue.prepend(&entry.node);

            // signal consumer
            self.channelHandle.notEmpty.signal(self.io);
        }
    };
}

pub fn Consumer(comptime T: type) type {
    return struct {
        const Self = @This();

        channelHandle: *UnboundedSPSCChannel(T),
        // io runtime interaction needed to interact with the mutex and condition variable
        io: std.Io,

        /// pop off single element from channel
        /// NOTE: will block until an element is on the queue
        pub fn pop(self: Self) !T {
            // check if channel is closed (using unordered to keep this check cheaper)
            // not critical if this instruction does not see earlier writes to stop
            if (self.channelHandle.closed.load(.unordered)) {
                return error.ChannelClosed;
            }

            try self.channelHandle.mu.lock(self.io);
            defer self.channelHandle.mu.unlock(self.io);

            // loop until queue has something to consume
            while (self.channelHandle.queue.last == null and !self.channelHandle.closed.load(.acquire)) {
                // wait internally unlocks the given mutex and defers locking the mutex
                // when the mutex is unlocked it the thread is put to sleep
                // once the function returns the mutex is locked so the above loop condition
                // check is safe to do. A while loop is required to protect against spurious
                // wakeups.
                try self.channelHandle.notEmpty.wait(self.io, &self.channelHandle.mu);
            }

            if (self.channelHandle.closed.load(.unordered)) {
                return error.ChannelClosed;
            }

            // safely pop off node
            const node: *ChannelEntry(T) = @fieldParentPtr("node", self.channelHandle.queue.pop().?);
            const data = node.data;

            // deallocate
            self.channelHandle.allocator.destroy(node);

            return data;
        }

        /// popIf will return a node if at the moment it is called
        /// this implies that it is possible for nothing to be returned
        /// this is an expensive call since it does not use the condition
        /// variable and use specific memory ordering to check if channel is closed
        pub fn popIf(self: *Self) !?T {
            // check if channel is closed with acquire to pull in all writes before this read
            if (self.channelHandle.closed.load(.acquire)) {
                return error.ChannelClosed;
            }

            try self.channelHandle.mu.lock(self.io);
            defer self.channelHandle.mu.unlock(self.io);

            if (self.channelHandle.queue.first == null and self.channelHandle.queue.last == null) {
                return null;
            }

            const node = self.channelHandle.queue.pop();
            if (node == null) {
                return null;
            }
            const parent: *ChannelEntry(T) = @fieldParentPtr("node", node.?);
            const data = parent.data;
            self.channelHandle.allocator.destroy(parent);

            return data;
        }
    };
}

pub fn ChannelEntry(comptime T: type) type {
    return struct {
        const Self = @This();

        data: T,
        node: std.DoublyLinkedList.Node,

        /// allocates the whole entry on the heap and returns a pointer to it
        pub fn init(allocator: std.mem.Allocator, data: T) !*Self {
            const self = try allocator.create(Self);
            self.* = .{
                .data = data,
                .node = .{},
            };
            return self;
        }
    };
}

///////////////////////// testing
const expect = std.testing.expect;
test "init" {
    const allocator = std.testing.allocator;
    const channel = UnboundedSPSCChannel(u8).init(allocator, std.testing.io);
    try expect(channel.queue.len() == 0);
    try expect(channel.mu.state.load(.unordered) == std.Io.Mutex.State.unlocked);
}

test "deinit - single threaded" {
    const allocator = std.testing.allocator;
    var channel = UnboundedSPSCChannel(u8).init(allocator, std.testing.io);
    try expect(channel.queue.len() == 0);
    try expect(channel.mu.state.load(.unordered) == std.Io.Mutex.State.unlocked);

    // allocate wrapper node
    const l = try ChannelEntry(u8).init(allocator, 2);

    // add node (pass pointer to the embedded node)
    channel.queue.prepend(&l.node);

    const node = channel.queue.pop();
    try expect(node != null);

    // recover the parent ChannelEntry from the embedded node, then free it
    const val: *ChannelEntry(u8) = @fieldParentPtr("node", node.?);
    try expect(val.data == 2);
    allocator.destroy(val);
    try channel.deinit();
}

test "push-pop single thread" {
    const allocator = std.testing.allocator;
    var channel = UnboundedSPSCChannel(u8).init(allocator, std.testing.io);
    const handles = channel.channel();
    var producer = handles.producer;
    var consumer = handles.consumer;
    try producer.push(2);
    try expect(try consumer.pop() == 2);
    try channel.deinit();
}

fn produce(producer: *Producer(u8), val: u8) !void {
    try producer.push(val);
}
fn consume(consumer: *Consumer(u8)) !void {
    _ = try consumer.pop();
}

test "push-pop two threads" {
    const allocator = std.testing.allocator;
    var channel = UnboundedSPSCChannel(u8).init(allocator, std.testing.io);
    var handles = channel.channel();

    // startup consumer to wait using condition
    const consumeThread = try std.Thread.spawn(.{}, consume, .{
        &handles.consumer,
    });

    // startup producer to push and signal the thread
    const produceThread = try std.Thread.spawn(.{}, produce, .{
        &handles.producer,
        2,
    });

    // wait for the threads to finish
    produceThread.join();
    consumeThread.join();

    // confirm queue is empty
    try expect(channel.queue.len() == 0);
    // try expect(channel.queue.first == null and channel.queue.last == null);

    // clear out any nodes that are left in the queue
    try channel.deinit();
}
