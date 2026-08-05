const std = @import("std");
const attributes = @import("attributes.zig");
const html = @import("../ui/html.zig");
const protobuf = @import("protobuf.zig");

pub const Tag = enum(u8) {
    name = 1,
    description = 2,
    unit = 3,
    point_attribute = 4,
};

pub const Attribute = attributes.Attribute;

pub fn encode(name: []const u8, description: []const u8, unit: []const u8, point: []const u8, kind: u8, sink: anytype) !void {
    try writeField(sink, .name, name);
    try writeField(sink, .description, description);
    try writeField(sink, .unit, unit);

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

pub const PointTag = enum(u8) {
    as_double = 1,
    as_int,
    flags,
    count,
    sum,
    min,
    max,
    bucket_counts,
    explicit_bounds,
    scale,
    zero_count,
    positive_offset,
    positive_bucket_counts,
    negative_offset,
    negative_bucket_counts,
    zero_threshold,
    quantile,
    exemplar,
};

pub const ExemplarTag = enum(u8) {
    time = 1,
    as_double,
    as_int,
    span_id,
    trace_id,
    filtered_attribute,
};

pub const PointField = struct { tag: PointTag, payload: []const u8 };

pub const PointIterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *PointIterator) !?PointField {
        const raw = try nextRawField(self.bytes, &self.offset) orelse return null;
        if (raw.tag == 0 or raw.tag > @intFromEnum(PointTag.exemplar)) return error.InvalidNormalizedMetricPoint;
        return .{ .tag = @enumFromInt(raw.tag), .payload = raw.payload };
    }
};

pub const ExemplarField = struct { tag: ExemplarTag, payload: []const u8 };

pub const ExemplarIterator = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *ExemplarIterator) !?ExemplarField {
        const raw = try nextRawField(self.bytes, &self.offset) orelse return null;
        if (raw.tag == 0 or raw.tag > @intFromEnum(ExemplarTag.filtered_attribute)) return error.InvalidNormalizedMetricExemplar;
        return .{ .tag = @enumFromInt(raw.tag), .payload = raw.payload };
    }
};

pub fn pointLength(input: []const u8, kind: u8) !usize {
    var counter: PointCountingWriter = .{};
    try encodePoint(input, kind, &counter);
    return counter.length;
}

pub fn writePoint(output: []u8, input: []const u8, kind: u8) !void {
    var writer: PointSliceWriter = .{ .bytes = output };
    try encodePoint(input, kind, &writer);
    if (writer.length != output.len) return error.NormalizedPointLengthMismatch;
}

fn encodePoint(input: []const u8, kind: u8, sink: anytype) !void {
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (kind) {
        1, 2 => try encodeNumberField(field, sink),
        3 => try encodeHistogramField(field, sink),
        4 => try encodeExponentialHistogramField(field, sink),
        5 => try encodeSummaryField(field, sink),
        else => return error.InvalidMetricKind,
    };
}

fn encodeNumberField(field: protobuf.Field, sink: anytype) !void {
    switch (field.number) {
        4 => if (field.wire() == .fixed64) try writeU64Field(sink, .as_double, field.value.fixed64),
        5 => if (field.wire() == .bytes) try encodeExemplar(field.value.bytes, sink),
        6 => if (field.wire() == .fixed64) try writeU64Field(sink, .as_int, field.value.fixed64),
        8 => if (field.wire() == .varint) try writeU64Field(sink, .flags, field.value.varint),
        else => {},
    }
}

fn encodeHistogramField(field: protobuf.Field, sink: anytype) !void {
    switch (field.number) {
        4 => if (field.wire() == .fixed64) try writeU64Field(sink, .count, field.value.fixed64),
        5 => if (field.wire() == .fixed64) try writeU64Field(sink, .sum, field.value.fixed64),
        6 => try writeRepeatedFixed64(field, .bucket_counts, sink),
        7 => try writeRepeatedFixed64(field, .explicit_bounds, sink),
        8 => if (field.wire() == .bytes) try encodeExemplar(field.value.bytes, sink),
        10 => if (field.wire() == .varint) try writeU64Field(sink, .flags, field.value.varint),
        11 => if (field.wire() == .fixed64) try writeU64Field(sink, .min, field.value.fixed64),
        12 => if (field.wire() == .fixed64) try writeU64Field(sink, .max, field.value.fixed64),
        else => {},
    }
}

