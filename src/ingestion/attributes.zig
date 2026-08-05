const std = @import("std");
const protobuf = @import("protobuf.zig");

pub const KnownKey = enum(u8) {
    service_namespace = 1,
    service_name,
    service_instance_id,
    service_version,
    deployment_environment_name,
    http_request_method,
    http_response_status_code,
    http_route,
    url_path,
    url_full,
    server_address,
    server_port,
    db_system_name,
    db_namespace,
    db_operation_name,
    db_query_text,
    error_type,
    exception_type,
    exception_message,
    exception_stacktrace,
};

pub const ValueType = enum(u8) { empty, string, boolean, integer, double, bytes, array, key_value_list };
const ValueEncoding = enum(u8) { generic, string, unsigned_16, known };

pub const KnownValue = enum(u8) {
    http_get = 1,
    http_head,
    http_post,
    http_put,
    http_delete,
    http_connect,
    http_options,
    http_trace,
    http_patch,
    db_postgresql,
    db_mysql,
    db_mariadb,
    db_microsoft_sql_server,
    db_oracle,
    db_sqlite,
    db_redis,
    db_mongodb,
};

pub const Attribute = struct {
    key: []const u8,
    value_type: ValueType,
    value: union(enum) { bytes: []const u8, unsigned_16: u16, known: KnownValue },

    pub fn valueText(self: Attribute, buffer: []u8) []const u8 {
        return switch (self.value) {
            .bytes => |bytes| bytes,
            .known => |value| knownValueName(value),
            .unsigned_16 => |value| std.fmt.bufPrint(buffer, "{d}", .{value}) catch unreachable,
        };
    }
};

pub const ResourceIdentity = struct {
    hash: [2]u64,
    namespace: []const u8,
    name: []const u8,
    instance: []const u8,
    version: []const u8,
};

pub fn encodeProtobuf(input: []const u8, sink: anytype) !struct { key: ?KnownKey, integer: ?u64 } {
    var raw_key: []const u8 = &.{};
    var raw_value: []const u8 = &.{};
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) {
            raw_key = field.value.bytes;
        },
        2 => if (field.wire() == .bytes) {
            raw_value = field.value.bytes;
        },
        else => {},
    };
    const key = knownKey(raw_key);
    if (key) |known| {
        try sink.writeByte(@intFromEnum(known));
    } else {
        try sink.writeByte(0);
        try sink.writeString(raw_key);
    }

    const selected = try selectAnyValue(raw_value);
    const value_type = valueType(selected);
    const integer: ?u64 = if (selected) |field| if (value_type == .integer) field.value.varint else null else null;
    if (key) |known| {
        if (known == .http_response_status_code and integer != null and integer.? <= std.math.maxInt(u16)) {
            try sink.writeByte(@intFromEnum(ValueEncoding.unsigned_16));
            try sink.writeU16(@intCast(integer.?));
            return .{ .key = key, .integer = integer };
        }
        if (selected) |field| if (value_type == .string) {
            if (knownValue(known, field.value.bytes)) |value| {
                try sink.writeByte(@intFromEnum(ValueEncoding.known));
                try sink.writeByte(@intFromEnum(value));
                return .{ .key = key, .integer = integer };
            }
            try sink.writeByte(@intFromEnum(ValueEncoding.string));
            try sink.writeString(field.value.bytes);
            return .{ .key = key, .integer = integer };
        };
    }

    try sink.writeByte(@intFromEnum(ValueEncoding.generic));
    try sink.writeByte(@intFromEnum(value_type));
    const start = try sink.beginLength();
    if (selected) |field| try writeValueDisplay(field, value_type, sink);
    try sink.endLength(start);
    return .{ .key = key, .integer = integer };
}

pub fn encodeAnyValueDisplay(input: []const u8, sink: anytype) !ValueType {
    const selected = try selectAnyValue(input);
    const value_type = valueType(selected);
    if (selected) |field| try writeValueDisplay(field, value_type, sink);
    return value_type;
}

