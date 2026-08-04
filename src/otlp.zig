const std = @import("std");
const protobuf = @import("protobuf.zig");

pub const Signal = enum { logs, traces, metrics };

pub const Stats = struct {
    resource_groups: u64 = 0,
    scope_groups: u64 = 0,
    log_records: u64 = 0,
    spans: u64 = 0,
    metric_points: u64 = 0,
};

pub const Limits = struct {
    max_depth: u8 = 16,
    max_fields_per_message: usize = 65_536,
    max_items: u64 = 1_000_000,
};

const Kind = enum {
    export_logs,
    export_traces,
    export_metrics,
    resource_logs,
    resource_spans,
    resource_metrics,
    scope_logs,
    scope_spans,
    scope_metrics,
    log_record,
    span,
    span_event,
    span_link,
    span_status,
    metric,
    gauge,
    sum,
    histogram,
    exponential_histogram,
    summary,
    number_point,
    histogram_point,
    exponential_point,
    exp_buckets,
    summary_point,
    quantile,
    exemplar,
    resource,
    entity_ref,
    scope,
    key_value,
    any_value,
    array_value,
    kvlist,
};

const Packed = enum { none, varint, fixed32, fixed64 };

const Rule = struct {
    wires: u8,
    child: ?Kind = null,
    packing: Packed = .none,
    utf8: bool = false,
    count: enum { none, resource, scope, log, span, point } = .none,
};

fn wireMask(wire: protobuf.WireType) u8 {
    return @as(u8, 1) << @intFromEnum(wire);
}

fn scalar(wire: protobuf.WireType) Rule {
    return .{ .wires = wireMask(wire) };
}

fn text() Rule {
    return .{ .wires = wireMask(.bytes), .utf8 = true };
}

fn bytes() Rule {
    return .{ .wires = wireMask(.bytes) };
}

fn child(kind: Kind) Rule {
    return .{ .wires = wireMask(.bytes), .child = kind };
}

fn counted(kind: Kind, count: @FieldType(Rule, "count")) Rule {
    return .{ .wires = wireMask(.bytes), .child = kind, .count = count };
}

fn packedField(wire: protobuf.WireType, encoding: Packed) Rule {
    return .{ .wires = wireMask(wire) | wireMask(.bytes), .packing = encoding };
}

pub fn decode(signal: Signal, body: []const u8, limits: Limits) !Stats {
    var stats: Stats = .{};
    const root: Kind = switch (signal) {
        .logs => .export_logs,
        .traces => .export_traces,
        .metrics => .export_metrics,
    };
    try visit(root, body, &stats, limits, 0);
    return stats;
}

fn visit(kind: Kind, input: []const u8, stats: *Stats, limits: Limits, depth: u8) !void {
    if (depth >= limits.max_depth) return error.NestingTooDeep;
    var reader = protobuf.Reader.init(input);
    var fields: usize = 0;
    while (try reader.next()) |field| {
        fields += 1;
        if (fields > limits.max_fields_per_message) return error.TooManyFields;
        const field_rule = rule(kind, field.number) orelse continue;
        if ((field_rule.wires & wireMask(field.wire())) == 0) return error.WrongWireType;
        if (field_rule.utf8 and !std.unicode.utf8ValidateSlice(field.value.bytes)) return error.InvalidUtf8;
        if (field.wire() == .bytes) {
            if (field_rule.child) |nested| try visit(nested, field.value.bytes, stats, limits, depth + 1);
            if (field_rule.packing != .none) try validatePacked(field.value.bytes, field_rule.packing);
        }
        try increment(stats, field_rule.count, limits.max_items);
    }
}

fn increment(stats: *Stats, which: @FieldType(Rule, "count"), max: u64) !void {
    const value: ?*u64 = switch (which) {
        .none => null,
        .resource => &stats.resource_groups,
        .scope => &stats.scope_groups,
        .log => &stats.log_records,
        .span => &stats.spans,
        .point => &stats.metric_points,
    };
    if (value) |counter| {
        if (counter.* == max) return error.TooManyItems;
        counter.* += 1;
    }
}

fn validatePacked(input: []const u8, encoding: Packed) !void {
    switch (encoding) {
        .none => {},
        .fixed32 => if (input.len % 4 != 0) return error.MalformedPackedField,
        .fixed64 => if (input.len % 8 != 0) return error.MalformedPackedField,
        .varint => {
            var reader = protobuf.Reader.init(input);
            while (reader.index < input.len) _ = try reader.readVarint();
        },
    }
}

