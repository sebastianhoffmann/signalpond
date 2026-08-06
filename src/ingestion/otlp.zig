const std = @import("std");
const config_mod = @import("../config.zig");
const http1 = @import("../http1.zig");
const server_mod = @import("../server.zig");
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

pub const Item = struct {
    signal: Signal,
    resource: []const u8,
    scope: []const u8,
    scope_schema_url: []const u8 = &.{},
    record: []const u8,
    auxiliary: []const u8 = &.{},
    timestamp: u64 = 0,
    end_timestamp: u64 = 0,
    key: [16]u8 = @splat(0),
    secondary: [8]u8 = @splat(0),
    parent_span_id: [8]u8 = @splat(0),
    kind: u8 = 0,
    severity: i32 = 0,
    metric_name: []const u8 = &.{},
    metric_description: []const u8 = &.{},
    metric_unit: []const u8 = &.{},
    metric_temporality: u8 = 0,
    metric_monotonic: bool = false,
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

fn decompressGzip(input: []const u8, output: []u8) error{ InvalidGzip, OutputTooLarge }![]const u8 {
    var input_reader: std.Io.Reader = .fixed(input);
    var output_writer: std.Io.Writer = .fixed(output);
    var decoder: std.compress.flate.Decompress = .init(&input_reader, .gzip, &.{});
    _ = decoder.reader.streamRemaining(&output_writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutputTooLarge,
        error.ReadFailed => return error.InvalidGzip,
    };
    if (input_reader.seek != input_reader.end) return error.InvalidGzip;
    return output_writer.buffered();
}

pub fn handleHead(self: *server_mod.Server, index: usize, head: http1.Head, head_len: usize) void {
    const signal: Signal = if (std.mem.eql(u8, head.target, "/v1/logs"))
        .logs
    else if (std.mem.eql(u8, head.target, "/v1/traces"))
        .traces
    else if (std.mem.eql(u8, head.target, "/v1/metrics"))
        .metrics
    else {
        self.discardInput(index, head_len, 0);
        self.prepareProtocolError(index, "404 Not Found", "unknown OTLP endpoint", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
        return;
    };
    if (!validAuthorization(self.config.otlp_auth, self.config.otlp_auth_token, head.authorization)) {
        self.discardInput(index, head_len, 0);
        prepareUnauthorized(self, index);
        return;
    }
    if (head.method != .POST) {
        self.discardInput(index, head_len, 0);
        self.prepareProtocolError(index, "405 Method Not Allowed", "OTLP endpoints require POST", false, .close);
        return;
    }
    if (head.has_transfer_encoding) {
        self.discardInput(index, head_len, 0);
        self.prepareProtocolError(index, "501 Not Implemented", "chunked request bodies are not supported", false, .close);
        return;
    }
    const content_length = head.content_length orelse {
        self.discardInput(index, head_len, 0);
        self.prepareProtocolError(index, "411 Length Required", "Content-Length is required", false, .close);
        return;
    };
    if (content_length > self.config.max_request_bytes) {
        self.discardInput(index, head_len, 0);
        self.prepareProtocolError(index, "413 Content Too Large", "request body exceeds configured limit", false, .close);
        return;
    }
    if (!head.content_type_protobuf) {
        self.discardInput(index, head_len, 0);
        self.prepareProtocolError(index, "415 Unsupported Media Type", "expected application/x-protobuf", false, .close);
        return;
    }
    if (head.content_encoding == .unsupported) {
        self.discardInput(index, head_len, 0);
        self.prepareProtocolError(index, "415 Unsupported Media Type", "expected identity or gzip content encoding", false, .close);
        return;
    }
    const slot = self.acquireBodySlot(index) orelse {
        self.discardInput(index, head_len, 0);
        self.counters.rejected_connections += 1;
        self.prepareProtocolError(index, "503 Service Unavailable", "no ingestion slot available", false, .close);
        return;
    };
    const conn = &self.connections[index];
    conn.body_slot = slot;
    conn.body_expected = content_length;
    conn.body_len = 0;
    conn.signal = signal;
    conn.content_encoding = head.content_encoding;
    const extra = conn.input_len - head_len;
    const initial = @min(extra, content_length);
    if (initial != 0) @memcpy(self.bodyBuffer(slot)[0..initial], self.inputBuffer(index)[head_len..][0..initial]);
    conn.body_len = initial;
    self.discardInput(index, head_len, initial);

    if (content_length == initial) {
        process(self, index);
    } else if (head.expect_continue) {
        self.prepareRaw(index, "HTTP/1.1 100 Continue\r\n\r\n", &.{}, .read_body);
    } else {
        conn.state = .reading_body;
    }
}

fn validAuthorization(mode: config_mod.OtlpAuth, expected_token: ?[]const u8, authorization: ?[]const u8) bool {
    if (mode == .none) return true;
    const expected = expected_token orelse return false;
    if (expected.len == 0) return false;
    const value = authorization orelse return false;
    if (value.len != "Bearer ".len + expected.len) return false;
    if (!std.ascii.eqlIgnoreCase(value[0.."Bearer".len], "Bearer") or value["Bearer".len] != ' ') return false;
    const supplied = value["Bearer ".len..];
    var difference: u8 = 0;
    for (supplied, expected) |actual, wanted| difference |= actual ^ wanted;
    return difference == 0;
}

fn prepareUnauthorized(self: *server_mod.Server, index: usize) void {
    const response = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer\r\nContent-Length: 0\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n";
    self.prepareRaw(index, response, &.{}, .close);
}

test "OTLP bearer authentication requires the configured token" {
    try std.testing.expect(validAuthorization(.none, null, null));
    try std.testing.expect(validAuthorization(.bearer, "secret-token", "Bearer secret-token"));
    try std.testing.expect(validAuthorization(.bearer, "secret-token", "bearer secret-token"));
    try std.testing.expect(!validAuthorization(.bearer, "secret-token", null));
    try std.testing.expect(!validAuthorization(.bearer, "secret-token", "Basic secret-token"));
    try std.testing.expect(!validAuthorization(.bearer, "secret-token", "Bearer wrong-token"));
    try std.testing.expect(!validAuthorization(.bearer, "secret-token", "Bearer  secret-token"));
}

pub fn process(self: *server_mod.Server, index: usize) void {
    const conn = &self.connections[index];
    const wire_body = self.bodyBuffer(conn.body_slot.?)[0..conn.body_len];
    const body = switch (conn.content_encoding) {
        .identity => wire_body,
        .gzip => decompressGzip(wire_body, self.decodedBodyBuffer(conn.body_slot.?)) catch |err| {
            self.counters.bad_requests += 1;
            self.releaseBodySlot(index);
            const status = if (err == error.OutputTooLarge) "413 Content Too Large" else "400 Bad Request";
            self.prepareProtocolError(index, status, @errorName(err), conn.keep_alive, if (conn.keep_alive) .keep_alive else .close);
            return;
        },
        .unsupported => unreachable,
    };
    _ = decode(conn.signal, body, .{}) catch |err| {
        self.counters.bad_requests += 1;
        self.releaseBodySlot(index);
        self.prepareProtocolError(index, "400 Bad Request", @errorName(err), conn.keep_alive, if (conn.keep_alive) .keep_alive else .close);
        return;
    };
    var sink: StoreSink = .{ .server = self };
    visitItems(conn.signal, body, &sink) catch |err| {
        self.counters.bad_requests += 1;
        self.releaseBodySlot(index);
        self.prepareProtocolError(index, "400 Bad Request", @errorName(err), conn.keep_alive, if (conn.keep_alive) .keep_alive else .close);
        return;
    };
    self.releaseBodySlot(index);
    var response: [512]u8 = undefined;
    const message = if (sink.rejected == 0) "" else "items exceeded the configured per-store capacity";
    const encoded = encodeSuccess(&response, sink.rejected, message) catch &.{};
    self.prepareInlineResponse(index, "200 OK", "application/x-protobuf", encoded, true, conn.keep_alive, if (conn.keep_alive) .keep_alive else .close);
}

const StoreSink = struct {
    server: *server_mod.Server,
    rejected: u64 = 0,
    resource: []const u8 = &.{},
    resource_id: u8 = 0,
    resource_initialized: bool = false,
    scope: []const u8 = &.{},
    scope_schema_url: []const u8 = &.{},
    scope_id: u8 = 0,
    scope_initialized: bool = false,

    pub fn onItem(self: *StoreSink, item: Item) !void {
        const resource_id = try self.resolveResource(item.resource);
        const scope_id = try self.resolveScope(item.scope, item.scope_schema_url);
        const accepted = switch (item.signal) {
            .logs => self.server.logs_store.insert(.{
                .resource_id = resource_id,
                .scope_id = scope_id,
                .record = item.record,
                .timestamp = item.timestamp,
                .observed_timestamp = item.end_timestamp,
                .trace_id = item.key,
                .span_id = item.secondary,
                .severity = item.severity,
            }),
            .traces => self.server.traces_store.insert(.{
                .resource_id = resource_id,
                .scope_id = scope_id,
                .record = item.record,
                .trace_id = item.key,
                .span_id = item.secondary,
                .parent_span_id = item.parent_span_id,
                .start_timestamp = item.timestamp,
                .end_timestamp = item.end_timestamp,
                .kind = item.kind,
            }),
            .metrics => self.server.metrics_store.insert(.{
                .resource_id = resource_id,
                .scope_id = scope_id,
                .name = item.metric_name,
                .description = item.metric_description,
                .unit = item.metric_unit,
                .point = item.record,
                .timestamp = item.end_timestamp,
                .start_timestamp = item.timestamp,
                .kind = item.kind,
                .temporality = item.metric_temporality,
                .monotonic = item.metric_monotonic,
            }),
        };
        _ = accepted catch {
            self.rejected +|= 1;
            switch (item.signal) {
                .logs => self.server.counters.rejected_logs +|= 1,
                .traces => self.server.counters.rejected_spans +|= 1,
                .metrics => self.server.counters.rejected_metric_points +|= 1,
            }
            return;
        };
        switch (item.signal) {
            .logs => self.server.counters.accepted_logs +|= 1,
            .traces => self.server.counters.accepted_spans +|= 1,
            .metrics => self.server.counters.accepted_metric_points +|= 1,
        }
    }

    fn resolveResource(self: *StoreSink, resource: []const u8) !u8 {
        if (!self.resource_initialized or self.resource.ptr != resource.ptr or self.resource.len != resource.len) {
            self.resource = resource;
            self.resource_id = try self.server.resources.resolve(resource);
            self.resource_initialized = true;
        }
        return self.resource_id;
    }

    fn resolveScope(self: *StoreSink, scope: []const u8, schema_url: []const u8) !u8 {
        if (!self.scope_initialized or self.scope.ptr != scope.ptr or self.scope.len != scope.len or self.scope_schema_url.ptr != schema_url.ptr or self.scope_schema_url.len != schema_url.len) {
            self.scope = scope;
            self.scope_schema_url = schema_url;
            self.scope_id = try self.server.scopes.resolve(scope, schema_url);
            self.scope_initialized = true;
        }
        return self.scope_id;
    }
};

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

pub fn visitItems(signal: Signal, body: []const u8, visitor: anytype) !void {
    var root = protobuf.Reader.init(body);
    while (try root.next()) |field| {
        if (field.number != 1 or field.wire() != .bytes) continue;
        try visitResourceGroup(signal, field.value.bytes, visitor);
    }
}

fn visitResourceGroup(signal: Signal, input: []const u8, visitor: anytype) !void {
    var resource: []const u8 = &.{};
    var first = protobuf.Reader.init(input);
    while (try first.next()) |field| {
        if (field.number == 1 and field.wire() == .bytes) resource = field.value.bytes;
    }
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| {
        if (field.number == 2 and field.wire() == .bytes)
            try visitScopeGroup(signal, resource, field.value.bytes, visitor);
    }
}

fn visitScopeGroup(signal: Signal, resource: []const u8, input: []const u8, visitor: anytype) !void {
    var scope: []const u8 = &.{};
    var schema_url: []const u8 = &.{};
    var first = protobuf.Reader.init(input);
    while (try first.next()) |field| {
        if (field.number == 1 and field.wire() == .bytes) scope = field.value.bytes;
        if (field.number == 3 and field.wire() == .bytes) schema_url = field.value.bytes;
    }
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| {
        if (field.number != 2 or field.wire() != .bytes) continue;
        switch (signal) {
            .logs => try visitor.onItem(logItem(resource, scope, schema_url, field.value.bytes)),
            .traces => try visitor.onItem(spanItem(resource, scope, schema_url, field.value.bytes)),
            .metrics => try visitMetric(resource, scope, schema_url, field.value.bytes, visitor),
        }
    }
}

fn visitMetric(resource: []const u8, scope: []const u8, schema_url: []const u8, metric: []const u8, visitor: anytype) !void {
    var reader = protobuf.Reader.init(metric);
    while (try reader.next()) |field| {
        if (field.wire() != .bytes) continue;
        const kind: u8 = switch (field.number) {
            5 => 1, // gauge
            7 => 2, // sum
            9 => 3, // histogram
            10 => 4, // exponential histogram
            11 => 5, // summary
            else => continue,
        };
        var points = protobuf.Reader.init(field.value.bytes);
        while (try points.next()) |point| {
            if (point.number != 1 or point.wire() != .bytes) continue;
            var item = pointItem(resource, scope, metric, point.value.bytes, kind);
            item.scope_schema_url = schema_url;
            try visitor.onItem(item);
        }
    }
}

fn logItem(resource: []const u8, scope: []const u8, schema_url: []const u8, record: []const u8) Item {
    var result: Item = .{ .signal = .logs, .resource = resource, .scope = scope, .scope_schema_url = schema_url, .record = record };
    var reader = protobuf.Reader.init(record);
    while (reader.next() catch null) |field| switch (field.number) {
        1 => if (field.wire() == .fixed64) {
            result.timestamp = field.value.fixed64;
        },
        11 => if (field.wire() == .fixed64) {
            result.end_timestamp = field.value.fixed64;
        },
        2 => if (field.wire() == .varint) {
            result.severity = @intCast(@min(field.value.varint, std.math.maxInt(i32)));
        },
        9 => if (field.wire() == .bytes) copyId(16, &result.key, field.value.bytes),
        10 => if (field.wire() == .bytes) copyId(8, &result.secondary, field.value.bytes),
        else => {},
    };
    return result;
}

fn spanItem(resource: []const u8, scope: []const u8, schema_url: []const u8, record: []const u8) Item {
    var result: Item = .{ .signal = .traces, .resource = resource, .scope = scope, .scope_schema_url = schema_url, .record = record };
    var reader = protobuf.Reader.init(record);
    while (reader.next() catch null) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) copyId(16, &result.key, field.value.bytes),
        2 => if (field.wire() == .bytes) copyId(8, &result.secondary, field.value.bytes),
        4 => if (field.wire() == .bytes) copyId(8, &result.parent_span_id, field.value.bytes),
        6 => if (field.wire() == .varint) {
            result.kind = @truncate(field.value.varint);
        },
        7 => if (field.wire() == .fixed64) {
            result.timestamp = field.value.fixed64;
        },
        8 => if (field.wire() == .fixed64) {
            result.end_timestamp = field.value.fixed64;
        },
        else => {},
    };
    return result;
}