fn encodeExponentialHistogramField(field: protobuf.Field, sink: anytype) !void {
    switch (field.number) {
        4 => if (field.wire() == .fixed64) try writeU64Field(sink, .count, field.value.fixed64),
        5 => if (field.wire() == .fixed64) try writeU64Field(sink, .sum, field.value.fixed64),
        6 => if (field.wire() == .varint) try writeU64Field(sink, .scale, field.value.varint),
        7 => if (field.wire() == .fixed64) try writeU64Field(sink, .zero_count, field.value.fixed64),
        8 => if (field.wire() == .bytes) try encodeExponentialBuckets(field.value.bytes, .positive_offset, .positive_bucket_counts, sink),
        9 => if (field.wire() == .bytes) try encodeExponentialBuckets(field.value.bytes, .negative_offset, .negative_bucket_counts, sink),
        10 => if (field.wire() == .varint) try writeU64Field(sink, .flags, field.value.varint),
        11 => if (field.wire() == .bytes) try encodeExemplar(field.value.bytes, sink),
        12 => if (field.wire() == .fixed64) try writeU64Field(sink, .min, field.value.fixed64),
        13 => if (field.wire() == .fixed64) try writeU64Field(sink, .max, field.value.fixed64),
        14 => if (field.wire() == .fixed64) try writeU64Field(sink, .zero_threshold, field.value.fixed64),
        else => {},
    }
}

fn encodeSummaryField(field: protobuf.Field, sink: anytype) !void {
    switch (field.number) {
        4 => if (field.wire() == .fixed64) try writeU64Field(sink, .count, field.value.fixed64),
        5 => if (field.wire() == .fixed64) try writeU64Field(sink, .sum, field.value.fixed64),
        6 => if (field.wire() == .bytes) try encodeQuantile(field.value.bytes, sink),
        8 => if (field.wire() == .varint) try writeU64Field(sink, .flags, field.value.varint),
        else => {},
    }
}

fn encodeExponentialBuckets(input: []const u8, offset_tag: PointTag, counts_tag: PointTag, sink: anytype) !void {
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .varint) try writeU64Field(sink, offset_tag, field.value.varint),
        2 => try writeRepeatedFixed64(field, counts_tag, sink),
        else => {},
    };
}

fn encodeQuantile(input: []const u8, sink: anytype) !void {
    var quantile: u64 = 0;
    var value: u64 = 0;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .fixed64) {
            quantile = field.value.fixed64;
        },
        2 => if (field.wire() == .fixed64) {
            value = field.value.fixed64;
        },
        else => {},
    };
    const start = try sink.beginField(PointTag.quantile);
    try sink.writeU64(quantile);
    try sink.writeU64(value);
    try sink.endField(start);
}

fn encodeExemplar(input: []const u8, sink: anytype) !void {
    const outer = try sink.beginField(PointTag.exemplar);
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        2 => if (field.wire() == .fixed64) try writeExemplarU64Field(sink, .time, field.value.fixed64),
        3 => if (field.wire() == .fixed64) try writeExemplarU64Field(sink, .as_double, field.value.fixed64),
        4 => if (field.wire() == .bytes) try writeBytesField(sink, ExemplarTag.span_id, field.value.bytes),
        5 => if (field.wire() == .bytes) try writeBytesField(sink, ExemplarTag.trace_id, field.value.bytes),
        6 => if (field.wire() == .fixed64) try writeExemplarU64Field(sink, .as_int, field.value.fixed64),
        7 => if (field.wire() == .bytes) {
            const start = try sink.beginField(ExemplarTag.filtered_attribute);
            _ = try attributes.encodeProtobuf(field.value.bytes, sink);
            try sink.endField(start);
        },
        else => {},
    };
    try sink.endField(outer);
}