pub fn protobufKnownKey(input: []const u8) !?KnownKey {
    return knownKey((try protobufAttributeParts(input)).key);
}

pub fn protobufSemanticHash(input: []const u8) ![2]u64 {
    const parts = try protobufAttributeParts(input);
    const selected = try selectAnyValue(parts.value);
    return .{
        semanticAttributeHash(0x7692_2559_2ca3_4517, parts.key, selected),
        semanticAttributeHash(0xb873_d10c_4e96_a25f, parts.key, selected),
    };
}

pub fn decode(payload: []const u8) !Attribute {
    if (payload.len < 2) return error.InvalidAttribute;
    var offset: usize = 0;
    const key_code = payload[offset];
    offset += 1;
    const key = if (key_code == 0)
        try readString(payload, &offset)
    else if (key_code <= @intFromEnum(KnownKey.exception_stacktrace))
        knownKeyName(@enumFromInt(key_code))
    else
        return error.InvalidAttribute;
    if (offset == payload.len) return error.InvalidAttribute;
    const raw_encoding = payload[offset];
    offset += 1;
    if (raw_encoding > @intFromEnum(ValueEncoding.known)) return error.InvalidAttribute;
    switch (@as(ValueEncoding, @enumFromInt(raw_encoding))) {
        .generic => {
            if (offset == payload.len) return error.InvalidAttribute;
            const raw_type = payload[offset];
            offset += 1;
            if (raw_type > @intFromEnum(ValueType.key_value_list)) return error.InvalidAttribute;
            const value = try readString(payload, &offset);
            if (offset != payload.len) return error.InvalidAttribute;
            return .{ .key = key, .value_type = @enumFromInt(raw_type), .value = .{ .bytes = value } };
        },
        .string => {
            const value = try readString(payload, &offset);
            if (offset != payload.len) return error.InvalidAttribute;
            return .{ .key = key, .value_type = .string, .value = .{ .bytes = value } };
        },
        .unsigned_16 => {
            if (payload.len - offset != 2) return error.InvalidAttribute;
            return .{ .key = key, .value_type = .integer, .value = .{ .unsigned_16 = readU16(payload[offset..][0..2]) } };
        },
        .known => {
            if (payload.len - offset != 1 or payload[offset] == 0 or payload[offset] > @intFromEnum(KnownValue.db_mongodb)) return error.InvalidAttribute;
            return .{ .key = key, .value_type = .string, .value = .{ .known = @enumFromInt(payload[offset]) } };
        },
    }
}

pub fn resourceIdentity(input: []const u8) !ResourceIdentity {
    var namespace: []const u8 = &.{};
    var name: []const u8 = &.{};
    var instance: []const u8 = &.{};
    var version: []const u8 = &.{};
    var sum: u64 = 0;
    var xor: u64 = 0;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| {
        if (field.number != 1 or field.wire() != .bytes) continue;
        const parts = try protobufAttributeParts(field.value.bytes);
        const selected = try selectAnyValue(parts.value);
        if (selected) |value| if (value.number == 1 and value.wire() == .bytes) {
            if (knownKey(parts.key)) |key| switch (key) {
                .service_namespace => namespace = value.value.bytes,
                .service_name => name = value.value.bytes,
                .service_instance_id => instance = value.value.bytes,
                .service_version => version = value.value.bytes,
                else => {},
            };
        };
        const attribute_hash = semanticAttributeHash(0x7692_2559_2ca3_4517, parts.key, selected);
        sum +%= attribute_hash;
        xor ^= std.math.rotl(u64, attribute_hash, @as(u6, @intCast(attribute_hash & 63)));
    }
    if (instance.len == 0) return .{ .hash = .{ sum, xor }, .namespace = namespace, .name = name, .instance = instance, .version = version };
    var first = std.hash.Wyhash.init(0x18a4_1f3d_8c72_b095);
    first.update(namespace);
    first.update(&.{0});
    first.update(name);
    first.update(&.{0});
    first.update(instance);
    var second = std.hash.Wyhash.init(0xc703_7ed1_a0b4_28db);
    second.update(namespace);
    second.update(&.{0});
    second.update(name);
    second.update(&.{0});
    second.update(instance);
    return .{ .hash = .{ first.final(), second.final() }, .namespace = namespace, .name = name, .instance = instance, .version = version };
}

