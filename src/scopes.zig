const std = @import("std");
const html = @import("html.zig");
const normalized = @import("normalized_span.zig");
const protobuf = @import("protobuf.zig");
const templates = @import("templates.zig");

pub const data_capacity = 1024 * 1024;
pub const descriptor_capacity = 255;

const Descriptor = struct {
    identity: [2]u64 = .{ 0, 0 },
    offset: u32 = 0,
    length: u32 = 0,
    last_seen: u64 = 0,
    occupied: bool = false,
};

pub const View = struct {
    name: []const u8,
    version: []const u8,
    schema_url: []const u8,
    blob: []const u8,
};

pub fn memoryCapacity() usize {
    var size = std.mem.alignForward(usize, 0, @alignOf(Descriptor));
    size += descriptor_capacity * @sizeOf(Descriptor);
    size += data_capacity;
    return size;
}

pub const Registry = struct {
    descriptors: []Descriptor,
    data: []u8,
    used: usize = 0,
    touch_sequence: u64 = 0,
    evictions: u64 = 0,
    rejected: u64 = 0,

    pub fn init(memory: []u8) !Registry {
        if (memory.len != memoryCapacity()) return error.InvalidScopeMemory;
        var fba = std.heap.FixedBufferAllocator.init(memory);
        const descriptors = try fba.allocator().alloc(Descriptor, descriptor_capacity);
        @memset(descriptors, .{});
        const data = try fba.allocator().alloc(u8, data_capacity);
        std.debug.assert(fba.end_index == memory.len);
        return .{ .descriptors = descriptors, .data = data };
    }

    pub fn resolve(self: *Registry, protobuf_scope: []const u8, schema_url: []const u8) !u8 {
        const scope_identity = try identity(protobuf_scope, schema_url);
        if (scope_identity.empty) return 0;
        for (self.descriptors, 1..) |*descriptor, id| {
            if (descriptor.occupied and descriptor.identity[0] == scope_identity.hash[0] and descriptor.identity[1] == scope_identity.hash[1]) {
                descriptor.last_seen = self.touch();
                return @intCast(id);
            }
        }

        var counter: CountingWriter = .{};
        try normalized.encodeScope(protobuf_scope, schema_url, &counter);
        if (counter.length > self.data.len) {
            self.rejected +|= 1;
            return 0;
        }

        var target: usize = 0;
        for (self.descriptors, 1..) |descriptor, id| if (!descriptor.occupied) {
            target = id;
            break;
        };
        if (target == 0) target = self.leastRecentlyUsed();
        if (self.descriptorAt(target).occupied) {
            self.descriptorAt(target).occupied = false;
            self.evictions +|= 1;
        }
        while (self.liveBytes() + counter.length > self.data.len) {
            const victim = self.leastRecentlyUsed();
            if (victim == 0) break;
            self.descriptorAt(victim).occupied = false;
            self.evictions +|= 1;
        }
        self.compact();

        var writer: SliceWriter = .{ .bytes = self.data[self.used..][0..counter.length] };
        try normalized.encodeScope(protobuf_scope, schema_url, &writer);
        std.debug.assert(writer.length == counter.length);
        self.descriptorAt(target).* = .{
            .identity = scope_identity.hash,
            .offset = @intCast(self.used),
            .length = @intCast(counter.length),
            .last_seen = self.touch(),
            .occupied = true,
        };
        self.used += counter.length;
        return @intCast(target);
    }

    pub fn get(self: *const Registry, id: u8) View {
        if (id == 0) return empty_view;
        const index: usize = id - 1;
        if (index >= self.descriptors.len or !self.descriptors[index].occupied) return empty_view;
        const descriptor = self.descriptors[index];
        const blob = self.data[descriptor.offset..][0..descriptor.length];
        return .{
            .name = normalized.findField(blob, .scope_name),
            .version = normalized.findField(blob, .scope_version),
            .schema_url = normalized.findField(blob, .scope_schema_url),
            .blob = blob,
        };
    }

    pub fn contains(self: *const Registry, id: u8) bool {
        if (id == 0) return false;
        const index: usize = id - 1;
        return index < self.descriptors.len and self.descriptors[index].occupied;
    }

    pub fn count(self: *const Registry) usize {
        var result: usize = 0;
        for (self.descriptors) |descriptor| if (descriptor.occupied) {
            result += 1;
        };
        return result;
    }

    fn descriptorAt(self: *Registry, id: usize) *Descriptor {
        std.debug.assert(id > 0 and id <= self.descriptors.len);
        return &self.descriptors[id - 1];
    }

    fn touch(self: *Registry) u64 {
        self.touch_sequence +%= 1;
        if (self.touch_sequence == 0) self.touch_sequence = 1;
        return self.touch_sequence;
    }

    fn leastRecentlyUsed(self: *const Registry) usize {
        var result: usize = 0;
        var oldest: u64 = std.math.maxInt(u64);
        for (self.descriptors, 1..) |descriptor, id| if (descriptor.occupied and descriptor.last_seen < oldest) {
            result = id;
            oldest = descriptor.last_seen;
        };
        return result;
    }

    fn liveBytes(self: *const Registry) usize {
        var result: usize = 0;
        for (self.descriptors) |descriptor| if (descriptor.occupied) {
            result += descriptor.length;
        };
        return result;
    }

    fn compact(self: *Registry) void {
        var destination: usize = 0;
        var after_offset: usize = 0;
        while (true) {
            var next: ?usize = null;
            var next_offset: usize = std.math.maxInt(usize);
            for (self.descriptors, 1..) |descriptor, id| {
                if (!descriptor.occupied or descriptor.offset < after_offset) continue;
                if (descriptor.offset < next_offset) {
                    next = id;
                    next_offset = descriptor.offset;
                }
            }
            const current = self.descriptorAt(next orelse break);
            const old_end = @as(usize, current.offset) + current.length;
            std.mem.copyForwards(u8, self.data[destination..][0..current.length], self.data[current.offset..][0..current.length]);
            current.offset = @intCast(destination);
            destination += current.length;
            after_offset = old_end;
        }
        self.used = destination;
    }
};

