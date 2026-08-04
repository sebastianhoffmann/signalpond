const std = @import("std");

pub const Signal = enum(u8) { logs, traces, metrics };

pub const Handle = struct {
    slot: u32,
    generation: u32,
};

pub const DisplayMetadata = struct {
    timestamp: u64 = 0,
    end_timestamp: u64 = 0,
    key: [16]u8 = @splat(0),
    secondary: [8]u8 = @splat(0),
    kind: u8 = 0,
    severity: i32 = 0,
};

pub const Parts = struct {
    resource: []const u8 = &.{},
    scope: []const u8 = &.{},
    item: []const u8,
    auxiliary: []const u8 = &.{},
};

pub const DecodedParts = struct {
    resource: []const u8,
    scope: []const u8,
    item: []const u8,
    auxiliary: []const u8,
};

pub const PageView = struct {
    handle: Handle,
    sequence: u64,
    previous: ?Handle,
    metadata: DisplayMetadata,
    parts: DecodedParts,
    primary: []const u8 = &.{},
};

pub fn encodedLength(parts: Parts) !usize {
    var result: usize = 16;
    inline for (.{ parts.resource, parts.scope, parts.item, parts.auxiliary }) |part| {
        if (part.len > std.math.maxInt(u32)) return error.ItemTooLarge;
        result = std.math.add(usize, result, part.len) catch return error.ItemTooLarge;
    }
    return result;
}

pub fn writeBlob(output: []u8, parts: Parts) void {
    writeU32(output[0..4], @intCast(parts.resource.len));
    writeU32(output[4..8], @intCast(parts.scope.len));
    writeU32(output[8..12], @intCast(parts.item.len));
    writeU32(output[12..16], @intCast(parts.auxiliary.len));
    var offset: usize = 16;
    inline for (.{ parts.resource, parts.scope, parts.item, parts.auxiliary }) |part| {
        @memcpy(output[offset..][0..part.len], part);
        offset += part.len;
    }
}

pub fn decodeParts(blob: []const u8) !DecodedParts {
    if (blob.len < 16) return error.CorruptBlob;
    const resource_len = readU32(blob[0..4]);
    const scope_len = readU32(blob[4..8]);
    const item_len = readU32(blob[8..12]);
    const auxiliary_len = readU32(blob[12..16]);
    const total = 16 + @as(usize, resource_len) + scope_len + item_len + auxiliary_len;
    if (total != blob.len) return error.CorruptBlob;
    var offset: usize = 16;
    const resource = blob[offset..][0..resource_len];
    offset += resource_len;
    const scope = blob[offset..][0..scope_len];
    offset += scope_len;
    const item = blob[offset..][0..item_len];
    offset += item_len;
    return .{ .resource = resource, .scope = scope, .item = item, .auxiliary = blob[offset..][0..auxiliary_len] };
}

pub fn writeU16(output: []u8, value: u16) void {
    const little = std.mem.nativeToLittle(u16, value);
    @memcpy(output[0..2], std.mem.asBytes(&little));
}

pub fn readU16(input: []const u8) u16 {
    const ptr: *align(1) const u16 = @ptrCast(input[0..2]);
    return std.mem.littleToNative(u16, ptr.*);
}

fn writeU32(output: []u8, value: u32) void {
    const little = std.mem.nativeToLittle(u32, value);
    @memcpy(output[0..4], std.mem.asBytes(&little));
}

fn readU32(input: []const u8) u32 {
    const ptr: *align(1) const u32 = @ptrCast(input[0..4]);
    return std.mem.littleToNative(u32, ptr.*);
}
