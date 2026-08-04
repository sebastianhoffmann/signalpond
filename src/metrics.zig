const std = @import("std");
const html = @import("html.zig");
const normalized = @import("normalized_metric.zig");
const payload_ring = @import("payload_ring.zig");
const resources = @import("resources.zig");
const scopes = @import("scopes.zig");
const templates = @import("templates.zig");
const types = @import("storage_types.zig");

const max_series_metadata = 2048;
const series_bytes_target = 8192;

pub const SeriesDescriptor = struct {
    generation: u32 = 0,
    occupied: bool = false,
    key: [16]u8 = @splat(0),
    resource_id: u8 = 0,
    scope_id: u8 = 0,
    kind: u8 = 0,
    temporality: u8 = 0,
    monotonic: bool = false,
    metadata_length: u16 = 0,
    last_sequence: u64 = 0,
    latest_point: ?types.Handle = null,
    point_count: usize = 0,
    metadata: [max_series_metadata]u8 = @splat(0),
};

pub const PointDescriptor = struct {
    generation: u32 = 0,
    payload: payload_ring.Allocation = .{ .logical_offset = 0, .length = 0 },
    sequence: u64 = 0,
    previous: ?types.Handle = null,
    previous_in_series: ?types.Handle = null,
    series: types.Handle = .{ .slot = 0, .generation = 0 },
    timestamp: u64 = 0,
    start_timestamp: u64 = 0,
    series_key: [16]u8 = @splat(0),
    kind: u8 = 0,
};

const IndexEntry = struct {
    key: [16]u8 = @splat(0),
    handle: types.Handle = .{ .slot = 0, .generation = 0 },
    occupied: bool = false,
};

pub const Input = struct {
    resource_id: u8,
    scope_id: u8,
    name: []const u8,
    description: []const u8,
    unit: []const u8,
    point: []const u8,
    timestamp: u64,
    start_timestamp: u64,
    kind: u8,
    temporality: u8,
    monotonic: bool,
};

pub const View = struct {
    handle: types.Handle,
    descriptor: *const PointDescriptor,
    parts: types.DecodedParts,
    primary: []const u8,
};

pub const SeriesView = struct {
    handle: types.Handle,
    descriptor: *const SeriesDescriptor,
    metadata: []const u8,
    latest: View,
};

