const std = @import("std");
const html = @import("html.zig");
const payload_ring = @import("payload_ring.zig");
const types = @import("storage_types.zig");

const max_series_metadata = 2048;
const series_bytes_target = 8192;

pub const SeriesDescriptor = struct {
    generation: u32 = 0,
    occupied: bool = false,
    key: [16]u8 = @splat(0),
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
    key: [16]u8,
    resource: []const u8,
    scope: []const u8,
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
        const series_handle = try self.findOrCreateSeries(input);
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
            .series_key = input.key,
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
        const decoded = decodeSeriesMetadata(series.metadata[0..series.metadata_length]) catch return null;
        return .{
            .handle = handle,
            .descriptor = point,
            .parts = .{
                .resource = decoded.resource,
                .scope = decoded.scope,
                .item = self.payloads.readable(point.payload),
                .auxiliary = series.metadata[0..series.metadata_length],
            },
            .primary = decoded.name,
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

    fn findOrCreateSeries(self: *Store, input: Input) !types.Handle {
        if (self.lookupSeries(input.key)) |handle| return handle;
        const metadata_length = try seriesMetadataLength(input);
        if (metadata_length > max_series_metadata) {
            self.rejected +|= 1;
            return error.SeriesMetadataTooLarge;
        }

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
            .key = input.key,
            .kind = input.kind,
            .temporality = input.temporality,
            .monotonic = input.monotonic,
            .metadata_length = @intCast(metadata_length),
            .last_sequence = self.next_sequence,
        };
        writeSeriesMetadata(series.metadata[0..metadata_length], input);
        self.seriesIndexPut(input.key, handle);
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

const PagePhase = enum { layout_start, records, gap_before_record, gap_in_record, layout_end, done };
const RecordPhase = enum { primary, component_heading, component, record_end };

pub const RenderState = struct {
    next: ?types.Handle,
    current: ?types.Handle = null,
    page_phase: PagePhase = .layout_start,
    record_phase: RecordPhase = .primary,
    component: u8 = 0,
    source_index: usize = 0,
};

pub fn beginPage(store: *const Store) RenderState {
    return .{ .next = store.newestHandle() };
}

pub fn renderPage(store: *const Store, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    if (state.page_phase == .layout_start) {
        const title = "Monit metrics";
        const heading = "Metrics";
        const description = "Unstyled B2 storage output. Points are retained per deduplicated metric series.";
        var writer: std.Io.Writer = .fixed(output);
        html.writeLayoutStart(&writer, title, heading, description) catch return error.OutputTooSmall;
        length = writer.end;
        state.page_phase = .records;
    }

    while (state.page_phase == .records and length < output.len) {
        if (state.current == null) {
            const handle = state.next orelse {
                state.page_phase = .layout_end;
                break;
            };
            const view = (try store.pageView(handle)) orelse {
                state.page_phase = .gap_before_record;
                break;
            };
            const record_start = length;
            var writer: std.Io.Writer = .fixed(output[record_start..]);
            writeRecordStart(&writer, view) catch {
                if (record_start == 0) return error.OutputTooSmall;
                break;
            };
            length = record_start + writer.end;
            state.current = handle;
            state.next = view.previous;
            state.source_index = 0;
            state.record_phase = .primary;
        }
        if (!try renderCurrentRecord(store, state, output, &length)) break;
    }

    if (state.page_phase == .gap_before_record or state.page_phase == .gap_in_record) {
        const message = if (state.page_phase == .gap_before_record) html.eviction_gap_before_record else html.eviction_gap;
        if (try emitStatic(message, output, &length)) state.page_phase = .layout_end;
    }
    if (state.page_phase == .layout_end) {
        if (try emitStatic(html.layout_end, output, &length)) state.page_phase = .done;
    }
    return .{ .length = length, .done = state.page_phase == .done };
}

fn renderCurrentRecord(store: *const Store, state: *RenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.record_phase) {
        .primary => {
            const view = (try currentPageView(store, state)) orelse {
                state.page_phase = .gap_in_record;
                return true;
            };
            if (!copyEscaped(view.primary, state, output, length)) return false;
            state.component = 0;
            state.record_phase = .component_heading;
        },
        .component_heading => {
            const view = (try currentPageView(store, state)) orelse {
                state.page_phase = .gap_in_record;
                return true;
            };
            if (state.component == 3 and view.parts.auxiliary.len == 0) {
                state.record_phase = .record_end;
                continue;
            }
            if (state.component >= 4) {
                state.record_phase = .record_end;
                continue;
            }
            const heading = switch (state.component) {
                0 => html.resource_heading,
                1 => html.scope_heading,
                2 => html.item_heading,
                3 => "</pre><h3>metric series metadata</h3><pre>",
                else => unreachable,
            };
            if (!try emitStatic(heading, output, length)) return false;
            state.source_index = 0;
            state.record_phase = .component;
        },
        .component => {
            const view = (try currentPageView(store, state)) orelse {
                state.page_phase = .gap_in_record;
                return true;
            };
            if (!copyHex(componentBytes(view, state.component), state, output, length)) return false;
            state.component += 1;
            state.record_phase = .component_heading;
        },
        .record_end => {
            if (!try emitStatic(html.record_end, output, length)) return false;
            state.current = null;
            return true;
        },
    };
    return false;
}

fn currentPageView(store: *const Store, state: *const RenderState) !?types.PageView {
    return store.pageView(state.current orelse return null);
}

fn componentBytes(view: types.PageView, component: u8) []const u8 {
    return switch (component) {
        0 => view.parts.resource,
        1 => view.parts.scope,
        2 => view.parts.item,
        3 => view.parts.auxiliary,
        else => unreachable,
    };
}

fn writeRecordStart(writer: *std.Io.Writer, view: types.PageView) !void {
    try writer.print("<article data-sequence=\"{d}\"><h2>metric point {d}</h2><dl><dt>timestamp_unix_nano</dt><dd>{d}</dd><dt>end_or_observed_unix_nano</dt><dd>{d}</dd><dt>kind</dt><dd>{d}</dd><dt>severity</dt><dd>{d}</dd><dt>key</dt><dd><code>", .{ view.sequence, view.sequence, view.metadata.timestamp, view.metadata.end_timestamp, view.metadata.kind, view.metadata.severity });
    for (view.metadata.key) |byte| try writer.print("{x:0>2}", .{byte});
    try writer.writeAll("</code></dd><dt>secondary</dt><dd><code>");
    for (view.metadata.secondary) |byte| try writer.print("{x:0>2}", .{byte});
    try writer.writeAll("</code></dd></dl><h3>primary text</h3><pre>");
}

fn emitStatic(source: []const u8, output: []u8, length: *usize) !bool {
    if (source.len > output.len - length.*) {
        if (length.* == 0) return error.OutputTooSmall;
        return false;
    }
    @memcpy(output[length.*..][0..source.len], source);
    length.* += source.len;
    return true;
}

fn copyEscaped(source: []const u8, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.source_index < source.len) {
        const escaped = html.escapedByte(source[state.source_index]);
        const bytes = if (escaped.len == 0) source[state.source_index..][0..1] else escaped;
        if (bytes.len > output.len - length.*) return false;
        @memcpy(output[length.*..][0..bytes.len], bytes);
        length.* += bytes.len;
        state.source_index += 1;
    }
    state.source_index = 0;
    return true;
}

