const std = @import("std");

pub const WireType = enum(u3) {
    varint = 0,
    fixed64 = 1,
    bytes = 2,
    start_group = 3,
    end_group = 4,
    fixed32 = 5,
};

pub const Value = union(WireType) {
    varint: u64,
    fixed64: u64,
    bytes: []const u8,
    start_group: void,
    end_group: void,
    fixed32: u32,
};

pub const Field = struct {
    number: u29,
    value: Value,

    pub fn wire(self: Field) WireType {
        return std.meta.activeTag(self.value);
    }
};

pub const Reader = struct {
    input: []const u8,
    index: usize = 0,

    pub fn init(input: []const u8) Reader {
        return .{ .input = input };
    }

    pub fn next(self: *Reader) !?Field {
        if (self.index == self.input.len) return null;
        const tag = try self.readVarint();
        const number64 = tag >> 3;
        if (number64 == 0 or number64 > std.math.maxInt(u29)) return error.InvalidTag;
        const number: u29 = @intCast(number64);
        const wire = try parseWire(tag);
        const value: Value = switch (wire) {
            .varint => .{ .varint = try self.readVarint() },
            .fixed64 => .{ .fixed64 = try self.readFixed(u64) },
            .bytes => bytes: {
                const length64 = try self.readVarint();
                const length = std.math.cast(usize, length64) orelse return error.LengthOverflow;
                if (length > self.input.len - self.index) return error.Truncated;
                const result = self.input[self.index..][0..length];
                self.index += length;
                break :bytes .{ .bytes = result };
            },
            .start_group => {
                try self.skipGroup(number, 0);
                return .{ .number = number, .value = .{ .start_group = {} } };
            },
            .end_group => return error.UnexpectedEndGroup,
            .fixed32 => .{ .fixed32 = try self.readFixed(u32) },
        };
        return .{ .number = number, .value = value };
    }

    pub fn readVarint(self: *Reader) !u64 {
        var result: u64 = 0;
        var shift: u6 = 0;
        for (0..10) |i| {
            if (self.index == self.input.len) return error.Truncated;
            const byte = self.input[self.index];
            self.index += 1;
            if (i == 9 and byte > 1) return error.VarintOverflow;
            result |= @as(u64, byte & 0x7f) << shift;
            if ((byte & 0x80) == 0) return result;
            shift += 7;
        }
        return error.VarintOverflow;
    }

    fn readFixed(self: *Reader, comptime T: type) !T {
        const size = @sizeOf(T);
        if (size > self.input.len - self.index) return error.Truncated;
        const raw: *align(1) const T = @ptrCast(self.input[self.index..][0..size]);
        self.index += size;
        return std.mem.littleToNative(T, raw.*);
    }

    fn skipGroup(self: *Reader, group_number: u29, depth: u8) !void {
        if (depth >= 16) return error.NestingTooDeep;
        while (self.index < self.input.len) {
            const tag = try self.readVarint();
            const number64 = tag >> 3;
            if (number64 == 0 or number64 > std.math.maxInt(u29)) return error.InvalidTag;
            const number: u29 = @intCast(number64);
            const wire = try parseWire(tag);
            switch (wire) {
                .varint => _ = try self.readVarint(),
                .fixed64 => _ = try self.readFixed(u64),
                .bytes => {
                    const length64 = try self.readVarint();
                    const length = std.math.cast(usize, length64) orelse return error.LengthOverflow;
                    if (length > self.input.len - self.index) return error.Truncated;
                    self.index += length;
                },
                .start_group => try self.skipGroup(number, depth + 1),
                .end_group => {
                    if (number != group_number) return error.MismatchedEndGroup;
                    return;
                },
                .fixed32 => _ = try self.readFixed(u32),
            }
        }
        return error.Truncated;
    }
};

fn parseWire(tag: u64) !WireType {
    const raw: u3 = @truncate(tag);
    if (raw == 6 or raw == 7) return error.InvalidWireType;
    return @enumFromInt(raw);
}

pub fn appendVarint(output: []u8, index: *usize, value_arg: u64) !void {
    var value = value_arg;
    while (value >= 0x80) {
        if (index.* == output.len) return error.NoSpaceLeft;
        output[index.*] = @as(u8, @truncate(value)) | 0x80;
        index.* += 1;
        value >>= 7;
    }
    if (index.* == output.len) return error.NoSpaceLeft;
    output[index.*] = @truncate(value);
    index.* += 1;
}

pub fn appendBytesField(output: []u8, index: *usize, number: u29, bytes: []const u8) !void {
    try appendVarint(output, index, (@as(u64, number) << 3) | 2);
    try appendVarint(output, index, bytes.len);
    if (bytes.len > output.len - index.*) return error.NoSpaceLeft;
    @memcpy(output[index.*..][0..bytes.len], bytes);
    index.* += bytes.len;
}

test "wire reader accepts every wire type and skips groups" {
    const encoded = [_]u8{
        0x08, 0x96, 0x01,
        0x11, 1,    2,
        3,    4,    5,
        6,    7,    8,
        0x1a, 0x02, 'o',
        'k',  0x23, 0x28,
        0x01, 0x24, 0x35,
        1,    2,    3,
        4,
    };
    var reader = Reader.init(&encoded);
    try std.testing.expectEqual(@as(u64, 150), (try reader.next()).?.value.varint);
    try std.testing.expectEqual(@as(u64, 0x0807060504030201), (try reader.next()).?.value.fixed64);
    try std.testing.expectEqualStrings("ok", (try reader.next()).?.value.bytes);
    try std.testing.expect((try reader.next()).?.wire() == .start_group);
    try std.testing.expectEqual(@as(u32, 0x04030201), (try reader.next()).?.value.fixed32);
    try std.testing.expect((try reader.next()) == null);
}

test "wire reader rejects malformed values" {
    var invalid_tag = Reader.init(&.{0});
    try std.testing.expectError(error.InvalidTag, invalid_tag.next());
    var truncated = Reader.init(&.{ 0x0a, 0x02, 0x01 });
    try std.testing.expectError(error.Truncated, truncated.next());
    var overflow = Reader.init(&.{ 0x08, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02 });
    try std.testing.expectError(error.VarintOverflow, overflow.next());
    var invalid_wire = Reader.init(&.{0x0e});
    try std.testing.expectError(error.InvalidWireType, invalid_wire.next());
    var truncated_fixed = Reader.init(&.{ 0x09, 1, 2, 3 });
    try std.testing.expectError(error.Truncated, truncated_fixed.next());
    var unexpected_end = Reader.init(&.{0x0c});
    try std.testing.expectError(error.UnexpectedEndGroup, unexpected_end.next());
    var mismatched_group = Reader.init(&.{ 0x0b, 0x14 });
    try std.testing.expectError(error.MismatchedEndGroup, mismatched_group.next());
    var nested_groups = Reader.init(&.{
        0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b,
        0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b, 0x0b,
    });
    try std.testing.expectError(error.NestingTooDeep, nested_groups.next());
}
