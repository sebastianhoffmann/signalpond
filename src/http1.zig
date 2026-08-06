const std = @import("std");

pub const Head = struct {
    method: std.http.Method,
    target: []const u8,
    version: std.http.Version,
    content_length: ?usize,
    keep_alive: bool,
    expect_continue: bool,
    content_type_protobuf: bool,
    content_encoding: ContentEncoding,
    has_transfer_encoding: bool,
    authorization: ?[]const u8,
    cookie: ?[]const u8,
};

pub const ContentEncoding = enum {
    identity,
    gzip,
    unsupported,
};

pub fn parseHead(input: []const u8) !Head {
    try validateLines(input);
    const parsed = try std.http.Server.Request.Head.parse(input);
    var host_count: usize = 0;
    var connection_close = false;
    var connection_keep_alive = false;
    var authorization: ?[]const u8 = null;
    var cookie: ?[]const u8 = null;
    var iterator = std.http.HeaderIterator.init(input);
    while (iterator.next()) |header| {
        if (!validHeaderName(header.name)) return error.InvalidHeaderName;
        if (!validHeaderValue(header.value)) return error.InvalidHeaderValue;
        if (std.ascii.eqlIgnoreCase(header.name, "host")) host_count += 1;
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            authorization = if (authorization == null) header.value else "";
        }
        if (std.ascii.eqlIgnoreCase(header.name, "cookie")) {
            if (cookie != null) return error.MultipleCookieHeaders;
            cookie = header.value;
        }
        if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
            var tokens = std.mem.splitScalar(u8, header.value, ',');
            while (tokens.next()) |raw| {
                const token = std.mem.trim(u8, raw, " \t");
                if (std.ascii.eqlIgnoreCase(token, "close")) connection_close = true;
                if (std.ascii.eqlIgnoreCase(token, "keep-alive")) connection_keep_alive = true;
            }
        }
    }
    if (parsed.version == .@"HTTP/1.1" and host_count != 1) return error.InvalidHost;
    if (parsed.content_length != null and parsed.transfer_encoding != .none) return error.AmbiguousBodyLength;
    const content_length: ?usize = if (parsed.content_length) |length|
        std.math.cast(usize, length) orelse return error.ContentLengthOverflow
    else
        null;
    const keep_alive = switch (parsed.version) {
        .@"HTTP/1.1" => !connection_close,
        .@"HTTP/1.0" => connection_keep_alive and !connection_close,
    };
    const expect_continue = if (parsed.expect) |expect|
        if (std.ascii.eqlIgnoreCase(expect, "100-continue")) true else return error.UnsupportedExpectation
    else
        false;
    return .{
        .method = parsed.method,
        .target = parsed.target,
        .version = parsed.version,
        .content_length = content_length,
        .keep_alive = keep_alive,
        .expect_continue = expect_continue,
        .content_type_protobuf = if (parsed.content_type) |value| isProtobufContentType(value) else false,
        .content_encoding = switch (parsed.transfer_compression) {
            .identity => .identity,
            .gzip => .gzip,
            else => .unsupported,
        },
        .has_transfer_encoding = parsed.transfer_encoding != .none,
        .authorization = authorization,
        .cookie = cookie,
    };
}

fn validateLines(input: []const u8) !void {
    if (!std.mem.endsWith(u8, input, "\r\n\r\n")) return error.InvalidLineEnding;
    for (input, 0..) |byte, i| switch (byte) {
        0 => return error.InvalidHeaderValue,
        '\n' => if (i == 0 or input[i - 1] != '\r') return error.InvalidLineEnding,
        '\r' => if (i + 1 == input.len or input[i + 1] != '\n') return error.InvalidLineEnding,
        else => {},
    };
}

fn validHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| if (!isToken(byte)) return false;
    return true;
}

fn isToken(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

fn validHeaderValue(value: []const u8) bool {
    for (value) |byte| {
        if (byte == '\t') continue;
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

fn isProtobufContentType(value: []const u8) bool {
    const semicolon = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    const media_type = std.mem.trim(u8, value[0..semicolon], " \t");
    return std.ascii.eqlIgnoreCase(media_type, "application/x-protobuf");
}

test "parses the bounded OTLP header subset" {
    const head = try parseHead(
        "POST /v1/logs HTTP/1.1\r\n" ++
            "Host: localhost:4318\r\n" ++
            "Authorization: Bearer token\r\n" ++
            "Content-Type: application/x-protobuf\r\n" ++
            "Content-Length: 8\r\n\r\n",
    );
    try std.testing.expectEqual(.POST, head.method);
    try std.testing.expectEqual(@as(?usize, 8), head.content_length);
    try std.testing.expect(head.keep_alive);
    try std.testing.expect(head.content_type_protobuf);
    try std.testing.expectEqualStrings("Bearer token", head.authorization.?);
    try std.testing.expectEqual(ContentEncoding.identity, head.content_encoding);
}

test "recognizes gzip content encoding" {
    const head = try parseHead(
        "POST /v1/logs HTTP/1.1\r\n" ++
            "Host: localhost:4318\r\n" ++
            "Content-Type: application/x-protobuf\r\n" ++
            "Content-Encoding: gzip\r\n" ++
            "Content-Length: 8\r\n\r\n",
    );
    try std.testing.expectEqual(ContentEncoding.gzip, head.content_encoding);
}

test "marks other recognized content encodings unsupported" {
    const head = try parseHead(
        "POST /v1/logs HTTP/1.1\r\n" ++
            "Host: localhost:4318\r\n" ++
            "Content-Type: application/x-protobuf\r\n" ++
            "Content-Encoding: deflate\r\n" ++
            "Content-Length: 8\r\n\r\n",
    );
    try std.testing.expectEqual(ContentEncoding.unsupported, head.content_encoding);
}

test "rejects framing ambiguity and malformed names" {
    try std.testing.expectError(error.AmbiguousBodyLength, parseHead(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
    ));
    try std.testing.expectError(error.InvalidHeaderName, parseHead(
        "GET / HTTP/1.1\r\nHost: x\r\nBad Name: x\r\n\r\n",
    ));
    try std.testing.expectError(error.InvalidHost, parseHead("GET / HTTP/1.1\r\n\r\n"));
}

test "multiple authorization headers are unusable" {
    const head = try parseHead(
        "POST /v1/logs HTTP/1.1\r\n" ++
            "Host: localhost:4318\r\n" ++
            "Authorization: Bearer one\r\n" ++
            "Authorization: Bearer two\r\n" ++
            "Content-Length: 0\r\n\r\n",
    );
    try std.testing.expectEqualStrings("", head.authorization.?);
}
