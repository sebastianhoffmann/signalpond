const std = @import("std");
const metric_ingestion = @import("../ingestion/metric_ingestion.zig");
const metrics = @import("../metrics.zig");
const resources = @import("../resources.zig");
const scopes = @import("../scopes.zig");
const types = @import("../storage_types.zig");
const html = @import("html.zig");
const templates = @import("templates.zig");

const PagePhase = enum { layout_before_main, metrics_before_loop, records, gap, metrics_after_loop, layout_after_main, done };

pub const RenderState = struct {
    series_slot: usize = 0,
    current: ?types.Handle = null,
    page_phase: PagePhase = .layout_before_main,
    layout_part: usize = 0,
    metrics_part: usize = 0,
    item_part: usize = 0,
    source_index: usize = 0,
};

pub fn beginPage(_: *const metrics.Store) RenderState {
    return .{};
}

pub fn renderPage(store: *const metrics.Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    while (length < output.len and state.page_phase != .done) switch (state.page_phase) {
        .layout_before_main, .layout_after_main => {
            if (!renderLayout(try templates.getLayout(), state, output, &length)) break;
        },
        .metrics_before_loop, .metrics_after_loop => {
            if (!renderMetricsTemplate(try templates.getMetricsPage(), state, output, &length)) break;
        },
        .records => {
            if (state.current == null) {
                while (state.series_slot < store.series.len) {
                    const slot = state.series_slot;
                    state.series_slot += 1;
                    const descriptor = &store.series[slot];
                    if (!descriptor.occupied or descriptor.point_count == 0) continue;
                    const handle: types.Handle = .{ .slot = @intCast(slot), .generation = descriptor.generation };
                    if (store.seriesView(handle) == null) continue;
                    state.current = handle;
                    break;
                }
                if (state.current == null) {
                    state.page_phase = .metrics_after_loop;
                    continue;
                }
                state.item_part = 0;
                state.source_index = 0;
            }
            if (!try renderMetricItem(store, resource_registry, scope_registry, try templates.getMetricListItem(), state, output, &length)) break;
        },
        .gap => {
            if (!html.copyBytes(html.eviction_gap_before_record, &state.source_index, output, &length)) break;
            state.current = null;
            state.page_phase = .metrics_after_loop;
        },
        .done => unreachable,
    };
    return .{ .length = length, .done = state.page_phase == .done };
}

pub const UpdateRenderState = struct {
    page: RenderState = .{ .page_phase = .records },
    after_sequence: u64,
    done: bool = false,
};

pub fn beginUpdates(after_sequence: u64) UpdateRenderState {
    return .{ .after_sequence = after_sequence };
}

pub fn renderUpdates(store: *const metrics.Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, state: *UpdateRenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    while (length < output.len and !state.done) {
        if (state.page.current == null) {
            while (state.page.series_slot < store.series.len) {
                const slot = state.page.series_slot;
                state.page.series_slot += 1;
                const descriptor = &store.series[slot];
                if (!descriptor.occupied or descriptor.point_count == 0 or descriptor.last_sequence <= state.after_sequence) continue;
                const handle: types.Handle = .{ .slot = @intCast(slot), .generation = descriptor.generation };
                if (store.seriesView(handle) == null) continue;
                state.page.current = handle;
                break;
            }
            if (state.page.current == null) {
                state.done = true;
                break;
            }
            state.page.item_part = 0;
            state.page.source_index = 0;
        }
        if (!try renderMetricItem(store, resource_registry, scope_registry, try templates.getMetricListItem(), &state.page, output, &length)) break;
        if (state.page.page_phase == .gap) state.done = true;
    }
    return .{ .length = length, .done = state.done };
}

fn renderLayout(parts: []const templates.LayoutPart, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.layout_part < parts.len) {
        switch (parts[state.layout_part]) {
            .blob => |blob| if (!html.copyBytes(blob, &state.source_index, output, length)) return false,
            .title => if (!html.copyEscaped("Signalpond metrics", &state.source_index, output, length)) return false,
            .main => {
                state.layout_part += 1;
                state.source_index = 0;
                state.page_phase = .metrics_before_loop;
                return true;
            },
        }
        state.layout_part += 1;
    }
    state.page_phase = .done;
    return true;
}

