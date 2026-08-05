const std = @import("std");
const trace_ingestion = @import("../ingestion/trace_ingestion.zig");
const resources = @import("../resources.zig");
const html = @import("html.zig");
const templates = @import("templates.zig");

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

pub fn renderDetail(registry: *const resources.Registry, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
    const parts = try templates.getResourceDetail();
    const resource = registry.get(state.resource_id);
    var length: usize = 0;
    while (state.part < parts.len and length < output.len) {
        const complete = switch (parts[state.part]) {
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
    return .{ .length = length, .done = state.part == parts.len };
}

fn renderAttributeBag(blob: []const u8, state: *RenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.attribute_phase) {
        .seek => {
            var iterator: trace_ingestion.Iterator = .{ .bytes = blob, .offset = state.attribute_offset };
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
            const attribute = try trace_ingestion.decodeAttribute((try fieldAt(blob, state.attribute_current)).payload);
            if (!html.copyEscaped(attribute.key, &state.source_index, output, length)) return false;
            state.attribute_phase = .middle;
        },
        .middle => {
            if (!html.copyBytes("</code><div class=\"min-w-0 whitespace-pre-wrap break-words font-mono text-slate-200\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .value;
        },
        .value => {
            const attribute = try trace_ingestion.decodeAttribute((try fieldAt(blob, state.attribute_current)).payload);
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

fn fieldAt(blob: []const u8, offset: usize) !trace_ingestion.Field {
    var iterator: trace_ingestion.Iterator = .{ .bytes = blob, .offset = offset };
    return (try iterator.next()) orelse error.InvalidNormalizedResource;
}

fn copyDecimal(value: u8, source_index: *usize, output: []u8, length: *usize) bool {
    var buffer: [3]u8 = undefined;
    const bytes = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;
    return html.copyBytes(bytes, source_index, output, length);
}

test "registry owns exactly 2 MiB of attributes plus 255 descriptors" {
    const memory = try std.testing.allocator.alloc(u8, resources.memoryCapacity());
    defer std.testing.allocator.free(memory);
    const registry = try resources.Registry.init(memory);
    try std.testing.expectEqual(@as(usize, 2 * 1024 * 1024), registry.attributes.len);
    try std.testing.expectEqual(@as(usize, 255), registry.descriptors.len);
    try std.testing.expect(memory.len > registry.attributes.len + registry.descriptors.len * @sizeOf(@TypeOf(registry.descriptors[0])));
}

test "service slices point into registry storage" {
    const memory = try std.testing.allocator.alloc(u8, resources.memoryCapacity());
    defer std.testing.allocator.free(memory);
    var registry = try resources.Registry.init(memory);
    const resource = "\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api";
    const id = try registry.resolve(resource);
    const view = registry.get(id);
    const services_start = @intFromPtr(registry.services.ptr);
    const services_end = services_start + registry.services.len * @sizeOf(@TypeOf(registry.services[0]));
    const name_address = @intFromPtr(view.service_name.ptr);
    try std.testing.expect(name_address >= services_start and name_address < services_end);
    try std.testing.expectEqualStrings("api", view.service_name);
}

test "resource detail streams direct fields and its attribute bag" {
    const memory = try std.testing.allocator.alloc(u8, resources.memoryCapacity());
    defer std.testing.allocator.free(memory);
    var registry = try resources.Registry.init(memory);
    const resource = "\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api" ++
        "\x0a\x25\x0a\x12telemetry.sdk.name\x12\x0f\x0a\x0dopentelemetry";
    const id = try registry.resolve(resource);
    try templates.init(std.testing.allocator, std.testing.io);
    defer templates.deinit();
    var state = beginDetail(id);
    var rendered: [8 * 1024]u8 = undefined;
    var rendered_length: usize = 0;
    var chunk: [127]u8 = undefined;
    while (true) {
        const result = try renderDetail(&registry, &state, &chunk);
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