const Identity = struct { hash: [2]u64, empty: bool };

fn identity(input: []const u8, schema_url: []const u8) !Identity {
    var name: []const u8 = &.{};
    var version: []const u8 = &.{};
    var attribute_sum: [2]u64 = @splat(0);
    var has_attribute = false;
    var reader = protobuf.Reader.init(input);
    while (try reader.next()) |field| switch (field.number) {
        1 => if (field.wire() == .bytes) {
            name = field.value.bytes;
        },
        2 => if (field.wire() == .bytes) {
            version = field.value.bytes;
        },
        3 => if (field.wire() == .bytes) {
            const hash = try normalized.attributes.protobufSemanticHash(field.value.bytes);
            attribute_sum[0] +%= hash[0];
            attribute_sum[1] +%= hash[1];
            has_attribute = true;
        },
        else => {},
    };
    if (name.len == 0 and version.len == 0 and schema_url.len == 0 and !has_attribute)
        return .{ .hash = .{ 0, 0 }, .empty = true };
    var first = std.hash.Wyhash.init(0x43c1_9e7a_65d2_b08f);
    var second = std.hash.Wyhash.init(0xa682_34fd_917c_5be0);
    updateIdentityPart(&first, 1, name);
    updateIdentityPart(&first, 2, version);
    updateIdentityPart(&first, 3, schema_url);
    updateIdentityPart(&second, 1, name);
    updateIdentityPart(&second, 2, version);
    updateIdentityPart(&second, 3, schema_url);
    for (attribute_sum) |value| {
        const little = std.mem.nativeToLittle(u64, value);
        first.update(std.mem.asBytes(&little));
        second.update(std.mem.asBytes(&little));
    }
    return .{ .hash = .{ first.final(), second.final() }, .empty = false };
}

fn updateIdentityPart(hash: *std.hash.Wyhash, tag: u8, value: []const u8) void {
    const length = std.mem.nativeToLittle(u64, value.len);
    hash.update(&.{tag});
    hash.update(std.mem.asBytes(&length));
    hash.update(value);
}

const AttributePhase = enum { seek, row_start, key, middle, value, row_end, done };

pub const RenderState = struct {
    scope_id: u8,
    part: usize = 0,
    source_index: usize = 0,
    attribute_phase: AttributePhase = .seek,
    attribute_offset: usize = 0,
    attribute_current: usize = 0,
};