fn rule(kind: Kind, number: u29) ?Rule {
    return switch (kind) {
        .export_logs => if (number == 1) counted(.resource_logs, .resource) else null,
        .export_traces => if (number == 1) counted(.resource_spans, .resource) else null,
        .export_metrics => if (number == 1) counted(.resource_metrics, .resource) else null,
        .resource_logs => switch (number) {
            1 => child(.resource),
            2 => counted(.scope_logs, .scope),
            3 => text(),
            else => null,
        },
        .resource_spans => switch (number) {
            1 => child(.resource),
            2 => counted(.scope_spans, .scope),
            3 => text(),
            else => null,
        },
        .resource_metrics => switch (number) {
            1 => child(.resource),
            2 => counted(.scope_metrics, .scope),
            3 => text(),
            else => null,
        },
        .scope_logs => switch (number) {
            1 => child(.scope),
            2 => counted(.log_record, .log),
            3 => text(),
            else => null,
        },
        .scope_spans => switch (number) {
            1 => child(.scope),
            2 => counted(.span, .span),
            3 => text(),
            else => null,
        },
        .scope_metrics => switch (number) {
            1 => child(.scope),
            2 => child(.metric),
            3 => text(),
            else => null,
        },
        .resource => switch (number) {
            1 => child(.key_value),
            2 => scalar(.varint),
            3 => child(.entity_ref),
            else => null,
        },
        .entity_ref => if (number >= 1 and number <= 4) text() else null,
        .scope => switch (number) {
            1, 2 => text(),
            3 => child(.key_value),
            4 => scalar(.varint),
            else => null,
        },
        .key_value => switch (number) {
            1 => text(),
            2 => child(.any_value),
            3 => scalar(.varint),
            else => null,
        },
        .any_value => switch (number) {
            1 => text(),
            2, 3, 8 => scalar(.varint),
            4 => scalar(.fixed64),
            5 => child(.array_value),
            6 => child(.kvlist),
            7 => bytes(),
            else => null,
        },
        .array_value => if (number == 1) child(.any_value) else null,
        .kvlist => if (number == 1) child(.key_value) else null,
        .log_record => switch (number) {
            1, 11 => scalar(.fixed64),
            2, 7 => scalar(.varint),
            3, 12 => text(),
            5 => child(.any_value),
            6 => child(.key_value),
            8 => scalar(.fixed32),
            9, 10 => bytes(),
            else => null,
        },
        .span => switch (number) {
            1, 2, 4 => bytes(),
            3, 5 => text(),
            6, 10, 12, 14 => scalar(.varint),
            7, 8 => scalar(.fixed64),
            9 => child(.key_value),
            11 => child(.span_event),
            13 => child(.span_link),
            15 => child(.span_status),
            16 => scalar(.fixed32),
            else => null,
        },
        .span_event => switch (number) {
            1 => scalar(.fixed64),
            2 => text(),
            3 => child(.key_value),
            4 => scalar(.varint),
            else => null,
        },
        .span_link => switch (number) {
            1, 2 => bytes(),
            3 => text(),
            4 => child(.key_value),
            5 => scalar(.varint),
            6 => scalar(.fixed32),
            else => null,
        },
        .span_status => switch (number) {
            2 => text(),
            3 => scalar(.varint),
            else => null,
        },
        .metric => switch (number) {
            1, 2, 3 => text(),
            5 => child(.gauge),
            7 => child(.sum),
            9 => child(.histogram),
            10 => child(.exponential_histogram),
            11 => child(.summary),
            12 => child(.key_value),
            else => null,
        },
        .gauge => if (number == 1) counted(.number_point, .point) else null,
        .sum => switch (number) {
            1 => counted(.number_point, .point),
            2, 3 => scalar(.varint),
            else => null,
        },
        .histogram => switch (number) {
            1 => counted(.histogram_point, .point),
            2 => scalar(.varint),
            else => null,
        },
        .exponential_histogram => switch (number) {
            1 => counted(.exponential_point, .point),
            2 => scalar(.varint),
            else => null,
        },
        .summary => if (number == 1) counted(.summary_point, .point) else null,
        .number_point => switch (number) {
            2, 3, 4, 6 => scalar(.fixed64),
            5 => child(.exemplar),
            7 => child(.key_value),
            8 => scalar(.varint),
            else => null,
        },
        .histogram_point => switch (number) {
            2, 3, 4, 5, 11, 12 => scalar(.fixed64),
            6, 7 => packedField(.fixed64, .fixed64),
            8 => child(.exemplar),
            9 => child(.key_value),
            10 => scalar(.varint),
            else => null,
        },
        .exponential_point => switch (number) {
            1 => child(.key_value),
            2, 3, 4, 5, 7, 12, 13, 14 => scalar(.fixed64),
            6, 10 => scalar(.varint),
            8, 9 => child(.exp_buckets),
            11 => child(.exemplar),
            else => null,
        },
        .exp_buckets => switch (number) {
            1 => scalar(.varint),
            2 => packedField(.varint, .varint),
            else => null,
        },
        .summary_point => switch (number) {
            2, 3, 4, 5 => scalar(.fixed64),
            6 => child(.quantile),
            7 => child(.key_value),
            8 => scalar(.varint),
            else => null,
        },
        .quantile => if (number == 1 or number == 2) scalar(.fixed64) else null,
        .exemplar => switch (number) {
            2, 3, 6 => scalar(.fixed64),
            4, 5 => bytes(),
            7 => child(.key_value),
            else => null,
        },
    };
}