fn writeRepeatedFixed64(field: protobuf.Field, tag: PointTag, sink: anytype) !void {
    switch (field.value) {
        .fixed64 => |value| try writeU64Field(sink, tag, value),
        .bytes => |bytes| {
            if (bytes.len % 8 != 0) return error.InvalidPackedFixed64;
            const start = try sink.beginField(tag);
            try sink.write(bytes);
            try sink.endField(start);
        },
        else => {},
    }
}

fn writeU64Field(sink: anytype, tag: PointTag, value: u64) !void {
    const start = try sink.beginField(tag);
    try sink.writeU64(value);
    try sink.endField(start);
}

fn writeExemplarU64Field(sink: anytype, tag: ExemplarTag, value: u64) !void {
    const start = try sink.beginField(tag);
    try sink.writeU64(value);
    try sink.endField(start);
}

fn writeBytesField(sink: anytype, tag: ExemplarTag, bytes: []const u8) !void {
    const start = try sink.beginField(tag);
    try sink.write(bytes);
    try sink.endField(start);
}

pub fn primaryPointValue(bytes: []const u8, buffer: []u8) []const u8 {
    var count: ?u64 = null;
    var sum: ?f64 = null;
    var iterator: PointIterator = .{ .bytes = bytes };
    while (iterator.next() catch null) |field| switch (field.tag) {
        .as_double => return displayFloat(pointDouble(field.payload) catch return "", buffer),
        .as_int => return std.fmt.bufPrint(buffer, "{d}", .{pointInt(field.payload) catch return ""}) catch "",
        .count => count = pointU64(field.payload) catch null,
        .sum => sum = pointDouble(field.payload) catch null,
        else => {},
    };
    if (count) |value| {
        if (sum) |sum_value| {
            const prefix = std.fmt.bufPrint(buffer, "count {d}, sum ", .{value}) catch return "";
            const number = displayFloat(sum_value, buffer[prefix.len..]);
            return buffer[0 .. prefix.len + number.len];
        }
        return std.fmt.bufPrint(buffer, "count {d}", .{value}) catch "";
    }
    return "";
}

/// Produces the compact value used by the metric-series list. Units belong to
/// the value, and histogram points are represented by their average rather
/// than exposing their transport-level count and sum.
pub fn displayPointValue(bytes: []const u8, unit: []const u8, buffer: []u8) []const u8 {
    var number: ?f64 = null;
    var integer: ?i64 = null;
    var count: ?u64 = null;
    var sum: ?f64 = null;
    var has_buckets = false;
    var iterator: PointIterator = .{ .bytes = bytes };
    while (iterator.next() catch null) |field| switch (field.tag) {
        .as_double => number = pointDouble(field.payload) catch null,
        .as_int => integer = pointInt(field.payload) catch null,
        .count => count = pointU64(field.payload) catch null,
        .sum => sum = pointDouble(field.payload) catch null,
        .bucket_counts, .positive_bucket_counts, .negative_bucket_counts => has_buckets = true,
        else => {},
    };

    if (has_buckets and count != null and count.? != 0 and sum != null) {
        const prefix = "avg ";
        if (buffer.len < prefix.len) return "value too large";
        @memcpy(buffer[0..prefix.len], prefix);
        const value = displayValueWithUnit(sum.? / @as(f64, @floatFromInt(count.?)), unit, buffer[prefix.len..]);
        if (std.mem.eql(u8, value, "value too large")) return value;
        return buffer[0 .. prefix.len + value.len];
    }
    if (number) |value| return displayValueWithUnit(value, unit, buffer);
    if (integer) |value| {
        if (std.mem.eql(u8, unit, "By")) return displayValueWithUnit(@floatFromInt(value), unit, buffer);
        const rendered = std.fmt.bufPrint(buffer, "{d}", .{value}) catch return "value too large";
        return appendUnit(buffer, rendered.len, unit);
    }

    const rendered = primaryPointValue(bytes, buffer);
    if (rendered.len == 0 or std.mem.eql(u8, rendered, "value too large")) return rendered;
    return appendUnit(buffer, rendered.len, unit);
}