fn renderMetricsTemplate(parts: []const templates.MetricsPart, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.metrics_part < parts.len) {
        switch (parts[state.metrics_part]) {
            .blob => |blob| if (!html.copyBytes(blob, &state.source_index, output, length)) return false,
            .metric_loop => {
                state.metrics_part += 1;
                state.source_index = 0;
                state.page_phase = .records;
                return true;
            },
        }
        state.metrics_part += 1;
    }
    state.page_phase = .layout_after_main;
    return true;
}

fn renderMetricItem(store: *const metrics.Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, parts: []const templates.MetricItemPart, state: *RenderState, output: []u8, length: *usize) !bool {
    const series_view = store.seriesView(state.current orelse return false) orelse {
        state.source_index = 0;
        state.page_phase = .gap;
        return true;
    };
    const metadata = series_view.metadata;
    const series = series_view.descriptor;
    const view = series_view.latest;
    const resource = resource_registry.get(series.resource_id);
    const scope = scope_registry.get(series.scope_id);
    while (state.item_part < parts.len) {
        const complete = switch (parts[state.item_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .series_slot => copyDecimal(series_view.handle.slot, state, output, length),
            .sequence => copyDecimal(view.descriptor.sequence, state, output, length),
            .name => html.copyEscaped(metric_ingestion.findField(metadata, .name), &state.source_index, output, length),
            .description => html.copyEscaped(metric_ingestion.findField(metadata, .description), &state.source_index, output, length),
            .unit => html.copyEscaped(metric_ingestion.findField(metadata, .unit), &state.source_index, output, length),
            .timestamp => copyDecimal(view.descriptor.timestamp, state, output, length),
            .start_timestamp => copyDecimal(view.descriptor.start_timestamp, state, output, length),
            .kind => html.copyEscaped(kindName(series.kind), &state.source_index, output, length),
            .temporality => copyDecimal(series.temporality, state, output, length),
            .monotonic => html.copyBytes(if (series.monotonic) "true" else "false", &state.source_index, output, length),
            .series_key => html.copyHex(&view.descriptor.series_key, &state.source_index, output, length),
            .resource_hex => copyDecimal(series.resource_id, state, output, length),
            .scope_hex => copyDecimal(series.scope_id, state, output, length),
            .service_name => html.copyEscaped(resource.service_name, &state.source_index, output, length),
            .service_instance => html.copyEscaped(resource.service_instance, &state.source_index, output, length),
            .scope_name => html.copyEscaped(scope.name, &state.source_index, output, length),
            .scope_version => html.copyEscaped(scope.version, &state.source_index, output, length),
            .last_value => copyPrimaryValue(view.parts.item, metric_ingestion.findField(metadata, .unit), state, output, length),
            .point_count => copyDecimal(series.point_count, state, output, length),
        };
        if (!complete) return false;
        state.item_part += 1;
    }
    state.current = null;
    state.item_part = 0;
    return true;
}

fn copyPrimaryValue(point: []const u8, unit: []const u8, state: *RenderState, output: []u8, length: *usize) bool {
    var buffer: [128]u8 = undefined;
    return html.copyEscaped(metric_ingestion.displayPointValue(point, unit, &buffer), &state.source_index, output, length);
}

fn kindName(kind: u8) []const u8 {
    return switch (kind) {
        1 => "Gauge",
        2 => "Sum",
        3 => "Histogram",
        4 => "Exponential histogram",
        5 => "Summary",
        else => "Unknown",
    };
}

const DetailPhase = enum { template, points, done };
const DetailAttributePhase = enum { seek, row_start, key, middle, value, row_end, done };
const PointDataPhase = enum { seek, label, separator, values, newline, done };

pub const DetailRenderState = struct {
    series: types.Handle,
    next: ?types.Handle,
    current: ?types.Handle = null,
    phase: DetailPhase = .template,
    template_part: usize = 0,
    point_part: usize = 0,
    source_index: usize = 0,
    attribute_phase: DetailAttributePhase = .seek,
    attribute_offset: usize = 0,
    attribute_current: usize = 0,
    point_data_phase: PointDataPhase = .seek,
    point_data_offset: usize = 0,
    point_data_current: usize = 0,
    point_data_value_index: usize = 0,
};

pub fn beginDetail(store: *const metrics.Store, key: [16]u8) ?DetailRenderState {
    const series = store.lookupSeriesKey(key) orelse return null;
    return .{ .series = series.handle, .next = series.descriptor.latest_point };
}

pub fn renderDetail(store: *const metrics.Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, state: *DetailRenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    while (length < output.len and state.phase != .done) switch (state.phase) {
        .template => {
            if (!try renderDetailTemplate(store, resource_registry, scope_registry, try templates.getMetricDetail(), state, output, &length)) break;
        },
        .points => {
            if (state.current == null) {
                const handle = state.next orelse {
                    state.phase = .template;
                    continue;
                };
                const view = store.get(handle) orelse {
                    state.next = null;
                    state.phase = .template;
                    continue;
                };
                if (view.descriptor.series.slot != state.series.slot or view.descriptor.series.generation != state.series.generation) {
                    state.next = null;
                    state.phase = .template;
                    continue;
                }
                state.current = handle;
                state.next = view.descriptor.previous_in_series;
                state.point_part = 0;
                state.source_index = 0;
                state.point_data_phase = .seek;
                state.point_data_offset = 0;
                state.point_data_current = 0;
                state.point_data_value_index = 0;
            }
            if (!try renderDetailPoint(store, try templates.getMetricDetailPoint(), state, output, &length)) break;
        },
        .done => unreachable,
    };
    return .{ .length = length, .done = state.phase == .done };
}

fn renderDetailTemplate(store: *const metrics.Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, parts: []const templates.MetricDetailPart, state: *DetailRenderState, output: []u8, length: *usize) !bool {
    const series = store.seriesView(state.series) orelse return error.MetricSeriesEvicted;
    const resource = resource_registry.get(series.descriptor.resource_id);
    const scope = scope_registry.get(series.descriptor.scope_id);
    while (state.template_part < parts.len) {
        const complete = switch (parts[state.template_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .name => html.copyEscaped(metric_ingestion.findField(series.metadata, .name), &state.source_index, output, length),
            .description => html.copyEscaped(metric_ingestion.findField(series.metadata, .description), &state.source_index, output, length),
            .unit => html.copyEscaped(metric_ingestion.findField(series.metadata, .unit), &state.source_index, output, length),
            .kind => html.copyEscaped(kindName(series.descriptor.kind), &state.source_index, output, length),
            .temporality => copyDetailDecimal(series.descriptor.temporality, state, output, length),
            .monotonic => html.copyBytes(if (series.descriptor.monotonic) "true" else "false", &state.source_index, output, length),
            .series_key => html.copyHex(&series.descriptor.key, &state.source_index, output, length),
            .resource_id => copyDetailDecimal(series.descriptor.resource_id, state, output, length),
            .service_name => html.copyEscaped(resource.service_name, &state.source_index, output, length),
            .service_instance => html.copyEscaped(resource.service_instance, &state.source_index, output, length),
            .scope_id => copyDetailDecimal(series.descriptor.scope_id, state, output, length),
            .scope_name => html.copyEscaped(scope.name, &state.source_index, output, length),
            .scope_version => html.copyEscaped(scope.version, &state.source_index, output, length),
            .attribute_bag => try renderSeriesAttributes(series.metadata, state, output, length),
            .point_loop => {
                state.template_part += 1;
                state.source_index = 0;
                state.phase = .points;
                return true;
            },
        };
        if (!complete) return false;
        state.template_part += 1;
        state.source_index = 0;
    }
    state.phase = .done;
    return true;
}

fn renderDetailPoint(store: *const metrics.Store, parts: []const templates.MetricDetailPointPart, state: *DetailRenderState, output: []u8, length: *usize) !bool {
    const view = store.get(state.current orelse return false) orelse {
        state.current = null;
        return true;
    };
    while (state.point_part < parts.len) {
        const complete = switch (parts[state.point_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .sequence => copyDetailDecimal(view.descriptor.sequence, state, output, length),
            .timestamp => copyDetailDecimal(view.descriptor.timestamp, state, output, length),
            .start_timestamp => copyDetailDecimal(view.descriptor.start_timestamp, state, output, length),
            .value => copyDetailPrimaryValue(view.parts.item, state, output, length),
            .point_data => try renderPointData(view.parts.item, state, output, length),
        };
        if (!complete) return false;
        state.point_part += 1;
        state.source_index = 0;
    }
    state.current = null;
    state.point_part = 0;
    return true;
}

fn renderPointData(point: []const u8, state: *DetailRenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.point_data_phase) {
        .seek => {
            var iterator: metric_ingestion.PointIterator = .{ .bytes = point, .offset = state.point_data_offset };
            const field = try iterator.next() orelse {
                state.point_data_phase = .done;
                continue;
            };
            _ = field;
            state.point_data_current = state.point_data_offset;
            state.point_data_offset = iterator.offset;
            state.point_data_value_index = 0;
            state.point_data_phase = .label;
        },
        .label => {
            const field = try pointFieldAt(point, state.point_data_current);
            if (!html.copyBytes(pointTagName(field.tag), &state.source_index, output, length)) return false;
            state.point_data_phase = .separator;
        },
        .separator => {
            if (!html.copyBytes(": ", &state.source_index, output, length)) return false;
            state.point_data_phase = .values;
        },
        .values => {
            const field = try pointFieldAt(point, state.point_data_current);
            var buffer: [256]u8 = undefined;
            const value = try pointFieldValue(field, state.point_data_value_index, &buffer);
            if (value == null) {
                state.point_data_phase = .newline;
                continue;
            }
            if (!html.copyEscaped(value.?, &state.source_index, output, length)) return false;
            state.point_data_value_index += 1;
        },
        .newline => {
            if (!html.copyBytes("\n", &state.source_index, output, length)) return false;
            state.point_data_phase = .seek;
        },
        .done => return true,
    };
    return false;
}

fn pointFieldAt(point: []const u8, offset: usize) !metric_ingestion.PointField {
    var iterator: metric_ingestion.PointIterator = .{ .bytes = point, .offset = offset };
    return (try iterator.next()) orelse error.InvalidNormalizedMetricPoint;
}

fn pointFieldValue(field: metric_ingestion.PointField, index: usize, buffer: []u8) !?[]const u8 {
    const prefix = if (index == 0) "" else ", ";
    return switch (field.tag) {
        .as_double, .sum, .min, .max, .zero_threshold => if (index == 0)
            prefixedDisplayFloat(prefix, try metric_ingestion.pointDouble(field.payload), buffer)
        else
            null,
        .as_int => if (index == 0)
            std.fmt.bufPrint(buffer, "{s}{d}", .{ prefix, try metric_ingestion.pointInt(field.payload) }) catch return error.ValueTooLarge
        else
            null,
        .flags, .count, .zero_count => if (index == 0)
            std.fmt.bufPrint(buffer, "{s}{d}", .{ prefix, try metric_ingestion.pointU64(field.payload) }) catch return error.ValueTooLarge
        else
            null,
        .scale, .positive_offset, .negative_offset => if (index == 0)
            std.fmt.bufPrint(buffer, "{s}{d}", .{ prefix, @as(i32, @bitCast(@as(u32, @truncate(try metric_ingestion.pointU64(field.payload))))) }) catch return error.ValueTooLarge
        else
            null,
        .bucket_counts, .positive_bucket_counts, .negative_bucket_counts => try packedValue(field.payload, index, false, buffer),
        .explicit_bounds => try packedValue(field.payload, index, true, buffer),
        .quantile => if (index == 0) quantile: {
            if (field.payload.len != 16) return error.InvalidNormalizedMetricPoint;
            const quantile = metric_ingestion.displayFloat(try metric_ingestion.pointDouble(field.payload[0..8]), buffer);
            if (quantile.len + 2 >= buffer.len) return error.ValueTooLarge;
            @memcpy(buffer[quantile.len..][0..2], ": ");
            const value = metric_ingestion.displayFloat(try metric_ingestion.pointDouble(field.payload[8..16]), buffer[quantile.len + 2 ..]);
            break :quantile buffer[0 .. quantile.len + 2 + value.len];
        } else null,
        .exemplar => if (index == 0) try exemplarSummary(field.payload, buffer) else null,
    };
}

fn packedValue(payload: []const u8, index: usize, as_double: bool, buffer: []u8) !?[]const u8 {
    if (payload.len % 8 != 0) return error.InvalidNormalizedMetricPoint;
    if (index >= payload.len / 8) return null;
    const prefix = if (index == 0) "" else ", ";
    const bytes = payload[index * 8 ..][0..8];
    return if (as_double)
        prefixedDisplayFloat(prefix, try metric_ingestion.pointDouble(bytes), buffer)
    else
        std.fmt.bufPrint(buffer, "{s}{d}", .{ prefix, try metric_ingestion.pointU64(bytes) }) catch return error.ValueTooLarge;
}

fn prefixedDisplayFloat(prefix: []const u8, value: f64, buffer: []u8) []const u8 {
    if (prefix.len > buffer.len) return "value too large";
    @memcpy(buffer[0..prefix.len], prefix);
    const number = metric_ingestion.displayFloat(value, buffer[prefix.len..]);
    return buffer[0 .. prefix.len + number.len];
}

fn exemplarSummary(payload: []const u8, buffer: []u8) ![]const u8 {
    var time: u64 = 0;
    var value_kind: []const u8 = "value absent";
    var has_trace = false;
    var has_span = false;
    var attribute_count: usize = 0;
    var iterator: metric_ingestion.ExemplarIterator = .{ .bytes = payload };
    while (try iterator.next()) |field| switch (field.tag) {
        .time => time = try metric_ingestion.pointU64(field.payload),
        .as_double => value_kind = "double value",
        .as_int => value_kind = "integer value",
        .trace_id => has_trace = field.payload.len != 0,
        .span_id => has_span = field.payload.len != 0,
        .filtered_attribute => attribute_count += 1,
    };
    return std.fmt.bufPrint(buffer, "{s}, time {d}, trace {s}, span {s}, {d} filtered attributes", .{ value_kind, time, if (has_trace) "linked" else "none", if (has_span) "linked" else "none", attribute_count }) catch error.ValueTooLarge;
}

fn pointTagName(tag: metric_ingestion.PointTag) []const u8 {
    return switch (tag) {
        .as_double, .as_int => "value",
        .flags => "flags",
        .count => "count",
        .sum => "sum",
        .min => "minimum",
        .max => "maximum",
        .bucket_counts => "bucket counts",
        .explicit_bounds => "explicit bounds",
        .scale => "scale",
        .zero_count => "zero count",
        .positive_offset => "positive bucket offset",
        .positive_bucket_counts => "positive bucket counts",
        .negative_offset => "negative bucket offset",
        .negative_bucket_counts => "negative bucket counts",
        .zero_threshold => "zero threshold",
        .quantile => "quantile",
        .exemplar => "exemplar",
    };
}

fn renderSeriesAttributes(metadata: []const u8, state: *DetailRenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.attribute_phase) {
        .seek => {
            var iterator: metric_ingestion.Iterator = .{ .bytes = metadata, .offset = state.attribute_offset };
            while (try iterator.next()) |field| {
                const current = state.attribute_offset;
                state.attribute_offset = iterator.offset;
                if (field.tag != .point_attribute) continue;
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
            const attribute = try metric_ingestion.decodeAttribute((try metricFieldAt(metadata, state.attribute_current)).payload);
            if (!html.copyEscaped(attribute.key, &state.source_index, output, length)) return false;
            state.attribute_phase = .middle;
        },
        .middle => {
            if (!html.copyBytes("</code><div class=\"min-w-0 whitespace-pre-wrap break-words font-mono text-slate-200\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .value;
        },
        .value => {
            const attribute = try metric_ingestion.decodeAttribute((try metricFieldAt(metadata, state.attribute_current)).payload);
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

fn metricFieldAt(metadata: []const u8, offset: usize) !metric_ingestion.Field {
    var iterator: metric_ingestion.Iterator = .{ .bytes = metadata, .offset = offset };
    return (try iterator.next()) orelse error.InvalidNormalizedMetric;
}

fn copyDetailDecimal(value: anytype, state: *DetailRenderState, output: []u8, length: *usize) bool {
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("{d}", .{value}) catch unreachable;
    return html.copyBytes(writer.buffered(), &state.source_index, output, length);
}

fn copyDetailPrimaryValue(point: []const u8, state: *DetailRenderState, output: []u8, length: *usize) bool {
    var buffer: [96]u8 = undefined;
    return html.copyEscaped(metric_ingestion.primaryPointValue(point, &buffer), &state.source_index, output, length);
}

fn copyDecimal(value: anytype, state: *RenderState, output: []u8, length: *usize) bool {
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("{d}", .{value}) catch unreachable;
    return html.copyBytes(writer.buffered(), &state.source_index, output, length);
}

const TestRegistries = struct {
    resource_memory: []u8,
    resources: resources.Registry,
    scope_memory: []u8,
    scopes: scopes.Registry,

    fn init() !TestRegistries {
        const resource_memory = try std.testing.allocator.alloc(u8, resources.memoryCapacity());
        errdefer std.testing.allocator.free(resource_memory);
        const scope_memory = try std.testing.allocator.alloc(u8, scopes.memoryCapacity());
        return .{
            .resource_memory = resource_memory,
            .resources = try resources.Registry.init(resource_memory),
            .scope_memory = scope_memory,
            .scopes = try scopes.Registry.init(scope_memory),
        };
    }

    fn deinit(self: *TestRegistries) void {
        std.testing.allocator.free(self.resource_memory);
        std.testing.allocator.free(self.scope_memory);
        self.* = undefined;
    }
};

test "metric store deduplicates series metadata across points" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try metrics.Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const common: metrics.Input = .{
        .resource_id = 7,
        .scope_id = 0,
        .name = "request.duration",
        .description = "duration",
        .unit = "s",
        .point = "\x31\x01\x00\x00\x00\x00\x00\x00\x00",
        .timestamp = 1,
        .start_timestamp = 0,
        .kind = 1,
        .temporality = 0,
        .monotonic = false,
    };
    const first = try store.insert(common);
    var second_input = common;
    second_input.point = "\x31\x02\x00\x00\x00\x00\x00\x00\x00";
    second_input.timestamp = 2;
    const second = try store.insert(second_input);
    try std.testing.expectEqual(@as(usize, 1), store.series_count);
    try std.testing.expectEqualStrings("request.duration", store.get(first).?.primary);
    var value_buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1", metric_ingestion.primaryPointValue(store.get(first).?.parts.item, &value_buffer));
    try std.testing.expectEqualStrings("2", metric_ingestion.primaryPointValue(store.get(second).?.parts.item, &value_buffer));
    try std.testing.expect(store.get(first).?.parts.item.len < common.point.len + 5);
}

test "metric series occupy arrival-order slots without moving on update" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try metrics.Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const first: metrics.Input = .{
        .resource_id = 1,
        .scope_id = 1,
        .name = "first",
        .description = "",
        .unit = "1",
        .point = "\x31\x01\x00\x00\x00\x00\x00\x00\x00",
        .timestamp = 1,
        .start_timestamp = 0,
        .kind = 1,
        .temporality = 0,
        .monotonic = false,
    };
    _ = try store.insert(first);
    var second = first;
    second.name = "second";
    second.timestamp = 2;
    _ = try store.insert(second);
    var update = first;
    update.point = "\x31\x03\x00\x00\x00\x00\x00\x00\x00";
    update.timestamp = 3;
    _ = try store.insert(update);

    const first_series = store.seriesView(.{ .slot = 0, .generation = store.series[0].generation }).?;
    try std.testing.expectEqualStrings("first", metric_ingestion.findField(first_series.metadata, .name));
    const second_series = store.seriesView(.{ .slot = 1, .generation = store.series[1].generation }).?;
    try std.testing.expectEqualStrings("second", metric_ingestion.findField(second_series.metadata, .name));
}

test "metric page renders preprocessed layout and point template" {
    var registries = try TestRegistries.init();
    defer registries.deinit();
    var metadata: [64 * 1024]u8 = undefined;
    var store = try metrics.Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const resource_id = try registries.resources.resolve("\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api");
    const scope_id = try registries.scopes.resolve("\x0a\x05meter", "");
    const input: metrics.Input = .{
        .resource_id = resource_id,
        .scope_id = scope_id,
        .name = "request.<duration>",
        .description = "duration & latency",
        .unit = "s",
        .point = "\x31\x01\x00\x00\x00\x00\x00\x00\x00",
        .timestamp = 20,
        .start_timestamp = 10,
        .kind = 2,
        .temporality = 1,
        .monotonic = true,
    };
    _ = try store.insert(input);
    var second = input;
    second.point = "\x31\x02\x00\x00\x00\x00\x00\x00\x00";
    second.timestamp = 30;
    _ = try store.insert(second);

    try templates.init(std.testing.allocator, std.testing.io);
    defer templates.deinit();
    var state = beginPage(&store);
    var complete: [16 * 1024]u8 = undefined;
    var complete_len: usize = 0;
    var chunk: [127]u8 = undefined;
    while (true) {
        const result = try renderPage(&store, &registries.resources, &registries.scopes, &state, &chunk);
        @memcpy(complete[complete_len..][0..result.length], chunk[0..result.length]);
        complete_len += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_len];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<title>Signalpond metrics</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "request.&lt;duration&gt;") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "request.&lt;duration&gt;"));
    try std.testing.expect(std.mem.indexOf(u8, rendered, "duration &amp; latency") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">api<") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-resource-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">meter<") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">Sum<") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-timestamp-part") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">2 s</td>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "##") == null);
    try std.testing.expect(std.mem.endsWith(u8, rendered, "</html>\n"));

    var updates = beginUpdates(0);
    var update_complete: [4096]u8 = undefined;
    var update_length: usize = 0;
    while (true) {
        const result = try renderUpdates(&store, &registries.resources, &registries.scopes, &updates, &chunk);
        @memcpy(update_complete[update_length..][0..result.length], chunk[0..result.length]);
        update_length += result.length;
        if (result.done) break;
    }
    const update_rendered = update_complete[0..update_length];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, update_rendered, "data-metric-open"));
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "data-sequence=\"2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "<title>") == null);
    var no_updates = beginUpdates(store.newestSequence());
    const empty = try renderUpdates(&store, &registries.resources, &registries.scopes, &no_updates, &chunk);
    try std.testing.expect(empty.done);
    try std.testing.expectEqual(@as(usize, 0), empty.length);
}