/// A metric series table plus a FIFO ring of points. Stable metric metadata is
/// stored once per series; points retain only normalized point-specific data.
pub const Store = struct {
    series: []SeriesDescriptor,
    series_index: []IndexEntry,
    points: []PointDescriptor,
    payloads: payload_ring.PayloadRing,
    oldest_slot: usize = 0,
    count: usize = 0,
    series_count: usize = 0,
    next_sequence: u64 = 1,
    newest: ?types.Handle = null,
    evictions: u64 = 0,
    rejected: u64 = 0,

    pub fn init(metadata_region: []u8, payload_capacity: usize) !Store {
        const series_capacity = @max(@as(usize, 1), metadata_region.len / series_bytes_target);
        const index_capacity = series_capacity * 2;
        const fixed_bytes = series_capacity * @sizeOf(SeriesDescriptor) + index_capacity * @sizeOf(IndexEntry);
        if (fixed_bytes >= metadata_region.len) return error.InvalidStoreCapacity;
        const point_capacity = (metadata_region.len - fixed_bytes) / @sizeOf(PointDescriptor);
        if (point_capacity == 0) return error.InvalidStoreCapacity;

        var fba = std.heap.FixedBufferAllocator.init(metadata_region);
        const allocator = fba.allocator();
        const series = try allocator.alloc(SeriesDescriptor, series_capacity);
        @memset(series, .{});
        const series_index = try allocator.alloc(IndexEntry, index_capacity);
        @memset(series_index, .{});
        const points = try allocator.alloc(PointDescriptor, point_capacity);
        @memset(points, .{});

        return .{
            .series = series,
            .series_index = series_index,
            .points = points,
            .payloads = try payload_ring.PayloadRing.init(payload_capacity),
        };
    }

    pub fn deinit(self: *Store) void {
        self.payloads.deinit();
        self.* = undefined;
    }

    pub fn insert(self: *Store, input: Input) !types.Handle {
        const point_length = normalized.pointLength(input.point, input.kind) catch |err| {
            self.rejected +|= 1;
            return err;
        };
        if (point_length > self.payloads.capacity()) {
            self.rejected +|= 1;
            return error.ItemTooLarge;
        }
        var metadata_buffer: [max_series_metadata]u8 = undefined;
        var metadata_writer: MetadataWriter = .{ .bytes = &metadata_buffer };
        normalized.encode(input.name, input.description, input.unit, input.point, input.kind, &metadata_writer) catch |err| {
            self.rejected +|= 1;
            return err;
        };
        const metadata = metadata_buffer[0..metadata_writer.length];
        const key = try normalized.seriesKey(input.resource_id, input.scope_id, input.kind, input.temporality, input.monotonic, metadata);
        const series_handle = try self.findOrCreateSeries(key, metadata, input);
        while (self.count == self.points.len or !self.payloads.canAllocate(point_length))
            self.evictOldest();

        const slot = (self.oldest_slot + self.count) % self.points.len;
        const point = &self.points[slot];
        point.generation +%= 1;
        if (point.generation == 0) point.generation = 1;
        const handle: types.Handle = .{ .slot = @intCast(slot), .generation = point.generation };
        const payload = self.payloads.allocate(point_length);
        normalized.writePoint(self.payloads.writable(payload), input.point, input.kind) catch unreachable;
        const series = &self.series[series_handle.slot];
        point.* = .{
            .generation = handle.generation,
            .payload = payload,
            .sequence = self.next_sequence,
            .previous = self.newest,
            .previous_in_series = series.latest_point,
            .series = series_handle,
            .timestamp = input.timestamp,
            .start_timestamp = input.start_timestamp,
            .series_key = key,
            .kind = input.kind,
        };
        series.last_sequence = self.next_sequence;
        series.latest_point = handle;
        series.point_count += 1;
        self.next_sequence +%= 1;
        if (self.next_sequence == 0) self.next_sequence = 1;
        self.count += 1;
        self.newest = handle;
        return handle;
    }

    pub fn get(self: *const Store, handle: types.Handle) ?View {
        if (handle.slot >= self.points.len) return null;
        const point = &self.points[handle.slot];
        if (point.generation != handle.generation or point.sequence == 0) return null;
        const series = self.getSeries(point.series) orelse return null;
        const metadata = series.metadata[0..series.metadata_length];
        return .{
            .handle = handle,
            .descriptor = point,
            .parts = .{
                .resource = std.mem.asBytes(&series.resource_id),
                .scope = std.mem.asBytes(&series.scope_id),
                .item = self.payloads.readable(point.payload),
                .auxiliary = metadata,
            },
            .primary = normalized.findField(metadata, .name),
        };
    }

    pub fn pageView(self: *const Store, handle: types.Handle) !?types.PageView {
        const view = self.get(handle) orelse return null;
        return .{
            .handle = handle,
            .sequence = view.descriptor.sequence,
            .previous = view.descriptor.previous,
            .metadata = .{
                .timestamp = view.descriptor.timestamp,
                .end_timestamp = view.descriptor.start_timestamp,
                .key = view.descriptor.series_key,
                .kind = view.descriptor.kind,
            },
            .parts = view.parts,
            .primary = view.primary,
        };
    }

    pub fn newestHandle(self: *const Store) ?types.Handle {
        return self.newest;
    }

    pub fn payloadCapacity(self: *const Store) usize {
        return self.payloads.capacity();
    }

    pub fn payloadUsed(self: *const Store) usize {
        return self.payloads.usedBytes();
    }

    pub fn pointCapacity(self: *const Store) usize {
        return self.points.len;
    }

    pub fn seriesCapacity(self: *const Store) usize {
        return self.series.len;
    }

    pub fn indexCapacity(self: *const Store) usize {
        return self.series_index.len;
    }

    pub fn oldestSequence(self: *const Store) u64 {
        if (self.count == 0) return 0;
        return self.points[self.oldest_slot].sequence;
    }

    pub fn newestSequence(self: *const Store) u64 {
        const view = self.get(self.newest orelse return 0) orelse return 0;
        return view.descriptor.sequence;
    }

    pub fn lookupSeriesKey(self: *const Store, key: [16]u8) ?SeriesView {
        return self.seriesView(self.lookupSeries(key) orelse return null);
    }

    fn seriesView(self: *const Store, handle: types.Handle) ?SeriesView {
        const series = self.getSeries(handle) orelse return null;
        if (series.point_count == 0) return null;
        return .{
            .handle = handle,
            .descriptor = series,
            .metadata = series.metadata[0..series.metadata_length],
            .latest = self.get(series.latest_point orelse return null) orelse return null,
        };
    }

    fn findOrCreateSeries(self: *Store, key: [16]u8, metadata: []const u8, input: Input) !types.Handle {
        if (self.lookupSeries(key)) |handle| return handle;

        var target: usize = undefined;
        if (self.series_count < self.series.len) {
            target = for (self.series, 0..) |series, slot| {
                if (!series.occupied) break slot;
            } else unreachable;
            self.series_count += 1;
        } else {
            target = 0;
            for (self.series[1..], 1..) |series, slot| {
                if (series.last_sequence < self.series[target].last_sequence) target = slot;
            }
        }

        const series = &self.series[target];
        series.generation +%= 1;
        if (series.generation == 0) series.generation = 1;
        const handle: types.Handle = .{ .slot = @intCast(target), .generation = series.generation };
        const generation = series.generation;
        series.* = .{
            .generation = generation,
            .occupied = true,
            .key = key,
            .resource_id = input.resource_id,
            .scope_id = input.scope_id,
            .kind = input.kind,
            .temporality = input.temporality,
            .monotonic = input.monotonic,
            .metadata_length = @intCast(metadata.len),
            .last_sequence = self.next_sequence,
            .latest_point = null,
            .point_count = 0,
        };
        @memcpy(series.metadata[0..metadata.len], metadata);
        self.seriesIndexPut(key, handle);
        return handle;
    }

    fn getSeries(self: *const Store, handle: types.Handle) ?*const SeriesDescriptor {
        if (handle.slot >= self.series.len) return null;
        const series = &self.series[handle.slot];
        if (!series.occupied or series.generation != handle.generation) return null;
        return series;
    }

    fn lookupSeries(self: *const Store, key: [16]u8) ?types.Handle {
        var slot = hashKey(key) % self.series_index.len;
        for (0..self.series_index.len) |_| {
            const entry = &self.series_index[slot];
            if (!entry.occupied) return null;
            if (std.mem.eql(u8, &entry.key, &key)) return if (self.getSeries(entry.handle) != null) entry.handle else null;
            slot = (slot + 1) % self.series_index.len;
        }
        return null;
    }

    fn seriesIndexPut(self: *Store, key: [16]u8, handle: types.Handle) void {
        var slot = hashKey(key) % self.series_index.len;
        for (0..self.series_index.len) |_| {
            const entry = &self.series_index[slot];
            if (!entry.occupied or std.mem.eql(u8, &entry.key, &key) or self.getSeries(entry.handle) == null) {
                entry.* = .{ .key = key, .handle = handle, .occupied = true };
                return;
            }
            slot = (slot + 1) % self.series_index.len;
        }
        self.series_index[hashKey(key) % self.series_index.len] = .{ .key = key, .handle = handle, .occupied = true };
    }

    fn evictOldest(self: *Store) void {
        std.debug.assert(self.count != 0);
        const point = &self.points[self.oldest_slot];
        const handle: types.Handle = .{ .slot = @intCast(self.oldest_slot), .generation = point.generation };
        if (self.getSeries(point.series)) |series_const| {
            const series: *SeriesDescriptor = @constCast(series_const);
            if (series.point_count != 0) series.point_count -= 1;
            if (series.latest_point != null and series.latest_point.?.slot == handle.slot and series.latest_point.?.generation == handle.generation)
                series.latest_point = null;
        }
        self.payloads.releaseOldest(point.payload);
        point.sequence = 0;
        self.oldest_slot = (self.oldest_slot + 1) % self.points.len;
        self.count -= 1;
        self.evictions +|= 1;
        if (self.count == 0) {
            self.newest = null;
        } else {
            self.points[self.oldest_slot].previous = null;
        }
    }
};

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