pub fn encodeSuccess(output: []u8, rejected: u64, message: []const u8) ![]const u8 {
    if (rejected == 0 and message.len == 0) return output[0..0];
    var nested: [512]u8 = undefined;
    var nested_len: usize = 0;
    try protobuf.appendVarint(&nested, &nested_len, 1 << 3);
    try protobuf.appendVarint(&nested, &nested_len, rejected);
    if (message.len != 0) try protobuf.appendBytesField(&nested, &nested_len, 2, message);
    var output_len: usize = 0;
    try protobuf.appendBytesField(output, &output_len, 1, nested[0..nested_len]);
    return output[0..output_len];
}

pub fn encodeStatus(output: []u8, code: u32, message: []const u8) ![]const u8 {
    var len: usize = 0;
    if (code != 0) {
        try protobuf.appendVarint(output, &len, 1 << 3);
        try protobuf.appendVarint(output, &len, code);
    }
    try protobuf.appendBytesField(output, &len, 2, message);
    return output[0..len];
}

test "official-style log trace and metric envelopes are counted" {
    // ExportLogsRequest { resource_logs { scope_logs { log_records {} } } }
    const logs = [_]u8{ 0x0a, 0x06, 0x12, 0x04, 0x12, 0x02, 0x2a, 0x00 };
    const log_stats = try decode(.logs, &logs, .{});
    try std.testing.expectEqual(@as(u64, 1), log_stats.log_records);

    const traces = [_]u8{ 0x0a, 0x06, 0x12, 0x04, 0x12, 0x02, 0x2a, 0x00 };
    const trace_stats = try decode(.traces, &traces, .{});
    try std.testing.expectEqual(@as(u64, 1), trace_stats.spans);

    // metric { gauge { data_points {} } }
    const metrics = [_]u8{ 0x0a, 0x0a, 0x12, 0x08, 0x12, 0x06, 0x2a, 0x04, 0x0a, 0x02, 0x0a, 0x00 };
    const metric_stats = try decode(.metrics, &metrics, .{});
    try std.testing.expectEqual(@as(u64, 1), metric_stats.metric_points);
}

test "stock .NET OTLP exporter fixtures decode" {
    const fixtures = @import("otlp_dotnet_fixture");
    const log_stats = try decode(.logs, fixtures.logs, .{});
    try std.testing.expectEqual(@as(u64, 1), log_stats.log_records);
    const trace_stats = try decode(.traces, fixtures.traces, .{});
    try std.testing.expectEqual(@as(u64, 1), trace_stats.spans);
    const metric_stats = try decode(.metrics, fixtures.metrics, .{});
    try std.testing.expectEqual(@as(u64, 1), metric_stats.metric_points);
}

test "unknown fields are skipped and known wrong wire types fail" {
    _ = try decode(.logs, &.{ 0x98, 0x06, 0x01 }, .{});
    try std.testing.expectError(error.WrongWireType, decode(.logs, &.{ 0x08, 0x01 }, .{}));
}

test "schema limits reject malformed nested content" {
    // ExportLogsRequest.resource_logs.resource.attributes.value.string_value
    // contains invalid UTF-8.
    const invalid_utf8 = [_]u8{ 0x0a, 0x09, 0x0a, 0x07, 0x0a, 0x05, 0x12, 0x03, 0x0a, 0x01, 0xff };
    try std.testing.expectError(error.InvalidUtf8, decode(.logs, &invalid_utf8, .{}));

    // Histogram explicit_bounds is a packed fixed64 field.
    const malformed_packed = [_]u8{ 0x0a, 0x0d, 0x12, 0x0b, 0x12, 0x09, 0x4a, 0x07, 0x0a, 0x05, 0x3a, 0x03, 1, 2, 3 };
    try std.testing.expectError(error.MalformedPackedField, decode(.metrics, &malformed_packed, .{}));
}

test "success and status responses use protobuf field numbers" {
    var output: [128]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try encodeSuccess(&output, 0, "")).len);
    try std.testing.expectEqualSlices(u8, &.{ 0x0a, 0x02, 0x08, 0x03 }, try encodeSuccess(&output, 3, ""));
    try std.testing.expectEqualSlices(u8, &.{ 0x08, 0x03, 0x12, 0x03, 'b', 'a', 'd' }, try encodeStatus(&output, 3, "bad"));
}
