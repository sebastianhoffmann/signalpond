const std = @import("std");
const protobuf = @import("protobuf.zig");

pub const Tag = enum(u8) {
    name = 1,
    trace_state = 2,
    status_message = 3,
    scope_name = 4,
    scope_version = 5,
    resource_attribute = 6,
    scope_attribute = 7,
    span_attribute = 8,
    event = 9,
    link = 10,
};

pub const ValueType = enum(u8) {
    empty,
    string,
    boolean,
    integer,
    double,
    bytes,
    array,
    key_value_list,
};

pub const Extracted = struct {
    status: u8 = 0,
    http_status: u16 = 0,
};

pub fn encode(resource: []const u8, scope: []const u8, span: []const u8, sink: anytype) !Extracted {
    try encodeResource(resource, sink);
    try encodeScope(scope, sink);
    var extracted: Extracted = .{};
    var reader = protobuf.Reader.init(span);
    while (try reader.next()) |field| switch (field.number) {
        3 => if (field.wire() == .bytes) try writeField(sink, .trace_state, field.value.bytes),
        5 => if (field.wire() == .bytes) try writeField(sink, .name, field.value.bytes),
        9 => if (field.wire() == .bytes) try encodeAttribute(field.value.bytes, .span_attribute, sink, &extracted),
        11 => if (field.wire() == .bytes) try encodeEvent(field.value.bytes, sink),
        13 => if (field.wire() == .bytes) try encodeLink(field.value.bytes, sink),
        15 => if (field.wire() == .bytes) try encodeStatus(field.value.bytes, sink, &extracted),
        else => {},
    };
    return extracted;
}

fn encodeResource(input: []const u8, sink: anytype) !void {
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| {
        if (field.number == 1 and field.wire() == .bytes)
            try encodeAttribute(field.value.bytes, .resource_attribute, sink, null);
    }
}

fn encodeScope(input: []const u8, sink: anytype) !void {
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) try writeField(sink, .scope_name, field.value.bytes),
        2 => if (field.wire() == .bytes) try writeField(sink, .scope_version, field.value.bytes),
        3 => if (field.wire() == .bytes) try encodeAttribute(field.value.bytes, .scope_attribute, sink, null),
        else => {},
    };
}

fn encodeStatus(input: []const u8, sink: anytype, extracted: *Extracted) !void {
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        2 => if (field.wire() == .bytes) try writeField(sink, .status_message, field.value.bytes),
        3 => {
            if (field.wire() == .varint) extracted.status = @intCast(@min(field.value.varint, 2));
        },
        else => {},
    };
}

fn encodeEvent(input: []const u8, sink: anytype) !void {
    const start = try sink.beginField(.event);
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .fixed64) try sink.writeTaggedU64(1, field.value.fixed64),
        2 => if (field.wire() == .bytes) try sink.writeTaggedBytes(2, field.value.bytes),
        3 => if (field.wire() == .bytes) try encodeNestedAttribute(field.value.bytes, 3, sink),
        4 => if (field.wire() == .varint) try sink.writeTaggedU64(4, field.value.varint),
        else => {},
    };
    try sink.endField(start);
}

fn encodeLink(input: []const u8, sink: anytype) !void {
    const start = try sink.beginField(.link);
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) try sink.writeTaggedBytes(1, field.value.bytes),
        2 => if (field.wire() == .bytes) try sink.writeTaggedBytes(2, field.value.bytes),
        3 => if (field.wire() == .bytes) try sink.writeTaggedBytes(3, field.value.bytes),
        4 => if (field.wire() == .bytes) try encodeNestedAttribute(field.value.bytes, 4, sink),
        5 => if (field.wire() == .varint) try sink.writeTaggedU64(5, field.value.varint),
        6 => if (field.wire() == .fixed32) try sink.writeTaggedU32(6, field.value.fixed32),
        else => {},
    };
    try sink.endField(start);
}