const ProtobufAttributeParts = struct { key: []const u8, value: []const u8 };

fn protobufAttributeParts(input: []const u8) !ProtobufAttributeParts {
    var result: ProtobufAttributeParts = .{ .key = &.{}, .value = &.{} };
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) {
            result.key = field.value.bytes;
        },
        2 => if (field.wire() == .bytes) {
            result.value = field.value.bytes;
        },
        else => {},
    };
    return result;
}

fn semanticAttributeHash(seed: u64, key: []const u8, selected: ?protobuf.Field) u64 {
    var hash = std.hash.Wyhash.init(seed);
    if (knownKey(key)) |known| hash.update(&.{@intFromEnum(known)}) else hash.update(key);
    if (selected) |field| {
        hash.update(&.{@intCast(field.number)});
        switch (field.value) {
            .varint => |value| hash.update(std.mem.asBytes(&value)),
            .fixed64 => |value| hash.update(std.mem.asBytes(&value)),
            .bytes => |value| hash.update(value),
            .fixed32 => |value| hash.update(std.mem.asBytes(&value)),
            else => {},
        }
    }
    return hash.final();
}

pub fn knownKey(raw: []const u8) ?KnownKey {
    const Entry = struct { []const u8, KnownKey };
    const entries = [_]Entry{
        .{ "service.namespace", .service_namespace },                     .{ "service.name", .service_name },               .{ "service.instance.id", .service_instance_id },   .{ "service.version", .service_version },
        .{ "deployment.environment.name", .deployment_environment_name }, .{ "http.request.method", .http_request_method }, .{ "http.method", .http_request_method },           .{ "http.response.status_code", .http_response_status_code },
        .{ "http.status_code", .http_response_status_code },              .{ "http.route", .http_route },                   .{ "url.path", .url_path },                         .{ "http.target", .url_path },
        .{ "url.full", .url_full },                                       .{ "http.url", .url_full },                       .{ "server.address", .server_address },             .{ "server.port", .server_port },
        .{ "db.system.name", .db_system_name },                           .{ "db.system", .db_system_name },                .{ "db.namespace", .db_namespace },                 .{ "db.name", .db_namespace },
        .{ "db.operation.name", .db_operation_name },                     .{ "db.query.text", .db_query_text },             .{ "db.statement", .db_query_text },                .{ "error.type", .error_type },
        .{ "exception.type", .exception_type },                           .{ "exception.message", .exception_message },     .{ "exception.stacktrace", .exception_stacktrace },
    };
    inline for (entries) |entry| if (std.mem.eql(u8, raw, entry[0])) return entry[1];
    return null;
}

pub fn knownKeyName(key: KnownKey) []const u8 {
    return switch (key) {
        .service_namespace => "service.namespace",
        .service_name => "service.name",
        .service_instance_id => "service.instance.id",
        .service_version => "service.version",
        .deployment_environment_name => "deployment.environment.name",
        .http_request_method => "http.request.method",
        .http_response_status_code => "http.response.status_code",
        .http_route => "http.route",
        .url_path => "url.path",
        .url_full => "url.full",
        .server_address => "server.address",
        .server_port => "server.port",
        .db_system_name => "db.system.name",
        .db_namespace => "db.namespace",
        .db_operation_name => "db.operation.name",
        .db_query_text => "db.query.text",
        .error_type => "error.type",
        .exception_type => "exception.type",
        .exception_message => "exception.message",
        .exception_stacktrace => "exception.stacktrace",
    };
}

