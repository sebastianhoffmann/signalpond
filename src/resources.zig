const std = @import("std");
const html = @import("html.zig");
const normalized = @import("normalized_span.zig");
const templates = @import("templates.zig");

pub const attribute_capacity = 2 * 1024 * 1024;
pub const descriptor_capacity = 255;
const service_capacity = 15;

const ServiceEntry = struct {
    namespace: [128]u8 = @splat(0),
    name: [128]u8 = @splat(0),
    namespace_length: u8 = 0,
    name_length: u8 = 0,
    occupied: bool = false,
};

const Descriptor = struct {
    identity: [2]u64 = .{ 0, 0 },
    offset: u32 = 0,
    length: u32 = 0,
    last_seen: u64 = 0,
    instance_length: u16 = 0,
    version_length: u16 = 0,
    service_id: u8 = 0,
    occupied: bool = false,
};

pub const View = struct {
    attributes: []const u8,
    service_namespace: []const u8,
    service_name: []const u8,
    service_instance: []const u8,
    service_version: []const u8,
};

pub fn memoryCapacity() usize {
    var size: usize = 0;
    size = std.mem.alignForward(usize, size, @alignOf(ServiceEntry));
    size += service_capacity * @sizeOf(ServiceEntry);
    size = std.mem.alignForward(usize, size, @alignOf(Descriptor));
    size += descriptor_capacity * @sizeOf(Descriptor);
    size += attribute_capacity;
    return size;
}

pub const Registry = struct {
    services: []ServiceEntry,
    descriptors: []Descriptor,
    attributes: []u8,
    used: usize = 0,
    touch_sequence: u64 = 0,
    evictions: u64 = 0,
    rejected: u64 = 0,

    pub fn init(memory: []u8) !Registry {
        if (memory.len != memoryCapacity()) return error.InvalidResourceMemory;
        var fba = std.heap.FixedBufferAllocator.init(memory);
        const allocator = fba.allocator();
        const services = try allocator.alloc(ServiceEntry, service_capacity);
        @memset(services, .{});
        const descriptors = try allocator.alloc(Descriptor, descriptor_capacity);
        @memset(descriptors, .{});
        const attributes = try allocator.alloc(u8, attribute_capacity);
        std.debug.assert(fba.end_index == memory.len);
        return .{ .services = services, .descriptors = descriptors, .attributes = attributes };
    }

    pub fn resolve(self: *Registry, protobuf_resource: []const u8) !u8 {
        if (protobuf_resource.len == 0) return 0;
        const identity = try normalized.attributes.resourceIdentity(protobuf_resource);
        for (self.descriptors, 1..) |*descriptor, id| {
            if (descriptor.occupied and descriptor.identity[0] == identity.hash[0] and descriptor.identity[1] == identity.hash[1]) {
                descriptor.last_seen = self.touch();
                return @intCast(id);
            }
        }

        var counter: CountingWriter = .{};
        try normalized.encodeResource(protobuf_resource, &counter);
        const record_length = counter.length + identity.instance.len + identity.version.len;
        if (identity.instance.len > std.math.maxInt(u16) or identity.version.len > std.math.maxInt(u16) or record_length > self.attributes.len) {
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
        while (self.liveBytes() + record_length > self.attributes.len) {
            const victim = self.leastRecentlyUsed();
            if (victim == 0) break;
            self.descriptorAt(victim).occupied = false;
            self.evictions +|= 1;
        }
        self.compact();

        const offset = self.used;
        @memcpy(self.attributes[offset..][0..identity.instance.len], identity.instance);
        @memcpy(self.attributes[offset + identity.instance.len ..][0..identity.version.len], identity.version);
        var writer: SliceWriter = .{ .bytes = self.attributes[offset + identity.instance.len + identity.version.len ..][0..counter.length] };
        try normalized.encodeResource(protobuf_resource, &writer);
        std.debug.assert(writer.length == counter.length);
        self.descriptorAt(target).* = .{
            .identity = identity.hash,
            .offset = @intCast(offset),
            .length = @intCast(counter.length),
            .instance_length = @intCast(identity.instance.len),
            .version_length = @intCast(identity.version.len),
            .service_id = self.resolveService(identity.namespace, identity.name),
            .last_seen = self.touch(),
            .occupied = true,
        };
        self.used += record_length;
        return @intCast(target);
    }

    pub fn get(self: *const Registry, id: u8) View {
        if (id == 0) return empty_view;
        const index: usize = id - 1;
        if (index >= self.descriptors.len or !self.descriptors[index].occupied) return empty_view;
        const descriptor = self.descriptors[index];
        const service_data = self.service(descriptor.service_id);
        return .{
            .attributes = self.attributes[descriptor.offset + descriptor.instance_length + descriptor.version_length ..][0..descriptor.length],
            .service_namespace = service_data.namespace,
            .service_name = service_data.name,
            .service_instance = self.attributes[descriptor.offset..][0..descriptor.instance_length],
            .service_version = self.attributes[descriptor.offset + descriptor.instance_length ..][0..descriptor.version_length],
        };
    }

    pub fn count(self: *const Registry) usize {
        var result: usize = 0;
        for (self.descriptors) |descriptor| if (descriptor.occupied) {
            result += 1;
        };
        return result;
    }

    pub fn contains(self: *const Registry, id: u8) bool {
        if (id == 0) return false;
        const index: usize = id - 1;
        return index < self.descriptors.len and self.descriptors[index].occupied;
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
            result += descriptor.length + descriptor.instance_length + descriptor.version_length;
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
            const id = next orelse break;
            const current = self.descriptorAt(id);
            const record_length = @as(usize, current.length) + current.instance_length + current.version_length;
            const old_end = @as(usize, current.offset) + record_length;
            std.mem.copyForwards(u8, self.attributes[destination..][0..record_length], self.attributes[current.offset..][0..record_length]);
            current.offset = @intCast(destination);
            destination += record_length;
            after_offset = old_end;
        }
        self.used = destination;
    }

    fn resolveService(self: *Registry, namespace: []const u8, name: []const u8) u8 {
        if (namespace.len > 128 or name.len > 128 or (namespace.len == 0 and name.len == 0)) return 0;
        var vacant: usize = 0;
        for (self.services, 1..) |*entry, id| {
            if (!entry.occupied) {
                if (vacant == 0) vacant = id;
                continue;
            }
            if (std.mem.eql(u8, entry.namespace[0..entry.namespace_length], namespace) and std.mem.eql(u8, entry.name[0..entry.name_length], name)) return @intCast(id);
        }
        if (vacant == 0) return 0;
        const entry = &self.services[vacant - 1];
        @memcpy(entry.namespace[0..namespace.len], namespace);
        @memcpy(entry.name[0..name.len], name);
        entry.namespace_length = @intCast(namespace.len);
        entry.name_length = @intCast(name.len);
        entry.occupied = true;
        return @intCast(vacant);
    }

    fn service(self: *const Registry, id: u8) struct { namespace: []const u8, name: []const u8 } {
        if (id == 0) return .{ .namespace = "", .name = "" };
        const index: usize = id - 1;
        if (index >= self.services.len or !self.services[index].occupied) return .{ .namespace = "", .name = "" };
        const entry = &self.services[index];
        return .{ .namespace = entry.namespace[0..entry.namespace_length], .name = entry.name[0..entry.name_length] };
    }
};

