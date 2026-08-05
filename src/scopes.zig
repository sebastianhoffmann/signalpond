const std = @import("std");
const protobuf = @import("ingestion/protobuf.zig");
const trace_ingestion = @import("ingestion/trace_ingestion.zig");

pub const data_capacity = 1024 * 1024;
pub const descriptor_capacity = 255;

const Descriptor = struct {
    identity: [2]u64 = .{ 0, 0 },
    offset: u32 = 0,
    length: u32 = 0,
    last_seen: u64 = 0,
    occupied: bool = false,
};

pub const View = struct {
    name: []const u8,
    version: []const u8,
    schema_url: []const u8,
    blob: []const u8,
};

pub fn memoryCapacity() usize {
    var size = std.mem.alignForward(usize, 0, @alignOf(Descriptor));
    size += descriptor_capacity * @sizeOf(Descriptor);
    size += data_capacity;
    return size;
}

pub const Registry = struct {
    descriptors: []Descriptor,
    data: []u8,
    used: usize = 0,
    touch_sequence: u64 = 0,
    evictions: u64 = 0,
    rejected: u64 = 0,

    pub fn init(memory: []u8) !Registry {
        if (memory.len != memoryCapacity()) return error.InvalidScopeMemory;
        var fba = std.heap.FixedBufferAllocator.init(memory);
        const descriptors = try fba.allocator().alloc(Descriptor, descriptor_capacity);
        @memset(descriptors, .{});
        const data = try fba.allocator().alloc(u8, data_capacity);
        std.debug.assert(fba.end_index == memory.len);
        return .{ .descriptors = descriptors, .data = data };
    }

    pub fn resolve(self: *Registry, protobuf_scope: []const u8, schema_url: []const u8) !u8 {
        const scope_identity = try identity(protobuf_scope, schema_url);
        if (scope_identity.empty) return 0;
        for (self.descriptors, 1..) |*descriptor, id| {
            if (descriptor.occupied and descriptor.identity[0] == scope_identity.hash[0] and descriptor.identity[1] == scope_identity.hash[1]) {
                descriptor.last_seen = self.touch();
                return @intCast(id);
            }
        }

        var counter: CountingWriter = .{};
        try trace_ingestion.encodeScope(protobuf_scope, schema_url, &counter);
        if (counter.length > self.data.len) {
            self.rejected +|= 1;
            return 0;
        }

        var target: usize = 0;
        for (self.descriptors, 1..) |descriptor, id| if (!descriptor.occupied) {
            target = id;
            break;
        };
        if (target == 0) target = self.leastRecentlyUsed();
        if (self.descriptorAt(target).occupied) {
            self.descriptorAt(target).occupied = false;
            self.evictions +|= 1;
        }
        while (self.liveBytes() + counter.length > self.data.len) {
            const victim = self.leastRecentlyUsed();
            if (victim == 0) break;
            self.descriptorAt(victim).occupied = false;
            self.evictions +|= 1;
        }
        self.compact();

        var writer: SliceWriter = .{ .bytes = self.data[self.used..][0..counter.length] };
        try trace_ingestion.encodeScope(protobuf_scope, schema_url, &writer);
        std.debug.assert(writer.length == counter.length);
        self.descriptorAt(target).* = .{
            .identity = scope_identity.hash,
            .offset = @intCast(self.used),
            .length = @intCast(counter.length),
            .last_seen = self.touch(),
            .occupied = true,
        };
        self.used += counter.length;
        return @intCast(target);
    }

    pub fn get(self: *const Registry, id: u8) View {
        if (id == 0) return empty_view;
        const index: usize = id - 1;
        if (index >= self.descriptors.len or !self.descriptors[index].occupied) return empty_view;
        const descriptor = self.descriptors[index];
        const blob = self.data[descriptor.offset..][0..descriptor.length];
        return .{
            .name = trace_ingestion.findField(blob, .scope_name),
            .version = trace_ingestion.findField(blob, .scope_version),
            .schema_url = trace_ingestion.findField(blob, .scope_schema_url),
            .blob = blob,
        };
    }

    pub fn contains(self: *const Registry, id: u8) bool {
        if (id == 0) return false;
        const index: usize = id - 1;
        return index < self.descriptors.len and self.descriptors[index].occupied;
    }

    pub fn count(self: *const Registry) usize {
        var result: usize = 0;
        for (self.descriptors) |descriptor| if (descriptor.occupied) {
            result += 1;
        };
        return result;
    }

    fn descriptorAt(self: *Registry, id: usize) *Descriptor {
        std.debug.assert(id > 0 and id <= self.descriptors.len);
        return &self.descriptors[id - 1];
    }

    fn touch(self: *Registry) u64 {
        self.touch_sequence +%= 1;
        if (self.touch_sequence == 0) self.touch_sequence = 1;
        return self.touch_sequence;
    }

    fn leastRecentlyUsed(self: *const Registry) usize {
        var result: usize = 0;
        var oldest: u64 = std.math.maxInt(u64);
        for (self.descriptors, 1..) |descriptor, id| if (descriptor.occupied and descriptor.last_seen < oldest) {
            result = id;
            oldest = descriptor.last_seen;
        };
        return result;
    }

    fn liveBytes(self: *const Registry) usize {
        var result: usize = 0;
        for (self.descriptors) |descriptor| if (descriptor.occupied) {
            result += descriptor.length;
        };
        return result;
    }

    fn compact(self: *Registry) void {
        var destination: usize = 0;
        var after_offset: usize = 0;
        while (true) {
            var next: ?usize = null;
            var next_offset: usize = std.math.maxInt(usize);
            for (self.descriptors, 1..) |descriptor, id| {
                if (!descriptor.occupied or descriptor.offset < after_offset) continue;
                if (descriptor.offset < next_offset) {
                    next = id;
                    next_offset = descriptor.offset;
                }
            }
            const current = self.descriptorAt(next orelse break);
            const old_end = @as(usize, current.offset) + current.length;
            std.mem.copyForwards(u8, self.data[destination..][0..current.length], self.data[current.offset..][0..current.length]);
            current.offset = @intCast(destination);
            destination += current.length;
            after_offset = old_end;
        }
        self.used = destination;
    }
};

