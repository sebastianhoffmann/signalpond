const std = @import("std");
const html = @import("html.zig");
const normalized = @import("normalized_log.zig");
const protobuf = @import("protobuf.zig");
const resources = @import("resources.zig");
const ringbuffer = @import("ringbuffer.zig");
const scopes = @import("scopes.zig");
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
    payload_offset: u64 = 0,
    payload_length: usize = 0,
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
    payload: ringbuffer.MirroredBuffer,
    payload_write_offset: u64 = 0,
    payload_reclaim_offset: u64 = 0,
    payload_used: usize = 0,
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
            .payload = try ringbuffer.MirroredBuffer.init(payload_capacity),
        };
    }

    pub fn deinit(self: *Store) void {
        self.payload.deinit();
        self.* = undefined;
    }

    pub fn insert(self: *Store, input: Input) !types.Handle {
        if (self.count == self.descriptors.len) self.evictOldest();
        var writer: PayloadWriter = .{ .store = self, .start = self.payload_write_offset };
        normalized.encode(input.record, &writer) catch |err| {
            self.rejected +|= 1;
            return err;
        };

        const slot = (self.oldest_slot + self.count) % self.descriptors.len;
        const descriptor = &self.descriptors[slot];
        descriptor.generation +%= 1;
        if (descriptor.generation == 0) descriptor.generation = 1;
        const handle: types.Handle = .{ .slot = @intCast(slot), .generation = descriptor.generation };
        descriptor.* = .{
            .generation = handle.generation,
            .payload_offset = writer.start,
            .payload_length = writer.length,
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
        self.payload_write_offset +%= @intCast(writer.length);
        self.payload_used += writer.length;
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
                .timestamp = view.descriptor.timestamp,
                .end_timestamp = view.descriptor.observed_timestamp,
                .key = view.descriptor.trace_id,
                .secondary = view.descriptor.span_id,
                .severity = view.descriptor.severity,
            },
            .parts = .{ .item = view.blob },
        };
    }

    pub fn newestHandle(self: *const Store) ?types.Handle {
        return self.newest;
    }

    pub fn lookupSequence(self: *const Store, sequence: u64) ?types.Handle {
        for (0..self.count) |index| {
            const slot = (self.oldest_slot + index) % self.descriptors.len;
            const descriptor = &self.descriptors[slot];
            if (descriptor.sequence == sequence)
                return .{ .slot = @intCast(slot), .generation = descriptor.generation };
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
        std.debug.assert(descriptor.payload_offset == self.payload_reclaim_offset);
        self.payload_reclaim_offset +%= @intCast(descriptor.payload_length);
        self.payload_used -= descriptor.payload_length;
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

    pub fn writeU16(self: *PayloadWriter, value: u16) !void {
        const little = std.mem.nativeToLittle(u16, value);
        try self.write(std.mem.asBytes(&little));
    }

    pub fn writeU32(self: *PayloadWriter, value: u32) !void {
        const little = std.mem.nativeToLittle(u32, value);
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

    pub fn printInt(self: *PayloadWriter, value: i64) !void {
        var buffer: [32]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }

    pub fn printFloat(self: *PayloadWriter, value: f64) !void {
        var buffer: [64]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    }

    pub fn writeHex(self: *PayloadWriter, bytes: []const u8) !void {
        for (bytes) |byte| try self.write(&.{ html.hexDigit(byte >> 4), html.hexDigit(byte) });
    }
};

const PagePhase = enum { layout_before_main, logs_before_loop, records, gap, logs_after_loop, layout_after_main, done };
const AttributePhase = enum { start, header, seek, row_start, key, middle, value, row_end, finish, done };

pub const RenderState = struct {
    next: ?types.Handle,
    current: ?types.Handle = null,
    page_phase: PagePhase = .layout_before_main,
    layout_part: usize = 0,
    logs_part: usize = 0,
    item_part: usize = 0,
    source_index: usize = 0,
    attribute_phase: AttributePhase = .start,
    attribute_offset: usize = 0,
    attribute_current: usize = 0,
};

pub fn beginPage(store: *const Store) RenderState {
    return .{ .next = store.newestHandle() };
}

pub fn renderPage(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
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
            if (!try renderLogItem(store, resource_registry, scope_registry, assets.log_item.parts, state, output, &length)) break;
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

pub const UpdateRenderState = struct {
    page: RenderState,
    after_sequence: u64,
    done: bool = false,
};

pub fn beginUpdates(store: *const Store, after_sequence: u64) UpdateRenderState {
    return .{
        .page = .{ .next = store.newestHandle(), .page_phase = .records },
        .after_sequence = after_sequence,
    };
}

pub fn renderUpdates(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *UpdateRenderState, output: []u8) !struct { length: usize, done: bool } {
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
            state.page.next = view.descriptor.previous;
            state.page.item_part = 0;
            state.page.source_index = 0;
        }
        try assets.ensureLogItem();
        if (!try renderLogItem(store, resource_registry, scope_registry, assets.log_item.parts, &state.page, output, &length)) break;
        if (state.page.page_phase == .gap) state.done = true;
    }
    return .{ .length = length, .done = state.done };
}

pub const TraceRenderState = struct {
    page: RenderState,
    trace_id: [16]u8,
    done: bool = false,
};

pub fn beginTraceLogs(store: *const Store, trace_id: [16]u8) TraceRenderState {
    return .{ .page = .{ .next = store.newestHandle(), .page_phase = .records }, .trace_id = trace_id };
}

pub fn renderTraceLogs(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *TraceRenderState, output: []u8) !struct { length: usize, done: bool } {
    var length: usize = 0;
    while (length < output.len and !state.done) {
        if (state.page.current == null) {
            while (state.page.next) |handle| {
                const view = store.get(handle) orelse {
                    state.done = true;
                    break;
                };
                state.page.next = view.descriptor.previous;
                if (!std.mem.eql(u8, &view.descriptor.trace_id, &state.trace_id)) continue;
                state.page.current = handle;
                state.page.item_part = 0;
                state.page.source_index = 0;
                break;
            } else state.done = true;
            if (state.done) break;
        }
        try assets.ensureLogItem();
        if (!try renderLogItem(store, resource_registry, scope_registry, assets.log_item.parts, &state.page, output, &length)) break;
        if (state.page.page_phase == .gap) state.done = true;
    }
    return .{ .length = length, .done = state.done };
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

fn renderLogItem(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, parts: []const templates.LogItemPart, state: *RenderState, output: []u8, length: *usize) !bool {
    const view = store.get(state.current orelse return false) orelse {
        state.source_index = 0;
        state.page_phase = .gap;
        return true;
    };
    const resource = resource_registry.get(view.descriptor.resource_id);
    const scope = scope_registry.get(view.descriptor.scope_id);
    while (state.item_part < parts.len) {
        const complete = switch (parts[state.item_part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, length),
            .sequence => copyDecimal(view.descriptor.sequence, state, output, length),
            .body => html.copyEscaped(normalized.findField(view.blob, .body), &state.source_index, output, length),
            .timestamp => copyDecimal(view.descriptor.timestamp, state, output, length),
            .observed_timestamp => copyDecimal(view.descriptor.observed_timestamp, state, output, length),
            .severity => copySeverity(view, state, output, length),
            .event_name => html.copyEscaped(normalized.findField(view.blob, .event_name), &state.source_index, output, length),
            .trace_id => html.copyHex(&view.descriptor.trace_id, &state.source_index, output, length),
            .span_id => html.copyHex(&view.descriptor.span_id, &state.source_index, output, length),
            .resource_id => copyDecimal(view.descriptor.resource_id, state, output, length),
            .service_name => html.copyEscaped(resource.service_name, &state.source_index, output, length),
            .service_instance => html.copyEscaped(resource.service_instance, &state.source_index, output, length),
            .scope_id => copyDecimal(view.descriptor.scope_id, state, output, length),
            .scope_name => html.copyEscaped(scope.name, &state.source_index, output, length),
            .scope_version => html.copyEscaped(scope.version, &state.source_index, output, length),
            .attribute_bag => try renderAttributeBag(view.blob, state, output, length),
        };
        if (!complete) return false;
        state.item_part += 1;
    }
    state.current = null;
    state.item_part = 0;
    state.attribute_phase = .start;
    state.attribute_offset = 0;
    state.attribute_current = 0;
    return true;
}

fn copySeverity(view: View, state: anytype, output: []u8, length: *usize) bool {
    const severity_text = normalized.findField(view.blob, .severity_text);
    if (severity_text.len != 0) return html.copyEscaped(severity_text, &state.source_index, output, length);
    return copyDecimal(view.descriptor.severity, state, output, length);
}

fn renderAttributeBag(blob: []const u8, state: anytype, output: []u8, length: *usize) !bool {
    while (length.* < output.len) switch (state.attribute_phase) {
        .start, .seek => {
            var iterator: normalized.Iterator = .{ .bytes = blob, .offset = state.attribute_offset };
            while (try iterator.next()) |field| {
                const current = state.attribute_offset;
                state.attribute_offset = iterator.offset;
                if (field.tag != .log_attribute) continue;
                state.attribute_current = current;
                state.attribute_phase = if (state.attribute_phase == .start) .header else .row_start;
                break;
            } else state.attribute_phase = if (state.attribute_phase == .start) .done else .finish;
        },
        .header => {
            if (!html.copyBytes("<section class=\"mt-4\"><h3 class=\"font-medium text-slate-300\">Attributes</h3><div class=\"mt-2 divide-y divide-slate-800 rounded border border-slate-800\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .row_start;
        },
        .row_start => {
            if (!html.copyBytes("<div class=\"grid grid-cols-[minmax(12rem,1fr)_minmax(16rem,2fr)] gap-4 px-3 py-2 text-sm\"><code class=\"break-all text-slate-300\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .key;
        },
        .key => {
            const attribute = try normalized.decodeAttribute((try normalizedFieldAt(blob, state.attribute_current)).payload);
            if (!html.copyEscaped(attribute.key, &state.source_index, output, length)) return false;
            state.attribute_phase = .middle;
        },
        .middle => {
            if (!html.copyBytes("</code><div class=\"min-w-0 whitespace-pre-wrap break-words font-mono text-slate-200\">", &state.source_index, output, length)) return false;
            state.attribute_phase = .value;
        },
        .value => {
            const attribute = try normalized.decodeAttribute((try normalizedFieldAt(blob, state.attribute_current)).payload);
            var buffer: [32]u8 = undefined;
            if (!html.copyEscaped(attribute.valueText(&buffer), &state.source_index, output, length)) return false;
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

fn normalizedFieldAt(blob: []const u8, offset: usize) !normalized.Field {
    var iterator: normalized.Iterator = .{ .bytes = blob, .offset = offset };
    return (try iterator.next()) orelse error.InvalidNormalizedLog;
}

fn copyDecimal(value: anytype, state: anytype, output: []u8, length: *usize) bool {
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("{d}", .{value}) catch unreachable;
    return html.copyBytes(writer.buffered(), &state.source_index, output, length);
}

pub const DetailRenderState = struct {
    handle: types.Handle,
    part: usize = 0,
    source_index: usize = 0,
    attribute_phase: AttributePhase = .start,
    attribute_offset: usize = 0,
    attribute_current: usize = 0,
};

pub fn beginDetail(store: *const Store, sequence: u64) ?DetailRenderState {
    return .{ .handle = store.lookupSequence(sequence) orelse return null };
}

pub fn renderDetail(store: *const Store, resource_registry: *const resources.Registry, scope_registry: *const scopes.Registry, assets: *templates.Assets, state: *DetailRenderState, output: []u8) !struct { length: usize, done: bool } {
    const view = store.get(state.handle) orelse return error.LogEntryEvicted;
    const resource = resource_registry.get(view.descriptor.resource_id);
    const scope = scope_registry.get(view.descriptor.scope_id);
    try assets.ensureLogDetail();
    var length: usize = 0;
    while (length < output.len and state.part < assets.log_detail.parts.len) {
        const complete = switch (assets.log_detail.parts[state.part]) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, &length),
            .sequence => copyDecimal(view.descriptor.sequence, state, output, &length),
            .body => html.copyEscaped(normalized.findField(view.blob, .body), &state.source_index, output, &length),
            .timestamp => copyDecimal(view.descriptor.timestamp, state, output, &length),
            .observed_timestamp => copyDecimal(view.descriptor.observed_timestamp, state, output, &length),
            .severity => copySeverity(view, state, output, &length),
            .event_name => html.copyEscaped(normalized.findField(view.blob, .event_name), &state.source_index, output, &length),
            .trace_id => html.copyHex(&view.descriptor.trace_id, &state.source_index, output, &length),
            .span_id => html.copyHex(&view.descriptor.span_id, &state.source_index, output, &length),
            .resource_id => copyDecimal(view.descriptor.resource_id, state, output, &length),
            .service_name => html.copyEscaped(resource.service_name, &state.source_index, output, &length),
            .service_instance => html.copyEscaped(resource.service_instance, &state.source_index, output, &length),
            .scope_id => copyDecimal(view.descriptor.scope_id, state, output, &length),
            .scope_name => html.copyEscaped(scope.name, &state.source_index, output, &length),
            .scope_version => html.copyEscaped(scope.version, &state.source_index, output, &length),
            .attribute_bag => try renderAttributeBag(view.blob, state, output, &length),
        };
        if (!complete) break;
        state.part += 1;
        state.source_index = 0;
    }
    return .{ .length = length, .done = state.part == assets.log_detail.parts.len };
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

fn appendTestLogAttribute(output: []u8, length: *usize, key: []const u8, value: []const u8) !void {
    var any_value: [256]u8 = undefined;
    var any_value_length: usize = 0;
    try protobuf.appendBytesField(&any_value, &any_value_length, 1, value);
    var key_value: [512]u8 = undefined;
    var key_value_length: usize = 0;
    try protobuf.appendBytesField(&key_value, &key_value_length, 1, key);
    try protobuf.appendBytesField(&key_value, &key_value_length, 2, any_value[0..any_value_length]);
    try protobuf.appendBytesField(output, length, 6, key_value[0..key_value_length]);
}

test "log descriptors retain log-specific fields across mirrored wrap" {
    var registries = try TestRegistries.init();
    defer registries.deinit();
    var metadata: [32 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var trace_id: [16]u8 = @splat(0);
    trace_id[0] = 9;
    const payload: [1000]u8 = @splat('x');
    var any_value: [1100]u8 = undefined;
    var any_value_length: usize = 0;
    try protobuf.appendBytesField(&any_value, &any_value_length, 1, &payload);
    var record: [1200]u8 = undefined;
    var record_length: usize = 0;
    try protobuf.appendBytesField(&record, &record_length, 5, any_value[0..any_value_length]);
    var handle: types.Handle = undefined;
    for (0..5) |_| handle = try store.insert(.{
        .resource_id = 0,
        .scope_id = 0,
        .record = record[0..record_length],
        .timestamp = 10,
        .observed_timestamp = 11,
        .trace_id = trace_id,
        .span_id = @splat(0),
        .severity = 17,
    });
    const view = store.get(handle).?;
    try std.testing.expectEqual(@as(u64, 10), view.descriptor.timestamp);
    try std.testing.expectEqual(@as(i32, 17), view.descriptor.severity);
    try std.testing.expectEqualSlices(u8, &payload, normalized.findField(view.blob, .body));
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
        const result = try renderPage(&store, &registries.resources, &registries.scopes, &assets, &page, &chunk);
        try std.testing.expect(std.mem.indexOf(u8, chunk[0..result.length], "data-eviction-gap") == null);
        if (result.done) break;
    }
}

test "log page streams and escapes its body" {
    var registries = try TestRegistries.init();
    defer registries.deinit();
    var metadata: [32 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    const resource_id = try registries.resources.resolve("\x0a\x15\x0a\x0cservice.name\x12\x05\x0a\x03api");
    const scope_id = try registries.scopes.resolve("\x0a\x05meter", "");
    var body: [16]u8 = undefined;
    var body_length: usize = 0;
    try protobuf.appendBytesField(&body, &body_length, 1, "<&>");
    var record: [1024]u8 = undefined;
    var record_length: usize = 0;
    try protobuf.appendBytesField(&record, &record_length, 5, body[0..body_length]);
    try appendTestLogAttribute(&record, &record_length, "db.system.name", "postgresql");
    try appendTestLogAttribute(&record, &record_length, "custom.key", "custom value");
    _ = try store.insert(.{
        .resource_id = resource_id,
        .scope_id = scope_id,
        .record = record[0..record_length],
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
        const result = try renderPage(&store, &registries.resources, &registries.scopes, &assets, &cursor, &chunk);
        @memcpy(complete[complete_len..][0..result.length], chunk[0..result.length]);
        complete_len += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_len];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<title>Monit logs</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "&lt;&amp;&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">api<") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-resource-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-log-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-scope-open") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "db.system.name") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "custom value") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "log protobuf") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "##") == null);
    try std.testing.expect(std.mem.endsWith(u8, rendered, "</html>\n"));

    var detail = beginDetail(&store, 1).?;
    var detail_complete: [16 * 1024]u8 = undefined;
    var detail_length: usize = 0;
    while (true) {
        const result = try renderDetail(&store, &registries.resources, &registries.scopes, &assets, &detail, &chunk);
        @memcpy(detail_complete[detail_length..][0..result.length], chunk[0..result.length]);
        detail_length += result.length;
        if (result.done) break;
    }
    const detail_rendered = detail_complete[0..detail_length];
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, "id=\"log-dialog\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, ">meter ") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, "data-scope-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, "data-correlation-trace") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, "db.system.name") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, "postgresql") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, "custom.key") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, "custom value") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail_rendered, "##") == null);

    var updates = beginUpdates(&store, 0);
    var update_complete: [4096]u8 = undefined;
    var update_length: usize = 0;
    while (true) {
        const result = try renderUpdates(&store, &registries.resources, &registries.scopes, &assets, &updates, &chunk);
        @memcpy(update_complete[update_length..][0..result.length], chunk[0..result.length]);
        update_length += result.length;
        if (result.done) break;
    }
    const update_rendered = update_complete[0..update_length];
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "data-log-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, update_rendered, "<title>") == null);
    var no_updates = beginUpdates(&store, store.newestSequence());
    const empty = try renderUpdates(&store, &registries.resources, &registries.scopes, &assets, &no_updates, &chunk);
    try std.testing.expect(empty.done);
    try std.testing.expectEqual(@as(usize, 0), empty.length);
}

