const std = @import("std");

pub const Error = error{
    InvalidGzip,
    OutputTooLarge,
};

/// Decompresses one gzip member into caller-owned fixed storage.
pub fn decompress(input: []const u8, output: []u8) Error![]const u8 {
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

test "decompresses a gzip member into fixed storage" {
    const encoded = [_]u8{
        0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x03,
        0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00, 0x86, 0xa6, 0x10,
        0x36, 0x05, 0x00, 0x00, 0x00,
    };
    var output: [5]u8 = undefined;
    try std.testing.expectEqualStrings("hello", try decompress(&encoded, &output));
}

test "rejects truncated gzip and bounded output overflow" {
    const encoded = [_]u8{
        0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x03,
        0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00, 0x86, 0xa6, 0x10,
        0x36, 0x05, 0x00, 0x00, 0x00,
    };
    var output: [5]u8 = undefined;
    try std.testing.expectError(error.InvalidGzip, decompress(encoded[0 .. encoded.len - 1], &output));
    try std.testing.expectError(error.OutputTooLarge, decompress(&encoded, output[0..4]));

    var malformed = encoded;
    malformed[0] = 0;
    try std.testing.expectError(error.InvalidGzip, decompress(&malformed, &output));
}
