const std = @import("std");
const ringbuffer = @import("ringbuffer.zig");

pub const Allocation = struct {
    logical_offset: u64,
    length: usize,
};

/// FIFO allocation mechanics over MirroredBuffer. It does not model a byte
/// stream: callers allocate complete records and later release those same
/// allocations in order.
pub const PayloadRing = struct {
    buffer: ringbuffer.MirroredBuffer,
    next_offset: u64 = 0,
    reclaim_offset: u64 = 0,
    used: usize = 0,

    pub fn init(capacity_bytes: usize) !PayloadRing {
        return .{ .buffer = try ringbuffer.MirroredBuffer.init(capacity_bytes) };
    }

    pub fn deinit(self: *PayloadRing) void {
        self.buffer.deinit();
        self.* = undefined;
    }

    pub fn capacity(self: *const PayloadRing) usize {
        return self.buffer.capacity();
    }

    pub fn usedBytes(self: *const PayloadRing) usize {
        return self.used;
    }

    pub fn canAllocate(self: *const PayloadRing, length: usize) bool {
        return length <= self.capacity() - self.used;
    }

    /// Advances allocation state immediately. Callers must only invoke this
    /// once all remaining operations for the insertion are infallible.
    pub fn allocate(self: *PayloadRing, length: usize) Allocation {
        std.debug.assert(self.canAllocate(length));
        const allocation: Allocation = .{ .logical_offset = self.next_offset, .length = length };
        self.next_offset +%= @intCast(length);
        self.used += length;
        return allocation;
    }

    pub fn writable(self: *PayloadRing, allocation: Allocation) []u8 {
        return self.buffer.slice(allocation.logical_offset, allocation.length);
    }

    pub fn readable(self: *const PayloadRing, allocation: Allocation) []const u8 {
        return self.buffer.constSlice(allocation.logical_offset, allocation.length);
    }

    pub fn releaseOldest(self: *PayloadRing, allocation: Allocation) void {
        std.debug.assert(allocation.logical_offset == self.reclaim_offset);
        std.debug.assert(allocation.length <= self.used);
        self.reclaim_offset +%= @intCast(allocation.length);
        self.used -= allocation.length;
    }
};

test "payload allocations remain contiguous and reclaim sequentially" {
    const capacity = std.heap.pageSize();
    var ring = try PayloadRing.init(capacity);
    defer ring.deinit();

    const first = ring.allocate(capacity - 4);
    @memset(ring.writable(first), 'a');
    ring.releaseOldest(first);

    const wrapped = ring.allocate(8);
    @memcpy(ring.writable(wrapped), "abcdefgh");
    try std.testing.expectEqualStrings("abcdefgh", ring.readable(wrapped));
    ring.releaseOldest(wrapped);
    try std.testing.expectEqual(@as(usize, 0), ring.usedBytes());
}
