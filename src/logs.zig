const std = @import("std");
const html = @import("html.zig");
const payload_ring = @import("payload_ring.zig");
const protobuf = @import("protobuf.zig");
const templates = @import("templates.zig");
const types = @import("storage_types.zig");

pub const Input = struct {
    resource_id: u8,
    scope_id: u8,
    record: []const u8,
    timestamp: u64,
    observed_timestamp: u64,
    trace_id: [16]u8,
    span_id: [8]u8,
    severity: i32,
};

pub const Descriptor = struct {
    generation: u32 = 0,
    payload: payload_ring.Allocation = .{ .logical_offset = 0, .length = 0 },
    sequence: u64 = 0,
    previous: ?types.Handle = null,
    timestamp: u64 = 0,
    observed_timestamp: u64 = 0,
    trace_id: [16]u8 = @splat(0),
    span_id: [8]u8 = @splat(0),
    severity: i32 = 0,
    resource_id: u8 = 0,
    scope_id: u8 = 0,
};

pub const View = struct {
    handle: types.Handle,
    descriptor: *const Descriptor,
    blob: []const u8,
};

pub const Store = struct {
    descriptors: []Descriptor,
    payloads: payload_ring.PayloadRing,
    oldest_slot: usize = 0,
    count: usize = 0,
    next_sequence: u64 = 1,
    newest: ?types.Handle = null,
    evictions: u64 = 0,
    rejected: u64 = 0,

    pub fn init(metadata_region: []u8, payload_capacity: usize) !Store {
        const descriptor_capacity = metadata_region.len / @sizeOf(Descriptor);
        if (descriptor_capacity == 0) return error.InvalidStoreCapacity;
        var fba = std.heap.FixedBufferAllocator.init(metadata_region);
        const descriptors = try fba.allocator().alloc(Descriptor, descriptor_capacity);
        @memset(descriptors, .{});
        return .{
            .descriptors = descriptors,
            .payloads = try payload_ring.PayloadRing.init(payload_capacity),
        };
    }

    pub fn deinit(self: *Store) void {
        self.payloads.deinit();
        self.* = undefined;
    }

    pub fn insert(self: *Store, input: Input) !types.Handle {
        const parts: types.Parts = .{ .item = input.record };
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
        const payload = self.payloads.allocate(payload_length);
        types.writeBlob(self.payloads.writable(payload), parts);
        descriptor.* = .{
            .generation = handle.generation,
            .payload = payload,
            .sequence = self.next_sequence,
            .previous = self.newest,
            .timestamp = input.timestamp,
            .observed_timestamp = input.observed_timestamp,
            .trace_id = input.trace_id,
            .span_id = input.span_id,
            .severity = input.severity,
            .resource_id = input.resource_id,
            .scope_id = input.scope_id,
        };
        self.next_sequence +%= 1;
        if (self.next_sequence == 0) self.next_sequence = 1;
        self.count += 1;
        self.newest = handle;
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
                .timestamp = view.descriptor.timestamp,
                .end_timestamp = view.descriptor.observed_timestamp,
                .key = view.descriptor.trace_id,
                .secondary = view.descriptor.span_id,
                .severity = view.descriptor.severity,
            },
            .parts = try types.decodeParts(view.blob),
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

    pub fn descriptorCapacity(self: *const Store) usize {
        return self.descriptors.len;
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
};

const PagePhase = enum { layout_before_main, logs_before_loop, records, gap, logs_after_loop, layout_after_main, done };

pub const RenderState = struct {
    next: ?types.Handle,
    current: ?types.Handle = null,
    page_phase: PagePhase = .layout_before_main,
    layout_part: usize = 0,
    logs_part: usize = 0,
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
        .logs_before_loop, .logs_after_loop => {
            try assets.ensureLogs();
            if (!renderLogsTemplate(assets.logs.parts, state, output, &length)) break;
        },
        .records => {
            if (state.current == null) {
                const handle = state.next orelse {
                    state.page_phase = .logs_after_loop;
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
            try assets.ensureLogItem();
            if (!try renderLogItem(store, assets.log_item.parts, state, output, &length)) break;
        },
        .gap => {
            if (!html.copyBytes(html.eviction_gap_before_record, &state.source_index, output, &length)) break;
            state.current = null;
            state.next = null;
            state.page_phase = .logs_after_loop;
        },
        .done => unreachable,
    };
    return .{ .length = length, .done = state.page_phase == .done };
}

fn renderLayout(parts: []const templates.LayoutPart, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.layout_part < parts.len) {
        switch (parts[state.layout_part]) {
            .blob => |blob| if (!html.copyBytes(blob, &state.source_index, output, length)) return false,
            .title => if (!html.copyEscaped("Monit logs", &state.source_index, output, length)) return false,
            .main => {
                state.layout_part += 1;
                state.source_index = 0;
                state.page_phase = .logs_before_loop;
                return true;
            },
        }
        state.layout_part += 1;
    }
    state.page_phase = .done;
    return true;
}

fn renderLogsTemplate(parts: []const templates.LogsPart, state: *RenderState, output: []u8, length: *usize) bool {
    while (state.logs_part < parts.len) {
        switch (parts[state.logs_part]) {
            .blob => |blob| if (!html.copyBytes(blob, &state.source_index, output, length)) return false,
            .log_loop => {
                state.logs_part += 1;
                state.source_index = 0;
                state.page_phase = .records;
                return true;
            },
        }
        state.logs_part += 1;
    }
    state.page_phase = .layout_after_main;
    return true;
}

fn renderLogItem(store: *const Store, parts: []const templates.LogItemPart, state: *RenderState, output: []u8, length: *usize) !bool {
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
            .body => html.copyEscaped(logBody(decoded.item), &state.source_index, output, length),
            .timestamp => copyDecimal(view.descriptor.timestamp, state, output, length),
            .observed_timestamp => copyDecimal(view.descriptor.observed_timestamp, state, output, length),
            .severity => copyDecimal(view.descriptor.severity, state, output, length),
            .trace_id => html.copyHex(&view.descriptor.trace_id, &state.source_index, output, length),
            .span_id => html.copyHex(&view.descriptor.span_id, &state.source_index, output, length),
            .resource_hex => copyDecimal(view.descriptor.resource_id, state, output, length),
            .scope_hex => copyDecimal(view.descriptor.scope_id, state, output, length),
            .log_hex => html.copyHex(decoded.item, &state.source_index, output, length),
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

fn logBody(item: []const u8) []const u8 {
    var reader = protobuf.Reader.init(item);
    while (reader.next() catch null) |field| {
        if (field.number == 5 and field.wire() == .bytes) {
            const body = findStringField(field.value.bytes, 1);
            if (body.len != 0) return body;
        }
    }
    return findStringField(item, 3);
}

fn findStringField(input: []const u8, number: u29) []const u8 {
    var reader = protobuf.Reader.init(input);
    while (reader.next() catch null) |field| {
        if (field.number == number and field.wire() == .bytes and std.unicode.utf8ValidateSlice(field.value.bytes)) return field.value.bytes;
    }
    return "";
}

test "log descriptors retain log-specific fields across mirrored wrap" {
    var metadata: [32 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var trace_id: [16]u8 = @splat(0);
    trace_id[0] = 9;
    const payload: [1000]u8 = @splat('x');
    var handle: types.Handle = undefined;
    for (0..5) |_| handle = try store.insert(.{
        .resource_id = 0,
        .scope_id = 0,
        .record = &payload,
        .timestamp = 10,
        .observed_timestamp = 11,
        .trace_id = trace_id,
        .span_id = @splat(0),
        .severity = 17,
    });
    const view = store.get(handle).?;
    try std.testing.expectEqual(@as(u64, 10), view.descriptor.timestamp);
    try std.testing.expectEqual(@as(i32, 17), view.descriptor.severity);
    try std.testing.expectEqualSlices(u8, &payload, (try types.decodeParts(view.blob)).item);
    try std.testing.expect(store.evictions != 0);
    try std.testing.expectEqual(@as(?types.Handle, null), store.descriptors[store.oldest_slot].previous);
    var retained: usize = 0;
    var next = store.newestHandle();
    while (next) |retained_handle| {
        const retained_view = store.get(retained_handle) orelse return error.StaleRetainedLink;
        retained += 1;
        next = retained_view.descriptor.previous;
    }
    try std.testing.expectEqual(store.count, retained);

    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var page = beginPage(&store);
    var chunk: [512]u8 = undefined;
    while (true) {
        const result = try renderPage(&store, &assets, &page, &chunk);
        try std.testing.expect(std.mem.indexOf(u8, chunk[0..result.length], "data-eviction-gap") == null);
        if (result.done) break;
    }
}

test "log page streams and escapes its body" {
    var metadata: [32 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const record = [_]u8{ 0x1a, 0x03, '<', '&', '>' };
    _ = try store.insert(.{
        .resource_id = 0,
        .scope_id = 0,
        .record = &record,
        .timestamp = 0,
        .observed_timestamp = 0,
        .trace_id = @splat(0),
        .span_id = @splat(0),
        .severity = 0,
    });
    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var cursor = beginPage(&store);
    var complete: [16 * 1024]u8 = undefined;
    var complete_len: usize = 0;
    var chunk: [127]u8 = undefined;
    while (true) {
        const result = try renderPage(&store, &assets, &cursor, &chunk);
        @memcpy(complete[complete_len..][0..result.length], chunk[0..result.length]);
        complete_len += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_len];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<title>Monit logs</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "&lt;&amp;&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "##") == null);
    try std.testing.expect(std.mem.endsWith(u8, rendered, "</html>\n"));
}
