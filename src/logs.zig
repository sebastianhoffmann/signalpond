const std = @import("std");
const log_ingestion = @import("ingestion/log_ingestion.zig");
const ringbuffer = @import("ringbuffer.zig");
const types = @import("storage_types.zig");

pub const Input = struct {
    resource_id: u8,
    scope_id: u8,
    record: []const u8,
    timestamp: u64,
    observed_timestamp: u64,
    trace_id: [16]u8,
    span_id: [8]u8,
    severity: i32,
};

pub const Descriptor = struct {
    generation: u32 = 0,
    payload_offset: u64 = 0,
    payload_length: usize = 0,
    sequence: u64 = 0,
    previous: ?types.Handle = null,
    timestamp: u64 = 0,
    observed_timestamp: u64 = 0,
    trace_id: [16]u8 = @splat(0),
    span_id: [8]u8 = @splat(0),
    severity: i32 = 0,
    resource_id: u8 = 0,
    scope_id: u8 = 0,
};

pub const View = struct {
    handle: types.Handle,
    descriptor: *const Descriptor,
    blob: []const u8,
};

pub const Store = struct {
    descriptors: []Descriptor,
    payload: ringbuffer.MirroredBuffer,
    payload_write_offset: u64 = 0,
    payload_reclaim_offset: u64 = 0,
    payload_used: usize = 0,
    oldest_slot: usize = 0,
    count: usize = 0,
    next_sequence: u64 = 1,
    newest: ?types.Handle = null,
    evictions: u64 = 0,
    rejected: u64 = 0,

    pub fn init(metadata_region: []u8, payload_capacity: usize) !Store {
        const descriptor_capacity = metadata_region.len / @sizeOf(Descriptor);
        if (descriptor_capacity == 0) return error.InvalidStoreCapacity;
        var fba = std.heap.FixedBufferAllocator.init(metadata_region);
        const descriptors = try fba.allocator().alloc(Descriptor, descriptor_capacity);
        @memset(descriptors, .{});
        return .{
            .descriptors = descriptors,
            .payload = try ringbuffer.MirroredBuffer.init(payload_capacity),
        };
    }

    pub fn deinit(self: *Store) void {
        self.payload.deinit();
        self.* = undefined;
    }

    pub fn insert(self: *Store, input: Input) !types.Handle {
        if (self.count == self.descriptors.len) self.evictOldest();
        var writer: PayloadWriter = .{ .store = self, .start = self.payload_write_offset };
        log_ingestion.encode(input.record, &writer) catch |err| {
            self.rejected +|= 1;
            return err;
        };

        const slot = (self.oldest_slot + self.count) % self.descriptors.len;
        const descriptor = &self.descriptors[slot];
        descriptor.generation +%= 1;
        if (descriptor.generation == 0) descriptor.generation = 1;
        const handle: types.Handle = .{ .slot = @intCast(slot), .generation = descriptor.generation };
        descriptor.* = .{
            .generation = handle.generation,
            .payload_offset = writer.start,
            .payload_length = writer.length,
            .sequence = self.next_sequence,
            .previous = self.newest,
            .timestamp = input.timestamp,
            .observed_timestamp = input.observed_timestamp,
            .trace_id = input.trace_id,
            .span_id = input.span_id,
            .severity = input.severity,
            .resource_id = input.resource_id,
            .scope_id = input.scope_id,
        };
        self.payload_write_offset +%= @intCast(writer.length);
        self.payload_used += writer.length;
        self.next_sequence +%= 1;
        if (self.next_sequence == 0) self.next_sequence = 1;
        self.count += 1;
        self.newest = handle;
        return handle;
    }

    pub fn get(self: *const Store, handle: types.Handle) ?View {
        if (handle.slot >= self.descriptors.len) return null;
        const descriptor = &self.descriptors[handle.slot];
        if (descriptor.generation != handle.generation or descriptor.sequence == 0) return null;
        return .{
            .handle = handle,
            .descriptor = descriptor,
            .blob = self.payload.constSlice(descriptor.payload_offset, descriptor.payload_length),
        };
    }

    pub fn pageView(self: *const Store, handle: types.Handle) !?types.PageView {
        const view = self.get(handle) orelse return null;
        return .{
            .handle = handle,
            .sequence = view.descriptor.sequence,
            .previous = view.descriptor.previous,
            .metadata = .{
                .timestamp = view.descriptor.timestamp,
                .end_timestamp = view.descriptor.observed_timestamp,
                .key = view.descriptor.trace_id,
                .secondary = view.descriptor.span_id,
                .severity = view.descriptor.severity,
            },
            .parts = .{ .item = view.blob },
        };
    }

    pub fn newestHandle(self: *const Store) ?types.Handle {
        return self.newest;
    }

    pub fn lookupSequence(self: *const Store, sequence: u64) ?types.Handle {
        for (0..self.count) |index| {
            const slot = (self.oldest_slot + index) % self.descriptors.len;
            const descriptor = &self.descriptors[slot];
            if (descriptor.sequence == sequence)
                return .{ .slot = @intCast(slot), .generation = descriptor.generation };
        }
        return null;
    }

    pub fn payloadCapacity(self: *const Store) usize {
        return self.payload.capacity();
    }

    pub fn payloadUsed(self: *const Store) usize {
        return self.payload_used;
    }

    pub fn descriptorCapacity(self: *const Store) usize {
        return self.descriptors.len;
    }

    pub fn oldestSequence(self: *const Store) u64 {
        if (self.count == 0) return 0;
        return self.descriptors[self.oldest_slot].sequence;
    }

    pub fn newestSequence(self: *const Store) u64 {
        const view = self.get(self.newest orelse return 0) orelse return 0;
        return view.descriptor.sequence;
    }

    fn evictOldest(self: *Store) void {
        std.debug.assert(self.count != 0);
        const descriptor = &self.descriptors[self.oldest_slot];
        std.debug.assert(descriptor.payload_offset == self.payload_reclaim_offset);
        self.payload_reclaim_offset +%= @intCast(descriptor.payload_length);
        self.payload_used -= descriptor.payload_length;
        descriptor.sequence = 0;
        self.oldest_slot = (self.oldest_slot + 1) % self.descriptors.len;
        self.count -= 1;
        self.evictions +|= 1;
        if (self.count == 0) {
            self.newest = null;
        } else {
            self.descriptors[self.oldest_slot].previous = null;
        }
    }
};