fn pointItem(resource: []const u8, scope: []const u8, metric: []const u8, point: []const u8, kind: u8) Item {
    var result: Item = .{ .signal = .metrics, .resource = resource, .scope = scope, .record = point, .auxiliary = metric, .kind = kind };
    var metric_reader = protobuf.Reader.init(metric);
    while (metric_reader.next() catch null) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) {
            result.metric_name = field.value.bytes;
        },
        2 => if (field.wire() == .bytes) {
            result.metric_description = field.value.bytes;
        },
        3 => if (field.wire() == .bytes) {
            result.metric_unit = field.value.bytes;
        },
        7, 9, 10 => if (field.wire() == .bytes) {
            const expected_field: u29 = switch (kind) {
                2 => 7,
                3 => 9,
                4 => 10,
                else => 0,
            };
            if (field.number == expected_field) {
                var data_reader = protobuf.Reader.init(field.value.bytes);
                while (data_reader.next() catch null) |property| switch (property.number) {
                    2 => if (property.wire() == .varint) {
                        result.metric_temporality = @truncate(property.value.varint);
                    },
                    3 => if (kind == 2 and property.wire() == .varint) {
                        result.metric_monotonic = property.value.varint != 0;
                    },
                    else => {},
                };
            }
        },
        else => {},
    };
    var reader = protobuf.Reader.init(point);
    while (reader.next() catch null) |field| switch (field.number) {
        2 => if (field.wire() == .fixed64) {
            result.timestamp = field.value.fixed64;
        },
        3 => if (field.wire() == .fixed64) {
            result.end_timestamp = field.value.fixed64;
        },
        else => {},
    };
    return result;
}

