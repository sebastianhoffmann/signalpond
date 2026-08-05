const std = @import("std");
const metric_ingestion = @import("ingestion/metric_ingestion.zig");
const payload_ring = @import("payload_ring.zig");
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
        const point_length = metric_ingestion.pointLength(input.point, input.kind) catch |err| {
            self.rejected +|= 1;
            return err;
        };
        if (point_length > self.payloads.capacity()) {
            self.rejected +|= 1;
            return error.ItemTooLarge;
        }
        var metadata_buffer: [max_series_metadata]u8 = undefined;
        var metadata_writer: MetadataWriter = .{ .bytes = &metadata_buffer };
        metric_ingestion.encode(input.name, input.description, input.unit, input.point, input.kind, &metadata_writer) catch |err| {
            self.rejected +|= 1;
            return err;
        };
        const metadata = metadata_buffer[0..metadata_writer.length];
        const key = try metric_ingestion.seriesKey(input.resource_id, input.scope_id, input.kind, input.temporality, input.monotonic, metadata);
        const series_handle = try self.findOrCreateSeries(key, metadata, input);
        while (self.count == self.points.len or !self.payloads.canAllocate(point_length))
            self.evictOldest();

        const slot = (self.oldest_slot + self.count) % self.points.len;
        const point = &self.points[slot];
        point.generation +%= 1;
        if (point.generation == 0) point.generation = 1;
        const handle: types.Handle = .{ .slot = @intCast(slot), .generation = point.generation };
        const payload = self.payloads.allocate(point_length);
        metric_ingestion.writePoint(self.payloads.writable(payload), input.point, input.kind) catch unreachable;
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
            .primary = metric_ingestion.findField(metadata, .name),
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

    pub fn seriesView(self: *const Store, handle: types.Handle) ?SeriesView {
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
    pub fn beginField(self: *MetadataWriter, tag: metric_ingestion.Tag) !usize {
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