const PayloadWriter = struct {
    store: *Store,
    start: u64,
    length: usize = 0,

    pub fn write(self: *PayloadWriter, bytes: []const u8) !void {
        if (bytes.len > self.store.payload.capacity() - self.length) return error.ItemTooLarge;
        while (self.store.payload_used + self.length + bytes.len > self.store.payload.capacity())
            self.store.evictOldest();
        @memcpy(self.store.payload.slice(self.start +% @as(u64, @intCast(self.length)), bytes.len), bytes);
        self.length += bytes.len;
    }

    pub fn writeByte(self: *PayloadWriter, value: u8) !void {
        try self.write(&.{value});
    }

    pub fn writeU16(self: *PayloadWriter, value: u16) !void {
        const little = std.mem.nativeToLittle(u16, value);
        try self.write(std.mem.asBytes(&little));
    }

    pub fn writeU32(self: *PayloadWriter, value: u32) !void {
        const little = std.mem.nativeToLittle(u32, value);
        try self.write(std.mem.asBytes(&little));
    }

    pub fn writeU64(self: *PayloadWriter, value: u64) !void {
        const little = std.mem.nativeToLittle(u64, value);
        try self.write(std.mem.asBytes(&little));
    }

    pub fn writeString(self: *PayloadWriter, value: []const u8) !void {
        if (value.len > std.math.maxInt(u32)) return error.ItemTooLarge;
        try self.writeU32(@intCast(value.len));
        try self.write(value);
    }

    pub fn beginLength(self: *PayloadWriter) !usize {
        try self.writeU32(0);
        return self.length;
    }

    pub fn endLength(self: *PayloadWriter, payload_start: usize) !void {
        const length = self.length - payload_start;
        if (length > std.math.maxInt(u32)) return error.ItemTooLarge;
        const little = std.mem.nativeToLittle(u32, @as(u32, @intCast(length)));
        @memcpy(self.store.payload.slice(self.start +% @as(u64, @intCast(payload_start - 4)), 4), std.mem.asBytes(&little));
    }

    pub fn beginField(self: *PayloadWriter, tag: log_ingestion.Tag) !usize {
        try self.writeByte(@intFromEnum(tag));
        return self.beginLength();
    }

    pub fn endField(self: *PayloadWriter, payload_start: usize) !void {
        try self.endLength(payload_start);
    }

    pub fn printInt(self: *PayloadWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }

    pub fn printFloat(self: *PayloadWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }

    pub fn writeHex(self: *PayloadWriter, bytes: []const u8) !void {
        for (bytes) |byte| try self.write(&.{ "0123456789abcdef"[byte >> 4], "0123456789abcdef"[byte & 0xf] });
    }
};
