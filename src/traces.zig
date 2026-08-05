const std = @import("std");
const html = @import("html.zig");
const normalized = @import("normalized_span.zig");
const resources = @import("resources.zig");
const scopes = @import("scopes.zig");
const ringbuffer = @import("ringbuffer.zig");
const templates = @import("templates.zig");
const types = @import("storage_types.zig");

pub const Input = struct {
    resource_id: u8 = 0,
    scope_id: u8 = 0,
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
    payload_offset: u64 = 0,
    payload_length: usize = 0,
    sequence: u64 = 0,
    previous: ?types.Handle = null,
    previous_in_trace: ?types.Handle = null,
    previous_root: ?types.Handle = null,
    trace_id: [16]u8 = @splat(0),
    span_id: [8]u8 = @splat(0),
    parent_span_id: [8]u8 = @splat(0),
    start_timestamp: u64 = 0,
    end_timestamp: u64 = 0,
    kind: u8 = 0,
    status: u8 = 0,
    http_status: u16 = 0,
    resource_id: u8 = 0,
    scope_id: u8 = 0,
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
    payload: ringbuffer.MirroredBuffer,
    payload_write_offset: u64 = 0,
    payload_reclaim_offset: u64 = 0,
    payload_used: usize = 0,
    oldest_slot: usize = 0,
    count: usize = 0,
    next_sequence: u64 = 1,
    newest: ?types.Handle = null,
    newest_root: ?types.Handle = null,
    evictions: u64 = 0,
    rejected: u64 = 0,

    pub fn init(metadata_region: []u8, payload_capacity: usize) !Store {
        const bytes_per_descriptor = @sizeOf(Descriptor) + 2 * @sizeOf(IndexEntry);
        var fba = std.heap.FixedBufferAllocator.init(metadata_region);
        const allocator = fba.allocator();
        const descriptor_capacity = metadata_region.len / bytes_per_descriptor;
        if (descriptor_capacity == 0) return error.InvalidStoreCapacity;
        const descriptors = try allocator.alloc(Descriptor, descriptor_capacity);
        @memset(descriptors, .{});
        const trace_index = try allocator.alloc(IndexEntry, descriptor_capacity * 2);
        @memset(trace_index, .{});
        return .{
            .descriptors = descriptors,
            .trace_index = trace_index,
            .payload = try ringbuffer.MirroredBuffer.init(payload_capacity),
        };
    }

    pub fn deinit(self: *Store) void {
        self.payload.deinit();
        self.* = undefined;
    }

    pub fn insert(self: *Store, input: Input) !types.Handle {
        const resource_id = input.resource_id;
        if (self.count == self.descriptors.len) self.evictOldest();
        var writer: PayloadWriter = .{ .store = self, .start = self.payload_write_offset };
        const extracted = normalized.encodeSpan(input.record, &writer) catch |err| {
            self.rejected +|= 1;
            return err;
        };

        const slot = (self.oldest_slot + self.count) % self.descriptors.len;
        const descriptor = &self.descriptors[slot];
        descriptor.generation +%= 1;
        if (descriptor.generation == 0) descriptor.generation = 1;
        const handle: types.Handle = .{ .slot = @intCast(slot), .generation = descriptor.generation };
        const previous_in_trace = if (!allZero(input.trace_id)) self.lookup(input.trace_id) else null;
        const is_root = allZero(input.parent_span_id);
        descriptor.* = .{
            .generation = handle.generation,
            .payload_offset = writer.start,
            .payload_length = writer.length,
            .sequence = self.next_sequence,
            .previous = self.newest,
            .previous_in_trace = previous_in_trace,
            .previous_root = if (is_root) self.newest_root else null,
            .trace_id = input.trace_id,
            .span_id = input.span_id,
            .parent_span_id = input.parent_span_id,
            .start_timestamp = input.start_timestamp,
            .end_timestamp = input.end_timestamp,
            .kind = input.kind,
            .status = extracted.status,
            .http_status = extracted.http_status,
            .resource_id = resource_id,
            .scope_id = input.scope_id,
        };
        self.payload_write_offset +%= @intCast(writer.length);
        self.payload_used += writer.length;
        self.next_sequence +%= 1;
        if (self.next_sequence == 0) self.next_sequence = 1;
        self.count += 1;
        self.newest = handle;
        if (is_root) self.newest_root = handle;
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
            .blob = self.payload.constSlice(descriptor.payload_offset, descriptor.payload_length),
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
            .parts = .{ .item = view.blob },
        };
    }

    pub fn newestHandle(self: *const Store) ?types.Handle {
        return self.newest;
    }

    pub fn newestRootHandle(self: *const Store) ?types.Handle {
        return self.newest_root;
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
        return self.payload.capacity();
    }

    pub fn payloadUsed(self: *const Store) usize {
        return self.payload_used;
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
        const evicted: types.Handle = .{ .slot = @intCast(self.oldest_slot), .generation = descriptor.generation };
        std.debug.assert(descriptor.payload_offset == self.payload_reclaim_offset);
        self.payload_reclaim_offset +%= @intCast(descriptor.payload_length);
        self.payload_used -= descriptor.payload_length;
        descriptor.sequence = 0;
        self.oldest_slot = (self.oldest_slot + 1) % self.descriptors.len;
        self.count -= 1;
        self.evictions +|= 1;
        if (self.count == 0) {
            self.newest = null;
            self.newest_root = null;
        } else {
            self.descriptors[self.oldest_slot].previous = null;
            if (self.newest_root != null and std.meta.eql(self.newest_root.?, evicted)) self.newest_root = null;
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

const PayloadWriter = struct {
    store: *Store,
    start: u64,
    length: usize = 0,

    pub fn write(self: *PayloadWriter, bytes: []const u8) !void {
        if (bytes.len > self.store.payload.capacity() - self.length) return error.ItemTooLarge;
        while (self.store.payload_used + self.length + bytes.len > self.store.payload.capacity())
            self.store.evictOldest();
        @memcpy(self.store.payload.slice(self.start +% @as(u64, @intCast(self.length)), bytes.len), bytes);
        self.length += bytes.len;
    }

    pub fn writeByte(self: *PayloadWriter, value: u8) !void {
        try self.write(&.{value});
    }

    pub fn writeU32(self: *PayloadWriter, value: u32) !void {
        const little = std.mem.nativeToLittle(u32, value);
        try self.write(std.mem.asBytes(&little));
    }

    pub fn writeU16(self: *PayloadWriter, value: u16) !void {
        const little = std.mem.nativeToLittle(u16, value);
        try self.write(std.mem.asBytes(&little));
    }

    pub fn writeU64(self: *PayloadWriter, value: u64) !void {
        const little = std.mem.nativeToLittle(u64, value);
        try self.write(std.mem.asBytes(&little));
    }

    pub fn writeString(self: *PayloadWriter, value: []const u8) !void {
        if (value.len > std.math.maxInt(u32)) return error.ItemTooLarge;
        try self.writeU32(@intCast(value.len));
        try self.write(value);
    }

    pub fn beginLength(self: *PayloadWriter) !usize {
        try self.writeU32(0);
        return self.length;
    }

    pub fn endLength(self: *PayloadWriter, payload_start: usize) !void {
        const length = self.length - payload_start;
        if (length > std.math.maxInt(u32)) return error.ItemTooLarge;
        const little = std.mem.nativeToLittle(u32, @as(u32, @intCast(length)));
        @memcpy(self.store.payload.slice(self.start +% @as(u64, @intCast(payload_start - 4)), 4), std.mem.asBytes(&little));
    }

    pub fn beginField(self: *PayloadWriter, tag: normalized.Tag) !usize {
        try self.writeByte(@intFromEnum(tag));
        return self.beginLength();
    }

    pub fn endField(self: *PayloadWriter, payload_start: usize) !void {
        try self.endLength(payload_start);
    }

    pub fn writeTaggedBytes(self: *PayloadWriter, tag: u8, bytes: []const u8) !void {
        try self.writeByte(tag);
        try self.writeString(bytes);
    }

    pub fn writeTaggedU64(self: *PayloadWriter, tag: u8, value: u64) !void {
        try self.writeByte(tag);
        try self.writeU64(value);
    }

    pub fn writeTaggedU32(self: *PayloadWriter, tag: u8, value: u32) !void {
        try self.writeByte(tag);
        try self.writeU32(value);
    }

    pub fn printInt(self: *PayloadWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.print("{d}", .{value});
        try self.write(writer.buffered());
    }

    pub fn printFloat(self: *PayloadWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.print("{d}", .{value});
        try self.write(writer.buffered());
    }

    pub fn writeHex(self: *PayloadWriter, bytes: []const u8) !void {
        for (bytes) |byte| try self.write(&.{ html.hexDigit(byte >> 4), html.hexDigit(byte) });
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
    return .{ .next = store.newestRootHandle() };
}

pub fn renderPage(store: *const Store, registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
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
                    state.next = null;
                    state.page_phase = .traces_after_loop;
                    continue;
                };
                state.current = handle;
                state.next = view.descriptor.previous_root;
                state.item_part = 0;
                state.source_index = 0;
            }
            try assets.ensureTraceItem();
            if (!try renderTraceItem(store, registry, scope_registry, assets.trace_item.parts, state, output, &length)) break;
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

pub const UpdateRenderState = struct {
    page: RenderState,
    after_sequence: u64,
    done: bool = false,
};

pub fn beginUpdates(store: *const Store, after_sequence: u64) UpdateRenderState {
    return .{
        .page = .{ .next = store.newestRootHandle(), .page_phase = .records },
        .after_sequence = after_sequence,
    };
}

pub fn renderUpdates(store: *const Store, registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *UpdateRenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    while (length < output.len and !state.done) {
        if (state.page.current == null) {
            const handle = state.page.next orelse {
                state.done = true;
                break;
            };
            const view = store.get(handle) orelse {
                state.done = true;
                break;
            };
            if (view.descriptor.sequence <= state.after_sequence) {
                state.done = true;
                break;
            }
            state.page.current = handle;
            state.page.next = view.descriptor.previous_root;
            state.page.item_part = 0;
            state.page.source_index = 0;
        }
        try assets.ensureTraceItem();
        if (!try renderTraceItem(store, registry, scope_registry, assets.trace_item.parts, &state.page, output, &length)) break;
        if (state.page.page_phase == .gap) state.done = true;
    }
    return .{ .length = length, .done = state.done };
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

fn renderTraceItem(store: *const Store, registry: *const resources.Registry, scope_registry: *const scopes.Registry, parts: []const templates.TraceItemPart, state: *RenderState, output: []u8, length: *usize) !bool {
    const view = store.get(state.current orelse return false) orelse {
        state.source_index = 0;
        state.page_phase = .gap;
        return true;
    };
    const resource = registry.get(view.descriptor.resource_id);
    const scope = scope_registry.get(view.descriptor.scope_id);
    while (state.item_part < parts.len) {
        const complete = switch (parts[state.item_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .sequence => copyDecimal(view.descriptor.sequence, state, output, length),
            .name => html.copyEscaped(normalized.findField(view.blob, .name), &state.source_index, output, length),
            .start_timestamp => copyDecimal(view.descriptor.start_timestamp, state, output, length),
            .end_timestamp => copyDecimal(view.descriptor.end_timestamp, state, output, length),
            .duration_ms => copyDuration(view.descriptor.start_timestamp, view.descriptor.end_timestamp, &state.source_index, output, length),
            .kind => copyDecimal(view.descriptor.kind, state, output, length),
            .service_name => html.copyEscaped(resource.service_name, &state.source_index, output, length),
            .service_instance => html.copyEscaped(resource.service_instance, &state.source_index, output, length),
            .resource_id => copyDecimal(view.descriptor.resource_id, state, output, length),
            .scope_id => copyDecimal(view.descriptor.scope_id, state, output, length),
            .scope_name => html.copyEscaped(scope.name, &state.source_index, output, length),
            .scope_version => html.copyEscaped(scope.version, &state.source_index, output, length),
            .status => html.copyEscaped(statusName(view.descriptor.status), &state.source_index, output, length),
            .http_status => copyPageOptionalDecimal(view.descriptor.http_status, state, output, length),
            .http_method, .http_route, .db_system, .db_operation, .db_namespace, .db_query, .events, .attribute_bags => true,
            .trace_id => html.copyHex(&view.descriptor.trace_id, &state.source_index, output, length),
            .span_id => html.copyHex(&view.descriptor.span_id, &state.source_index, output, length),
            .parent_span_id => html.copyHex(&view.descriptor.parent_span_id, &state.source_index, output, length),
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

fn copyPageOptionalDecimal(value: u16, state: *RenderState, output: []u8, length: *usize) bool {
    if (value == 0) return true;
    return copyDecimal(value, state, output, length);
}

const DetailPhase = enum { template_before_loop, spans, gap, template_after_loop, done };
const AttributePhase = enum { start, seek, row_start, key, middle, value, row_end, finish, done };
const EventPhase = enum { start, seek, card_start, time_attribute, time_middle, time_text, name_start, name, header_end, attributes_start, attribute_seek, attribute_row_start, attribute_key, attribute_middle, attribute_value, attribute_row_end, attributes_end, dropped, card_end, finish, done };

pub const DetailRenderState = struct {
    next: ?types.Handle,
    current: ?types.Handle = null,
    phase: DetailPhase = .template_before_loop,
    template_part: usize = 0,
    item_part: usize = 0,
    source_index: usize = 0,
    attribute_phase: AttributePhase = .start,
    attribute_offset: usize = 0,
    attribute_current: usize = 0,
    event_phase: EventPhase = .start,
    event_offset: usize = 0,
    event_current: usize = 0,
    event_attribute_offset: usize = 0,
    event_attribute_current: usize = 0,
};

pub fn beginDetail(store: *const Store, trace_id: [16]u8) ?DetailRenderState {
    return .{ .next = store.lookup(trace_id) orelse return null };
}

pub fn renderDetail(store: *const Store, registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *DetailRenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    while (length < output.len and state.phase != .done) switch (state.phase) {
        .template_before_loop, .template_after_loop => {
            try assets.ensureTraceDetail();
            if (!renderDetailTemplate(assets.trace_detail.parts, state, output, &length)) break;
        },
        .spans => {
            if (state.current == null) {
                const handle = state.next orelse {
                    state.phase = .template_after_loop;
                    continue;
                };
                const view = store.get(handle) orelse {
                    state.phase = .gap;
                    continue;
                };
                state.current = handle;
                state.next = view.descriptor.previous_in_trace;
                state.item_part = 0;
                state.source_index = 0;
                state.attribute_phase = .start;
                state.attribute_offset = 0;
                state.attribute_current = 0;
                state.event_phase = .start;
                state.event_offset = 0;
                state.event_current = 0;
                state.event_attribute_offset = 0;
                state.event_attribute_current = 0;
            }
            try assets.ensureTraceDetailSpan();
            if (!try renderDetailSpan(store, registry, scope_registry, assets.trace_detail_span.parts, state, output, &length)) break;
        },
        .gap => {
            if (!html.copyBytes(html.eviction_gap_before_record, &state.source_index, output, &length)) break;
            state.current = null;
            state.next = null;
            state.phase = .template_after_loop;
        },
        .done => unreachable,
    };
    return .{ .length = length, .done = state.phase == .done };
}

fn renderDetailTemplate(parts: []const templates.TraceDetailPart, state: *DetailRenderState, output: []u8, length: *usize) bool {
    while (state.template_part < parts.len) {
        switch (parts[state.template_part]) {
            .blob => |blob| if (!html.copyBytes(blob, &state.source_index, output, length)) return false,
            .span_loop => {
                state.template_part += 1;
                state.source_index = 0;
                state.phase = .spans;
                return true;
            },
        }
        state.template_part += 1;
    }
    state.phase = .done;
    return true;
}

fn renderDetailSpan(store: *const Store, registry: *const resources.Registry, scope_registry: *const scopes.Registry, parts: []const templates.TraceItemPart, state: *DetailRenderState, output: []u8, length: *usize) !bool {
    const view = store.get(state.current orelse return false) orelse {
        state.source_index = 0;
        state.phase = .gap;
        return true;
    };
    const resource = registry.get(view.descriptor.resource_id);
    const scope = scope_registry.get(view.descriptor.scope_id);
    while (state.item_part < parts.len) {
        const complete = switch (parts[state.item_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .sequence => copyDetailDecimal(view.descriptor.sequence, state, output, length),
            .name => html.copyEscaped(normalized.findField(view.blob, .name), &state.source_index, output, length),
            .start_timestamp => copyDetailDecimal(view.descriptor.start_timestamp, state, output, length),
            .end_timestamp => copyDetailDecimal(view.descriptor.end_timestamp, state, output, length),
            .duration_ms => copyDuration(view.descriptor.start_timestamp, view.descriptor.end_timestamp, &state.source_index, output, length),
            .kind => copyDetailDecimal(view.descriptor.kind, state, output, length),
            .service_name => html.copyEscaped(resource.service_name, &state.source_index, output, length),
            .service_instance => html.copyEscaped(resource.service_instance, &state.source_index, output, length),
            .resource_id => copyDetailDecimal(view.descriptor.resource_id, state, output, length),
            .scope_id => copyDetailDecimal(view.descriptor.scope_id, state, output, length),
            .scope_name => html.copyEscaped(scope.name, &state.source_index, output, length),
            .scope_version => html.copyEscaped(scope.version, &state.source_index, output, length),
            .status => html.copyEscaped(statusName(view.descriptor.status), &state.source_index, output, length),
            .http_status => copyOptionalDecimal(view.descriptor.http_status, state, output, length),
            .http_method => html.copyEscaped(attributeValue(view.blob, .span_attribute, &.{ "http.request.method", "http.method" }), &state.source_index, output, length),
            .http_route => html.copyEscaped(attributeValue(view.blob, .span_attribute, &.{ "http.route", "url.path", "http.target" }), &state.source_index, output, length),
            .db_system => html.copyEscaped(attributeValue(view.blob, .span_attribute, &.{ "db.system.name", "db.system" }), &state.source_index, output, length),
            .db_operation => html.copyEscaped(attributeValue(view.blob, .span_attribute, &.{"db.operation.name"}), &state.source_index, output, length),
            .db_namespace => html.copyEscaped(attributeValue(view.blob, .span_attribute, &.{ "db.namespace", "db.name" }), &state.source_index, output, length),
            .db_query => html.copyEscaped(attributeValue(view.blob, .span_attribute, &.{ "db.query.text", "db.statement" }), &state.source_index, output, length),
            .events => try renderEvents(view.blob, state, output, length),
            .attribute_bags => try renderAttributeBags(view.blob, state, output, length),
            .trace_id => html.copyHex(&view.descriptor.trace_id, &state.source_index, output, length),
            .span_id => html.copyHex(&view.descriptor.span_id, &state.source_index, output, length),
            .parent_span_id => html.copyHex(&view.descriptor.parent_span_id, &state.source_index, output, length),
        };
        if (!complete) return false;
        state.item_part += 1;
    }
    state.current = null;
    state.item_part = 0;
    return true;
}

fn copyDetailDecimal(value: anytype, state: *DetailRenderState, output: []u8, length: *usize) bool {
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("{d}", .{value}) catch unreachable;
    return html.copyBytes(writer.buffered(), &state.source_index, output, length);
}

fn copyOptionalDecimal(value: u16, state: *DetailRenderState, output: []u8, length: *usize) bool {
    if (value == 0) return true;
    return copyDetailDecimal(value, state, output, length);
}

fn statusName(status: u8) []const u8 {
    return switch (status) {
        1 => "OK",
        2 => "Error",
        else => "Unset",
    };
}

fn renderAttributeBags(span_blob: []const u8, state: *DetailRenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.attribute_phase) {
        .start => {
            if (!html.copyBytes("<section class=\"mt-3\"><h4 class=\"font-medium text-slate-300\">Attributes</h4><div class=\"mt-2 divide-y divide-slate-800 rounded border border-slate-800\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .seek;
        },
        .seek => {
            var iterator: normalized.Iterator = .{ .bytes = span_blob, .offset = state.attribute_offset };
            while (try iterator.next()) |field| {
                const current = state.attribute_offset;
                state.attribute_offset = iterator.offset;
                if (field.tag != .span_attribute) continue;
                state.attribute_current = current;
                state.attribute_phase = .row_start;
                break;
            } else state.attribute_phase = .finish;
        },
        .row_start => {
            const field = try normalizedFieldAt(span_blob, state.attribute_current);
            const prefix = switch (field.tag) {
                .span_attribute => "<div class=\"grid grid-cols-[minmax(12rem,1fr)_minmax(16rem,2fr)] gap-4 px-3 py-2\"><div class=\"min-w-0\"><span class=\"mr-2 rounded bg-slate-800 px-1.5 py-0.5 text-[10px] uppercase text-slate-500\">span</span><code class=\"break-all text-slate-300\">",
                else => return error.InvalidNormalizedSpan,
            };
            if (!html.copyBytes(prefix, &state.source_index, output, length)) return false;
            state.attribute_phase = .key;
        },
        .key => {
            const attribute = try normalized.decodeAttribute((try normalizedFieldAt(span_blob, state.attribute_current)).payload);
            if (!html.copyEscaped(attribute.key, &state.source_index, output, length)) return false;
            state.attribute_phase = .middle;
        },
        .middle => {
            if (!html.copyBytes("</code></div><div class=\"min-w-0 whitespace-pre-wrap break-words font-mono text-slate-200\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .value;
        },
        .value => {
            const attribute = try normalized.decodeAttribute((try normalizedFieldAt(span_blob, state.attribute_current)).payload);
            var value_buffer: [32]u8 = undefined;
            if (!html.copyEscaped(attribute.valueText(&value_buffer), &state.source_index, output, length)) return false;
            state.attribute_phase = .row_end;
        },
        .row_end => {
            if (!html.copyBytes("</div></div>", &state.source_index, output, length)) return false;
            state.attribute_phase = .seek;
        },
        .finish => {
            if (!html.copyBytes("</div></section>", &state.source_index, output, length)) return false;
            state.attribute_phase = .done;
        },
        .done => return true,
    };
    return false;
}

fn renderEvents(span_blob: []const u8, state: *DetailRenderState, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.event_phase) {
        .start => {
            if (!try hasRenderableEvents(span_blob)) {
                state.event_phase = .done;
                continue;
            }
            if (!html.copyBytes("<section class=\"mt-3\"><h4 class=\"font-medium text-slate-300\">Events</h4><div class=\"mt-2 space-y-2\">", &state.source_index, output, length)) return false;
            state.event_phase = .seek;
        },
        .seek => {
            var iterator: normalized.Iterator = .{ .bytes = span_blob, .offset = state.event_offset };
            while (try iterator.next()) |field| {
                const current = state.event_offset;
                state.event_offset = iterator.offset;
                if (field.tag != .event) continue;
                state.event_current = current;
                state.event_attribute_offset = 0;
                state.event_phase = .card_start;
                break;
            } else state.event_phase = .finish;
        },
        .card_start => {
            const event = try normalized.decodeEvent((try normalizedFieldAt(span_blob, state.event_current)).payload);
            const is_exception = std.mem.eql(u8, event.name, "exception") or std.mem.endsWith(u8, event.name, ".exception");
            const prefix = if (is_exception)
                "<article class=\"rounded border border-slate-800 bg-slate-900/60 p-3\"><header class=\"flex flex-wrap items-baseline gap-2\"><span class=\"text-xs font-semibold uppercase tracking-wide text-red-400\">Exception</span><time class=\"ml-auto text-xs text-slate-500\" data-unix-nano=\""
            else
                "<article class=\"rounded border border-slate-800 bg-slate-900/60 p-3\"><header class=\"flex flex-wrap items-baseline gap-2\"><span class=\"text-xs font-semibold uppercase tracking-wide text-slate-500\">Event</span><time class=\"ml-auto text-xs text-slate-500\" data-unix-nano=\"";
            if (!html.copyBytes(prefix, &state.source_index, output, length)) return false;
            state.event_phase = .time_attribute;
        },
        .time_attribute => {
            const event = try normalized.decodeEvent((try normalizedFieldAt(span_blob, state.event_current)).payload);
            if (!copyDetailDecimal(event.timestamp, state, output, length)) return false;
            state.event_phase = .time_middle;
        },
        .time_middle => {
            if (!html.copyBytes("\">", &state.source_index, output, length)) return false;
            state.event_phase = .time_text;
        },
        .time_text => {
            const event = try normalized.decodeEvent((try normalizedFieldAt(span_blob, state.event_current)).payload);
            if (!copyDetailDecimal(event.timestamp, state, output, length)) return false;
            state.event_phase = .name_start;
        },
        .name_start => {
            if (!html.copyBytes("</time></header><h5 class=\"mt-2 font-medium text-slate-100\">", &state.source_index, output, length)) return false;
            state.event_phase = .name;
        },
        .name => {
            const event = try normalized.decodeEvent((try normalizedFieldAt(span_blob, state.event_current)).payload);
            if (!html.copyEscaped(if (event.name.len == 0) "Unnamed event" else event.name, &state.source_index, output, length)) return false;
            state.event_phase = .header_end;
        },
        .header_end => {
            if (!html.copyBytes("</h5>", &state.source_index, output, length)) return false;
            state.event_phase = .attributes_start;
        },
        .attributes_start => {
            const payload = (try normalizedFieldAt(span_blob, state.event_current)).payload;
            var iterator: normalized.EventAttributeIterator = .{ .payload = payload };
            if (try iterator.next() == null) {
                state.event_phase = .dropped;
                continue;
            }
            if (!html.copyBytes("<dl class=\"mt-2 grid grid-cols-[max-content_minmax(0,1fr)] gap-x-3 gap-y-1 text-xs\">", &state.source_index, output, length)) return false;
            state.event_phase = .attribute_seek;
        },
        .attribute_seek => {
            const payload = (try normalizedFieldAt(span_blob, state.event_current)).payload;
            var iterator: normalized.EventAttributeIterator = .{ .payload = payload, .offset = state.event_attribute_offset };
            const current = state.event_attribute_offset;
            if (try iterator.next()) |_| {
                state.event_attribute_offset = iterator.offset;
                state.event_attribute_current = current;
                state.event_phase = .attribute_row_start;
            } else state.event_phase = .attributes_end;
        },
        .attribute_row_start => {
            if (!html.copyBytes("<dt><code class=\"break-all text-slate-500\">", &state.source_index, output, length)) return false;
            state.event_phase = .attribute_key;
        },
        .attribute_key => {
            const attribute = try normalized.decodeAttribute(try eventAttributeAt((try normalizedFieldAt(span_blob, state.event_current)).payload, state.event_attribute_current));
            if (!html.copyEscaped(attribute.key, &state.source_index, output, length)) return false;
            state.event_phase = .attribute_middle;
        },
        .attribute_middle => {
            if (!html.copyBytes("</code></dt><dd class=\"min-w-0 whitespace-pre-wrap break-words font-mono text-slate-200\">", &state.source_index, output, length)) return false;
            state.event_phase = .attribute_value;
        },
        .attribute_value => {
            const attribute = try normalized.decodeAttribute(try eventAttributeAt((try normalizedFieldAt(span_blob, state.event_current)).payload, state.event_attribute_current));
            var value_buffer: [32]u8 = undefined;
            if (!html.copyEscaped(attribute.valueText(&value_buffer), &state.source_index, output, length)) return false;
            state.event_phase = .attribute_row_end;
        },
        .attribute_row_end => {
            if (!html.copyBytes("</dd>", &state.source_index, output, length)) return false;
            state.event_phase = .attribute_seek;
        },
        .attributes_end => {
            if (!html.copyBytes("</dl>", &state.source_index, output, length)) return false;
            state.event_phase = .dropped;
        },
        .dropped => {
            const event = try normalized.decodeEvent((try normalizedFieldAt(span_blob, state.event_current)).payload);
            if (event.dropped_attributes != 0) {
                var buffer: [96]u8 = undefined;
                const notice = std.fmt.bufPrint(&buffer, "<p class=\"mt-2 text-xs text-slate-500\">{d} attributes dropped</p>", .{event.dropped_attributes}) catch return error.InvalidNormalizedSpan;
                if (!html.copyBytes(notice, &state.source_index, output, length)) return false;
            }
            state.event_phase = .card_end;
        },
        .card_end => {
            if (!html.copyBytes("</article>", &state.source_index, output, length)) return false;
            state.event_phase = .seek;
        },
        .finish => {
            if (!html.copyBytes("</div></section>", &state.source_index, output, length)) return false;
            state.event_phase = .done;
        },
        .done => return true,
    };
    return false;
}

fn hasRenderableEvents(span_blob: []const u8) !bool {
    var iterator: normalized.Iterator = .{ .bytes = span_blob };
    var count: usize = 0;
    var only_event_is_first_response = false;
    while (try iterator.next()) |field| {
        if (field.tag != .event) continue;
        count += 1;
        if (count > 1) return true;
        const event = try normalized.decodeEvent(field.payload);
        only_event_is_first_response = std.mem.eql(u8, event.name, "received-first-response");
    }
    return count == 1 and !only_event_is_first_response;
}

fn eventAttributeAt(payload: []const u8, offset: usize) ![]const u8 {
    var iterator: normalized.EventAttributeIterator = .{ .payload = payload, .offset = offset };
    return (try iterator.next()) orelse error.InvalidNormalizedSpan;
}

fn normalizedFieldAt(blob: []const u8, offset: usize) !normalized.Field {
    var iterator: normalized.Iterator = .{ .bytes = blob, .offset = offset };
    return (try iterator.next()) orelse error.InvalidNormalizedSpan;
}

fn copyDuration(start_timestamp: u64, end_timestamp: u64, source_index: *usize, output: []u8, length: *usize) bool {
    const nanoseconds = end_timestamp -| start_timestamp;
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("{d}.{d:0>3}", .{ nanoseconds / 1_000_000, (nanoseconds % 1_000_000) / 1_000 }) catch unreachable;
    return html.copyBytes(writer.buffered(), source_index, output, length);
}

fn attributeValue(blob: []const u8, tag: normalized.Tag, keys: []const []const u8) []const u8 {
    const attribute = normalized.findAttribute(blob, tag, keys) orelse return "";
    return switch (attribute.value) {
        .bytes => |bytes| bytes,
        .known => |value| normalized.attributes.knownValueName(value),
        .unsigned_16 => "",
    };
}

fn allZero(id: anytype) bool {
    for (id) |byte| if (byte != 0) return false;
    return true;
}

fn hashTraceId(trace_id: [16]u8) usize {
    return @truncate(std.hash.Wyhash.hash(0, &trace_id));
}

const TestRegistry = struct {
    memory: []u8,
    registry: resources.Registry,
    scope_memory: []u8,
    scopes: scopes.Registry,

    fn init() !TestRegistry {
        const memory = try std.testing.allocator.alloc(u8, resources.memoryCapacity());
        errdefer std.testing.allocator.free(memory);
        const scope_memory = try std.testing.allocator.alloc(u8, scopes.memoryCapacity());
        return .{ .memory = memory, .registry = try resources.Registry.init(memory), .scope_memory = scope_memory, .scopes = try scopes.Registry.init(scope_memory) };
    }

    fn deinit(self: *TestRegistry) void {
        std.testing.allocator.free(self.memory);
        std.testing.allocator.free(self.scope_memory);
        self.* = undefined;
    }
};

test "span descriptors retain parentage and per-trace linkage" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var trace_id: [16]u8 = @splat(0);
    trace_id[0] = 42;
    var parent_id: [8]u8 = @splat(0);
    parent_id[0] = 3;
    const first = try store.insert(.{
        .scope_id = 0,
        .record = "\x2a\x05first",
        .trace_id = trace_id,
        .span_id = @splat(0),
        .parent_span_id = @splat(0),
        .start_timestamp = 1,
        .end_timestamp = 2,
        .kind = 2,
    });
    const second = try store.insert(.{
        .scope_id = 0,
        .record = "\x2a\x06second",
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
    try std.testing.expectEqual(first, store.newestRootHandle().?);
}

test "span eviction terminates the retained chronological chain" {
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var record: [1003]u8 = @splat('s');
    record[0] = 0x2a;
    record[1] = 0xe8;
    record[2] = 0x07;
    for (0..5) |_| _ = try store.insert(.{
        .scope_id = 0,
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
    var test_registry = try TestRegistry.init();
    defer test_registry.deinit();
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const span = "\x2a\x06GET /x";
    var trace_id: [16]u8 = @splat(0);
    trace_id[0] = 0xab;
    var root_span_id: [8]u8 = @splat(0);
    root_span_id[0] = 1;
    _ = try store.insert(.{
        .scope_id = 0,
        .record = span,
        .trace_id = trace_id,
        .span_id = root_span_id,
        .parent_span_id = @splat(0),
        .start_timestamp = 10,
        .end_timestamp = 20,
        .kind = 2,
    });
    _ = try store.insert(.{
        .scope_id = 0,
        .record = "\x2a\x05child",
        .trace_id = trace_id,
        .span_id = @splat(2),
        .parent_span_id = root_span_id,
        .start_timestamp = 12,
        .end_timestamp = 18,
        .kind = 3,
    });

    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var state = beginPage(&store);
    var complete: [16 * 1024]u8 = undefined;
    var complete_len: usize = 0;
    var chunk: [127]u8 = undefined;
    while (true) {
        const result = try renderPage(&store, &test_registry.registry, &test_registry.scopes, &assets, &state, &chunk);
        @memcpy(complete[complete_len..][0..result.length], chunk[0..result.length]);
        complete_len += result.length;
        if (result.done) break;
    }
    const page = complete[0..complete_len];
    try std.testing.expect(std.mem.indexOf(u8, page, "<title>Monit traces</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, ">GET /x</div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, ">child</") == null);
    try std.testing.expect(std.mem.indexOf(u8, page, "ab000000000000000000000000000000") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "data-resource-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "data-timestamp-part=\"time\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "data-timestamp-part=\"date\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "##") == null);
    try std.testing.expect(std.mem.endsWith(u8, page, "</html>\n"));

    var updates = beginUpdates(&store, 0);
    var update_complete: [4096]u8 = undefined;
    var update_length: usize = 0;
    while (true) {
        const result = try renderUpdates(&store, &test_registry.registry, &test_registry.scopes, &assets, &updates, &chunk);
        @memcpy(update_complete[update_length..][0..result.length], chunk[0..result.length]);
        update_length += result.length;
        if (result.done) break;
    }
    const update_rendered = update_complete[0..update_length];
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "GET /x") != null);
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "child") == null);
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "<title>") == null);
    var no_updates = beginUpdates(&store, 1);
    const empty = try renderUpdates(&store, &test_registry.registry, &test_registry.scopes, &assets, &no_updates, &chunk);
    try std.testing.expect(empty.done);
    try std.testing.expectEqual(@as(usize, 0), empty.length);
}

test "trace detail streams every retained span for one trace" {
    var test_registry = try TestRegistry.init();
    defer test_registry.deinit();
    const resource_id = try test_registry.registry.resolve("\x0a\x25\x0a\x12telemetry.sdk.name\x12\x0f\x0a\x0dopentelemetry");
    const scope_id = try test_registry.scopes.resolve("\x0a\x1cMicrosoft.AspNetCore.Hosting\x12\x05" ++ "9.0.0", "");
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var trace_id: [16]u8 = @splat(0);
    trace_id[0] = 0xab;
    var root_span_id: [8]u8 = @splat(0);
    root_span_id[0] = 1;
    const root_record = "\x2a\x04root" ++
        "\x4a\x20\x0a\x19http.response.status_code\x12\x03\x18\x94\x03" ++
        "\x4a\x1b\x0a\x0ddb.query.text\x12\x0a\x0a\x08select 1" ++
        "\x5a\x65\x09\x7b\x00\x00\x00\x00\x00\x00\x00\x12\x09exception" ++
        "\x1a\x22\x0a\x11exception.message\x12\x0d\x0a\x0bbad <thing>" ++
        "\x1a\x29\x0a\x14exception.stacktrace\x12\x11\x0a\x0fline 1\nline <2>" ++
        "\x20\x02" ++
        "\x7a\x02\x18\x02";
    _ = try store.insert(.{
        .resource_id = resource_id,
        .scope_id = scope_id,
        .record = root_record,
        .trace_id = trace_id,
        .span_id = root_span_id,
        .parent_span_id = @splat(0),
        .start_timestamp = 10,
        .end_timestamp = 20,
        .kind = 2,
    });
    _ = try store.insert(.{
        .resource_id = resource_id,
        .scope_id = scope_id,
        .record = "\x2a\x05child",
        .trace_id = trace_id,
        .span_id = @splat(2),
        .parent_span_id = root_span_id,
        .start_timestamp = 12,
        .end_timestamp = 18,
        .kind = 3,
    });

    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var state = beginDetail(&store, trace_id).?;
    var complete: [16 * 1024]u8 = undefined;
    var complete_len: usize = 0;
    var chunk: [113]u8 = undefined;
    while (true) {
        const result = try renderDetail(&store, &test_registry.registry, &test_registry.scopes, &assets, &state, &chunk);
        @memcpy(complete[complete_len..][0..result.length], chunk[0..result.length]);
        complete_len += result.length;
        if (result.done) break;
    }
    const detail = complete[0..complete_len];
    const first_span_start = std.mem.indexOf(u8, detail, "<details data-trace-span").?;
    const first_span_tag_end = std.mem.indexOfPos(u8, detail, first_span_start, ">").?;
    try std.testing.expect(std.mem.indexOf(u8, detail[first_span_start..first_span_tag_end], " open") == null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "group-open:rotate-90") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "title=\"root\">root</div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "title=\"child\">child</div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "data-parent-span-id=\"0100000000000000\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "data-scope-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "Microsoft.AspNetCore.Hosting") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "select 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "http.response.status_code") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, ">Events</h4>") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, ">Exception</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, ">exception</h5>") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "bad &lt;thing&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "line 1\nline &lt;2&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "2 attributes dropped") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "data-trace-related-logs") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "Resource protobuf") == null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "telemetry.sdk.name") == null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "opentelemetry") == null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "##") == null);
}