fn copyHex(source: []const u8, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.source_index < source.len) {
        if (output.len - length.* < 2) return false;
        const byte = source[state.source_index];
        output[length.*] = html.hexDigit(byte >> 4);
        output[length.* + 1] = html.hexDigit(byte);
        length.* += 2;
        state.source_index += 1;
    }
    state.source_index = 0;
    return true;
}

const SeriesMetadata = struct {
    resource: []const u8,
    scope: []const u8,
    name: []const u8,
    description: []const u8,
    unit: []const u8,
};

fn seriesMetadataLength(input: Input) !usize {
    var result: usize = 10;
    inline for (.{ input.resource, input.scope, input.name, input.description, input.unit }) |part| {
        if (part.len > std.math.maxInt(u16)) return error.SeriesMetadataTooLarge;
        result = std.math.add(usize, result, part.len) catch return error.SeriesMetadataTooLarge;
    }
    return result;
}

fn writeSeriesMetadata(output: []u8, input: Input) void {
    const parts = .{ input.resource, input.scope, input.name, input.description, input.unit };
    inline for (parts, 0..) |part, i| types.writeU16(output[i * 2 ..][0..2], @intCast(part.len));
    var offset: usize = 10;
    inline for (parts) |part| {
        @memcpy(output[offset..][0..part.len], part);
        offset += part.len;
    }
}

fn decodeSeriesMetadata(input: []const u8) !SeriesMetadata {
    if (input.len < 10) return error.CorruptBlob;
    var lengths: [5]u16 = undefined;
    for (&lengths, 0..) |*length, i| length.* = types.readU16(input[i * 2 ..][0..2]);
    var total: usize = 10;
    for (lengths) |length| total += length;
    if (total != input.len) return error.CorruptBlob;
    var offset: usize = 10;
    var parts: [5][]const u8 = undefined;
    for (&parts, lengths) |*part, length| {
        part.* = input[offset..][0..length];
        offset += length;
    }
    return .{ .resource = parts[0], .scope = parts[1], .name = parts[2], .description = parts[3], .unit = parts[4] };
}

fn hashKey(key: [16]u8) usize {
    return @truncate(std.hash.Wyhash.hash(0, &key));
}

test "metric store deduplicates series metadata across points" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var key: [16]u8 = @splat(0);
    key[0] = 7;
    const common: Input = .{
        .key = key,
        .resource = "resource",
        .scope = "scope",
        .name = "request.duration",
        .description = "duration",
        .unit = "s",
        .point = "first",
        .timestamp = 1,
        .start_timestamp = 0,
        .kind = 1,
        .temporality = 0,
        .monotonic = false,
    };
    const first = try store.insert(common);
    var second_input = common;
    second_input.point = "second";
    second_input.timestamp = 2;
    const second = try store.insert(second_input);
    try std.testing.expectEqual(@as(usize, 1), store.series_count);
    try std.testing.expectEqualStrings("request.duration", store.get(first).?.primary);
    try std.testing.expectEqualStrings("first", store.get(first).?.parts.item);
    try std.testing.expectEqualStrings("second", store.get(second).?.parts.item);
}

test "metric eviction terminates the retained chronological chain" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var key: [16]u8 = @splat(0);
    key[0] = 1;
    const point: [1000]u8 = @splat('p');
    for (0..5) |_| _ = try store.insert(.{
        .key = key,
        .resource = "resource",
        .scope = "scope",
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