fn displayValueWithUnit(value: f64, unit: []const u8, buffer: []u8) []const u8 {
    if (std.mem.eql(u8, unit, "By")) return html.formatByteSize(value, buffer);
    var display_value = value;
    var display_unit = unit;
    const seconds: ?f64 = if (std.mem.eql(u8, unit, "s"))
        value
    else if (std.mem.eql(u8, unit, "ms"))
        value / 1_000
    else if (std.mem.eql(u8, unit, "us") or std.mem.eql(u8, unit, "µs"))
        value / 1_000_000
    else if (std.mem.eql(u8, unit, "ns"))
        value / 1_000_000_000
    else
        null;

    if (seconds) |duration| {
        const magnitude = @abs(duration);
        if (magnitude == 0 or magnitude >= 1) {
            display_value = duration;
            display_unit = "s";
        } else if (magnitude >= 0.000_1) {
            display_value = duration * 1_000;
            display_unit = "ms";
        } else if (magnitude >= 0.000_001) {
            display_value = duration * 1_000_000;
            display_unit = "µs";
        } else {
            display_value = duration * 1_000_000_000;
            display_unit = "ns";
        }
    }

    const rendered = displayFloat(display_value, buffer);
    if (std.mem.eql(u8, rendered, "value too large")) return rendered;
    return appendUnit(buffer, rendered.len, display_unit);
}

fn appendUnit(buffer: []u8, value_length: usize, unit: []const u8) []const u8 {
    const annotated = unit.len >= 2 and unit[0] == '{' and unit[unit.len - 1] == '}';
    if (unit.len == 0 or std.mem.eql(u8, unit, "1") or annotated) return buffer[0..value_length];
    if (value_length + 1 + unit.len > buffer.len) return "value too large";
    buffer[value_length] = ' ';
    @memcpy(buffer[value_length + 1 ..][0..unit.len], unit);
    return buffer[0 .. value_length + 1 + unit.len];
}

/// Formats telemetry values as ordinary decimal numbers. Scientific notation is
/// compact for serialization, but needlessly difficult to scan in the UI.
pub fn displayFloat(value: f64, buffer: []u8) []const u8 {
    const magnitude = @abs(value);
    const precision: usize = if (magnitude >= 1_000_000)
        1
    else if (magnitude >= 1_000)
        2
    else if (magnitude >= 1)
        4
    else if (magnitude >= 0.001)
        7
    else if (magnitude >= 0.000_001)
        10
    else
        16;

    const rendered = std.fmt.float.render(buffer, value, .{
        .mode = .decimal,
        .precision = precision,
    }) catch return "value too large";

    if (std.mem.indexOfScalar(u8, rendered, '.') == null) return rendered;
    var end = rendered.len;
    while (end > 0 and rendered[end - 1] == '0') end -= 1;
    if (end > 0 and rendered[end - 1] == '.') end -= 1;
    return rendered[0..end];
}

test "display floats without scientific notation or binary noise" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("0.0036583", displayFloat(3.6583000000000006e-3, &buffer));
    try std.testing.expectEqualStrings("12.5", displayFloat(12.5, &buffer));
    try std.testing.expectEqualStrings("0.000000125", displayFloat(1.25e-7, &buffer));
}

test "series values suppress annotated units and average duration histograms" {
    var point_buffer: [128]u8 = undefined;
    var writer: PointSliceWriter = .{ .bytes = &point_buffer };

    var start = try writer.beginField(PointTag.as_int);
    try writer.writeU64(@bitCast(@as(i64, 15)));
    try writer.endField(start);
    var display_buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("15", displayPointValue(point_buffer[0..writer.length], "{match_attempt}", &display_buffer));

    writer.length = 0;
    start = try writer.beginField(PointTag.as_int);
    try writer.writeU64(@bitCast(@as(i64, 1536)));
    try writer.endField(start);
    try std.testing.expectEqualStrings("1.5 KB", displayPointValue(point_buffer[0..writer.length], "By", &display_buffer));

    writer.length = 0;
    start = try writer.beginField(PointTag.count);
    try writer.writeU64(15);
    try writer.endField(start);
    start = try writer.beginField(PointTag.sum);
    try writer.writeU64(@bitCast(@as(f64, 0.00375)));
    try writer.endField(start);
    start = try writer.beginField(PointTag.bucket_counts);
    try writer.writeU64(15);
    try writer.endField(start);
    try std.testing.expectEqualStrings("avg 0.25 ms", displayPointValue(point_buffer[0..writer.length], "s", &display_buffer));
}