pub fn beginDetail(scope_id: u8) RenderState {
    return .{ .scope_id = scope_id };
}

pub fn renderDetail(registry: *const Registry, assets: *templates.Assets, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
    try assets.ensureScopeDetail();
    const scope = registry.get(state.scope_id);
    var length: usize = 0;
    while (state.part < assets.scope_detail.parts.len and length < output.len) {
        const complete = switch (assets.scope_detail.parts[state.part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, &length),
            .scope_id => copyDecimal(state.scope_id, &state.source_index, output, &length),
            .scope_name => html.copyEscaped(scope.name, &state.source_index, output, &length),
            .scope_version => html.copyEscaped(scope.version, &state.source_index, output, &length),
            .schema_url => html.copyEscaped(scope.schema_url, &state.source_index, output, &length),
            .attribute_bag => try renderAttributeBag(scope.blob, state, output, &length),
        };
        if (!complete) break;
        state.part += 1;
        state.source_index = 0;
    }
    return .{ .length = length, .done = state.part == assets.scope_detail.parts.len };
}

fn renderAttributeBag(blob: []const u8, state: *RenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.attribute_phase) {
        .seek => {
            var iterator: normalized.Iterator = .{ .bytes = blob, .offset = state.attribute_offset };
            while (try iterator.next()) |field| {
                const current = state.attribute_offset;
                state.attribute_offset = iterator.offset;
                if (field.tag != .scope_attribute) continue;
                state.attribute_current = current;
                state.attribute_phase = .row_start;
                break;
            } else state.attribute_phase = .done;
        },
        .row_start => {
            if (!html.copyBytes("<div class=\"grid grid-cols-[minmax(12rem,1fr)_minmax(16rem,2fr)] gap-4 px-3 py-2 text-sm\"><code class=\"break-all text-slate-300\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .key;
        },
        .key => {
            const attribute = try normalized.decodeAttribute((try fieldAt(blob, state.attribute_current)).payload);
            if (!html.copyEscaped(attribute.key, &state.source_index, output, length)) return false;
            state.attribute_phase = .middle;
        },
        .middle => {
            if (!html.copyBytes("</code><div class=\"min-w-0 whitespace-pre-wrap break-words font-mono text-slate-200\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .value;
        },
        .value => {
            const attribute = try normalized.decodeAttribute((try fieldAt(blob, state.attribute_current)).payload);
            var buffer: [32]u8 = undefined;
            if (!html.copyEscaped(attribute.valueText(&buffer), &state.source_index, output, length)) return false;
            state.attribute_phase = .row_end;
        },
        .row_end => {
            if (!html.copyBytes("</div></div>", &state.source_index, output, length)) return false;
            state.attribute_phase = .seek;
        },
        .done => return true,
    };
    return false;
}

fn fieldAt(blob: []const u8, offset: usize) !normalized.Field {
    var iterator: normalized.Iterator = .{ .bytes = blob, .offset = offset };
    return (try iterator.next()) orelse error.InvalidNormalizedScope;
}

fn copyDecimal(value: u8, source_index: *usize, output: []u8, length: *usize) bool {
    var buffer: [3]u8 = undefined;
    const bytes = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;
    return html.copyBytes(bytes, source_index, output, length);
}

const empty_view: View = .{ .name = "", .version = "", .schema_url = "", .blob = "" };

const CountingWriter = struct {
    length: usize = 0,
    pub fn write(self: *CountingWriter, bytes: []const u8) !void {
        self.length += bytes.len;
    }
    pub fn writeByte(self: *CountingWriter, _: u8) !void {
        self.length += 1;
    }
    pub fn writeU16(self: *CountingWriter, _: u16) !void {
        self.length += 2;
    }
    pub fn writeU32(self: *CountingWriter, _: u32) !void {
        self.length += 4;
    }
    pub fn writeU64(self: *CountingWriter, _: u64) !void {
        self.length += 8;
    }
    pub fn writeString(self: *CountingWriter, value: []const u8) !void {
        self.length += 4 + value.len;
    }
    pub fn beginLength(self: *CountingWriter) !usize {
        self.length += 4;
        return self.length;
    }
    pub fn endLength(_: *CountingWriter, _: usize) !void {}
    pub fn beginField(self: *CountingWriter, _: normalized.Tag) !usize {
        self.length += 1;
        return self.beginLength();
    }
    pub fn endField(_: *CountingWriter, _: usize) !void {}
    pub fn printInt(self: *CountingWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        self.length += (std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable).len;
    }
    pub fn printFloat(self: *CountingWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        self.length += (std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable).len;
    }
    pub fn writeHex(self: *CountingWriter, bytes: []const u8) !void {
        self.length += bytes.len * 2;
    }
};

const SliceWriter = struct {
    bytes: []u8,
    length: usize = 0,
    pub fn write(self: *SliceWriter, input: []const u8) !void {
        if (input.len > self.bytes.len - self.length) return error.ItemTooLarge;
        @memcpy(self.bytes[self.length..][0..input.len], input);
        self.length += input.len;
    }
    pub fn writeByte(self: *SliceWriter, value: u8) !void {
        try self.write(&.{value});
    }
    pub fn writeU16(self: *SliceWriter, value: u16) !void {
        const little = std.mem.nativeToLittle(u16, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeU32(self: *SliceWriter, value: u32) !void {
        const little = std.mem.nativeToLittle(u32, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeU64(self: *SliceWriter, value: u64) !void {
        const little = std.mem.nativeToLittle(u64, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeString(self: *SliceWriter, value: []const u8) !void {
        if (value.len > std.math.maxInt(u32)) return error.ItemTooLarge;
        try self.writeU32(@intCast(value.len));
        try self.write(value);
    }
    pub fn beginLength(self: *SliceWriter) !usize {
        try self.writeU32(0);
        return self.length;
    }
    pub fn endLength(self: *SliceWriter, start: usize) !void {
        const little = std.mem.nativeToLittle(u32, @as(u32, @intCast(self.length - start)));
        @memcpy(self.bytes[start - 4 ..][0..4], std.mem.asBytes(&little));
    }
    pub fn beginField(self: *SliceWriter, tag: normalized.Tag) !usize {
        try self.writeByte(@intFromEnum(tag));
        return self.beginLength();
    }
    pub fn endField(self: *SliceWriter, start: usize) !void {
        try self.endLength(start);
    }
    pub fn printInt(self: *SliceWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }
    pub fn printFloat(self: *SliceWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }
    pub fn writeHex(self: *SliceWriter, bytes: []const u8) !void {
        for (bytes) |byte| try self.write(&.{ hexDigit(byte >> 4), hexDigit(byte) });
    }
};

fn hexDigit(value: u8) u8 {
    return "0123456789abcdef"[value & 0xf];
}

test "registry deduplicates semantic scope identity" {
    const memory = try std.testing.allocator.alloc(u8, memoryCapacity());
    defer std.testing.allocator.free(memory);
    var registry = try Registry.init(memory);
    const scope = "\x0a\x0bmonit-smoke\x12\x05" ++ "1.2.3";
    const first = try registry.resolve(scope, "https://opentelemetry.io/schemas/1.40.0");
    const second = try registry.resolve(scope, "https://opentelemetry.io/schemas/1.40.0");
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqualStrings("monit-smoke", registry.get(first).name);
    try std.testing.expectEqualStrings("1.2.3", registry.get(first).version);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), registry.data.len);
}

test "scope detail streams identity and normalized attributes" {
    const memory = try std.testing.allocator.alloc(u8, memoryCapacity());
    defer std.testing.allocator.free(memory);
    var registry = try Registry.init(memory);
    const id = try registry.resolve("\x0a\x05meter\x1a\x10\x0a\x0ascope.flag\x12\x02\x10\x01", "schema.example/v1");
    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var state = beginDetail(id);
    var complete: [8192]u8 = undefined;
    var complete_length: usize = 0;
    var chunk: [97]u8 = undefined;
    while (true) {
        const result = try renderDetail(&registry, &assets, &state, &chunk);
        @memcpy(complete[complete_length..][0..result.length], chunk[0..result.length]);
        complete_length += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_length];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "id=\"scope-dialog\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "meter") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "scope.flag") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "schema.example/v1") != null);
}
