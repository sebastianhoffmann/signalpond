const std = @import("std");
const html = @import("html.zig");
const normalized = @import("normalized_metric.zig");
const payload_ring = @import("payload_ring.zig");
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
    metadata: [max_series_metadata]u8 = @splat(0),
};

pub const PointDescriptor = struct {
    generation: u32 = 0,
    payload: payload_ring.Allocation = .{ .logical_offset = 0, .length = 0 },
    sequence: u64 = 0,
    previous: ?types.Handle = null,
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

/// A metric series table plus a FIFO ring of points. Stable metric metadata is
/// stored once per series; only point protobuf is repeated in payload storage.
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
        if (input.point.len > self.payloads.capacity()) {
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
        while (self.count == self.points.len or !self.payloads.canAllocate(input.point.len))
            self.evictOldest();

        const slot = (self.oldest_slot + self.count) % self.points.len;
        const point = &self.points[slot];
        point.generation +%= 1;
        if (point.generation == 0) point.generation = 1;
        const handle: types.Handle = .{ .slot = @intCast(slot), .generation = point.generation };
        const payload = self.payloads.allocate(input.point.len);
        @memcpy(self.payloads.writable(payload), input.point);
        point.* = .{
            .generation = handle.generation,
            .payload = payload,
            .sequence = self.next_sequence,
            .previous = self.newest,
            .series = series_handle,
            .timestamp = input.timestamp,
            .start_timestamp = input.start_timestamp,
            .series_key = key,
            .kind = input.kind,
        };
        self.series[series_handle.slot].last_sequence = self.next_sequence;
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
    next: ?types.Handle,
    current: ?types.Handle = null,
    page_phase: PagePhase = .layout_before_main,
    layout_part: usize = 0,
    metrics_part: usize = 0,
    item_part: usize = 0,
    source_index: usize = 0,
};

pub fn beginPage(store: *const Store) RenderState {
    return .{ .next = store.newestHandle() };
}

pub fn renderPage(store: *const Store, assets: *templates.Assets, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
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
                const handle = state.next orelse {
                    state.page_phase = .metrics_after_loop;
                    continue;
                };
                const view = store.get(handle) orelse {
                    state.page_phase = .gap;
                    continue;
                };
                state.current = handle;
                state.next = view.descriptor.previous;
                state.item_part = 0;
                state.source_index = 0;
            }
            try assets.ensureMetricItem();
            if (!try renderMetricItem(store, assets.metric_item.parts, state, output, &length)) break;
        },
        .gap => {
            if (!html.copyBytes(html.eviction_gap_before_record, &state.source_index, output, &length)) break;
            state.current = null;
            state.next = null;
            state.page_phase = .metrics_after_loop;
        },
        .done => unreachable,
    };
    return .{ .length = length, .done = state.page_phase == .done };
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

fn renderMetricItem(store: *const Store, parts: []const templates.MetricItemPart, state: *RenderState, output: []u8, length: *usize) !bool {
    const view = store.get(state.current orelse return false) orelse {
        state.source_index = 0;
        state.page_phase = .gap;
        return true;
    };
    const metadata = view.parts.auxiliary;
    const series = store.getSeries(view.descriptor.series) orelse {
        state.source_index = 0;
        state.page_phase = .gap;
        return true;
    };
    while (state.item_part < parts.len) {
        const complete = switch (parts[state.item_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .sequence => copyDecimal(view.descriptor.sequence, state, output, length),
            .name => html.copyEscaped(normalized.findField(metadata, .name), &state.source_index, output, length),
            .description => html.copyEscaped(normalized.findField(metadata, .description), &state.source_index, output, length),
            .unit => html.copyEscaped(normalized.findField(metadata, .unit), &state.source_index, output, length),
            .timestamp => copyDecimal(view.descriptor.timestamp, state, output, length),
            .start_timestamp => copyDecimal(view.descriptor.start_timestamp, state, output, length),
            .kind => copyDecimal(view.descriptor.kind, state, output, length),
            .temporality => copyDecimal(series.temporality, state, output, length),
            .monotonic => html.copyBytes(if (series.monotonic) "true" else "false", &state.source_index, output, length),
            .series_key => html.copyHex(&view.descriptor.series_key, &state.source_index, output, length),
            .resource_hex => copyDecimal(series.resource_id, state, output, length),
            .scope_hex => copyDecimal(series.scope_id, state, output, length),
            .point_hex => html.copyHex(view.parts.item, &state.source_index, output, length),
        };
        if (!complete) return false;
        state.item_part += 1;
    }
    state.current = null;
    state.item_part = 0;
    return true;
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
        .point = "\x21\x01\x00\x00\x00\x00\x00\x00\x00",
        .timestamp = 1,
        .start_timestamp = 0,
        .kind = 1,
        .temporality = 0,
        .monotonic = false,
    };
    const first = try store.insert(common);
    var second_input = common;
    second_input.point = "\x21\x02\x00\x00\x00\x00\x00\x00\x00";
    second_input.timestamp = 2;
    const second = try store.insert(second_input);
    try std.testing.expectEqual(@as(usize, 1), store.series_count);
    try std.testing.expectEqualStrings("request.duration", store.get(first).?.primary);
    try std.testing.expectEqualSlices(u8, common.point, store.get(first).?.parts.item);
    try std.testing.expectEqualSlices(u8, second_input.point, store.get(second).?.parts.item);
}

test "metric page renders preprocessed layout and point template" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    _ = try store.insert(.{
        .resource_id = 0xab,
        .scope_id = 0,
        .name = "request.<duration>",
        .description = "duration & latency",
        .unit = "s",
        .point = "\x21\x01\x00\x00\x00\x00\x00\x00\x00",
        .timestamp = 20,
        .start_timestamp = 10,
        .kind = 2,
        .temporality = 1,
        .monotonic = true,
    });

    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var state = beginPage(&store);
    var complete: [16 * 1024]u8 = undefined;
    var complete_len: usize = 0;
    var chunk: [127]u8 = undefined;
    while (true) {
        const result = try renderPage(&store, &assets, &state, &chunk);
        @memcpy(complete[complete_len..][0..result.length], chunk[0..result.length]);
        complete_len += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_len];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<title>Monit metrics</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "request.&lt;duration&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "duration &amp; latency") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "##") == null);
    try std.testing.expect(std.mem.endsWith(u8, rendered, "</html>\n"));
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
    point[0] = 0x7a;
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
        .kind = 1,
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
