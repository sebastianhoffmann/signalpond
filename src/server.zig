const std = @import("std");
const config_mod = @import("config.zig");
const http1 = @import("http1.zig");
const memory = @import("memory.zig");
const log_storage = @import("logs.zig");
const trace_storage = @import("traces.zig");
const metric_storage = @import("metrics.zig");
const otlp = @import("ingestion/otlp.zig");
const resource_storage = @import("resources.zig");
const scope_storage = @import("scopes.zig");
const status_partial = @import("ui/status_rendering.zig");
const log_rendering = @import("ui/log_rendering.zig");
const metric_rendering = @import("ui/metric_rendering.zig");
const resource_rendering = @import("ui/resource_rendering.zig");
const scope_rendering = @import("ui/scope_rendering.zig");
const templates = @import("ui/templates.zig");
const oidc = @import("ui/oidc.zig");
const trace_rendering = @import("ui/trace_rendering.zig");
const ui_requests = @import("ui/request_handling.zig");
const build_options = @import("build_options");

const linux = std.os.linux;
const posix = std.posix;
const output_capacity = memory.response_bytes_per_client;
const request_timeout_ms: i64 = 10_000;
const idle_timeout_ms: i64 = 30_000;

var stop_requested = std.atomic.Value(bool).init(false);

const ListenerKind = enum { ui, otlp };
const State = enum { reading_head, reading_body, writing };
pub const AfterWrite = enum { close, keep_alive, read_body, html_next, css_next };

const HtmlRenderState = union(enum) {
    none,
    logs: log_rendering.RenderState,
    log_updates: log_rendering.UpdateRenderState,
    log_detail: log_rendering.DetailRenderState,
    trace_logs: log_rendering.TraceRenderState,
    traces: trace_rendering.RenderState,
    trace_updates: trace_rendering.UpdateRenderState,
    trace_detail: trace_rendering.DetailRenderState,
    resource_detail: resource_rendering.RenderState,
    scope_detail: scope_rendering.RenderState,
    metrics: metric_rendering.RenderState,
    metric_updates: metric_rendering.UpdateRenderState,
    metric_detail: metric_rendering.DetailRenderState,
    status: status_partial.RenderState,
};

const Connection = struct {
    fd: posix.fd_t = -1,
    kind: ListenerKind = .ui,
    state: State = .reading_head,
    head_parser: std.http.HeadParser = .{},
    input_len: usize = 0,
    scan_pos: usize = 0,
    body_slot: ?usize = null,
    body_len: usize = 0,
    body_expected: usize = 0,
    signal: otlp.Signal = .logs,
    content_encoding: http1.ContentEncoding = .identity,
    keep_alive: bool = false,
    output_head_len: usize = 0,
    output_head_sent: usize = 0,
    output_body: []const u8 = &.{},
    output_body_sent: usize = 0,
    extra_response_headers: []const u8 = &.{},
    after_write: AfterWrite = .close,
    html_render_state: HtmlRenderState = .none,
    html_finished: bool = false,
    css_offset: usize = 0,
    asset_generation: ?u64 = null,
    last_activity_ms: i64 = 0,

    fn active(self: Connection) bool {
        return self.fd >= 0;
    }
};

comptime {
    if (@sizeOf(Connection) > memory.connection_state_reservation)
        @compileError("increase memory.connection_state_reservation");
    if (@sizeOf(posix.pollfd) > memory.pollfd_reservation)
        @compileError("increase memory.pollfd_reservation");
}