test "a lone Npgsql first response event is not rendered" {
    const first_response = "\x09\x1c\x00\x00\x00\x02\x17\x00\x00\x00received-first-response";
    const exception = "\x09\x0e\x00\x00\x00\x02\x09\x00\x00\x00exception";
    try std.testing.expect(!try hasRenderableEvents(""));
    try std.testing.expect(!try hasRenderableEvents(first_response));
    try std.testing.expect(try hasRenderableEvents(exception));
    try std.testing.expect(try hasRenderableEvents(first_response ++ exception));
}

test "resource display fields decode string attributes" {
    const resource = "\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api" ++
        "\x0a\x1e\x0a\x13service.instance.id\x12\x07\x0a\x05api-1" ++
        "\x0a\x18\x0a\x0fservice.version\x12\x05\x0a\x031.2";
    var test_registry = try TestRegistry.init();
    defer test_registry.deinit();
    const resource_id = try test_registry.registry.resolve(resource);
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const handle = try store.insert(.{
        .resource_id = resource_id,
        .scope_id = 0,
        .record = "\x2a\x04root",
        .trace_id = @splat(1),
        .span_id = @splat(2),
        .parent_span_id = @splat(0),
        .start_timestamp = 1,
        .end_timestamp = 2,
        .kind = 2,
    });
    const resource_view = test_registry.registry.get(store.get(handle).?.descriptor.resource_id);
    const blob = resource_view.attributes;
    try std.testing.expectEqualStrings("api", resource_view.service_name);
    try std.testing.expectEqualStrings("api-1", resource_view.service_instance);
    try std.testing.expectEqualStrings("1.2", resource_view.service_version);
    try std.testing.expectEqualStrings("", attributeValue(blob, .resource_attribute, &.{"service.version"}));
    try std.testing.expectEqualStrings("", attributeValue(blob, .resource_attribute, &.{"missing"}));
}