fn encodeNestedAttribute(input: []const u8, tag: u8, sink: anytype) !void {
    try sink.writeByte(tag);
    const start = try sink.beginLength();
    try writeAttributePayload(input, sink, null);
    try sink.endLength(start);
}

fn encodeAttribute(input: []const u8, tag: Tag, sink: anytype, extracted: ?*Extracted) !void {
    const start = try sink.beginField(tag);
    try writeAttributePayload(input, sink, extracted);
    try sink.endField(start);
}

fn writeAttributePayload(input: []const u8, sink: anytype, extracted: ?*Extracted) !void {
    var key: []const u8 = &.{};
    var value: []const u8 = &.{};
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => {
            if (field.wire() == .bytes) key = field.value.bytes;
        },
        2 => {
            if (field.wire() == .bytes) value = field.value.bytes;
        },
        else => {},
    };
    try sink.writeString(key);
    const value_type = try writeAnyValue(value, sink);
    if (extracted) |result| {
        if ((std.mem.eql(u8, key, "http.response.status_code") or std.mem.eql(u8, key, "http.status_code")) and value_type == .integer)
            result.http_status = @intCast(@min(parseAnyInteger(value), std.math.maxInt(u16)));
    }
}

fn writeAnyValue(input: []const u8, sink: anytype) !ValueType {
    const selected = try selectAnyValue(input);
    const field = selected orelse {
        try sink.writeByte(@intFromEnum(ValueType.empty));
        try sink.writeString("");
        return .empty;
    };
    const value_type: ValueType = switch (field.number) {
        1 => .string,
        2 => .boolean,
        3 => .integer,
        4 => .double,
        5 => .array,
        6 => .key_value_list,
        7 => .bytes,
        else => .empty,
    };
    try sink.writeByte(@intFromEnum(value_type));
    const start = try sink.beginLength();
    try writeValueDisplay(field, value_type, sink);
    try sink.endLength(start);
    return value_type;
}

fn writeValueDisplay(field: protobuf.Field, value_type: ValueType, sink: anytype) anyerror!void {
    switch (value_type) {
        .empty => {},
        .string => try sink.write(field.value.bytes),
        .boolean => try sink.write(if (field.value.varint == 0) "false" else "true"),
        .integer => try sink.printInt(@bitCast(field.value.varint)),
        .double => try sink.printFloat(@bitCast(field.value.fixed64)),
        .bytes => try sink.writeHex(field.value.bytes),
        .array => try writeArray(field.value.bytes, sink),
        .key_value_list => try writeKeyValueList(field.value.bytes, sink),
    }
}

fn selectAnyValue(input: []const u8) !?protobuf.Field {
    var selected: ?protobuf.Field = null;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| selected = field;
    return selected;
}

fn writeArray(input: []const u8, sink: anytype) anyerror!void {
    try sink.write("[");
    var first = true;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| {
        if (field.number != 1 or field.wire() != .bytes) continue;
        if (!first) try sink.write(", ");
        first = false;
        const nested = (try selectAnyValue(field.value.bytes)) orelse continue;
        const nested_type: ValueType = switch (nested.number) {
            1 => .string,
            2 => .boolean,
            3 => .integer,
            4 => .double,
            5 => .array,
            6 => .key_value_list,
            7 => .bytes,
            else => .empty,
        };
        try writeValueDisplay(nested, nested_type, sink);
    }
    try sink.write("]");
}