const Identity = struct { hash: [2]u64, empty: bool };

fn identity(input: []const u8, schema_url: []const u8) !Identity {
    var name: []const u8 = &.{};
    var version: []const u8 = &.{};
    var attribute_sum: [2]u64 = @splat(0);
    var has_attribute = false;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) {
            name = field.value.bytes;
        },
        2 => if (field.wire() == .bytes) {
            version = field.value.bytes;
        },
        3 => if (field.wire() == .bytes) {
            const hash = try trace_ingestion.attributes.protobufSemanticHash(field.value.bytes);
            attribute_sum[0] +%= hash[0];
            attribute_sum[1] +%= hash[1];
            has_attribute = true;
        },
        else => {},
    };
    if (name.len == 0 and version.len == 0 and schema_url.len == 0 and !has_attribute)
        return .{ .hash = .{ 0, 0 }, .empty = true };
    var first = std.hash.Wyhash.init(0x43c1_9e7a_65d2_b08f);
    var second = std.hash.Wyhash.init(0xa682_34fd_917c_5be0);
    updateIdentityPart(&first, 1, name);
    updateIdentityPart(&first, 2, version);
    updateIdentityPart(&first, 3, schema_url);
    updateIdentityPart(&second, 1, name);
    updateIdentityPart(&second, 2, version);
    updateIdentityPart(&second, 3, schema_url);
    for (attribute_sum) |value| {
        const little = std.mem.nativeToLittle(u64, value);
        first.update(std.mem.asBytes(&little));
        second.update(std.mem.asBytes(&little));
    }
    return .{ .hash = .{ first.final(), second.final() }, .empty = false };
}

