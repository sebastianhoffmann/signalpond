const std = @import("std");
const html = @import("html.zig");
const payload_ring = @import("payload_ring.zig");
const protobuf = @import("protobuf.zig");
const types = @import("storage_types.zig");

pub const Input = struct {
    resource: []const u8,
    scope: []const u8,
    record: []const u8,
    trace_id: [16]u8,
    span_id: [8]u8,
    parent_span_id: [8]u8,
    start_timestamp: u64,
    end_timestamp: u64,
    kind: u8,
};

pub const Descriptor = struct {
    generation: u32 = 0,
    payload: payload_ring.Allocation = .{ .logical_offset = 0, .length = 0 },
    sequence: u64 = 0,
    previous: ?types.Handle = null,
    previous_in_trace: ?types.Handle = null,
    trace_id: [16]u8 = @splat(0),
    span_id: [8]u8 = @splat(0),
    parent_span_id: [8]u8 = @splat(0),
    start_timestamp: u64 = 0,
    end_timestamp: u64 = 0,
    kind: u8 = 0,
};

const IndexEntry = struct {
    trace_id: [16]u8 = @splat(0),
    handle: types.Handle = .{ .slot = 0, .generation = 0 },
    occupied: bool = false,
};

pub const View = struct {
    handle: types.Handle,
    descriptor: *const Descriptor,
    blob: []const u8,
};

