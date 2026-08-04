const std = @import("std");
const html = @import("html.zig");
const payload_ring = @import("payload_ring.zig");
const protobuf = @import("protobuf.zig");
const templates = @import("templates.zig");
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

const PagePhase = enum { layout_before_main, traces_before_loop, records, gap, traces_after_loop, layout_after_main, done };

pub const RenderState = struct {
    next: ?types.Handle,
    current: ?types.Handle = null,
    page_phase: PagePhase = .layout_before_main,
    layout_part: usize = 0,
    traces_part: usize = 0,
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
        .traces_before_loop, .traces_after_loop => {
            try assets.ensureTraces();
            if (!renderTracesTemplate(assets.traces.parts, state, output, &length)) break;
        },
        .records => {
            if (state.current == null) {
                const handle = state.next orelse {
                    state.page_phase = .traces_after_loop;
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
            try assets.ensureTraceItem();
            if (!try renderTraceItem(store, assets.trace_item.parts, state, output, &length)) break;
        },
        .gap => {
            if (!html.copyBytes(html.eviction_gap_before_record, &state.source_index, output, &length)) break;
            state.current = null;
            state.next = null;
            state.page_phase = .traces_after_loop;
        },
        .done => unreachable,
    };
    return .{ .length = length, .done = state.page_phase == .done };
}

fn renderLayout(parts: []const templates.LayoutPart, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.layout_part < parts.len) {
        switch (parts[state.layout_part]) {
            .blob => |blob| if (!html.copyBytes(blob, &state.source_index, output, length)) return false,
            .title => if (!html.copyEscaped("Monit traces", &state.source_index, output, length)) return false,
            .main => {
                state.layout_part += 1;
                state.source_index = 0;
                state.page_phase = .traces_before_loop;
                return true;
            },
        }
        state.layout_part += 1;
    }
    state.page_phase = .done;
    return true;
}

fn renderTracesTemplate(parts: []const templates.TracesPart, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.traces_part < parts.len) {
        switch (parts[state.traces_part]) {
            .blob => |blob| if (!html.copyBytes(blob, &state.source_index, output, length)) return false,
            .trace_loop => {
                state.traces_part += 1;
                state.source_index = 0;
                state.page_phase = .records;
                return true;
            },
        }
        state.traces_part += 1;
    }
    state.page_phase = .layout_after_main;
    return true;
}

fn renderTraceItem(store: *const Store, parts: []const templates.TraceItemPart, state: *RenderState, output: []u8, length: *usize) !bool {
    const view = store.get(state.current orelse return false) orelse {
        state.source_index = 0;
        state.page_phase = .gap;
        return true;
    };
    const decoded = try types.decodeParts(view.blob);
    while (state.item_part < parts.len) {
        const complete = switch (parts[state.item_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .sequence => copyDecimal(view.descriptor.sequence, state, output, length),
            .name => html.copyEscaped(primaryText(decoded.item), &state.source_index, output, length),
            .start_timestamp => copyDecimal(view.descriptor.start_timestamp, state, output, length),
            .end_timestamp => copyDecimal(view.descriptor.end_timestamp, state, output, length),
            .kind => copyDecimal(view.descriptor.kind, state, output, length),
            .trace_id => html.copyHex(&view.descriptor.trace_id, &state.source_index, output, length),
            .span_id => html.copyHex(&view.descriptor.span_id, &state.source_index, output, length),
            .parent_span_id => html.copyHex(&view.descriptor.parent_span_id, &state.source_index, output, length),
            .resource_hex => html.copyHex(decoded.resource, &state.source_index, output, length),
            .scope_hex => html.copyHex(decoded.scope, &state.source_index, output, length),
            .span_hex => html.copyHex(decoded.item, &state.source_index, output, length),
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

fn primaryText(item: []const u8) []const u8 {
    var reader = protobuf.Reader.init(item);
    while (reader.next() catch null) |field| {
        if (field.number == 5 and field.wire() == .bytes and std.unicode.utf8ValidateSlice(field.value.bytes)) return field.value.bytes;
    }
    return "";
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

test "trace page renders preprocessed layout and item templates" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const span = "\x2a\x06GET /x";
    var trace_id: [16]u8 = @splat(0);
    trace_id[0] = 0xab;
    _ = try store.insert(.{
        .resource = "resource",
        .scope = "scope",
        .record = span,
        .trace_id = trace_id,
        .span_id = @splat(0),
        .parent_span_id = @splat(0),
        .start_timestamp = 10,
        .end_timestamp = 20,
        .kind = 2,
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
    const page = complete[0..complete_len];
    try std.testing.expect(std.mem.indexOf(u8, page, "<title>Monit traces</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "<h2 class=\"font-medium\">GET /x</h2>") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "ab000000000000000000000000000000") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "##") == null);
    try std.testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
}