const AttributePhase = enum { seek, row_start, key, middle, value, row_end, done };

pub const RenderState = struct {
    resource_id: u8,
    part: usize = 0,
    source_index: usize = 0,
    attribute_phase: AttributePhase = .seek,
    attribute_offset: usize = 0,
    attribute_current: usize = 0,
};

pub fn beginDetail(resource_id: u8) RenderState {
    return .{ .resource_id = resource_id };
}

pub fn renderDetail(registry: *const Registry, assets: *templates.Assets, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
    try assets.ensureResourceDetail();
    const resource = registry.get(state.resource_id);
    var length: usize = 0;
    while (state.part < assets.resource_detail.parts.len and length < output.len) {
        const complete = switch (assets.resource_detail.parts[state.part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, &length),
            .resource_id => copyDecimal(state.resource_id, &state.source_index, output, &length),
            .service_namespace => html.copyEscaped(resource.service_namespace, &state.source_index, output, &length),
            .service_name => html.copyEscaped(resource.service_name, &state.source_index, output, &length),
            .service_instance => html.copyEscaped(resource.service_instance, &state.source_index, output, &length),
            .service_version => html.copyEscaped(resource.service_version, &state.source_index, output, &length),
            .attribute_bag => try renderAttributeBag(resource.attributes, state, output, &length),
        };
        if (!complete) break;
        state.part += 1;
        state.source_index = 0;
    }
    return .{ .length = length, .done = state.part == assets.resource_detail.parts.len };
}