pub const Counters = struct {
    accepted_connections: u64 = 0,
    active_connections: usize = 0,
    rejected_connections: u64 = 0,
    requests: u64 = 0,
    bad_requests: u64 = 0,
    accepted_logs: u64 = 0,
    accepted_spans: u64 = 0,
    accepted_metric_points: u64 = 0,
    rejected_logs: u64 = 0,
    rejected_spans: u64 = 0,
    rejected_metric_points: u64 = 0,
    evictions: u64 = 0,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod.Config,
    heap: []u8,
    layout: memory.Layout,
    connections: []Connection,
    input_buffers: []u8,
    output_buffers: []u8,
    body_owners: []?usize,
    body_buffers: []u8,
    decoded_body_buffers: []u8,
    resources: resource_storage.Registry,
    scopes: scope_storage.Registry,
    logs_store: log_storage.Store,
    traces_store: trace_storage.Store,
    metrics_store: metric_storage.Store,
    poll_fds: []posix.pollfd,
    ui_fd: posix.fd_t,
    otlp_fd: posix.fd_t,
    started: std.Io.Timestamp,
    counters: Counters = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: config_mod.Config, heap: []u8) !Server {
        var layout = try config.memoryLayout();
        if (heap.len != layout.total) return error.InvalidHeapSize;

        var serving_fba = std.heap.FixedBufferAllocator.init(layout.serving.slice(heap));
        const serving = serving_fba.allocator();
        const connections = try serving.alloc(Connection, config.max_clients);
        @memset(connections, .{});
        const input_buffers = try serving.alloc(u8, config.max_clients * config.max_header_bytes);
        const output_buffers = try serving.alloc(u8, config.max_clients * output_capacity);
        const poll_fds = try serving.alloc(posix.pollfd, config.max_clients + 3);
        @memset(poll_fds, .{ .fd = -1, .events = 0, .revents = 0 });
        layout.serving.used = serving_fba.end_index;
        layout.serving.high_water = serving_fba.end_index;

        var ingestion_fba = std.heap.FixedBufferAllocator.init(layout.ingestion.slice(heap));
        const ingestion = ingestion_fba.allocator();
        const slot_count = layout.ingestion_slots;
        if (slot_count == 0) return error.MemoryBudgetTooSmall;
        const body_owners = try ingestion.alloc(?usize, slot_count);
        @memset(body_owners, null);
        const body_buffers = try ingestion.alloc(u8, slot_count * config.max_request_bytes);
        const decoded_body_buffers = try ingestion.alloc(u8, slot_count * config.max_request_bytes);
        layout.ingestion.used = ingestion_fba.end_index;
        layout.ingestion.high_water = ingestion_fba.end_index;

        const resources = try resource_storage.Registry.init(layout.resources.slice(heap));
        const scopes = try scope_storage.Registry.init(layout.scopes.slice(heap));
        var logs_store = try log_storage.Store.init(layout.logs.slice(heap), layout.logs_payload_capacity);
        errdefer logs_store.deinit();
        var traces_store = try trace_storage.Store.init(layout.traces.slice(heap), layout.traces_payload_capacity);
        errdefer traces_store.deinit();
        var metrics_store = try metric_storage.Store.init(layout.metrics.slice(heap), layout.metrics_payload_capacity);
        errdefer metrics_store.deinit();
        try templates.init(allocator, io);
        errdefer templates.deinit();
        const runtime = layout.runtime.slice(heap);
        const oidc_scratch = runtime[0..if (config.ui_auth == .oidc) config_mod.oidc_scratch_bytes else 0];
        try oidc.init(io, config, oidc_scratch);
        errdefer oidc.deinit();
        layout.runtime.used = oidc_scratch.len;
        layout.runtime.high_water = oidc_scratch.len;

        const ui_fd = try openListener(config.http);
        errdefer closeFd(ui_fd);
        const otlp_fd = try openListener(config.otlp_http);
        errdefer closeFd(otlp_fd);

        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .heap = heap,
            .layout = layout,
            .connections = connections,
            .input_buffers = input_buffers,
            .output_buffers = output_buffers,
            .body_owners = body_owners,
            .body_buffers = body_buffers,
            .decoded_body_buffers = decoded_body_buffers,
            .resources = resources,
            .scopes = scopes,
            .logs_store = logs_store,
            .traces_store = traces_store,
            .metrics_store = metrics_store,
            .poll_fds = poll_fds,
            .ui_fd = ui_fd,
            .otlp_fd = otlp_fd,
            .started = .now(io, .awake),
        };
    }

    pub fn deinit(self: *Server) void {
        for (self.connections) |conn| {
            if (conn.active()) closeFd(conn.fd);
        }
        closeFd(self.ui_fd);
        closeFd(self.otlp_fd);
        oidc.deinit();
        templates.deinit();
        self.logs_store.deinit();
        self.traces_store.deinit();
        self.metrics_store.deinit();
    }

    pub fn run(self: *Server) !void {
        stop_requested.store(false, .release);
        installSignalHandlers();
        while (!stop_requested.load(.acquire)) {
            self.preparePoll();
            _ = try posix.poll(self.poll_fds, 250);
            if ((self.poll_fds[0].revents & posix.POLL.IN) != 0) self.acceptReady(self.ui_fd, .ui);
            if ((self.poll_fds[1].revents & posix.POLL.IN) != 0) self.acceptReady(self.otlp_fd, .otlp);
            if ((self.poll_fds[2].revents & posix.POLL.IN) != 0) templates.processEvents();
            for (self.connections, 0..) |conn, i| {
                if (!conn.active()) continue;
                const events = self.poll_fds[i + 3].revents;
                if ((events & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
                    self.closeConnection(i);
                } else if (conn.state == .writing and (events & posix.POLL.OUT) != 0) {
                    self.writeConnection(i);
                } else if (conn.state != .writing and (events & posix.POLL.IN) != 0) {
                    self.readConnection(i);
                } else if ((events & posix.POLL.HUP) != 0) {
                    self.closeConnection(i);
                }
            }
            self.expireConnections();
        }
    }

    fn preparePoll(self: *Server) void {
        self.poll_fds[0] = .{ .fd = self.ui_fd, .events = posix.POLL.IN, .revents = 0 };
        self.poll_fds[1] = .{ .fd = self.otlp_fd, .events = posix.POLL.IN, .revents = 0 };
        const template_watcher_fd = templates.watcherFd();
        self.poll_fds[2] = .{ .fd = template_watcher_fd, .events = if (template_watcher_fd < 0) 0 else posix.POLL.IN, .revents = 0 };
        for (self.connections, 0..) |conn, i| self.poll_fds[i + 3] = .{
            .fd = conn.fd,
            .events = if (!conn.active()) 0 else if (conn.state == .writing) posix.POLL.OUT else posix.POLL.IN,
            .revents = 0,
        };
    }

    fn acceptReady(self: *Server, listener: posix.fd_t, kind: ListenerKind) void {
        while (true) {
            const result = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
            const fd: posix.fd_t = switch (linux.errno(result)) {
                .SUCCESS => @intCast(result),
                .INTR => continue,
                .AGAIN => return,
                else => return,
            };
            var free_index: ?usize = null;
            for (self.connections, 0..) |conn, i| if (!conn.active()) {
                free_index = i;
                break;
            };
            if (free_index) |i| {
                self.connections[i] = .{ .fd = fd, .kind = kind, .last_activity_ms = self.nowMs() };
                self.counters.accepted_connections += 1;
                self.counters.active_connections += 1;
            } else {
                self.counters.rejected_connections += 1;
                sendBestEffort(fd, response503);
                closeFd(fd);
            }
        }
    }

    fn readConnection(self: *Server, index: usize) void {
        switch (self.connections[index].state) {
            .reading_head => self.readHead(index),
            .reading_body => self.readBody(index),
            .writing => unreachable,
        }
    }

    fn readHead(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        const buffer = self.inputBuffer(index);
        if (conn.input_len == buffer.len) {
            self.counters.bad_requests += 1;
            self.preparePlain(index, "431 Request Header Fields Too Large", "", false, .close);
            return;
        }
        const result = linux.recvfrom(conn.fd, buffer.ptr + conn.input_len, buffer.len - conn.input_len, 0, null, null);
        const received = switch (linux.errno(result)) {
            .SUCCESS => result,
            .INTR, .AGAIN => return,
            else => return self.closeConnection(index),
        };
        if (received == 0) return self.closeConnection(index);
        conn.input_len += received;
        conn.last_activity_ms = self.nowMs();
        self.scanHead(index);
    }

    fn scanHead(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        const buffer = self.inputBuffer(index);
        conn.scan_pos += conn.head_parser.feed(buffer[conn.scan_pos..conn.input_len]);
        if (conn.head_parser.state == .finished) self.handleHead(index, conn.scan_pos);
    }

    fn handleHead(self: *Server, index: usize, head_len: usize) void {
        const conn = &self.connections[index];
        const buffer = self.inputBuffer(index);
        const head = http1.parseHead(buffer[0..head_len]) catch |err| {
            self.counters.bad_requests += 1;
            const status = if (err == error.UnsupportedExpectation) "417 Expectation Failed" else "400 Bad Request";
            self.discardInput(index, head_len, 0);
            self.prepareProtocolError(index, status, @errorName(err), false, .close);
            return;
        };
        self.counters.requests += 1;
        conn.keep_alive = head.keep_alive;

        if (conn.kind == .ui) {
            ui_requests.handleHead(self, index, head, head_len);
        } else {
            otlp.handleHead(self, index, head, head_len);
        }
    }

    fn readBody(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        const slot = conn.body_slot.?;
        const buffer = self.bodyBuffer(slot);
        const remaining = conn.body_expected - conn.body_len;
        const result = linux.recvfrom(conn.fd, buffer.ptr + conn.body_len, remaining, 0, null, null);
        const received = switch (linux.errno(result)) {
            .SUCCESS => result,
            .INTR, .AGAIN => return,
            else => return self.closeConnection(index),
        };
        if (received == 0) return self.closeConnection(index);
        conn.body_len += received;
        conn.last_activity_ms = self.nowMs();
        if (conn.body_len == conn.body_expected) otlp.process(self, index);
    }

    fn writeConnection(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        if (conn.asset_generation) |generation| {
            if (generation != templates.generation()) return self.closeConnection(index);
        }
        const output = self.outputBuffer(index);
        if (conn.output_head_sent < conn.output_head_len) {
            const bytes = output[conn.output_head_sent..conn.output_head_len];
            const result = linux.sendto(conn.fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
            const sent = switch (linux.errno(result)) {
                .SUCCESS => result,
                .INTR, .AGAIN => return,
                else => return self.closeConnection(index),
            };
            if (sent == 0) return self.closeConnection(index);
            conn.output_head_sent += sent;
            conn.last_activity_ms = self.nowMs();
            if (conn.output_head_sent < conn.output_head_len) return;
        }
        if (conn.output_body_sent < conn.output_body.len) {
            const bytes = conn.output_body[conn.output_body_sent..];
            const result = linux.sendto(conn.fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
            const sent = switch (linux.errno(result)) {
                .SUCCESS => result,
                .INTR, .AGAIN => return,
                else => return self.closeConnection(index),
            };
            if (sent == 0) return self.closeConnection(index);
            conn.output_body_sent += sent;
            conn.last_activity_ms = self.nowMs();
            if (conn.output_body_sent < conn.output_body.len) return;
        }
        const after = conn.after_write;
        conn.output_body = &.{};
        switch (after) {
            .close => self.closeConnection(index),
            .read_body => conn.state = .reading_body,
            .keep_alive => self.resetForNextRequest(index),
            .html_next => ui_requests.prepareChunk(self, index),
            .css_next => ui_requests.prepareCssChunk(self, index),
        }
    }

    fn resetForNextRequest(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        conn.state = .reading_head;
        conn.head_parser = .{};
        conn.scan_pos = 0;
        conn.body_len = 0;
        conn.body_expected = 0;
        conn.content_encoding = .identity;
        conn.keep_alive = false;
        conn.html_render_state = .none;
        conn.html_finished = false;
        conn.css_offset = 0;
        conn.asset_generation = null;
        if (conn.input_len != 0) self.scanHead(index);
    }

    pub fn discardInput(self: *Server, index: usize, head_len: usize, body_bytes: usize) void {
        const conn = &self.connections[index];
        const consumed = head_len + body_bytes;
        const remaining = conn.input_len - consumed;
        if (remaining != 0) std.mem.copyForwards(u8, self.inputBuffer(index)[0..remaining], self.inputBuffer(index)[consumed..conn.input_len]);
        conn.input_len = remaining;
        conn.scan_pos = 0;
    }

    pub fn prepareStatus(self: *Server, index: usize, send_body: bool, keep_alive: bool) void {
        var json_buffer: [output_capacity - 256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&json_buffer);
        const uptime_ms = self.started.durationTo(.now(self.io, .awake)).toMilliseconds();
        writeStatusJson(self, &writer, uptime_ms) catch {
            self.preparePlain(index, "500 Internal Server Error", "", false, .close);
            return;
        };
        self.prepareInlineResponse(index, "200 OK", "application/json", writer.buffered(), send_body, keep_alive, if (keep_alive) .keep_alive else .close);
    }

    pub fn prepareProtocolError(self: *Server, index: usize, status: []const u8, message: []const u8, keep_alive: bool, after: AfterWrite) void {
        var encoded: [512]u8 = undefined;
        const body = otlp.encodeStatus(&encoded, rpcCode(status), message) catch &.{};
        self.prepareInlineResponse(index, status, "application/x-protobuf", body, true, keep_alive, after);
    }

    pub fn preparePlain(self: *Server, index: usize, status: []const u8, body: []const u8, keep_alive: bool, after: AfterWrite) void {
        self.prepareInlineResponse(index, status, "text/plain; charset=utf-8", body, true, keep_alive, after);
    }

    pub fn prepareRedirect(self: *Server, index: usize, location: []const u8, keep_alive: bool) void {
        const output = self.outputBuffer(index);
        var writer: std.Io.Writer = .fixed(output);
        writer.print("HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: {s}\r\nCache-Control: no-store\r\n\r\n", .{ location, if (keep_alive) "keep-alive" else "close" }) catch return self.closeConnection(index);
        self.prepareRaw(index, writer.buffered(), &.{}, if (keep_alive) .keep_alive else .close);
    }

    pub fn prepareInlineResponse(self: *Server, index: usize, status: []const u8, content_type: []const u8, body: []const u8, send_body: bool, keep_alive: bool, after: AfterWrite) void {
        const output = self.outputBuffer(index);
        var writer: std.Io.Writer = .fixed(output);
        writeResponseHead(&writer, status, content_type, body.len, keep_alive) catch return self.closeConnection(index);
        const head_len = writer.end;
        if (send_body) writer.writeAll(body) catch return self.closeConnection(index);
        const inline_body = output[head_len..writer.end];
        self.prepareRaw(index, output[0..head_len], inline_body, after);
    }

    pub fn prepareResponse(self: *Server, index: usize, status: []const u8, content_type: []const u8, body: []const u8, send_body: bool, keep_alive: bool, after: AfterWrite) void {
        const output = self.outputBuffer(index);
        var writer: std.Io.Writer = .fixed(output);
        writeResponseHead(&writer, status, content_type, body.len, keep_alive) catch return self.closeConnection(index);
        self.prepareRaw(index, writer.buffered(), if (send_body) body else &.{}, after);
    }

    pub fn prepareRaw(self: *Server, index: usize, head: []const u8, body: []const u8, after: AfterWrite) void {
        const conn = &self.connections[index];
        const output = self.outputBuffer(index);
        if (head.ptr != output.ptr) @memcpy(output[0..head.len], head);
        var head_len = head.len;
        var response_body = body;
        const extra_headers = conn.extra_response_headers;
        conn.extra_response_headers = &.{};
        if (extra_headers.len != 0) {
            const inline_body = body.len != 0 and body.ptr == output.ptr + head_len;
            head_len = insertExtraResponseHeaders(output, head_len, if (inline_body) body.len else 0, extra_headers) catch return self.closeConnection(index);
            if (inline_body) response_body = output[head_len..][0..body.len];
        }
        conn.output_head_len = head_len;
        conn.output_head_sent = 0;
        conn.output_body = response_body;
        conn.output_body_sent = 0;
        conn.after_write = after;
        conn.state = .writing;
    }

    pub fn setExtraResponseHeaders(self: *Server, index: usize, headers: []const u8) void {
        self.connections[index].extra_response_headers = headers;
    }

    pub fn acquireBodySlot(self: *Server, owner: usize) ?usize {
        for (self.body_owners, 0..) |current, i| if (current == null) {
            self.body_owners[i] = owner;
            return i;
        };
        return null;
    }

    pub fn releaseBodySlot(self: *Server, connection_index: usize) void {
        const conn = &self.connections[connection_index];
        if (conn.body_slot) |slot| self.body_owners[slot] = null;
        conn.body_slot = null;
    }

    pub fn closeConnection(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        if (!conn.active()) return;
        self.releaseBodySlot(index);
        closeFd(conn.fd);
        conn.* = .{};
        self.counters.active_connections -= 1;
    }

    fn expireConnections(self: *Server) void {
        const now = self.nowMs();
        for (self.connections, 0..) |conn, i| {
            if (!conn.active()) continue;
            const timeout = if (conn.state == .reading_head and conn.input_len == 0) idle_timeout_ms else request_timeout_ms;
            if (now - conn.last_activity_ms >= timeout) self.closeConnection(i);
        }
    }

    pub fn inputBuffer(self: *Server, index: usize) []u8 {
        const start = index * self.config.max_header_bytes;
        return self.input_buffers[start..][0..self.config.max_header_bytes];
    }

    pub fn outputBuffer(self: *Server, index: usize) []u8 {
        const start = index * output_capacity;
        return self.output_buffers[start..][0..output_capacity];
    }

    pub fn bodyBuffer(self: *Server, index: usize) []u8 {
        const start = index * self.config.max_request_bytes;
        return self.body_buffers[start..][0..self.config.max_request_bytes];
    }

    pub fn decodedBodyBuffer(self: *Server, index: usize) []u8 {
        const start = index * self.config.max_request_bytes;
        return self.decoded_body_buffers[start..][0..self.config.max_request_bytes];
    }

    fn nowMs(self: *Server) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    pub fn statusValues(self: *Server) status_partial.Values {
        const uptime = self.started.durationTo(.now(self.io, .awake)).toMilliseconds();
        return .{
            .build_version = build_options.version,
            .zig_version = @import("builtin").zig_version_string,
            .uptime_ms = @intCast(@max(0, uptime)),
            .total_memory_bytes = self.layout.totalMemoryCapacity(),
            .log_payload_used = self.logs_store.payloadUsed(),
            .log_payload_capacity = self.logs_store.payloadCapacity(),
            .retained_logs = self.logs_store.count,
            .log_descriptor_capacity = self.logs_store.descriptorCapacity(),
            .log_oldest_sequence = self.logs_store.oldestSequence(),
            .log_newest_sequence = self.logs_store.newestSequence(),
            .log_evictions = self.logs_store.evictions,
            .trace_payload_used = self.traces_store.payloadUsed(),
            .trace_payload_capacity = self.traces_store.payloadCapacity(),
            .retained_spans = self.traces_store.count,
            .trace_descriptor_capacity = self.traces_store.descriptorCapacity(),
            .trace_oldest_sequence = self.traces_store.oldestSequence(),
            .trace_newest_sequence = self.traces_store.newestSequence(),
            .trace_evictions = self.traces_store.evictions,
            .metric_payload_used = self.metrics_store.payloadUsed(),
            .metric_payload_capacity = self.metrics_store.payloadCapacity(),
            .retained_metric_points = self.metrics_store.count,
            .metric_point_capacity = self.metrics_store.pointCapacity(),
            .retained_metric_series = self.metrics_store.series_count,
            .metric_series_capacity = self.metrics_store.seriesCapacity(),
            .metric_oldest_sequence = self.metrics_store.oldestSequence(),
            .metric_newest_sequence = self.metrics_store.newestSequence(),
            .metric_evictions = self.metrics_store.evictions,
            .resource_data_used = self.resources.used,
            .resource_data_capacity = resource_storage.attribute_capacity,
            .retained_resources = self.resources.count(),
            .resource_descriptor_capacity = resource_storage.descriptor_capacity,
            .resource_evictions = self.resources.evictions,
            .resource_rejections = self.resources.rejected,
            .scope_data_used = self.scopes.used,
            .scope_data_capacity = scope_storage.data_capacity,
            .retained_scopes = self.scopes.count(),
            .scope_descriptor_capacity = scope_storage.descriptor_capacity,
            .scope_evictions = self.scopes.evictions,
            .scope_rejections = self.scopes.rejected,
            .ingestion_used = self.layout.ingestion.used,
            .ingestion_capacity = self.layout.ingestion.capacity,
            .ingestion_slots = self.layout.ingestion_slots,
            .serving_used = self.layout.serving.used,
            .serving_capacity = self.layout.serving.capacity,
            .serving_high_water = self.layout.serving.high_water,
            .runtime_used = self.layout.runtime.used,
            .runtime_capacity = self.layout.runtime.capacity,
            .active_connections = self.counters.active_connections,
            .connection_capacity = self.connections.len,
            .accepted_connections = self.counters.accepted_connections,
            .accepted_logs = self.counters.accepted_logs,
            .accepted_spans = self.counters.accepted_spans,
            .accepted_metric_points = self.counters.accepted_metric_points,
            .rejected_logs = self.counters.rejected_logs,
            .rejected_spans = self.counters.rejected_spans,
            .rejected_metric_points = self.counters.rejected_metric_points,
            .rejected_connections = self.counters.rejected_connections,
            .rejected_requests = self.counters.bad_requests,
        };
    }
};

fn insertExtraResponseHeaders(output: []u8, head_len: usize, inline_body_len: usize, extra_headers: []const u8) !usize {
    if (head_len < 4 or !std.mem.eql(u8, output[head_len - 4 .. head_len], "\r\n\r\n")) return error.InvalidResponseHead;
    const insertion = head_len - 2;
    const moved_end = try std.math.add(usize, head_len, inline_body_len);
    const new_end = try std.math.add(usize, moved_end, extra_headers.len);
    if (new_end > output.len) return error.ResponseTooLarge;
    std.mem.copyBackwards(u8, output[insertion + extra_headers.len .. new_end], output[insertion..moved_end]);
    @memcpy(output[insertion..][0..extra_headers.len], extra_headers);
    return head_len + extra_headers.len;
}

fn writeStatusJson(self: *Server, writer: *std.Io.Writer, uptime_ms: i64) !void {
    try writer.print(
        "{{\"build\":{{\"version\":\"{s}\",\"zig\":\"{s}\"}},\"uptime_ms\":{d},\"memory\":{{\"capacity_bytes\":{d},\"heap_address\":\"0x{x}\",\"storage\":{{\"capacity_bytes\":{d},",
        .{ build_options.version, @import("builtin").zig_version_string, uptime_ms, self.layout.totalMemoryCapacity(), @intFromPtr(self.heap.ptr), self.layout.storage.capacity },
    );
    try writer.print(
        "\"logs\":{{\"budget_bytes\":{d},\"metadata_capacity_bytes\":{d},\"payload\":{{\"capacity_bytes\":{d},\"used_bytes\":{d}}},\"descriptors\":{{\"capacity\":{d},\"retained\":{d}}},\"oldest_sequence\":{d},\"newest_sequence\":{d},\"evictions\":{d}}},",
        .{ self.config.logs_memory_bytes, self.layout.logs.capacity, self.logs_store.payloadCapacity(), self.logs_store.payloadUsed(), self.logs_store.descriptorCapacity(), self.logs_store.count, self.logs_store.oldestSequence(), self.logs_store.newestSequence(), self.logs_store.evictions },
    );
    try writer.print(
        "\"traces\":{{\"budget_bytes\":{d},\"metadata_capacity_bytes\":{d},\"payload\":{{\"capacity_bytes\":{d},\"used_bytes\":{d}}},\"descriptors\":{{\"capacity\":{d},\"retained\":{d}}},\"index_capacity\":{d},\"oldest_sequence\":{d},\"newest_sequence\":{d},\"evictions\":{d}}},",
        .{ self.config.traces_memory_bytes, self.layout.traces.capacity, self.traces_store.payloadCapacity(), self.traces_store.payloadUsed(), self.traces_store.descriptorCapacity(), self.traces_store.count, self.traces_store.indexCapacity(), self.traces_store.oldestSequence(), self.traces_store.newestSequence(), self.traces_store.evictions },
    );
    try writer.print(
        "\"metrics\":{{\"budget_bytes\":{d},\"metadata_capacity_bytes\":{d},\"payload\":{{\"capacity_bytes\":{d},\"used_bytes\":{d}}},\"points\":{{\"capacity\":{d},\"retained\":{d}}},\"series\":{{\"capacity\":{d},\"retained\":{d}}},\"index_capacity\":{d},\"oldest_sequence\":{d},\"newest_sequence\":{d},\"evictions\":{d}}}}},",
        .{ self.config.metrics_memory_bytes, self.layout.metrics.capacity, self.metrics_store.payloadCapacity(), self.metrics_store.payloadUsed(), self.metrics_store.pointCapacity(), self.metrics_store.count, self.metrics_store.seriesCapacity(), self.metrics_store.series_count, self.metrics_store.indexCapacity(), self.metrics_store.oldestSequence(), self.metrics_store.newestSequence(), self.metrics_store.evictions },
    );
    try writer.print(
        "\"resources\":{{\"attribute_capacity_bytes\":{d},\"attribute_used_bytes\":{d},\"descriptors\":{{\"capacity\":{d},\"retained\":{d}}},\"evictions\":{d},\"rejected\":{d}}},",
        .{ resource_storage.attribute_capacity, self.resources.used, resource_storage.descriptor_capacity, self.resources.count(), self.resources.evictions, self.resources.rejected },
    );
    try writer.print(
        "\"scopes\":{{\"data_capacity_bytes\":{d},\"data_used_bytes\":{d},\"descriptors\":{{\"capacity\":{d},\"retained\":{d}}},\"evictions\":{d},\"rejected\":{d}}},",
        .{ scope_storage.data_capacity, self.scopes.used, scope_storage.descriptor_capacity, self.scopes.count(), self.scopes.evictions, self.scopes.rejected },
    );
    try writer.print(
        "\"operational\":{{\"capacity\":{d},\"ingestion\":{{\"capacity\":{d},\"used\":{d},\"slots\":{d}}},\"serving\":{{\"capacity\":{d},\"used\":{d},\"high_water\":{d}}},\"runtime\":{{\"capacity\":{d},\"used\":{d}}}}}}},",
        .{ self.layout.operationalCapacity(), self.layout.ingestion.capacity, self.layout.ingestion.used, self.layout.ingestion_slots, self.layout.serving.capacity, self.layout.serving.used, self.layout.serving.high_water, self.layout.runtime.capacity, self.layout.runtime.used },
    );
    try writer.print(
        "\"connections\":{{\"active\":{d},\"capacity\":{d},\"accepted\":{d}}},\"accepted\":{{\"logs\":{d},\"spans\":{d},\"metric_points\":{d}}},\"rejections\":{{\"connections\":{d},\"requests\":{d},\"logs\":{d},\"spans\":{d},\"metric_points\":{d}}}}}",
        .{ self.counters.active_connections, self.connections.len, self.counters.accepted_connections, self.counters.accepted_logs, self.counters.accepted_spans, self.counters.accepted_metric_points, self.counters.rejected_connections, self.counters.bad_requests, self.counters.rejected_logs, self.counters.rejected_spans, self.counters.rejected_metric_points },
    );
}

fn writeResponseHead(writer: *std.Io.Writer, status: []const u8, content_type: []const u8, content_length: usize, keep_alive: bool) !void {
    try writer.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: {s}\r\nCache-Control: no-store\r\n\r\n", .{ status, content_type, content_length, if (keep_alive) "keep-alive" else "close" });
}

pub fn writeChunkedResponseHead(writer: *std.Io.Writer, status: []const u8, content_type: []const u8, keep_alive: bool) !void {
    try writer.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nTransfer-Encoding: chunked\r\nConnection: {s}\r\nCache-Control: no-store\r\n\r\n", .{ status, content_type, if (keep_alive) "keep-alive" else "close" });
}

pub fn writeChunkedSequenceResponseHead(writer: *std.Io.Writer, keep_alive: bool, oldest_sequence: u64, newest_sequence: u64) !void {
    try writer.print(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nTransfer-Encoding: chunked\r\nConnection: {s}\r\nCache-Control: no-store\r\nX-Signalpond-Oldest-Sequence: {d}\r\nX-Signalpond-Newest-Sequence: {d}\r\n\r\n",
        .{ if (keep_alive) "keep-alive" else "close", oldest_sequence, newest_sequence },
    );
}

fn rpcCode(status: []const u8) u32 {
    if (std.mem.startsWith(u8, status, "413") or
        std.mem.startsWith(u8, status, "429") or
        std.mem.startsWith(u8, status, "431")) return 8; // RESOURCE_EXHAUSTED
    if (std.mem.startsWith(u8, status, "503")) return 14; // UNAVAILABLE
    if (std.mem.startsWith(u8, status, "404") or
        std.mem.startsWith(u8, status, "405") or
        std.mem.startsWith(u8, status, "415") or
        std.mem.startsWith(u8, status, "501")) return 12; // UNIMPLEMENTED
    return 3; // INVALID_ARGUMENT
}

fn openListener(address: config_mod.Listener) !posix.fd_t {
    const socket_result = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(socket_result) != .SUCCESS) return error.SocketCreateFailed;
    const fd: posix.fd_t = @intCast(socket_result);
    errdefer closeFd(fd);
    var one: i32 = 1;
    const option_result = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&one), @sizeOf(i32));
    if (linux.errno(option_result) != .SUCCESS) return error.SetSocketOptionFailed;
    var socket_address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, address.port), .addr = @bitCast(address.host) };
    const bind_result = linux.bind(fd, @ptrCast(&socket_address), @sizeOf(linux.sockaddr.in));
    if (linux.errno(bind_result) != .SUCCESS) return error.BindFailed;
    const listen_result = linux.listen(fd, 128);
    if (linux.errno(listen_result) != .SUCCESS) return error.ListenFailed;
    return fd;
}