fn updateIdentityPart(hash: *std.hash.Wyhash, tag: u8, value: []const u8) void {
    const length = std.mem.nativeToLittle(u64, value.len);
    hash.update(&.{tag});
    hash.update(std.mem.asBytes(&length));
    hash.update(value);
}

const empty_view: View = .{ .name = "", .version = "", .schema_url = "", .blob = "" };

const CountingWriter = struct {
    length: usize = 0,
    pub fn write(self: *CountingWriter, bytes: []const u8) !void {
        self.length += bytes.len;
    }
    pub fn writeByte(self: *CountingWriter, _: u8) !void {
        self.length += 1;
    }
    pub fn writeU16(self: *CountingWriter, _: u16) !void {
        self.length += 2;
    }
    pub fn writeU32(self: *CountingWriter, _: u32) !void {
        self.length += 4;
    }
    pub fn writeU64(self: *CountingWriter, _: u64) !void {
        self.length += 8;
    }
    pub fn writeString(self: *CountingWriter, value: []const u8) !void {
        self.length += 4 + value.len;
    }
    pub fn beginLength(self: *CountingWriter) !usize {
        self.length += 4;
        return self.length;
    }
    pub fn endLength(_: *CountingWriter, _: usize) !void {}
    pub fn beginField(self: *CountingWriter, _: trace_ingestion.Tag) !usize {
        self.length += 1;
        return self.beginLength();
    }
    pub fn endField(_: *CountingWriter, _: usize) !void {}
    pub fn printInt(self: *CountingWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        self.length += (std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable).len;
    }
    pub fn printFloat(self: *CountingWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        self.length += (std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable).len;
    }
    pub fn writeHex(self: *CountingWriter, bytes: []const u8) !void {
        self.length += bytes.len * 2;
    }
};

const SliceWriter = struct {
    bytes: []u8,
    length: usize = 0,
    pub fn write(self: *SliceWriter, input: []const u8) !void {
        if (input.len > self.bytes.len - self.length) return error.ItemTooLarge;
        @memcpy(self.bytes[self.length..][0..input.len], input);
        self.length += input.len;
    }
    pub fn writeByte(self: *SliceWriter, value: u8) !void {
        try self.write(&.{value});
    }
    pub fn writeU16(self: *SliceWriter, value: u16) !void {
        const little = std.mem.nativeToLittle(u16, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeU32(self: *SliceWriter, value: u32) !void {
        const little = std.mem.nativeToLittle(u32, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeU64(self: *SliceWriter, value: u64) !void {
        const little = std.mem.nativeToLittle(u64, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeString(self: *SliceWriter, value: []const u8) !void {
        if (value.len > std.math.maxInt(u32)) return error.ItemTooLarge;
        try self.writeU32(@intCast(value.len));
        try self.write(value);
    }
    pub fn beginLength(self: *SliceWriter) !usize {
        try self.writeU32(0);
        return self.length;
    }
    pub fn endLength(self: *SliceWriter, start: usize) !void {
        const little = std.mem.nativeToLittle(u32, @as(u32, @intCast(self.length - start)));
        @memcpy(self.bytes[start - 4 ..][0..4], std.mem.asBytes(&little));
    }
    pub fn beginField(self: *SliceWriter, tag: trace_ingestion.Tag) !usize {
        try self.writeByte(@intFromEnum(tag));
        return self.beginLength();
    }
    pub fn endField(self: *SliceWriter, start: usize) !void {
        try self.endLength(start);
    }
    pub fn printInt(self: *SliceWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }
    pub fn printFloat(self: *SliceWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }
    pub fn writeHex(self: *SliceWriter, bytes: []const u8) !void {
        for (bytes) |byte| try self.write(&.{ hexDigit(byte >> 4), hexDigit(byte) });
    }
};

fn hexDigit(value: u8) u8 {
    return "0123456789abcdef"[value & 0xf];
}
