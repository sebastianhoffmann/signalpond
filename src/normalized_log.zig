const std = @import("std");
const attributes = @import("attributes.zig");
const protobuf = @import("protobuf.zig");

pub const Tag = enum(u8) {
    body = 1,
    severity_text,
    event_name,
    log_attribute,
};

pub const Attribute = attributes.Attribute;

pub fn encode(record: []const u8, sink: anytype) !void {
    var reader = protobuf.Reader.init(record);
    while (try reader.next()) |field| switch (field.number) {
        3 => if (field.wire() == .bytes) try writeField(sink, .severity_text, field.value.bytes),
        5 => if (field.wire() == .bytes) {
            const start = try sink.beginField(.body);
            _ = try attributes.encodeAnyValueDisplay(field.value.bytes, sink);
            try sink.endField(start);
        },
        6 => if (field.wire() == .bytes) {
            const start = try sink.beginField(.log_attribute);
            _ = try attributes.encodeProtobuf(field.value.bytes, sink);
            try sink.endField(start);
        },
        12 => if (field.wire() == .bytes) try writeField(sink, .event_name, field.value.bytes),
        else => {},
    };
}

fn writeField(sink: anytype, tag: Tag, bytes: []const u8) !void {
    const start = try sink.beginField(tag);
    try sink.write(bytes);
    try sink.endField(start);
}

pub const Field = struct {
    tag: Tag,
    payload: []const u8,
};

pub const Iterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *Iterator) !?Field {
        if (self.offset == self.bytes.len) return null;
        if (self.bytes.len - self.offset < 5) return error.InvalidNormalizedLog;
        const raw_tag = self.bytes[self.offset];
        if (raw_tag < @intFromEnum(Tag.body) or raw_tag > @intFromEnum(Tag.log_attribute))
            return error.InvalidNormalizedLog;
        const length = readU32(self.bytes[self.offset + 1 ..][0..4]);
        if (length > self.bytes.len - self.offset - 5) return error.InvalidNormalizedLog;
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

fn readU32(bytes: []const u8) usize {
    const value: *align(1) const u32 = @ptrCast(bytes.ptr);
    return std.mem.littleToNative(u32, value.*);
}