fn copyId(comptime length: usize, output: *[length]u8, input: []const u8) void {
    if (input.len == length) @memcpy(output, input);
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
    const fixtures = @import("testdata/otlp_dotnet.zig");
    const log_stats = try decode(.logs, fixtures.logs, .{});
    try std.testing.expectEqual(@as(u64, 1), log_stats.log_records);
    const trace_stats = try decode(.traces, fixtures.traces, .{});
    try std.testing.expectEqual(@as(u64, 1), trace_stats.spans);
    const metric_stats = try decode(.metrics, fixtures.metrics, .{});
    try std.testing.expectEqual(@as(u64, 1), metric_stats.metric_points);
}

test "item visitor emits stock exporter records and points" {
    const fixtures = @import("testdata/otlp_dotnet.zig");
    const Counter = struct {
        count: usize = 0,
        fn onItem(self: *@This(), _: Item) !void {
            self.count += 1;
        }
    };
    var logs: Counter = .{};
    try visitItems(.logs, fixtures.logs, &logs);
    try std.testing.expectEqual(@as(usize, 1), logs.count);
    var traces: Counter = .{};
    try visitItems(.traces, fixtures.traces, &traces);
    try std.testing.expectEqual(@as(usize, 1), traces.count);
    var metrics: Counter = .{};
    try visitItems(.metrics, fixtures.metrics, &metrics);
    try std.testing.expectEqual(@as(usize, 1), metrics.count);
}

