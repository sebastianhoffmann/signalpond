const std = @import("std");
const attributes = @import("attributes.zig");
const protobuf = @import("protobuf.zig");

pub const Tag = enum(u8) {
    name = 1,
    description = 2,
    unit = 3,
    scope_name = 4,
    scope_version = 5,
    scope_attribute = 6,
    point_attribute = 7,
};

pub const Attribute = attributes.Attribute;

pub fn encode(scope: []const u8, name: []const u8, description: []const u8, unit: []const u8, point: []const u8, kind: u8, sink: anytype) !void {
    try writeField(sink, .name, name);
    try writeField(sink, .description, description);
    try writeField(sink, .unit, unit);

    var scope_name: []const u8 = &.{};
    var scope_version: []const u8 = &.{};
    var scope_reader = protobuf.Reader.init(scope);
    while (try scope_reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) {
            scope_name = field.value.bytes;
        },
        2 => if (field.wire() == .bytes) {
            scope_version = field.value.bytes;
        },
        else => {},
    };
    try writeField(sink, .scope_name, scope_name);
    try writeField(sink, .scope_version, scope_version);
    scope_reader = protobuf.Reader.init(scope);
    while (try scope_reader.next()) |field| {
        if (field.number == 3 and field.wire() == .bytes)
            try writeAttribute(sink, .scope_attribute, field.value.bytes);
    }

    const attribute_field: u29 = switch (kind) {
        1, 2, 5 => 7,
        3 => 9,
        4 => 1,
        else => return error.InvalidMetricKind,
    };
    var point_reader = protobuf.Reader.init(point);
    while (try point_reader.next()) |field| {
        if (field.number == attribute_field and field.wire() == .bytes)
            try writeAttribute(sink, .point_attribute, field.value.bytes);
    }
}

fn writeField(sink: anytype, tag: Tag, bytes: []const u8) !void {
    const start = try sink.beginField(tag);
    try sink.write(bytes);
    try sink.endField(start);
}

fn writeAttribute(sink: anytype, tag: Tag, input: []const u8) !void {
    const start = try sink.beginField(tag);
    _ = try attributes.encodeProtobuf(input, sink);
    try sink.endField(start);
}

pub const Field = struct { tag: Tag, payload: []const u8 };

pub const Iterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *Iterator) !?Field {
        if (self.offset == self.bytes.len) return null;
        if (self.bytes.len - self.offset < 5) return error.InvalidNormalizedMetric;
        const raw_tag = self.bytes[self.offset];
        if (raw_tag < @intFromEnum(Tag.name) or raw_tag > @intFromEnum(Tag.point_attribute))
            return error.InvalidNormalizedMetric;
        const length = readU32(self.bytes[self.offset + 1 ..][0..4]);
        if (length > self.bytes.len - self.offset - 5) return error.InvalidNormalizedMetric;
        const payload = self.bytes[self.offset + 5 ..][0..length];
        self.offset += 5 + length;
        return .{ .tag = @enumFromInt(raw_tag), .payload = payload };
    }
};

pub fn findField(bytes: []const u8, tag: Tag) []const u8 {
    var iterator: Iterator = .{ .bytes = bytes };
    while (iterator.next() catch null) |field| if (field.tag == tag) return field.payload;
    return "";
}

pub fn decodeAttribute(payload: []const u8) !Attribute {
    return attributes.decode(payload);
}

/// The key deliberately excludes description and point values. Attribute bags
/// are combined independently of protobuf field order after canonical encoding.
pub fn seriesKey(resource_id: u8, kind: u8, temporality: u8, monotonic: bool, metadata: []const u8) ![16]u8 {
    var first = std.hash.Wyhash.init(0x67e2_9d4b_81f0_3a15);
    var second = std.hash.Wyhash.init(0xb4c7_16a9_2e53_d801);
    first.update(&.{ resource_id, kind, temporality, @intFromBool(monotonic) });
    second.update(&.{ resource_id, kind, temporality, @intFromBool(monotonic) });
    var scope_sum: [2]u64 = @splat(0);
    var point_sum: [2]u64 = @splat(0);
    var iterator: Iterator = .{ .bytes = metadata };
    while (try iterator.next()) |field| switch (field.tag) {
        .description => {},
        .scope_attribute, .point_attribute => {
            const target = if (field.tag == .scope_attribute) &scope_sum else &point_sum;
            target[0] +%= std.hash.Wyhash.hash(0x91a2_c3d4_e5f6_0718, field.payload);
            target[1] +%= std.hash.Wyhash.hash(0x2b7c_4d9e_60f1_a385, field.payload);
        },
        else => {
            const tag = @intFromEnum(field.tag);
            const length = std.mem.nativeToLittle(u64, field.payload.len);
            first.update(&.{tag});
            first.update(std.mem.asBytes(&length));
            first.update(field.payload);
            second.update(&.{tag});
            second.update(std.mem.asBytes(&length));
            second.update(field.payload);
        },
    };
    for (scope_sum ++ point_sum) |value| {
        const little = std.mem.nativeToLittle(u64, value);
        first.update(std.mem.asBytes(&little));
        second.update(std.mem.asBytes(&little));
    }
    var result: [16]u8 = undefined;
    const a = std.mem.nativeToLittle(u64, first.final());
    const b = std.mem.nativeToLittle(u64, second.final());
    @memcpy(result[0..8], std.mem.asBytes(&a));
    @memcpy(result[8..16], std.mem.asBytes(&b));
    return result;
}