test "normalized spans retain attributes and promote status fields" {
    const span = "\x2a\x04root" ++
        "\x4a\x20\x0a\x19http.response.status_code\x12\x03\x18\x94\x03" ++
        "\x4a\x1b\x0a\x0ddb.query.text\x12\x0a\x0a\x08select 1" ++
        "\x7a\x02\x18\x02";
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const handle = try store.insert(.{
        .scope_id = 0,
        .record = span,
        .trace_id = @splat(1),
        .span_id = @splat(2),
        .parent_span_id = @splat(0),
        .start_timestamp = 1,
        .end_timestamp = 2,
        .kind = 2,
    });
    const view = store.get(handle).?;
    try std.testing.expectEqual(@as(u8, 2), view.descriptor.status);
    try std.testing.expectEqual(@as(u16, 404), view.descriptor.http_status);
    try std.testing.expectEqualStrings("select 1", attributeValue(view.blob, .span_attribute, &.{"db.query.text"}));
    const status_attribute = normalized.findAttribute(view.blob, .span_attribute, &.{"http.response.status_code"}).?;
    var status_buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("404", status_attribute.valueText(&status_buffer));
}

test "resource envelopes are normalized once and referenced by byte id" {
    const resource = "\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api" ++
        "\x0a\x1e\x0a\x13service.instance.id\x12\x07\x0a\x05api-1";
    var test_registry = try TestRegistry.init();
    defer test_registry.deinit();
    var metadata: [64 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const resource_id = try test_registry.registry.resolve(resource);
    const handle = try store.insert(.{
        .resource_id = resource_id,
        .scope_id = 0,
        .record = "\x2a\x04root",
        .trace_id = @splat(1),
        .span_id = @splat(2),
        .parent_span_id = @splat(0),
        .start_timestamp = 1,
        .end_timestamp = 2,
        .kind = 2,
    });
    const view = store.get(handle).?;
    try std.testing.expect(resource_id != 0);
    try std.testing.expectEqual(resource_id, view.descriptor.resource_id);
    try std.testing.expectEqualStrings("", normalized.findField(view.blob, .resource_attribute));
    const resource_view = test_registry.registry.get(resource_id);
    try std.testing.expectEqualStrings("api", resource_view.service_name);
    try std.testing.expectEqualStrings("api-1", resource_view.service_instance);
    try std.testing.expectEqual(resource_id, try test_registry.registry.resolve(resource));
    try std.testing.expectEqual(@as(usize, 1), test_registry.registry.count());
}

test "resource ids evict the least recently seen envelope" {
    var test_registry = try TestRegistry.init();
    defer test_registry.deinit();
    var first_buffer: [64]u8 = undefined;
    const first_resource = makeInstanceResource(&first_buffer, 0);
    const first_id = try test_registry.registry.resolve(first_resource);
    var second_id: u8 = 0;
    for (1..255) |number| {
        var buffer: [64]u8 = undefined;
        const id = try test_registry.registry.resolve(makeInstanceResource(&buffer, number));
        if (number == 1) second_id = id;
    }
    try std.testing.expectEqual(first_id, try test_registry.registry.resolve(first_resource));
    var replacement_buffer: [64]u8 = undefined;
    const replacement_id = try test_registry.registry.resolve(makeInstanceResource(&replacement_buffer, 255));
    try std.testing.expectEqual(second_id, replacement_id);
    try std.testing.expectEqual(@as(u64, 1), test_registry.registry.evictions);
    try std.testing.expectEqual(first_id, try test_registry.registry.resolve(first_resource));
}

fn makeInstanceResource(buffer: *[64]u8, number: usize) []const u8 {
    var id_buffer: [3]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buffer, "{d:0>3}", .{number}) catch unreachable;
    const key = "service.instance.id";
    const key_value_length = 2 + key.len + 4 + id.len;
    var offset: usize = 0;
    buffer[offset] = 0x0a;
    buffer[offset + 1] = @intCast(key_value_length);
    offset += 2;
    buffer[offset] = 0x0a;
    buffer[offset + 1] = key.len;
    offset += 2;
    @memcpy(buffer[offset..][0..key.len], key);
    offset += key.len;
    buffer[offset] = 0x12;
    buffer[offset + 1] = @intCast(2 + id.len);
    buffer[offset + 2] = 0x0a;
    buffer[offset + 3] = @intCast(id.len);
    offset += 4;
    @memcpy(buffer[offset..][0..id.len], id);
    return buffer[0 .. offset + id.len];
}
