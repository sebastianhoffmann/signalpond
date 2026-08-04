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

pub const resource_heading = "</pre><h3>resource protobuf</h3><pre>";
pub const scope_heading = "</pre><h3>scope protobuf</h3><pre>";
pub const item_heading = "</pre><h3>item protobuf</h3><pre>";
pub const record_end = "</pre></article><hr>";
pub const eviction_gap_before_record = "<p data-eviction-gap>Entry evicted while this page was streaming.</p>";
pub const eviction_gap = "</pre></article><p data-eviction-gap>Entry evicted while this page was streaming.</p>";
pub const layout_end = "</main></body></html>";