fn readU32(bytes: []const u8) usize {
    const value: *align(1) const u32 = @ptrCast(bytes.ptr);
    return std.mem.littleToNative(u32, value.*);
}

test "series identity ignores attribute order and description" {
    const Writer = struct {
        bytes: []u8,
        length: usize = 0,
        pub fn write(self: *@This(), input: []const u8) !void {
            if (input.len > self.bytes.len - self.length) return error.NoSpaceLeft;
            @memcpy(self.bytes[self.length..][0..input.len], input);
            self.length += input.len;
        }
        pub fn writeByte(self: *@This(), value: u8) !void {
            try self.write(&.{value});
        }
        pub fn writeU16(self: *@This(), value: u16) !void {
            const v = std.mem.nativeToLittle(u16, value);
            try self.write(std.mem.asBytes(&v));
        }
        pub fn writeU32(self: *@This(), value: u32) !void {
            const v = std.mem.nativeToLittle(u32, value);
            try self.write(std.mem.asBytes(&v));
        }
        pub fn writeU64(self: *@This(), value: u64) !void {
            const v = std.mem.nativeToLittle(u64, value);
            try self.write(std.mem.asBytes(&v));
        }
        pub fn writeString(self: *@This(), value: []const u8) !void {
            try self.writeU32(@intCast(value.len));
            try self.write(value);
        }
        pub fn beginLength(self: *@This()) !usize {
            try self.writeU32(0);
            return self.length;
        }
        pub fn endLength(self: *@This(), start: usize) !void {
            const v = std.mem.nativeToLittle(u32, @as(u32, @intCast(self.length - start)));
            @memcpy(self.bytes[start - 4 ..][0..4], std.mem.asBytes(&v));
        }
        pub fn beginField(self: *@This(), tag: Tag) !usize {
            try self.writeByte(@intFromEnum(tag));
            return self.beginLength();
        }
        pub fn endField(self: *@This(), start: usize) !void {
            try self.endLength(start);
        }
        pub fn printInt(self: *@This(), value: i64) !void {
            var b: [32]u8 = undefined;
            try self.write(std.fmt.bufPrint(&b, "{d}", .{value}) catch unreachable);
        }
        pub fn printFloat(self: *@This(), value: f64) !void {
            var b: [64]u8 = undefined;
            try self.write(std.fmt.bufPrint(&b, "{d}", .{value}) catch unreachable);
        }
        pub fn writeHex(self: *@This(), value: []const u8) !void {
            for (value) |byte| try self.write(&.{ "0123456789abcdef"[byte >> 4], "0123456789abcdef"[byte & 0xf] });
        }
    };
    const a = "\x1a\x05\x0a\x01a\x12\x00\x1a\x05\x0a\x01b\x12\x00";
    const b = "\x1a\x05\x0a\x01b\x12\x00\x1a\x05\x0a\x01a\x12\x00";
    var one_buffer: [256]u8 = undefined;
    var two_buffer: [256]u8 = undefined;
    var one: Writer = .{ .bytes = &one_buffer };
    var two: Writer = .{ .bytes = &two_buffer };
    try encode(a, "metric", "first", "s", &.{}, 1, &one);
    try encode(b, "metric", "second", "s", &.{}, 1, &two);
    try std.testing.expectEqualSlices(u8, &try seriesKey(3, 1, 0, false, one_buffer[0..one.length]), &try seriesKey(3, 1, 0, false, two_buffer[0..two.length]));
}