pub fn beginPage(_: *const Store) RenderState {
    return .{};
}

pub fn renderPage(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    while (length < output.len and state.page_phase != .done) switch (state.page_phase) {
        .layout_before_main, .layout_after_main => {
            try assets.ensureLayout();
            if (!renderLayout(assets.layout.parts, state, output, &length)) break;
        },
        .metrics_before_loop, .metrics_after_loop => {
            try assets.ensureMetrics();
            if (!renderMetricsTemplate(assets.metrics.parts, state, output, &length)) break;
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
            try assets.ensureMetricItem();
            if (!try renderMetricItem(store, resource_registry, scope_registry, assets.metric_item.parts, state, output, &length)) break;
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

pub fn renderUpdates(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *UpdateRenderState, output: []u8) !struct { length: usize, done: bool } {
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
        try assets.ensureMetricItem();
        if (!try renderMetricItem(store, resource_registry, scope_registry, assets.metric_item.parts, &state.page, output, &length)) break;
        if (state.page.page_phase == .gap) state.done = true;
    }
    return .{ .length = length, .done = state.done };
}

fn renderLayout(parts: []const templates.LayoutPart, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.layout_part < parts.len) {
        switch (parts[state.layout_part]) {
            .blob => |blob| if (!html.copyBytes(blob, &state.source_index, output, length)) return false,
            .title => if (!html.copyEscaped("Monit metrics", &state.source_index, output, length)) return false,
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

fn renderMetricItem(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, parts: []const templates.MetricItemPart, state: *RenderState, output: []u8, length: *usize) !bool {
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
            .name => html.copyEscaped(normalized.findField(metadata, .name), &state.source_index, output, length),
            .description => html.copyEscaped(normalized.findField(metadata, .description), &state.source_index, output, length),
            .unit => html.copyEscaped(normalized.findField(metadata, .unit), &state.source_index, output, length),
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
            .last_value => copyPrimaryValue(view.parts.item, normalized.findField(metadata, .unit), state, output, length),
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
    return html.copyEscaped(normalized.displayPointValue(point, unit, &buffer), &state.source_index, output, length);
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

pub fn beginDetail(store: *const Store, key: [16]u8) ?DetailRenderState {
    const series = store.lookupSeriesKey(key) orelse return null;
    return .{ .series = series.handle, .next = series.descriptor.latest_point };
}

pub fn renderDetail(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *DetailRenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    while (length < output.len and state.phase != .done) switch (state.phase) {
        .template => {
            try assets.ensureMetricDetail();
            if (!try renderDetailTemplate(store, resource_registry, scope_registry, assets.metric_detail.parts, state, output, &length)) break;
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
            try assets.ensureMetricDetailPoint();
            if (!try renderDetailPoint(store, assets.metric_detail_point.parts, state, output, &length)) break;
        },
        .done => unreachable,
    };
    return .{ .length = length, .done = state.phase == .done };
}

fn renderDetailTemplate(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, parts: []const templates.MetricDetailPart, state: *DetailRenderState, output: []u8, length: *usize) !bool {
    const series = store.seriesView(state.series) orelse return error.MetricSeriesEvicted;
    const resource = resource_registry.get(series.descriptor.resource_id);
    const scope = scope_registry.get(series.descriptor.scope_id);
    while (state.template_part < parts.len) {
        const complete = switch (parts[state.template_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .name => html.copyEscaped(normalized.findField(series.metadata, .name), &state.source_index, output, length),
            .description => html.copyEscaped(normalized.findField(series.metadata, .description), &state.source_index, output, length),
            .unit => html.copyEscaped(normalized.findField(series.metadata, .unit), &state.source_index, output, length),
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

fn renderDetailPoint(store: *const Store, parts: []const templates.MetricDetailPointPart, state: *DetailRenderState, output: []u8, length: *usize) !bool {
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
            var iterator: normalized.PointIterator = .{ .bytes = point, .offset = state.point_data_offset };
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

fn pointFieldAt(point: []const u8, offset: usize) !normalized.PointField {
    var iterator: normalized.PointIterator = .{ .bytes = point, .offset = offset };
    return (try iterator.next()) orelse error.InvalidNormalizedMetricPoint;
}

fn pointFieldValue(field: normalized.PointField, index: usize, buffer: []u8) !?[]const u8 {
    const prefix = if (index == 0) "" else ", ";
    return switch (field.tag) {
        .as_double, .sum, .min, .max, .zero_threshold => if (index == 0)
            prefixedDisplayFloat(prefix, try normalized.pointDouble(field.payload), buffer)
        else
            null,
        .as_int => if (index == 0)
            std.fmt.bufPrint(buffer, "{s}{d}", .{ prefix, try normalized.pointInt(field.payload) }) catch return error.ValueTooLarge
        else
            null,
        .flags, .count, .zero_count => if (index == 0)
            std.fmt.bufPrint(buffer, "{s}{d}", .{ prefix, try normalized.pointU64(field.payload) }) catch return error.ValueTooLarge
        else
            null,
        .scale, .positive_offset, .negative_offset => if (index == 0)
            std.fmt.bufPrint(buffer, "{s}{d}", .{ prefix, @as(i32, @bitCast(@as(u32, @truncate(try normalized.pointU64(field.payload))))) }) catch return error.ValueTooLarge
        else
            null,
        .bucket_counts, .positive_bucket_counts, .negative_bucket_counts => try packedValue(field.payload, index, false, buffer),
        .explicit_bounds => try packedValue(field.payload, index, true, buffer),
        .quantile => if (index == 0) quantile: {
            if (field.payload.len != 16) return error.InvalidNormalizedMetricPoint;
            const quantile = normalized.displayFloat(try normalized.pointDouble(field.payload[0..8]), buffer);
            if (quantile.len + 2 >= buffer.len) return error.ValueTooLarge;
            @memcpy(buffer[quantile.len..][0..2], ": ");
            const value = normalized.displayFloat(try normalized.pointDouble(field.payload[8..16]), buffer[quantile.len + 2 ..]);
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
        prefixedDisplayFloat(prefix, try normalized.pointDouble(bytes), buffer)
    else
        std.fmt.bufPrint(buffer, "{s}{d}", .{ prefix, try normalized.pointU64(bytes) }) catch return error.ValueTooLarge;
}

fn prefixedDisplayFloat(prefix: []const u8, value: f64, buffer: []u8) []const u8 {
    if (prefix.len > buffer.len) return "value too large";
    @memcpy(buffer[0..prefix.len], prefix);
    const number = normalized.displayFloat(value, buffer[prefix.len..]);
    return buffer[0 .. prefix.len + number.len];
}

fn exemplarSummary(payload: []const u8, buffer: []u8) ![]const u8 {
    var time: u64 = 0;
    var value_kind: []const u8 = "value absent";
    var has_trace = false;
    var has_span = false;
    var attribute_count: usize = 0;
    var iterator: normalized.ExemplarIterator = .{ .bytes = payload };
    while (try iterator.next()) |field| switch (field.tag) {
        .time => time = try normalized.pointU64(field.payload),
        .as_double => value_kind = "double value",
        .as_int => value_kind = "integer value",
        .trace_id => has_trace = field.payload.len != 0,
        .span_id => has_span = field.payload.len != 0,
        .filtered_attribute => attribute_count += 1,
    };
    return std.fmt.bufPrint(buffer, "{s}, time {d}, trace {s}, span {s}, {d} filtered attributes", .{ value_kind, time, if (has_trace) "linked" else "none", if (has_span) "linked" else "none", attribute_count }) catch error.ValueTooLarge;
}

fn pointTagName(tag: normalized.PointTag) []const u8 {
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
            var iterator: normalized.Iterator = .{ .bytes = metadata, .offset = state.attribute_offset };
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
            const attribute = try normalized.decodeAttribute((try metricFieldAt(metadata, state.attribute_current)).payload);
            if (!html.copyEscaped(attribute.key, &state.source_index, output, length)) return false;
            state.attribute_phase = .middle;
        },
        .middle => {
            if (!html.copyBytes("</code><div class=\"min-w-0 whitespace-pre-wrap break-words font-mono text-slate-200\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .value;
        },
        .value => {
            const attribute = try normalized.decodeAttribute((try metricFieldAt(metadata, state.attribute_current)).payload);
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

fn metricFieldAt(metadata: []const u8, offset: usize) !normalized.Field {
    var iterator: normalized.Iterator = .{ .bytes = metadata, .offset = offset };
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
    return html.copyEscaped(normalized.primaryPointValue(point, &buffer), &state.source_index, output, length);
}

fn copyDecimal(value: anytype, state: *RenderState, output: []u8, length: *usize) bool {
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("{d}", .{value}) catch unreachable;
    return html.copyBytes(writer.buffered(), &state.source_index, output, length);
}

const MetadataWriter = struct {
    bytes: []u8,
    length: usize = 0,

    pub fn write(self: *MetadataWriter, input: []const u8) !void {
        if (input.len > self.bytes.len - self.length) return error.SeriesMetadataTooLarge;
        @memcpy(self.bytes[self.length..][0..input.len], input);
        self.length += input.len;
    }
    pub fn writeByte(self: *MetadataWriter, value: u8) !void {
        try self.write(&.{value});
    }
    pub fn writeU16(self: *MetadataWriter, value: u16) !void {
        const little = std.mem.nativeToLittle(u16, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeU32(self: *MetadataWriter, value: u32) !void {
        const little = std.mem.nativeToLittle(u32, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeU64(self: *MetadataWriter, value: u64) !void {
        const little = std.mem.nativeToLittle(u64, value);
        try self.write(std.mem.asBytes(&little));
    }
    pub fn writeString(self: *MetadataWriter, value: []const u8) !void {
        if (value.len > std.math.maxInt(u32)) return error.SeriesMetadataTooLarge;
        try self.writeU32(@intCast(value.len));
        try self.write(value);
    }
    pub fn beginLength(self: *MetadataWriter) !usize {
        try self.writeU32(0);
        return self.length;
    }
    pub fn endLength(self: *MetadataWriter, start: usize) !void {
        const length = self.length - start;
        if (length > std.math.maxInt(u32)) return error.SeriesMetadataTooLarge;
        const little = std.mem.nativeToLittle(u32, @as(u32, @intCast(length)));
        @memcpy(self.bytes[start - 4 ..][0..4], std.mem.asBytes(&little));
    }
    pub fn beginField(self: *MetadataWriter, tag: normalized.Tag) !usize {
        try self.writeByte(@intFromEnum(tag));
        return self.beginLength();
    }
    pub fn endField(self: *MetadataWriter, start: usize) !void {
        try self.endLength(start);
    }
    pub fn printInt(self: *MetadataWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }
    pub fn printFloat(self: *MetadataWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }
    pub fn writeHex(self: *MetadataWriter, input: []const u8) !void {
        for (input) |byte| try self.write(&.{ hexDigit(byte >> 4), hexDigit(byte) });
    }
};

fn hexDigit(value: u8) u8 {
    return "0123456789abcdef"[value & 0xf];
}

fn hashKey(key: [16]u8) usize {
    return @truncate(std.hash.Wyhash.hash(0, &key));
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
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const common: Input = .{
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
    try std.testing.expectEqualStrings("1", normalized.primaryPointValue(store.get(first).?.parts.item, &value_buffer));
    try std.testing.expectEqualStrings("2", normalized.primaryPointValue(store.get(second).?.parts.item, &value_buffer));
    try std.testing.expect(store.get(first).?.parts.item.len < common.point.len + 5);
}

test "metric series occupy arrival-order slots without moving on update" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const first: Input = .{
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
    try std.testing.expectEqualStrings("first", normalized.findField(first_series.metadata, .name));
    const second_series = store.seriesView(.{ .slot = 1, .generation = store.series[1].generation }).?;
    try std.testing.expectEqualStrings("second", normalized.findField(second_series.metadata, .name));
}

test "metric page renders preprocessed layout and point template" {
    var registries = try TestRegistries.init();
    defer registries.deinit();
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const resource_id = try registries.resources.resolve("\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api");
    const scope_id = try registries.scopes.resolve("\x0a\x05meter", "");
    const input: Input = .{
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

    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var state = beginPage(&store);
    var complete: [16 * 1024]u8 = undefined;
    var complete_len: usize = 0;
    var chunk: [127]u8 = undefined;
    while (true) {
        const result = try renderPage(&store, &registries.resources, &registries.scopes, &assets, &state, &chunk);
        @memcpy(complete[complete_len..][0..result.length], chunk[0..result.length]);
        complete_len += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_len];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<title>Monit metrics</title>") != null);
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
        const result = try renderUpdates(&store, &registries.resources, &registries.scopes, &assets, &updates, &chunk);
        @memcpy(update_complete[update_length..][0..result.length], chunk[0..result.length]);
        update_length += result.length;
        if (result.done) break;
    }
    const update_rendered = update_complete[0..update_length];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, update_rendered, "data-metric-open"));
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "data-sequence=\"2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "<title>") == null);
    var no_updates = beginUpdates(store.newestSequence());
    const empty = try renderUpdates(&store, &registries.resources, &registries.scopes, &assets, &no_updates, &chunk);
    try std.testing.expect(empty.done);
    try std.testing.expectEqual(@as(usize, 0), empty.length);
}

test "metric detail streams one series and its retained points" {
    var registries = try TestRegistries.init();
    defer registries.deinit();
    const resource_id = try registries.resources.resolve("\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api");
    const scope_id = try registries.scopes.resolve("\x0a\x05meter", "");
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const input: Input = .{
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

    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var state = beginDetail(&store, key).?;
    var complete: [16 * 1024]u8 = undefined;
    var complete_length: usize = 0;
    var chunk: [109]u8 = undefined;
    while (true) {
        const result = try renderDetail(&store, &registries.resources, &registries.scopes, &assets, &state, &chunk);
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
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const base: Input = .{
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
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const old_semconv: Input = .{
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
    var store = try Store.init(&metadata, std.heap.pageSize());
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
