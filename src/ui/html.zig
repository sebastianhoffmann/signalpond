const std = @import("std");

pub fn writeLayoutStart(writer: *std.Io.Writer, title: []const u8, heading: []const u8, description: []const u8) !void {
    try writer.print("<!doctype html><html><head><meta charset=\"utf-8\"><title>{s}</title></head><body><nav><a href=\"/logs\">logs</a> <a href=\"/traces\">traces</a> <a href=\"/metrics\">metrics</a></nav><main><h1>{s}</h1><p>{s}</p>", .{ title, heading, description });
}

pub fn escapedByte(byte: u8) []const u8 {
    return switch (byte) {
        '&' => "&amp;",
        '<' => "&lt;",
        '>' => "&gt;",
        '"' => "&quot;",
        '\'' => "&#39;",
        else => "",
    };
}

pub fn hexDigit(nibble: u8) u8 {
    return "0123456789abcdef"[nibble & 0x0f];
}

pub fn formatByteSize(value: f64, buffer: []u8) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB" };
    var divisor: f64 = 1;
    var unit: usize = 0;
    while (unit + 1 < units.len and @abs(value) >= divisor * 1024) : (unit += 1) divisor *= 1024;

    const rendered = std.fmt.float.render(buffer, value / divisor, .{
        .mode = .decimal,
        .precision = 1,
    }) catch return "value too large";
    var end = rendered.len;
    if (std.mem.endsWith(u8, rendered, ".0")) end -= 2;
    if (end + 1 + units[unit].len > buffer.len) return "value too large";
    buffer[end] = ' ';
    @memcpy(buffer[end + 1 ..][0..units[unit].len], units[unit]);
    return buffer[0 .. end + 1 + units[unit].len];
}

pub fn copyBytes(source: []const u8, source_index: *usize, output: []u8, length: *usize) bool {
    const count = @min(source.len - source_index.*, output.len - length.*);
    @memcpy(output[length.*..][0..count], source[source_index.*..][0..count]);
    length.* += count;
    source_index.* += count;
    if (source_index.* != source.len) return false;
    source_index.* = 0;
    return true;
}

pub fn copyEscaped(source: []const u8, source_index: *usize, output: []u8, length: *usize) bool {
    while (source_index.* < source.len) {
        const escaped = escapedByte(source[source_index.*]);
        const bytes = if (escaped.len == 0) source[source_index.*..][0..1] else escaped;
        if (bytes.len > output.len - length.*) return false;
        @memcpy(output[length.*..][0..bytes.len], bytes);
        length.* += bytes.len;
        source_index.* += 1;
    }
    source_index.* = 0;
    return true;
}

pub fn copyHex(source: []const u8, source_index: *usize, output: []u8, length: *usize) bool {
    while (source_index.* < source.len) {
        if (output.len - length.* < 2) return false;
        const byte = source[source_index.*];
        output[length.*] = hexDigit(byte >> 4);
        output[length.* + 1] = hexDigit(byte);
        length.* += 2;
        source_index.* += 1;
    }
    source_index.* = 0;
    return true;
}

pub const eviction_gap_before_record = "<p data-eviction-gap>Entry evicted while this page was streaming.</p>";