fn knownValue(key: KnownKey, raw: []const u8) ?KnownValue {
    if (key == .http_request_method) {
        inline for (.{ .{ "GET", KnownValue.http_get }, .{ "HEAD", .http_head }, .{ "POST", .http_post }, .{ "PUT", .http_put }, .{ "DELETE", .http_delete }, .{ "CONNECT", .http_connect }, .{ "OPTIONS", .http_options }, .{ "TRACE", .http_trace }, .{ "PATCH", .http_patch } }) |entry|
            if (std.mem.eql(u8, raw, entry[0])) return entry[1];
    }
    if (key == .db_system_name) {
        inline for (.{ .{ "postgresql", KnownValue.db_postgresql }, .{ "mysql", .db_mysql }, .{ "mariadb", .db_mariadb }, .{ "microsoft.sql_server", .db_microsoft_sql_server }, .{ "oracle.db", .db_oracle }, .{ "sqlite", .db_sqlite }, .{ "redis", .db_redis }, .{ "mongodb", .db_mongodb } }) |entry|
            if (std.mem.eql(u8, raw, entry[0])) return entry[1];
    }
    return null;
}

pub fn knownValueName(value: KnownValue) []const u8 {
    return switch (value) {
        .http_get => "GET",
        .http_head => "HEAD",
        .http_post => "POST",
        .http_put => "PUT",
        .http_delete => "DELETE",
        .http_connect => "CONNECT",
        .http_options => "OPTIONS",
        .http_trace => "TRACE",
        .http_patch => "PATCH",
        .db_postgresql => "postgresql",
        .db_mysql => "mysql",
        .db_mariadb => "mariadb",
        .db_microsoft_sql_server => "microsoft.sql_server",
        .db_oracle => "oracle.db",
        .db_sqlite => "sqlite",
        .db_redis => "redis",
        .db_mongodb => "mongodb",
    };
}

fn valueType(field: ?protobuf.Field) ValueType {
    return if (field) |value| switch (value.number) {
        1 => .string,
        2 => .boolean,
        3 => .integer,
        4 => .double,
        5 => .array,
        6 => .key_value_list,
        7 => .bytes,
        else => .empty,
    } else .empty;
}

fn selectAnyValue(input: []const u8) !?protobuf.Field {
    var selected: ?protobuf.Field = null;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| selected = field;
    return selected;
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

fn writeArray(input: []const u8, sink: anytype) anyerror!void {
    try sink.write("[");
    var first = true;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| {
        if (field.number != 1 or field.wire() != .bytes) continue;
        if (!first) try sink.write(", ");
        first = false;
        if (try selectAnyValue(field.value.bytes)) |nested| try writeValueDisplay(nested, valueType(nested), sink);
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
        const parts = try protobufAttributeParts(field.value.bytes);
        try sink.write(parts.key);
        try sink.write(": ");
        if (try selectAnyValue(parts.value)) |nested| try writeValueDisplay(nested, valueType(nested), sink);
    }
    try sink.write("}");
}

fn readString(bytes: []const u8, offset: *usize) ![]const u8 {
    if (bytes.len - offset.* < 4) return error.InvalidAttribute;
    const length: usize = @intCast(readU32(bytes[offset.*..][0..4]));
    offset.* += 4;
    if (length > bytes.len - offset.*) return error.InvalidAttribute;
    const result = bytes[offset.*..][0..length];
    offset.* += length;
    return result;
}
fn readU16(bytes: *const [2]u8) u16 {
    return std.mem.littleToNative(u16, @as(*align(1) const u16, @ptrCast(bytes)).*);
}
fn readU32(bytes: *const [4]u8) u32 {
    return std.mem.littleToNative(u32, @as(*align(1) const u32, @ptrCast(bytes)).*);
}