fn writeKeyValueList(input: []const u8, sink: anytype) anyerror!void {
    try sink.write("{");
    var first = true;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| {
        if (field.number != 1 or field.wire() != .bytes) continue;
        if (!first) try sink.write(", ");
        first = false;
        var key: []const u8 = &.{};
        var value: []const u8 = &.{};
        var attribute = protobuf.Reader.init(field.value.bytes);
        while (try attribute.next()) |part| switch (part.number) {
            1 => {
                if (part.wire() == .bytes) key = part.value.bytes;
            },
            2 => {
                if (part.wire() == .bytes) value = part.value.bytes;
            },
            else => {},
        };
        try sink.write(key);
        try sink.write(": ");
        const nested = (try selectAnyValue(value)) orelse continue;
        const nested_type: ValueType = switch (nested.number) {
            1 => .string,
            2 => .boolean,
            3 => .integer,
            4 => .double,
            5 => .array,
            6 => .key_value_list,
            7 => .bytes,
            else => .empty,
        };
        try writeValueDisplay(nested, nested_type, sink);
    }
    try sink.write("}");
}

fn parseAnyInteger(input: []const u8) u64 {
    var reader = protobuf.Reader.init(input);
    while (reader.next() catch null) |field| {
        if (field.number == 3 and field.wire() == .varint) return field.value.varint;
    }
    return 0;
}

fn writeField(sink: anytype, tag: Tag, bytes: []const u8) !void {
    const start = try sink.beginField(tag);
    try sink.write(bytes);
    try sink.endField(start);
}

pub const Field = struct { tag: Tag, payload: []const u8 };

pub const Iterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *Iterator) !?Field {
        if (self.offset == self.bytes.len) return null;
        if (self.bytes.len - self.offset < 5) return error.InvalidNormalizedSpan;
        const raw_tag = self.bytes[self.offset];
        if (raw_tag < @intFromEnum(Tag.name) or raw_tag > @intFromEnum(Tag.link)) return error.InvalidNormalizedSpan;
        const tag: Tag = @enumFromInt(raw_tag);
        const length = readU32(self.bytes[self.offset + 1 ..][0..4]);
        if (length > self.bytes.len - self.offset - 5) return error.InvalidNormalizedSpan;
        const payload = self.bytes[self.offset + 5 ..][0..length];
        self.offset += 5 + length;
        return .{ .tag = tag, .payload = payload };
    }
};

pub const Attribute = struct {
    key: []const u8,
    value_type: ValueType,
    value: []const u8,
};

pub fn decodeAttribute(payload: []const u8) !Attribute {
    var offset: usize = 0;
    const key = try readString(payload, &offset);
    if (offset == payload.len) return error.InvalidNormalizedSpan;
    const raw_type = payload[offset];
    if (raw_type > @intFromEnum(ValueType.key_value_list)) return error.InvalidNormalizedSpan;
    const value_type: ValueType = @enumFromInt(raw_type);
    offset += 1;
    const value = try readString(payload, &offset);
    if (offset != payload.len) return error.InvalidNormalizedSpan;
    return .{ .key = key, .value_type = value_type, .value = value };
}

pub fn findField(bytes: []const u8, tag: Tag) []const u8 {
    var iterator: Iterator = .{ .bytes = bytes };
    while (iterator.next() catch null) |field| if (field.tag == tag) return field.payload;
    return "";
}

pub fn findAttribute(bytes: []const u8, tag: Tag, keys: []const []const u8) ?Attribute {
    var iterator: Iterator = .{ .bytes = bytes };
    while (iterator.next() catch null) |field| {
        if (field.tag != tag) continue;
        const attribute = decodeAttribute(field.payload) catch continue;
        for (keys) |key| if (std.mem.eql(u8, attribute.key, key)) return attribute;
    }
    return null;
}

fn readString(bytes: []const u8, offset: *usize) ![]const u8 {
    if (bytes.len - offset.* < 4) return error.InvalidNormalizedSpan;
    const length = readU32(bytes[offset.*..][0..4]);
    offset.* += 4;
    if (length > bytes.len - offset.*) return error.InvalidNormalizedSpan;
    const value = bytes[offset.*..][0..length];
    offset.* += length;
    return value;
}

fn readU32(bytes: []const u8) usize {
    const value: *align(1) const u32 = @ptrCast(bytes.ptr);
    return std.mem.littleToNative(u32, value.*);
}