test "trace log partial streams only correlated entries" {
    var registries = try TestRegistries.init();
    defer registries.deinit();
    var metadata: [32 * 1024]u8 = undefined;
    var store = try Store.init(&metadata, std.heap.pageSize());
    defer store.deinit();
    var trace_a: [16]u8 = @splat(0);
    trace_a[0] = 1;
    var trace_b: [16]u8 = @splat(0);
    trace_b[0] = 2;
    const inputs = [_]struct { trace_id: [16]u8, record: []const u8 }{
        .{ .trace_id = trace_a, .record = "\x2a\x0b\x0a\x09match one" },
        .{ .trace_id = trace_b, .record = "\x2a\x07\x0a\x05other" },
        .{ .trace_id = trace_a, .record = "\x2a\x0b\x0a\x09match two" },
    };
    for (inputs) |input| _ = try store.insert(.{
        .resource_id = 0,
        .scope_id = 0,
        .record = input.record,
        .timestamp = 0,
        .observed_timestamp = 0,
        .trace_id = input.trace_id,
        .span_id = @splat(0),
        .severity = 0,
    });

    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var state = beginTraceLogs(&store, trace_a);
    var complete: [4096]u8 = undefined;
    var complete_length: usize = 0;
    var chunk: [79]u8 = undefined;
    while (true) {
        const result = try renderTraceLogs(&store, &registries.resources, &registries.scopes, &assets, &state, &chunk);
        @memcpy(complete[complete_length..][0..result.length], chunk[0..result.length]);
        complete_length += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_length];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "match one") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "match two") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "other") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-log-open") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<title>") == null);

    var trace_c: [16]u8 = @splat(0);
    trace_c[0] = 3;
    var no_matches = beginTraceLogs(&store, trace_c);
    const empty = try renderTraceLogs(&store, &registries.resources, &registries.scopes, &assets, &no_matches, &chunk);
    try std.testing.expect(empty.done);
    try std.testing.expectEqual(@as(usize, 0), empty.length);
}