test "stock exporter metric points enter deduplicated metric storage" {
    const metric_storage = @import("../metrics.zig");
    const fixtures = @import("testdata/otlp_dotnet.zig");
    var metadata: [64 * 1024]u8 = undefined;
    var metric_store = try metric_storage.Store.init(&metadata, std.heap.pageSize());
    defer metric_store.deinit();

    const Sink = struct {
        store: *metric_storage.Store,

        fn onItem(self: *@This(), item: Item) !void {
            _ = try self.store.insert(.{
                .resource_id = 1,
                .scope_id = 1,
                .name = item.metric_name,
                .description = item.metric_description,
                .unit = item.metric_unit,
                .point = item.record,
                .timestamp = item.end_timestamp,
                .start_timestamp = item.timestamp,
                .kind = item.kind,
                .temporality = item.metric_temporality,
                .monotonic = item.metric_monotonic,
            });
        }
    };
    var sink: Sink = .{ .store = &metric_store };
    try visitItems(.metrics, fixtures.metrics, &sink);

    try std.testing.expectEqual(@as(usize, 1), metric_store.count);
    try std.testing.expectEqual(@as(usize, 1), metric_store.series_count);
    const view = metric_store.get(metric_store.newestHandle().?).?;
    try std.testing.expect(view.primary.len != 0);
    try std.testing.expect(view.parts.item.len != 0);
}