fn renderAttributeBag(blob: []const u8, state: *RenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.attribute_phase) {
        .seek => {
            var iterator: normalized.Iterator = .{ .bytes = blob, .offset = state.attribute_offset };
            while (try iterator.next()) |field| {
                const current = state.attribute_offset;
                state.attribute_offset = iterator.offset;
                if (field.tag != .resource_attribute) continue;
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
    return (try iterator.next()) orelse error.InvalidNormalizedResource;
}

fn copyDecimal(value: u8, source_index: *usize, output: []u8, length: *usize) bool {
    var buffer: [3]u8 = undefined;
    const bytes = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;
    return html.copyBytes(bytes, source_index, output, length);
}

const empty_view: View = .{ .attributes = "", .service_namespace = "", .service_name = "", .service_instance = "", .service_version = "" };

const CountingWriter = struct {
    length: usize = 0,
    pub fn write(self: *CountingWriter, bytes: []const u8) !void {
        self.length += bytes.len;
    }
    pub fn writeByte(self: *CountingWriter, value: u8) !void {
        _ = value;
        self.length += 1;
    }
    pub fn writeU16(self: *CountingWriter, value: u16) !void {
        _ = value;
        self.length += 2;
    }
    pub fn writeU32(self: *CountingWriter, value: u32) !void {
        _ = value;
        self.length += 4;
    }
    pub fn writeU64(self: *CountingWriter, value: u64) !void {
        _ = value;
        self.length += 8;
    }
    pub fn writeString(self: *CountingWriter, value: []const u8) !void {
        self.length += 4 + value.len;
    }
    pub fn beginLength(self: *CountingWriter) !usize {
        self.length += 4;
        return self.length;
    }
    pub fn endLength(self: *CountingWriter, start: usize) !void {
        _ = self;
        _ = start;
    }
    pub fn beginField(self: *CountingWriter, tag: normalized.Tag) !usize {
        _ = tag;
        self.length += 1;
        return self.beginLength();
    }
    pub fn endField(self: *CountingWriter, start: usize) !void {
        _ = self;
        _ = start;
    }
    pub fn writeTaggedBytes(self: *CountingWriter, tag: u8, bytes: []const u8) !void {
        _ = tag;
        self.length += 5 + bytes.len;
    }
    pub fn writeTaggedU64(self: *CountingWriter, tag: u8, value: u64) !void {
        _ = tag;
        _ = value;
        self.length += 9;
    }
    pub fn writeTaggedU32(self: *CountingWriter, tag: u8, value: u32) !void {
        _ = tag;
        _ = value;
        self.length += 5;
    }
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
    pub fn write(self: *SliceWriter, bytes: []const u8) !void {
        if (bytes.len > self.bytes.len - self.length) return error.ItemTooLarge;
        @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
        self.length += bytes.len;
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
        const length = self.length - start;
        if (length > std.math.maxInt(u32)) return error.ItemTooLarge;
        const little = std.mem.nativeToLittle(u32, @as(u32, @intCast(length)));
        @memcpy(self.bytes[start - 4 ..][0..4], std.mem.asBytes(&little));
    }
    pub fn beginField(self: *SliceWriter, tag: normalized.Tag) !usize {
        try self.writeByte(@intFromEnum(tag));
        return self.beginLength();
    }
    pub fn endField(self: *SliceWriter, start: usize) !void {
        try self.endLength(start);
    }
    pub fn writeTaggedBytes(self: *SliceWriter, tag: u8, bytes: []const u8) !void {
        try self.writeByte(tag);
        try self.writeString(bytes);
    }
    pub fn writeTaggedU64(self: *SliceWriter, tag: u8, value: u64) !void {
        try self.writeByte(tag);
        try self.writeU64(value);
    }
    pub fn writeTaggedU32(self: *SliceWriter, tag: u8, value: u32) !void {
        try self.writeByte(tag);
        try self.writeU32(value);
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

test "registry owns exactly 2 MiB of attributes plus 255 descriptors" {
    const memory = try std.testing.allocator.alloc(u8, memoryCapacity());
    defer std.testing.allocator.free(memory);
    const registry = try Registry.init(memory);
    try std.testing.expectEqual(@as(usize, 2 * 1024 * 1024), registry.attributes.len);
    try std.testing.expectEqual(@as(usize, 255), registry.descriptors.len);
    try std.testing.expect(memory.len > registry.attributes.len + registry.descriptors.len * @sizeOf(Descriptor));
}

test "service slices point into registry storage" {
    const memory = try std.testing.allocator.alloc(u8, memoryCapacity());
    defer std.testing.allocator.free(memory);
    var registry = try Registry.init(memory);
    const resource = "\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api";
    const id = try registry.resolve(resource);
    const view = registry.get(id);
    const services_start = @intFromPtr(registry.services.ptr);
    const services_end = services_start + registry.services.len * @sizeOf(ServiceEntry);
    const name_address = @intFromPtr(view.service_name.ptr);
    try std.testing.expect(name_address >= services_start and name_address < services_end);
    try std.testing.expectEqualStrings("api", view.service_name);
}

test "resource detail streams direct fields and its attribute bag" {
    const memory = try std.testing.allocator.alloc(u8, memoryCapacity());
    defer std.testing.allocator.free(memory);
    var registry = try Registry.init(memory);
    const resource = "\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api" ++
        "\x0a\x25\x0a\x12telemetry.sdk.name\x12\x0f\x0a\x0dopentelemetry";
    const id = try registry.resolve(resource);
    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var state = beginDetail(id);
    var rendered: [8 * 1024]u8 = undefined;
    var rendered_length: usize = 0;
    var chunk: [127]u8 = undefined;
    while (true) {
        const result = try renderDetail(&registry, &assets, &state, &chunk);
        @memcpy(rendered[rendered_length..][0..result.length], chunk[0..result.length]);
        rendered_length += result.length;
        if (result.done) break;
    }
    const output = rendered[0..rendered_length];
    try std.testing.expect(std.mem.indexOf(u8, output, "id=\"resource-dialog\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, ">api</") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "telemetry.sdk.name") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "opentelemetry") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "##") == null);
}