pub fn pointU64(payload: []const u8) !u64 {
    if (payload.len != 8) return error.InvalidNormalizedMetricPoint;
    const value: *align(1) const u64 = @ptrCast(payload.ptr);
    return std.mem.littleToNative(u64, value.*);
}

pub fn pointInt(payload: []const u8) !i64 {
    return @bitCast(try pointU64(payload));
}

pub fn pointDouble(payload: []const u8) !f64 {
    return @bitCast(try pointU64(payload));
}

const RawField = struct { tag: u8, payload: []const u8 };

fn nextRawField(bytes: []const u8, offset: *usize) !?RawField {
    if (offset.* == bytes.len) return null;
    if (bytes.len - offset.* < 5) return error.InvalidNormalizedMetricPoint;
    const tag = bytes[offset.*];
    const length = readU32(bytes[offset.* + 1 ..][0..4]);
    if (length > bytes.len - offset.* - 5) return error.InvalidNormalizedMetricPoint;
    const payload = bytes[offset.* + 5 ..][0..length];
    offset.* += 5 + length;
    return .{ .tag = tag, .payload = payload };
}

/// The key deliberately excludes description and point values. Attribute bags
/// are combined independently of protobuf field order after canonical encoding.
pub fn seriesKey(resource_id: u8, scope_id: u8, kind: u8, temporality: u8, monotonic: bool, metadata: []const u8) ![16]u8 {
    var first = std.hash.Wyhash.init(0x67e2_9d4b_81f0_3a15);
    var second = std.hash.Wyhash.init(0xb4c7_16a9_2e53_d801);
    first.update(&.{ resource_id, scope_id, kind, temporality, @intFromBool(monotonic) });
    second.update(&.{ resource_id, scope_id, kind, temporality, @intFromBool(monotonic) });
    var point_sum: [2]u64 = @splat(0);
    var iterator: Iterator = .{ .bytes = metadata };
    while (try iterator.next()) |field| switch (field.tag) {
        .description => {},
        .point_attribute => {
            point_sum[0] +%= std.hash.Wyhash.hash(0x91a2_c3d4_e5f6_0718, field.payload);
            point_sum[1] +%= std.hash.Wyhash.hash(0x2b7c_4d9e_60f1_a385, field.payload);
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
    for (point_sum) |value| {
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

const PointCountingWriter = struct {
    length: usize = 0,
    pub fn write(self: *PointCountingWriter, bytes: []const u8) !void {
        self.length += bytes.len;
    }
    pub fn writeByte(self: *PointCountingWriter, _: u8) !void {
        self.length += 1;
    }
    pub fn writeU16(self: *PointCountingWriter, _: u16) !void {
        self.length += 2;
    }
    pub fn writeU32(self: *PointCountingWriter, _: u32) !void {
        self.length += 4;
    }
    pub fn writeU64(self: *PointCountingWriter, _: u64) !void {
        self.length += 8;
    }
    pub fn writeString(self: *PointCountingWriter, value: []const u8) !void {
        self.length += 4 + value.len;
    }
    pub fn beginLength(self: *PointCountingWriter) !usize {
        self.length += 4;
        return self.length;
    }
    pub fn endLength(_: *PointCountingWriter, _: usize) !void {}
    pub fn beginField(self: *PointCountingWriter, _: anytype) !usize {
        self.length += 1;
        return self.beginLength();
    }
    pub fn endField(_: *PointCountingWriter, _: usize) !void {}
    pub fn printInt(self: *PointCountingWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        self.length += (std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable).len;
    }
    pub fn printFloat(self: *PointCountingWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        self.length += (std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable).len;
    }
    pub fn writeHex(self: *PointCountingWriter, bytes: []const u8) !void {
        self.length += bytes.len * 2;
    }
};

const PointSliceWriter = struct {
    bytes: []u8,
    length: usize = 0,
    pub fn write(self: *PointSliceWriter, input: []const u8) !void {
        if (input.len > self.bytes.len - self.length) return error.NoSpaceLeft;
        @memcpy(self.bytes[self.length..][0..input.len], input);
        self.length += input.len;
    }
    pub fn writeByte(self: *PointSliceWriter, value: u8) !void {
        try self.write(&.{value});
    }
    pub fn writeU16(self: *PointSliceWriter, value: u16) !void {
        const little = std.mem.nativeToLittle(u16, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeU32(self: *PointSliceWriter, value: u32) !void {
        const little = std.mem.nativeToLittle(u32, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeU64(self: *PointSliceWriter, value: u64) !void {
        const little = std.mem.nativeToLittle(u64, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeString(self: *PointSliceWriter, value: []const u8) !void {
        if (value.len > std.math.maxInt(u32)) return error.NoSpaceLeft;
        try self.writeU32(@intCast(value.len));
        try self.write(value);
    }
    pub fn beginLength(self: *PointSliceWriter) !usize {
        try self.writeU32(0);
        return self.length;
    }
    pub fn endLength(self: *PointSliceWriter, start: usize) !void {
        const length = self.length - start;
        if (length > std.math.maxInt(u32)) return error.NoSpaceLeft;
        const little = std.mem.nativeToLittle(u32, @as(u32, @intCast(length)));
        @memcpy(self.bytes[start - 4 ..][0..4], std.mem.asBytes(&little));
    }
    pub fn beginField(self: *PointSliceWriter, tag: anytype) !usize {
        try self.writeByte(@intFromEnum(tag));
        return self.beginLength();
    }
    pub fn endField(self: *PointSliceWriter, start: usize) !void {
        try self.endLength(start);
    }
    pub fn printInt(self: *PointSliceWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }
    pub fn printFloat(self: *PointSliceWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }
    pub fn writeHex(self: *PointSliceWriter, bytes: []const u8) !void {
        for (bytes) |byte| try self.write(&.{ "0123456789abcdef"[byte >> 4], "0123456789abcdef"[byte & 0xf] });
    }
};

test "number and histogram points normalize without attributes or timestamps" {
    const number = "\x11\x01\x00\x00\x00\x00\x00\x00\x00" ++
        "\x19\x02\x00\x00\x00\x00\x00\x00\x00" ++
        "\x31\x2a\x00\x00\x00\x00\x00\x00\x00" ++
        "\x3a\x05\x0a\x01x\x12\x00";
    const length = try pointLength(number, 1);
    var normalized_point: [64]u8 = undefined;
    try writePoint(normalized_point[0..length], number, 1);
    var iterator: PointIterator = .{ .bytes = normalized_point[0..length] };
    const value = (try iterator.next()).?;
    try std.testing.expectEqual(PointTag.as_int, value.tag);
    try std.testing.expectEqual(@as(i64, 42), try pointInt(value.payload));
    try std.testing.expect((try iterator.next()) == null);

    const histogram = "\x21\x03\x00\x00\x00\x00\x00\x00\x00" ++
        "\x32\x10\x01\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00";
    const histogram_length = try pointLength(histogram, 3);
    try writePoint(normalized_point[0..histogram_length], histogram, 3);
    iterator = .{ .bytes = normalized_point[0..histogram_length] };
    try std.testing.expectEqual(PointTag.count, (try iterator.next()).?.tag);
    const buckets = (try iterator.next()).?;
    try std.testing.expectEqual(PointTag.bucket_counts, buckets.tag);
    try std.testing.expectEqual(@as(usize, 16), buckets.payload.len);
}

test "exponential histogram buckets and summary quantiles normalize" {
    const exponential = "\x21\x03\x00\x00\x00\x00\x00\x00\x00" ++
        "\x30\x02" ++
        "\x39\x01\x00\x00\x00\x00\x00\x00\x00" ++
        "\x42\x0c\x08\x01\x12\x08\x04\x00\x00\x00\x00\x00\x00\x00";
    const length = try pointLength(exponential, 4);
    var output: [256]u8 = undefined;
    try writePoint(output[0..length], exponential, 4);
    var iterator: PointIterator = .{ .bytes = output[0..length] };
    try std.testing.expectEqual(PointTag.count, (try iterator.next()).?.tag);
    try std.testing.expectEqual(PointTag.scale, (try iterator.next()).?.tag);
    try std.testing.expectEqual(PointTag.zero_count, (try iterator.next()).?.tag);
    try std.testing.expectEqual(PointTag.positive_offset, (try iterator.next()).?.tag);
    const counts = (try iterator.next()).?;
    try std.testing.expectEqual(PointTag.positive_bucket_counts, counts.tag);
    try std.testing.expectEqual(@as(u64, 4), try pointU64(counts.payload));

    const summary = "\x21\x02\x00\x00\x00\x00\x00\x00\x00" ++
        "\x32\x12\x09\x00\x00\x00\x00\x00\x00\xe0\x3f\x11\x00\x00\x00\x00\x00\x00\xf8\x3f";
    const summary_length = try pointLength(summary, 5);
    try writePoint(output[0..summary_length], summary, 5);
    iterator = .{ .bytes = output[0..summary_length] };
    try std.testing.expectEqual(PointTag.count, (try iterator.next()).?.tag);
    const quantile = (try iterator.next()).?;
    try std.testing.expectEqual(PointTag.quantile, quantile.tag);
    try std.testing.expectEqual(@as(f64, 0.5), try pointDouble(quantile.payload[0..8]));
    try std.testing.expectEqual(@as(f64, 1.5), try pointDouble(quantile.payload[8..16]));
}

test "metric exemplars retain values correlation ids and filtered attributes" {
    const exemplar = "\x2a\x26" ++
        "\x11\x07\x00\x00\x00\x00\x00\x00\x00" ++
        "\x31\x09\x00\x00\x00\x00\x00\x00\x00" ++
        "\x22\x08\x01\x02\x03\x04\x05\x06\x07\x08" ++
        "\x3a\x08\x0a\x04zone\x12\x00";
    const length = try pointLength(exemplar, 1);
    var output: [256]u8 = undefined;
    try writePoint(output[0..length], exemplar, 1);
    var points: PointIterator = .{ .bytes = output[0..length] };
    const outer = (try points.next()).?;
    try std.testing.expectEqual(PointTag.exemplar, outer.tag);
    var fields: ExemplarIterator = .{ .bytes = outer.payload };
    try std.testing.expectEqual(ExemplarTag.time, (try fields.next()).?.tag);
    try std.testing.expectEqual(ExemplarTag.as_int, (try fields.next()).?.tag);
    try std.testing.expectEqual(ExemplarTag.span_id, (try fields.next()).?.tag);
    const attribute = (try fields.next()).?;
    try std.testing.expectEqual(ExemplarTag.filtered_attribute, attribute.tag);
    try std.testing.expectEqualStrings("zone", (try attributes.decode(attribute.payload)).key);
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
    const a = "\x3a\x05\x0a\x01a\x12\x00\x3a\x05\x0a\x01b\x12\x00";
    const b = "\x3a\x05\x0a\x01b\x12\x00\x3a\x05\x0a\x01a\x12\x00";
    var one_buffer: [256]u8 = undefined;
    var two_buffer: [256]u8 = undefined;
    var one: Writer = .{ .bytes = &one_buffer };
    var two: Writer = .{ .bytes = &two_buffer };
    try encode("metric", "first", "s", a, 1, &one);
    try encode("metric", "second", "s", b, 1, &two);
    try std.testing.expectEqualSlices(u8, &try seriesKey(3, 4, 1, 0, false, one_buffer[0..one.length]), &try seriesKey(3, 4, 1, 0, false, two_buffer[0..two.length]));
}