test "stock exporter spans enter normalized trace storage" {
    const trace_storage = @import("../traces.zig");
    const trace_ingestion = @import("trace_ingestion.zig");
    const resource_storage = @import("../resources.zig");
    const scope_storage = @import("../scopes.zig");
    const fixtures = @import("testdata/otlp_dotnet.zig");
    var metadata: [64 * 1024]u8 = undefined;
    var trace_store = try trace_storage.Store.init(&metadata, std.heap.pageSize());
    defer trace_store.deinit();
    const resource_memory = try std.testing.allocator.alloc(u8, resource_storage.memoryCapacity());
    defer std.testing.allocator.free(resource_memory);
    var resources = try resource_storage.Registry.init(resource_memory);
    const scope_memory = try std.testing.allocator.alloc(u8, scope_storage.memoryCapacity());
    defer std.testing.allocator.free(scope_memory);
    var scopes = try scope_storage.Registry.init(scope_memory);

    const Sink = struct {
        store: *trace_storage.Store,
        resources: *resource_storage.Registry,
        scopes: *scope_storage.Registry,

        fn onItem(self: *@This(), item: Item) !void {
            _ = try self.store.insert(.{
                .resource_id = try self.resources.resolve(item.resource),
                .scope_id = try self.scopes.resolve(item.scope, item.scope_schema_url),
                .record = item.record,
                .trace_id = item.key,
                .span_id = item.secondary,
                .parent_span_id = item.parent_span_id,
                .start_timestamp = item.timestamp,
                .end_timestamp = item.end_timestamp,
                .kind = item.kind,
            });
        }
    };
    var sink: Sink = .{ .store = &trace_store, .resources = &resources, .scopes = &scopes };
    try visitItems(.traces, fixtures.traces, &sink);

    try std.testing.expectEqual(@as(usize, 1), trace_store.count);
    const view = trace_store.get(trace_store.newestHandle().?).?;
    try std.testing.expectEqualStrings("stock-dotnet-span", trace_ingestion.findField(view.blob, .name));
    try std.testing.expectEqualStrings("", trace_ingestion.findField(view.blob, .scope_name));
    try std.testing.expectEqualStrings("\x6d\x6f\x6e\x69\x74-smoke", scopes.get(view.descriptor.scope_id).name);
    try std.testing.expect(view.blob.len < fixtures.traces.len);
    try std.testing.expectEqualStrings("unknown_service:\x6d\x6f\x6e\x69\x74-dotnet-smoke", resources.get(view.descriptor.resource_id).service_name);
}