fn sendBestEffort(fd: posix.fd_t, bytes: []const u8) void {
    _ = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
}

fn closeFd(fd: posix.fd_t) void {
    _ = linux.close(fd);
}

fn signalHandler(_: posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

fn installSignalHandlers() void {
    const action: posix.Sigaction = .{ .handler = .{ .handler = signalHandler }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &action, null);
    posix.sigaction(.TERM, &action, null);
}

const response503 = "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

test "bounded connection storage survives churn without growing" {
    var region: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&region);
    const connections = try fixed.allocator().alloc(Connection, 64);
    @memset(connections, .{});
    const allocated_bytes = fixed.end_index;
    for (0..10_000) |i| {
        const slot = &connections[i % connections.len];
        slot.* = .{ .fd = @intCast(i % 1024) };
        slot.* = .{};
    }
    try std.testing.expectEqual(allocated_bytes, fixed.end_index);
}

test "extra response headers preserve an inline response body" {
    const head = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n";
    const body = "test";
    const extra = "Set-Cookie: session=new\r\n";
    var output: [256]u8 = undefined;
    @memcpy(output[0..head.len], head);
    @memcpy(output[head.len..][0..body.len], body);
    const new_head_len = try insertExtraResponseHeaders(&output, head.len, body.len, extra);
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nSet-Cookie: session=new\r\n\r\n", output[0..new_head_len]);
    try std.testing.expectEqualStrings(body, output[new_head_len..][0..body.len]);
}

