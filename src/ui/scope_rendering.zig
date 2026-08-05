const std = @import("std");
const trace_ingestion = @import("../ingestion/trace_ingestion.zig");
const scopes = @import("../scopes.zig");
const html = @import("html.zig");
const templates = @import("templates.zig");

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

pub fn renderDetail(registry: *const scopes.Registry, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
    const parts = try templates.getScopeDetail();
    const scope = registry.get(state.scope_id);
    var length: usize = 0;
    while (state.part < parts.len and length < output.len) {
        const complete = switch (parts[state.part]) {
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
    return .{ .length = length, .done = state.part == parts.len };
}

fn renderAttributeBag(blob: []const u8, state: *RenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.attribute_phase) {
        .seek => {
            var iterator: trace_ingestion.Iterator = .{ .bytes = blob, .offset = state.attribute_offset };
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
    return (try iterator.next()) orelse error.InvalidNormalizedScope;
}

fn copyDecimal(value: u8, source_index: *usize, output: []u8, length: *usize) bool {
    var buffer: [3]u8 = undefined;
    const bytes = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;
    return html.copyBytes(bytes, source_index, output, length);
}

test "registry deduplicates semantic scope identity" {
    const memory = try std.testing.allocator.alloc(u8, scopes.memoryCapacity());
    defer std.testing.allocator.free(memory);
    var registry = try scopes.Registry.init(memory);
    const scope = "\x0a\x10signalpond-smoke\x12\x05" ++ "1.2.3";
    const first = try registry.resolve(scope, "https://opentelemetry.io/schemas/1.40.0");
    const second = try registry.resolve(scope, "https://opentelemetry.io/schemas/1.40.0");
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqualStrings("signalpond-smoke", registry.get(first).name);
    try std.testing.expectEqualStrings("1.2.3", registry.get(first).version);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), registry.data.len);
}

test "scope detail streams identity and normalized attributes" {
    const memory = try std.testing.allocator.alloc(u8, scopes.memoryCapacity());
    defer std.testing.allocator.free(memory);
    var registry = try scopes.Registry.init(memory);
    const id = try registry.resolve("\x0a\x05meter\x1a\x10\x0a\x0ascope.flag\x12\x02\x10\x01", "schema.example/v1");
    try templates.init(std.testing.allocator, std.testing.io);
    defer templates.deinit();
    var state = beginDetail(id);
    var complete: [8192]u8 = undefined;
    var complete_length: usize = 0;
    var chunk: [97]u8 = undefined;
    while (true) {
        const result = try renderDetail(&registry, &state, &chunk);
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
