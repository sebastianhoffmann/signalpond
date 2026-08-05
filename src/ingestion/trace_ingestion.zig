const std = @import("std");
pub const attributes = @import("attributes.zig");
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
    scope_schema_url = 11,
};

pub const ValueType = attributes.ValueType;
pub const Attribute = attributes.Attribute;

pub const Extracted = struct {
    status: u8 = 0,
    http_status: u16 = 0,
};

pub fn encodeSpan(span: []const u8, sink: anytype) !Extracted {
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

pub fn encodeResource(input: []const u8, sink: anytype) !void {
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| {
        if (field.number == 1 and field.wire() == .bytes) {
            const key = try attributes.protobufKnownKey(field.value.bytes);
            if (key == .service_namespace or key == .service_name or key == .service_instance_id or key == .service_version) continue;
            try encodeAttribute(field.value.bytes, .resource_attribute, sink, null);
        }
    }
}

pub fn encodeScope(input: []const u8, schema_url: []const u8, sink: anytype) !void {
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) try writeField(sink, .scope_name, field.value.bytes),
        2 => if (field.wire() == .bytes) try writeField(sink, .scope_version, field.value.bytes),
        3 => if (field.wire() == .bytes) try encodeAttribute(field.value.bytes, .scope_attribute, sink, null),
        else => {},
    };
    if (schema_url.len != 0) try writeField(sink, .scope_schema_url, schema_url);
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
    const result = try attributes.encodeProtobuf(input, sink);
    if (extracted) |output| {
        if (result.key == .http_response_status_code and result.integer != null)
            output.http_status = @intCast(@min(result.integer.?, std.math.maxInt(u16)));
    }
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
        if (raw_tag < @intFromEnum(Tag.name) or raw_tag > @intFromEnum(Tag.scope_schema_url)) return error.InvalidNormalizedSpan;
        const tag: Tag = @enumFromInt(raw_tag);
        const length = readU32(self.bytes[self.offset + 1 ..][0..4]);
        if (length > self.bytes.len - self.offset - 5) return error.InvalidNormalizedSpan;
        const payload = self.bytes[self.offset + 5 ..][0..length];
        self.offset += 5 + length;
        return .{ .tag = tag, .payload = payload };
    }
};

pub fn decodeAttribute(payload: []const u8) !Attribute {
    return attributes.decode(payload);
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

pub const Event = struct {
    timestamp: u64 = 0,
    name: []const u8 = &.{},
    dropped_attributes: u64 = 0,
};

pub fn decodeEvent(payload: []const u8) !Event {
    var result: Event = .{};
    var offset: usize = 0;
    while (offset < payload.len) {
        const tag = payload[offset];
        offset += 1;
        switch (tag) {
            1, 4 => {
                if (payload.len - offset < 8) return error.InvalidNormalizedSpan;
                const value: *align(1) const u64 = @ptrCast(payload[offset..][0..8]);
                if (tag == 1)
                    result.timestamp = std.mem.littleToNative(u64, value.*)
                else
                    result.dropped_attributes = std.mem.littleToNative(u64, value.*);
                offset += 8;
            },
            2, 3 => {
                const value = try readString(payload, &offset);
                if (tag == 2) result.name = value;
            },
            else => return error.InvalidNormalizedSpan,
        }
    }
    return result;
}

pub const EventAttributeIterator = struct {
    payload: []const u8,
    offset: usize = 0,

    pub fn next(self: *EventAttributeIterator) !?[]const u8 {
        while (self.offset < self.payload.len) {
            const tag = self.payload[self.offset];
            self.offset += 1;
            switch (tag) {
                1, 4 => {
                    if (self.payload.len - self.offset < 8) return error.InvalidNormalizedSpan;
                    self.offset += 8;
                },
                2, 3 => {
                    const value = try readString(self.payload, &self.offset);
                    if (tag == 3) return value;
                },
                else => return error.InvalidNormalizedSpan,
            }
        }
        return null;
    }
};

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