test "status reports each store's independent capacity limits" {
    const args = [_][]const u8{ "signalpond", "--storage-memory", "512KiB" };
    const config = try config_mod.Config.parse(&args);
    const layout = try config.memoryLayout();
    const heap = try std.testing.allocator.alloc(u8, layout.total);
    defer std.testing.allocator.free(heap);

    var logs_store = try log_storage.Store.init(layout.logs.slice(heap), layout.logs_payload_capacity);
    defer logs_store.deinit();
    var traces_store = try trace_storage.Store.init(layout.traces.slice(heap), layout.traces_payload_capacity);
    defer traces_store.deinit();
    var metrics_store = try metric_storage.Store.init(layout.metrics.slice(heap), layout.metrics_payload_capacity);
    defer metrics_store.deinit();
    const resources = try resource_storage.Registry.init(layout.resources.slice(heap));
    const scopes = try scope_storage.Registry.init(layout.scopes.slice(heap));

    var server: Server = undefined;
    server.config = config;
    server.heap = heap;
    server.layout = layout;
    server.connections = &.{};
    server.logs_store = logs_store;
    server.traces_store = traces_store;
    server.metrics_store = metrics_store;
    server.resources = resources;
    server.scopes = scopes;
    server.counters = .{};

    var buffer: [output_capacity - 256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeStatusJson(&server, &writer, 123);
    const json = writer.buffered();
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, json, "\"payload\":{\"capacity_bytes\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"descriptors\":{\"capacity\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"points\":{\"capacity\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"index_capacity\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"attribute_capacity_bytes\":2097152") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"data_capacity_bytes\":1048576") != null);
}
