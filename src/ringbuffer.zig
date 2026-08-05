const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;
const linux = std.os.linux;
const page_alignment = std.heap.page_size_min;

/// A Linux-only memory region mapped twice into adjacent virtual address
/// ranges. A slice of at most `capacity()` bytes is therefore contiguous even
/// when its logical offset crosses the physical end of the region.
pub const MirroredBuffer = struct {
    mapping: []align(page_alignment) u8,
    size: usize,

    pub fn init(size: usize) !MirroredBuffer {
        if (comptime builtin.os.tag != .linux)
            @compileError("MirroredBuffer currently requires Linux");

        const page_size = std.heap.pageSize();
        if (size == 0 or size % page_size != 0) return error.InvalidCapacity;

        const mapping_size = std.math.mul(usize, size, 2) catch
            return error.CapacityTooLarge;
        const backing_size = std.math.cast(linux.off_t, size) orelse
            return error.CapacityTooLarge;

        const reservation = try posix.mmap(
            null,
            mapping_size,
            .{},
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        errdefer posix.munmap(reservation);

        const fd = try posix.memfd_create("signalpond-mirrored-buffer", 0);
        defer _ = linux.close(fd);

        if (posix.errno(linux.ftruncate(fd, backing_size)) != .SUCCESS)
            return error.BackingStoreResizeFailed;

        const protection: posix.PROT = .{ .READ = true, .WRITE = true };
        const fixed_shared: posix.MAP = .{ .TYPE = .SHARED, .FIXED = true };

        _ = try posix.mmap(
            reservation.ptr,
            size,
            protection,
            fixed_shared,
            fd,
            0,
        );

        const second_address: [*]align(page_alignment) u8 = @ptrFromInt(
            @intFromPtr(reservation.ptr) + size,
        );
        _ = try posix.mmap(
            second_address,
            size,
            protection,
            fixed_shared,
            fd,
            0,
        );

        return .{
            .mapping = reservation,
            .size = size,
        };
    }

    pub fn deinit(self: *MirroredBuffer) void {
        posix.munmap(self.mapping);
        self.* = undefined;
    }

    pub fn capacity(self: *const MirroredBuffer) usize {
        return self.size;
    }

    /// Returns mutable storage at a monotonically increasing logical offset.
    /// `len` may not exceed the physical capacity.
    pub fn slice(self: *MirroredBuffer, logical_offset: u64, len: usize) []u8 {
        std.debug.assert(len <= self.size);
        const physical_offset = self.physicalOffset(logical_offset);
        return self.mapping[physical_offset..][0..len];
    }

    /// Returns immutable storage at a monotonically increasing logical offset.
    /// `len` may not exceed the physical capacity.
    pub fn constSlice(self: *const MirroredBuffer, logical_offset: u64, len: usize) []const u8 {
        std.debug.assert(len <= self.size);
        const physical_offset = self.physicalOffset(logical_offset);
        return self.mapping[physical_offset..][0..len];
    }

    fn physicalOffset(self: *const MirroredBuffer, logical_offset: u64) usize {
        const capacity_u64: u64 = @intCast(self.size);
        return @intCast(logical_offset % capacity_u64);
    }
};

/// Producer/consumer byte-ring semantics layered on `MirroredBuffer`.
///
/// Slices returned by this type remain valid only until their bytes are marked
/// as read and subsequently overwritten.
pub const MagicRingBuffer = struct {
    backing: MirroredBuffer,
    read_pos: u64 = 0,
    write_pos: u64 = 0,
    used: usize = 0,

    pub fn init(size: usize) !MagicRingBuffer {
        return .{ .backing = try MirroredBuffer.init(size) };
    }

    pub fn deinit(self: *MagicRingBuffer) void {
        self.backing.deinit();
        self.* = undefined;
    }

    pub fn capacity(self: *const MagicRingBuffer) usize {
        return self.backing.capacity();
    }

    pub fn isEmpty(self: *const MagicRingBuffer) bool {
        return self.used == 0;
    }

    pub fn isFull(self: *const MagicRingBuffer) bool {
        return self.used == self.capacity();
    }

    pub fn availableReadBytes(self: *const MagicRingBuffer) usize {
        return self.used;
    }

    pub fn availableWriteBytes(self: *const MagicRingBuffer) usize {
        return self.capacity() - self.used;
    }

    pub fn readableSlice(self: *const MagicRingBuffer) []const u8 {
        return self.backing.constSlice(self.read_pos, self.used);
    }

    pub fn writableSlice(self: *MagicRingBuffer) []u8 {
        return self.backing.slice(self.write_pos, self.availableWriteBytes());
    }

    /// Commits bytes previously written through `writableSlice`.
    pub fn markWritten(self: *MagicRingBuffer, len: usize) void {
        std.debug.assert(len <= self.availableWriteBytes());
        if (len == 0) return;

        self.write_pos +%= @intCast(len);
        self.used += len;
    }

    /// Releases bytes at the beginning of `readableSlice` for reuse.
    pub fn markRead(self: *MagicRingBuffer, len: usize) void {
        std.debug.assert(len <= self.availableReadBytes());
        if (len == 0) return;

        self.read_pos +%= @intCast(len);
        self.used -= len;
    }

    pub fn write(self: *MagicRingBuffer, bytes: []const u8) !void {
        if (bytes.len > self.availableWriteBytes()) return error.OutOfMemory;
        @memcpy(self.writableSlice()[0..bytes.len], bytes);
        self.markWritten(bytes.len);
    }

    pub fn clear(self: *MagicRingBuffer) void {
        self.read_pos = 0;
        self.write_pos = 0;
        self.used = 0;
    }
};

test "mirrored buffer rejects invalid capacities" {
    try std.testing.expectError(error.InvalidCapacity, MirroredBuffer.init(0));
    try std.testing.expectError(error.InvalidCapacity, MirroredBuffer.init(std.heap.pageSize() - 1));
}

test "mirrored buffer maps the same physical bytes twice" {
    const size = std.heap.pageSize();
    var buffer = try MirroredBuffer.init(size);
    defer buffer.deinit();

    try std.testing.expectEqual(size * 2, buffer.mapping.len);

    buffer.mapping[7] = 0x5a;
    try std.testing.expectEqual(@as(u8, 0x5a), buffer.mapping[size + 7]);

    buffer.mapping[size + 11] = 0xa5;
    try std.testing.expectEqual(@as(u8, 0xa5), buffer.mapping[11]);
}

test "mirrored buffer returns one slice across its boundary" {
    const size = std.heap.pageSize();
    var buffer = try MirroredBuffer.init(size);
    defer buffer.deinit();

    const bytes = buffer.slice(size - 4, 8);
    @memcpy(bytes, "abcdefgh");

    try std.testing.expectEqualStrings("abcd", buffer.constSlice(size - 4, 4));
    try std.testing.expectEqualStrings("efgh", buffer.constSlice(0, 4));
}

test "magic ring supports its complete physical capacity" {
    const size = std.heap.pageSize();
    var ring = try MagicRingBuffer.init(size);
    defer ring.deinit();

    @memset(ring.writableSlice(), 0x3c);
    ring.markWritten(size);

    try std.testing.expect(ring.isFull());
    try std.testing.expectEqual(@as(usize, 0), ring.availableWriteBytes());
    try std.testing.expectEqual(size, ring.readableSlice().len);
    try std.testing.expectError(error.OutOfMemory, ring.write("x"));

    ring.markRead(size);
    try std.testing.expect(ring.isEmpty());
}

test "magic ring exposes a contiguous slice across its boundary" {
    const size = std.heap.pageSize();
    var ring = try MagicRingBuffer.init(size);
    defer ring.deinit();

    const initial_len = size - 4;
    @memset(ring.writableSlice()[0..initial_len], 'a');
    ring.markWritten(initial_len);
    ring.markRead(initial_len - 4);

    const wrapped = "0123456789abcdef";
    try ring.write(wrapped);

    ring.markRead(4);
    try std.testing.expectEqualStrings(wrapped, ring.readableSlice()[0..wrapped.len]);
}

test "magic ring direct write and clear" {
    const size = std.heap.pageSize();
    var ring = try MagicRingBuffer.init(size);
    defer ring.deinit();

    const destination = ring.writableSlice()[0..5];
    @memcpy(destination, "hello");
    ring.markWritten(destination.len);
    try std.testing.expectEqualStrings("hello", ring.readableSlice());

    ring.clear();
    try std.testing.expect(ring.isEmpty());
    try std.testing.expectEqual(size, ring.availableWriteBytes());
}