test "stock exporter logs use global resource and scope registries" {
    const log_storage = @import("../logs.zig");
    const log_ingestion = @import("log_ingestion.zig");
    const resource_storage = @import("../resources.zig");
    const scope_storage = @import("../scopes.zig");
    const fixtures = @import("testdata/otlp_dotnet.zig");
    var metadata: [64 * 1024]u8 = undefined;
    var log_store = try log_storage.Store.init(&metadata, std.heap.pageSize());
    defer log_store.deinit();
    const resource_memory = try std.testing.allocator.alloc(u8, resource_storage.memoryCapacity());
    defer std.testing.allocator.free(resource_memory);
    var resources = try resource_storage.Registry.init(resource_memory);
    const scope_memory = try std.testing.allocator.alloc(u8, scope_storage.memoryCapacity());
    defer std.testing.allocator.free(scope_memory);
    var scopes = try scope_storage.Registry.init(scope_memory);

    const Sink = struct {
        store: *log_storage.Store,
        resources: *resource_storage.Registry,
        scopes: *scope_storage.Registry,

        fn onItem(self: *@This(), item: Item) !void {
            _ = try self.store.insert(.{
                .resource_id = try self.resources.resolve(item.resource),
                .scope_id = try self.scopes.resolve(item.scope, item.scope_schema_url),
                .record = item.record,
                .timestamp = item.timestamp,
                .observed_timestamp = item.end_timestamp,
                .trace_id = item.key,
                .span_id = item.secondary,
                .severity = item.severity,
            });
        }
    };
    var sink: Sink = .{ .store = &log_store, .resources = &resources, .scopes = &scopes };
    try visitItems(.logs, fixtures.logs, &sink);

    try std.testing.expectEqual(@as(usize, 1), log_store.count);
    const view = log_store.get(log_store.newestHandle().?).?;
    try std.testing.expectEqualStrings("stock-dotnet-log", log_ingestion.findField(view.blob, .body));
    try std.testing.expectEqualStrings("Information", log_ingestion.findField(view.blob, .severity_text));
    try std.testing.expectEqualStrings("\x6d\x6f\x6e\x69\x74-smoke", scopes.get(view.descriptor.scope_id).name);
    try std.testing.expectEqualStrings("unknown_service:\x6d\x6f\x6e\x69\x74-dotnet-smoke", resources.get(view.descriptor.resource_id).service_name);
    try std.testing.expect(view.blob.len < fixtures.logs.len);
}

test "span item extracts parent span id" {
    const record = [_]u8{ 0x22, 0x08, 1, 2, 3, 4, 5, 6, 7, 8 };
    const item = spanItem(&.{}, &.{}, &.{}, &record);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, &item.parent_span_id);
}

test "metric item extracts sum temporality and monotonicity" {
    const metric = [_]u8{ 0x3a, 0x04, 0x10, 0x02, 0x18, 0x01 };
    const item = pointItem(&.{}, &.{}, &metric, &.{}, 2);
    try std.testing.expectEqual(@as(u8, 2), item.metric_temporality);
    try std.testing.expect(item.metric_monotonic);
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