pub const Store = struct {
    descriptors: []Descriptor,
    trace_index: []IndexEntry,
    payloads: payload_ring.PayloadRing,
    oldest_slot: usize = 0,
    count: usize = 0,
    next_sequence: u64 = 1,
    newest: ?types.Handle = null,
    evictions: u64 = 0,
    rejected: u64 = 0,

    pub fn init(metadata_region: []u8, payload_capacity: usize) !Store {
        const bytes_per_descriptor = @sizeOf(Descriptor) + 2 * @sizeOf(IndexEntry);
        const descriptor_capacity = metadata_region.len / bytes_per_descriptor;
        if (descriptor_capacity == 0) return error.InvalidStoreCapacity;
        var fba = std.heap.FixedBufferAllocator.init(metadata_region);
        const allocator = fba.allocator();
        const descriptors = try allocator.alloc(Descriptor, descriptor_capacity);
        @memset(descriptors, .{});
        const trace_index = try allocator.alloc(IndexEntry, descriptor_capacity * 2);
        @memset(trace_index, .{});
        return .{
            .descriptors = descriptors,
            .trace_index = trace_index,
            .payloads = try payload_ring.PayloadRing.init(payload_capacity),
        };
    }

    pub fn deinit(self: *Store) void {
        self.payloads.deinit();
        self.* = undefined;
    }

    pub fn insert(self: *Store, input: Input) !types.Handle {
        const parts: types.Parts = .{ .resource = input.resource, .scope = input.scope, .item = input.record };
        const payload_length = try types.encodedLength(parts);
        if (payload_length > self.payloads.capacity()) {
            self.rejected +|= 1;
            return error.ItemTooLarge;
        }
        while (self.count == self.descriptors.len or !self.payloads.canAllocate(payload_length))
            self.evictOldest();

        const slot = (self.oldest_slot + self.count) % self.descriptors.len;
        const descriptor = &self.descriptors[slot];
        descriptor.generation +%= 1;
        if (descriptor.generation == 0) descriptor.generation = 1;
        const handle: types.Handle = .{ .slot = @intCast(slot), .generation = descriptor.generation };
        const previous_in_trace = if (!allZero(input.trace_id)) self.lookup(input.trace_id) else null;
        const payload = self.payloads.allocate(payload_length);
        types.writeBlob(self.payloads.writable(payload), parts);
        descriptor.* = .{
            .generation = handle.generation,
            .payload = payload,
            .sequence = self.next_sequence,
            .previous = self.newest,
            .previous_in_trace = previous_in_trace,
            .trace_id = input.trace_id,
            .span_id = input.span_id,
            .parent_span_id = input.parent_span_id,
            .start_timestamp = input.start_timestamp,
            .end_timestamp = input.end_timestamp,
            .kind = input.kind,
        };
        self.next_sequence +%= 1;
        if (self.next_sequence == 0) self.next_sequence = 1;
        self.count += 1;
        self.newest = handle;
        if (!allZero(input.trace_id)) self.indexPut(input.trace_id, handle);
        return handle;
    }

    pub fn get(self: *const Store, handle: types.Handle) ?View {
        if (handle.slot >= self.descriptors.len) return null;
        const descriptor = &self.descriptors[handle.slot];
        if (descriptor.generation != handle.generation or descriptor.sequence == 0) return null;
        return .{
            .handle = handle,
            .descriptor = descriptor,
            .blob = self.payloads.readable(descriptor.payload),
        };
    }

    pub fn pageView(self: *const Store, handle: types.Handle) !?types.PageView {
        const view = self.get(handle) orelse return null;
        return .{
            .handle = handle,
            .sequence = view.descriptor.sequence,
            .previous = view.descriptor.previous,
            .metadata = .{
                .timestamp = view.descriptor.start_timestamp,
                .end_timestamp = view.descriptor.end_timestamp,
                .key = view.descriptor.trace_id,
                .secondary = view.descriptor.span_id,
                .kind = view.descriptor.kind,
            },
            .parts = try types.decodeParts(view.blob),
        };
    }

    pub fn newestHandle(self: *const Store) ?types.Handle {
        return self.newest;
    }

    pub fn lookup(self: *const Store, trace_id: [16]u8) ?types.Handle {
        var slot = hashTraceId(trace_id) % self.trace_index.len;
        for (0..self.trace_index.len) |_| {
            const entry = &self.trace_index[slot];
            if (!entry.occupied) return null;
            if (std.mem.eql(u8, &entry.trace_id, &trace_id)) return if (self.get(entry.handle) != null) entry.handle else null;
            slot = (slot + 1) % self.trace_index.len;
        }
        return null;
    }

    pub fn payloadCapacity(self: *const Store) usize {
        return self.payloads.capacity();
    }

    pub fn payloadUsed(self: *const Store) usize {
        return self.payloads.usedBytes();
    }

    pub fn descriptorCapacity(self: *const Store) usize {
        return self.descriptors.len;
    }

    pub fn indexCapacity(self: *const Store) usize {
        return self.trace_index.len;
    }

    pub fn oldestSequence(self: *const Store) u64 {
        if (self.count == 0) return 0;
        return self.descriptors[self.oldest_slot].sequence;
    }

    pub fn newestSequence(self: *const Store) u64 {
        const view = self.get(self.newest orelse return 0) orelse return 0;
        return view.descriptor.sequence;
    }

    fn evictOldest(self: *Store) void {
        std.debug.assert(self.count != 0);
        const descriptor = &self.descriptors[self.oldest_slot];
        self.payloads.releaseOldest(descriptor.payload);
        descriptor.sequence = 0;
        self.oldest_slot = (self.oldest_slot + 1) % self.descriptors.len;
        self.count -= 1;
        self.evictions +|= 1;
        if (self.count == 0) {
            self.newest = null;
        } else {
            self.descriptors[self.oldest_slot].previous = null;
        }
    }

    fn indexPut(self: *Store, trace_id: [16]u8, handle: types.Handle) void {
        var slot = hashTraceId(trace_id) % self.trace_index.len;
        for (0..self.trace_index.len) |_| {
            const entry = &self.trace_index[slot];
            if (!entry.occupied or std.mem.eql(u8, &entry.trace_id, &trace_id) or self.get(entry.handle) == null) {
                entry.* = .{ .trace_id = trace_id, .handle = handle, .occupied = true };
                return;
            }
            slot = (slot + 1) % self.trace_index.len;
        }
        self.trace_index[hashTraceId(trace_id) % self.trace_index.len] = .{ .trace_id = trace_id, .handle = handle, .occupied = true };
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
        const title = "Monit traces";
        const heading = "Traces";
        const description = "Unstyled B2 storage output. Protobuf components are shown losslessly as hexadecimal.";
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
            if (!copyEscaped(primaryText(view), state, output, length)) return false;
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
                3 => "</pre><h3>auxiliary protobuf</h3><pre>",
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

fn primaryText(view: types.PageView) []const u8 {
    var reader = protobuf.Reader.init(view.parts.item);
    while (reader.next() catch null) |field| {
        if (field.number == 5 and field.wire() == .bytes and std.unicode.utf8ValidateSlice(field.value.bytes)) return field.value.bytes;
    }
    return "";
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
    try writer.print("<article data-sequence=\"{d}\"><h2>span {d}</h2><dl><dt>timestamp_unix_nano</dt><dd>{d}</dd><dt>end_or_observed_unix_nano</dt><dd>{d}</dd><dt>kind</dt><dd>{d}</dd><dt>severity</dt><dd>{d}</dd><dt>key</dt><dd><code>", .{ view.sequence, view.sequence, view.metadata.timestamp, view.metadata.end_timestamp, view.metadata.kind, view.metadata.severity });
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

fn allZero(trace_id: [16]u8) bool {
    for (trace_id) |byte| if (byte != 0) return false;
    return true;
}

fn hashTraceId(trace_id: [16]u8) usize {
    return @truncate(std.hash.Wyhash.hash(0, &trace_id));
}

test "span descriptors retain parentage and per-trace linkage" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var trace_id: [16]u8 = @splat(0);
    trace_id[0] = 42;
    var parent_id: [8]u8 = @splat(0);
    parent_id[0] = 3;
    const first = try store.insert(.{
        .resource = &.{},
        .scope = &.{},
        .record = "first",
        .trace_id = trace_id,
        .span_id = @splat(0),
        .parent_span_id = @splat(0),
        .start_timestamp = 1,
        .end_timestamp = 2,
        .kind = 2,
    });
    const second = try store.insert(.{
        .resource = &.{},
        .scope = &.{},
        .record = "second",
        .trace_id = trace_id,
        .span_id = @splat(0),
        .parent_span_id = parent_id,
        .start_timestamp = 3,
        .end_timestamp = 4,
        .kind = 3,
    });
    const view = store.get(second).?;
    try std.testing.expectEqual(first, view.descriptor.previous_in_trace.?);
    try std.testing.expectEqual(parent_id, view.descriptor.parent_span_id);
    try std.testing.expectEqual(second, store.lookup(trace_id).?);
}

test "span eviction terminates the retained chronological chain" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const record: [1000]u8 = @splat('s');
    for (0..5) |_| _ = try store.insert(.{
        .resource = &.{},
        .scope = &.{},
        .record = &record,
        .trace_id = @splat(0),
        .span_id = @splat(0),
        .parent_span_id = @splat(0),
        .start_timestamp = 1,
        .end_timestamp = 2,
        .kind = 1,
    });
    try std.testing.expect(store.evictions != 0);
    try std.testing.expectEqual(@as(?types.Handle, null), store.descriptors[store.oldest_slot].previous);
    var retained: usize = 0;
    var next = store.newestHandle();
    while (next) |handle| {
        const view = store.get(handle) orelse return error.StaleRetainedLink;
        retained += 1;
        next = view.descriptor.previous;
    }
    try std.testing.expectEqual(store.count, retained);
}