test "metric detail streams one series and its retained points" {
    var registries = try TestRegistries.init();
    defer registries.deinit();
    const resource_id = try registries.resources.resolve("\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api");
    const scope_id = try registries.scopes.resolve("\x0a\x05meter", "");
    var metadata: [64 * 1024]u8 = undefined;
    var store = try metrics.Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const input: metrics.Input = .{
        .resource_id = resource_id,
        .scope_id = scope_id,
        .name = "requests",
        .description = "request count",
        .unit = "{request}",
        .point = "\x31\x01\x00\x00\x00\x00\x00\x00\x00\x3a\x08\x0a\x04zone\x12\x00",
        .timestamp = 20,
        .start_timestamp = 10,
        .kind = 2,
        .temporality = 1,
        .monotonic = true,
    };
    _ = try store.insert(input);
    var second = input;
    second.point = "\x31\x02\x00\x00\x00\x00\x00\x00\x00\x3a\x08\x0a\x04zone\x12\x00";
    second.timestamp = 30;
    const latest = try store.insert(second);
    const key = store.get(latest).?.descriptor.series_key;

    try templates.init(std.testing.allocator, std.testing.io);
    defer templates.deinit();
    var state = beginDetail(&store, key).?;
    var complete: [16 * 1024]u8 = undefined;
    var complete_length: usize = 0;
    var chunk: [109]u8 = undefined;
    while (true) {
        const result = try renderDetail(&store, &registries.resources, &registries.scopes, &state, &chunk);
        @memcpy(complete[complete_length..][0..result.length], chunk[0..result.length]);
        complete_length += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_length];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "id=\"metric-dialog\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "request count") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "zone") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">2</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">1</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-resource-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-scope-open") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, "data-metric-point"));
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-metric-chart") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "##") == null);
}

test "resource identity and point attributes participate in series identity" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try metrics.Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const base: metrics.Input = .{
        .resource_id = 1,
        .scope_id = 0,
        .name = "requests",
        .description = "",
        .unit = "{request}",
        .point = "\x3a\x08\x0a\x04zone\x12\x00",
        .timestamp = 1,
        .start_timestamp = 0,
        .kind = 1,
        .temporality = 0,
        .monotonic = false,
    };
    _ = try store.insert(base);
    var another_resource = base;
    another_resource.resource_id = 2;
    _ = try store.insert(another_resource);
    var another_attribute = base;
    another_attribute.point = "\x3a\x09\x0a\x05route\x12\x00";
    _ = try store.insert(another_attribute);
    try std.testing.expectEqual(@as(usize, 3), store.series_count);
}

test "known metric attribute aliases share a series" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try metrics.Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const old_semconv: metrics.Input = .{
        .resource_id = 1,
        .scope_id = 0,
        .name = "requests",
        .description = "",
        .unit = "{request}",
        .point = "\x3a\x14\x0a\x0bhttp.method\x12\x05\x0a\x03GET",
        .timestamp = 1,
        .start_timestamp = 0,
        .kind = 1,
        .temporality = 0,
        .monotonic = false,
    };
    _ = try store.insert(old_semconv);
    var current_semconv = old_semconv;
    current_semconv.point = "\x3a\x1c\x0a\x13http.request.method\x12\x05\x0a\x03GET";
    _ = try store.insert(current_semconv);
    try std.testing.expectEqual(@as(usize, 1), store.series_count);
}

test "metric eviction terminates the retained chronological chain" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try metrics.Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var point: [1003]u8 = @splat('p');
    point[0] = 0x32;
    point[1] = 0xe8;
    point[2] = 0x07;
    for (0..5) |_| _ = try store.insert(.{
        .resource_id = 1,
        .scope_id = 0,
        .name = "metric",
        .description = "",
        .unit = "1",
        .point = &point,
        .timestamp = 1,
        .start_timestamp = 0,
        .kind = 3,
        .temporality = 0,
        .monotonic = false,
    });
    try std.testing.expect(store.evictions != 0);
    try std.testing.expectEqual(@as(?types.Handle, null), store.points[store.oldest_slot].previous);
    var retained: usize = 0;
    var next = store.newestHandle();
    while (next) |handle| {
        const view = store.get(handle) orelse return error.StaleRetainedLink;
        retained += 1;
        next = view.descriptor.previous;
    }
    try std.testing.expectEqual(store.count, retained);
}
