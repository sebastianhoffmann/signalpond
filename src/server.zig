const std = @import("std");
const config_mod = @import("config.zig");
const http1 = @import("http1.zig");
const memory = @import("memory.zig");
const otlp = @import("otlp.zig");
const build_options = @import("build_options");

const c = std.c;
const posix = std.posix;
const index_html = build_options.index_html;
const output_capacity = memory.response_bytes_per_client;
const request_timeout_ms: i64 = 10_000;
const idle_timeout_ms: i64 = 30_000;

var stop_requested = std.atomic.Value(bool).init(false);

const ListenerKind = enum { ui, otlp };
const State = enum { reading_head, reading_body, writing };
const AfterWrite = enum { close, keep_alive, read_body };

const Connection = struct {
    fd: c.fd_t = -1,
    kind: ListenerKind = .ui,
    state: State = .reading_head,
    head_parser: std.http.HeadParser = .{},
    input_len: usize = 0,
    scan_pos: usize = 0,
    body_slot: ?usize = null,
    body_len: usize = 0,
    body_expected: usize = 0,
    signal: otlp.Signal = .logs,
    keep_alive: bool = false,
    output_head_len: usize = 0,
    output_head_sent: usize = 0,
    output_body: []const u8 = &.{},
    output_body_sent: usize = 0,
    after_write: AfterWrite = .close,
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
    evictions: u64 = 0,
};

pub const Server = struct {
    io: std.Io,
    config: config_mod.Config,
    heap: []u8,
    layout: memory.Layout,
    connections: []Connection,
    input_buffers: []u8,
    output_buffers: []u8,
    body_owners: []?usize,
    body_buffers: []u8,
    poll_fds: []posix.pollfd,
    ui_fd: c.fd_t,
    otlp_fd: c.fd_t,
    started: std.Io.Timestamp,
    counters: Counters = .{},

    pub fn init(io: std.Io, config: config_mod.Config, heap: []u8) !Server {
        var layout = try config.memoryLayout();
        if (heap.len != layout.total) return error.InvalidHeapSize;

        var serving_fba = std.heap.FixedBufferAllocator.init(layout.serving.slice(heap));
        const serving = serving_fba.allocator();
        const connections = try serving.alloc(Connection, config.max_clients);
        @memset(connections, .{});
        const input_buffers = try serving.alloc(u8, config.max_clients * config.max_header_bytes);
        const output_buffers = try serving.alloc(u8, config.max_clients * output_capacity);
        const poll_fds = try serving.alloc(posix.pollfd, config.max_clients + 2);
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
        layout.ingestion.used = ingestion_fba.end_index;
        layout.ingestion.high_water = ingestion_fba.end_index;

        const ui_fd = try openListener(config.http);
        errdefer _ = c.close(ui_fd);
        const otlp_fd = try openListener(config.otlp_http);
        errdefer _ = c.close(otlp_fd);

        return .{
            .io = io,
            .config = config,
            .heap = heap,
            .layout = layout,
            .connections = connections,
            .input_buffers = input_buffers,
            .output_buffers = output_buffers,
            .body_owners = body_owners,
            .body_buffers = body_buffers,
            .poll_fds = poll_fds,
            .ui_fd = ui_fd,
            .otlp_fd = otlp_fd,
            .started = .now(io, .awake),
        };
    }

    pub fn deinit(self: *Server) void {
        for (self.connections) |conn| {
            if (conn.active()) _ = c.close(conn.fd);
        }
        _ = c.close(self.ui_fd);
        _ = c.close(self.otlp_fd);
    }

    pub fn run(self: *Server) !void {
        stop_requested.store(false, .release);
        installSignalHandlers();
        while (!stop_requested.load(.acquire)) {
            self.preparePoll();
            _ = try posix.poll(self.poll_fds, 250);
            if ((self.poll_fds[0].revents & posix.POLL.IN) != 0) self.acceptReady(self.ui_fd, .ui);
            if ((self.poll_fds[1].revents & posix.POLL.IN) != 0) self.acceptReady(self.otlp_fd, .otlp);
            for (self.connections, 0..) |conn, i| {
                if (!conn.active()) continue;
                const events = self.poll_fds[i + 2].revents;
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
        for (self.connections, 0..) |conn, i| self.poll_fds[i + 2] = .{
            .fd = conn.fd,
            .events = if (!conn.active()) 0 else if (conn.state == .writing) posix.POLL.OUT else posix.POLL.IN,
            .revents = 0,
        };
    }

    fn acceptReady(self: *Server, listener: c.fd_t, kind: ListenerKind) void {
        while (true) {
            const fd = c.accept4(listener, null, null, c.SOCK.CLOEXEC | c.SOCK.NONBLOCK);
            if (fd < 0) switch (posix.errno(fd)) {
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
                _ = c.close(fd);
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
        const rc = c.recv(conn.fd, buffer.ptr + conn.input_len, buffer.len - conn.input_len, 0);
        if (rc == 0) return self.closeConnection(index);
        if (rc < 0) return switch (posix.errno(rc)) {
            .INTR, .AGAIN => {},
            else => self.closeConnection(index),
        };
        conn.input_len += @intCast(rc);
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
            self.handleUiHead(index, head, head_len);
        } else {
            self.handleOtlpHead(index, head, head_len);
        }
    }

    fn handleUiHead(self: *Server, index: usize, head: http1.Head, head_len: usize) void {
        if (head.has_transfer_encoding or (head.content_length orelse 0) != 0) {
            self.discardInput(index, head_len, 0);
            self.preparePlain(index, "400 Bad Request", "request body not allowed\n", false, .close);
            return;
        }
        const send_body = head.method != .HEAD;
        if (head.method != .GET and head.method != .HEAD) {
            self.discardInput(index, head_len, 0);
            self.preparePlain(index, "405 Method Not Allowed", "", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
            return;
        }
        if (std.mem.eql(u8, head.target, "/healthz")) {
            self.discardInput(index, head_len, 0);
            self.prepareResponse(index, "200 OK", "text/plain; charset=utf-8", "ok\n", send_body, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
        } else if (std.mem.eql(u8, head.target, "/api/v1/status")) {
            self.discardInput(index, head_len, 0);
            self.prepareStatus(index, send_body, head.keep_alive);
        } else if (std.mem.eql(u8, head.target, "/") or std.mem.eql(u8, head.target, "/index.html")) {
            self.discardInput(index, head_len, 0);
            self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", index_html, send_body, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
        } else {
            self.discardInput(index, head_len, 0);
            self.preparePlain(index, "404 Not Found", "", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
        }
    }

    fn handleOtlpHead(self: *Server, index: usize, head: http1.Head, head_len: usize) void {
        const signal: otlp.Signal = if (std.mem.eql(u8, head.target, "/v1/logs"))
            .logs
        else if (std.mem.eql(u8, head.target, "/v1/traces"))
            .traces
        else if (std.mem.eql(u8, head.target, "/v1/metrics"))
            .metrics
        else {
            self.discardInput(index, head_len, 0);
            self.prepareProtocolError(index, "404 Not Found", "unknown OTLP endpoint", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
            return;
        };
        if (head.method != .POST) {
            self.discardInput(index, head_len, 0);
            self.prepareProtocolError(index, "405 Method Not Allowed", "OTLP endpoints require POST", false, .close);
            return;
        }
        if (head.has_transfer_encoding) {
            self.discardInput(index, head_len, 0);
            self.prepareProtocolError(index, "501 Not Implemented", "chunked request bodies are not supported", false, .close);
            return;
        }
        const content_length = head.content_length orelse {
            self.discardInput(index, head_len, 0);
            self.prepareProtocolError(index, "411 Length Required", "Content-Length is required", false, .close);
            return;
        };
        if (content_length > self.config.max_request_bytes) {
            self.discardInput(index, head_len, 0);
            self.prepareProtocolError(index, "413 Content Too Large", "request body exceeds configured limit", false, .close);
            return;
        }
        if (!head.content_type_protobuf or !head.content_encoding_identity) {
            self.discardInput(index, head_len, 0);
            self.prepareProtocolError(index, "415 Unsupported Media Type", "expected uncompressed application/x-protobuf", false, .close);
            return;
        }
        const slot = self.acquireBodySlot(index) orelse {
            self.discardInput(index, head_len, 0);
            self.counters.rejected_connections += 1;
            self.prepareProtocolError(index, "503 Service Unavailable", "no ingestion slot available", false, .close);
            return;
        };
        const conn = &self.connections[index];
        conn.body_slot = slot;
        conn.body_expected = content_length;
        conn.body_len = 0;
        conn.signal = signal;
        const extra = conn.input_len - head_len;
        const initial = @min(extra, content_length);
        if (initial != 0) @memcpy(self.bodyBuffer(slot)[0..initial], self.inputBuffer(index)[head_len..][0..initial]);
        conn.body_len = initial;
        self.discardInput(index, head_len, initial);

        if (content_length == initial) {
            self.processOtlp(index);
        } else if (head.expect_continue) {
            self.prepareRaw(index, "HTTP/1.1 100 Continue\r\n\r\n", &.{}, .read_body);
        } else {
            conn.state = .reading_body;
        }
    }

    fn readBody(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        const slot = conn.body_slot.?;
        const buffer = self.bodyBuffer(slot);
        const remaining = conn.body_expected - conn.body_len;
        const rc = c.recv(conn.fd, buffer.ptr + conn.body_len, remaining, 0);
        if (rc == 0) return self.closeConnection(index);
        if (rc < 0) return switch (posix.errno(rc)) {
            .INTR, .AGAIN => {},
            else => self.closeConnection(index),
        };
        conn.body_len += @intCast(rc);
        conn.last_activity_ms = self.nowMs();
        if (conn.body_len == conn.body_expected) self.processOtlp(index);
    }

    fn processOtlp(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        const body = self.bodyBuffer(conn.body_slot.?)[0..conn.body_len];
        const stats = otlp.decode(conn.signal, body, .{}) catch |err| {
            self.counters.bad_requests += 1;
            self.releaseBodySlot(index);
            self.prepareProtocolError(index, "400 Bad Request", @errorName(err), conn.keep_alive, if (conn.keep_alive) .keep_alive else .close);
            return;
        };
        self.counters.accepted_logs +|= stats.log_records;
        self.counters.accepted_spans +|= stats.spans;
        self.counters.accepted_metric_points +|= stats.metric_points;
        self.releaseBodySlot(index);
        self.prepareResponse(index, "200 OK", "application/x-protobuf", &.{}, true, conn.keep_alive, if (conn.keep_alive) .keep_alive else .close);
    }

    fn writeConnection(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        const output = self.outputBuffer(index);
        if (conn.output_head_sent < conn.output_head_len) {
            const bytes = output[conn.output_head_sent..conn.output_head_len];
            const sent = c.send(conn.fd, bytes.ptr, bytes.len, c.MSG.NOSIGNAL);
            if (sent < 0) return switch (posix.errno(sent)) {
                .INTR, .AGAIN => {},
                else => self.closeConnection(index),
            };
            if (sent == 0) return self.closeConnection(index);
            conn.output_head_sent += @intCast(sent);
            conn.last_activity_ms = self.nowMs();
            if (conn.output_head_sent < conn.output_head_len) return;
        }
        if (conn.output_body_sent < conn.output_body.len) {
            const bytes = conn.output_body[conn.output_body_sent..];
            const sent = c.send(conn.fd, bytes.ptr, bytes.len, c.MSG.NOSIGNAL);
            if (sent < 0) return switch (posix.errno(sent)) {
                .INTR, .AGAIN => {},
                else => self.closeConnection(index),
            };
            if (sent == 0) return self.closeConnection(index);
            conn.output_body_sent += @intCast(sent);
            conn.last_activity_ms = self.nowMs();
            if (conn.output_body_sent < conn.output_body.len) return;
        }
        const after = conn.after_write;
        conn.output_body = &.{};
        switch (after) {
            .close => self.closeConnection(index),
            .read_body => conn.state = .reading_body,
            .keep_alive => self.resetForNextRequest(index),
        }
    }

    fn resetForNextRequest(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        conn.state = .reading_head;
        conn.head_parser = .{};
        conn.scan_pos = 0;
        conn.body_len = 0;
        conn.body_expected = 0;
        conn.keep_alive = false;
        if (conn.input_len != 0) self.scanHead(index);
    }

    fn discardInput(self: *Server, index: usize, head_len: usize, body_bytes: usize) void {
        const conn = &self.connections[index];
        const consumed = head_len + body_bytes;
        const remaining = conn.input_len - consumed;
        if (remaining != 0) std.mem.copyForwards(u8, self.inputBuffer(index)[0..remaining], self.inputBuffer(index)[consumed..conn.input_len]);
        conn.input_len = remaining;
        conn.scan_pos = 0;
    }

    fn prepareStatus(self: *Server, index: usize, send_body: bool, keep_alive: bool) void {
        var json_buffer: [896]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&json_buffer);
        const uptime_ms = self.started.durationTo(.now(self.io, .awake)).toMilliseconds();
        writer.print(
            "{{\"build\":{{\"version\":\"{s}\",\"zig\":\"{s}\"}},\"uptime_ms\":{d},\"memory\":{{\"capacity_bytes\":{d},\"heap_address\":\"0x{x}\",\"storage\":{{\"capacity\":{d},\"logs\":{{\"capacity\":{d},\"used\":{d}}},\"traces\":{{\"capacity\":{d},\"used\":{d}}},\"metrics\":{{\"capacity\":{d},\"used\":{d}}}}},\"operational\":{{\"capacity\":{d},\"ingestion\":{{\"capacity\":{d},\"used\":{d},\"slots\":{d}}},\"serving\":{{\"capacity\":{d},\"used\":{d},\"high_water\":{d}}},\"runtime\":{{\"capacity\":{d},\"used\":{d}}}}}}},\"connections\":{{\"active\":{d},\"capacity\":{d},\"accepted\":{d}}},\"retained\":{{\"logs\":0,\"spans\":0,\"metric_points\":0}},\"accepted\":{{\"logs\":{d},\"spans\":{d},\"metric_points\":{d}}},\"evictions\":{d},\"rejections\":{{\"connections\":{d},\"requests\":{d}}}}}",
            .{ build_options.version, @import("builtin").zig_version_string, uptime_ms, self.heap.len, @intFromPtr(self.heap.ptr), self.layout.storage.capacity, self.layout.logs.capacity, self.layout.logs.used, self.layout.traces.capacity, self.layout.traces.used, self.layout.metrics.capacity, self.layout.metrics.used, self.layout.operationalCapacity(), self.layout.ingestion.capacity, self.layout.ingestion.used, self.layout.ingestion_slots, self.layout.serving.capacity, self.layout.serving.used, self.layout.serving.high_water, self.layout.runtime.capacity, self.layout.runtime.used, self.counters.active_connections, self.connections.len, self.counters.accepted_connections, self.counters.accepted_logs, self.counters.accepted_spans, self.counters.accepted_metric_points, self.counters.evictions, self.counters.rejected_connections, self.counters.bad_requests },
        ) catch {
            self.preparePlain(index, "500 Internal Server Error", "", false, .close);
            return;
        };
        self.prepareInlineResponse(index, "200 OK", "application/json", writer.buffered(), send_body, keep_alive, if (keep_alive) .keep_alive else .close);
    }

    fn prepareProtocolError(self: *Server, index: usize, status: []const u8, message: []const u8, keep_alive: bool, after: AfterWrite) void {
        var encoded: [512]u8 = undefined;
        const body = otlp.encodeStatus(&encoded, rpcCode(status), message) catch &.{};
        self.prepareInlineResponse(index, status, "application/x-protobuf", body, true, keep_alive, after);
    }

    fn preparePlain(self: *Server, index: usize, status: []const u8, body: []const u8, keep_alive: bool, after: AfterWrite) void {
        self.prepareInlineResponse(index, status, "text/plain; charset=utf-8", body, true, keep_alive, after);
    }

    fn prepareInlineResponse(self: *Server, index: usize, status: []const u8, content_type: []const u8, body: []const u8, send_body: bool, keep_alive: bool, after: AfterWrite) void {
        const output = self.outputBuffer(index);
        var writer: std.Io.Writer = .fixed(output);
        writeResponseHead(&writer, status, content_type, body.len, keep_alive) catch return self.closeConnection(index);
        const head_len = writer.end;
        if (send_body) writer.writeAll(body) catch return self.closeConnection(index);
        const inline_body = output[head_len..writer.end];
        self.prepareRaw(index, output[0..head_len], inline_body, after);
    }

    fn prepareResponse(self: *Server, index: usize, status: []const u8, content_type: []const u8, body: []const u8, send_body: bool, keep_alive: bool, after: AfterWrite) void {
        const output = self.outputBuffer(index);
        var writer: std.Io.Writer = .fixed(output);
        writeResponseHead(&writer, status, content_type, body.len, keep_alive) catch return self.closeConnection(index);
        self.prepareRaw(index, writer.buffered(), if (send_body) body else &.{}, after);
    }

    fn prepareRaw(self: *Server, index: usize, head: []const u8, body: []const u8, after: AfterWrite) void {
        const conn = &self.connections[index];
        const output = self.outputBuffer(index);
        if (head.ptr != output.ptr) @memcpy(output[0..head.len], head);
        conn.output_head_len = head.len;
        conn.output_head_sent = 0;
        conn.output_body = body;
        conn.output_body_sent = 0;
        conn.after_write = after;
        conn.state = .writing;
    }

    fn acquireBodySlot(self: *Server, owner: usize) ?usize {
        for (self.body_owners, 0..) |current, i| if (current == null) {
            self.body_owners[i] = owner;
            return i;
        };
        return null;
    }

    fn releaseBodySlot(self: *Server, connection_index: usize) void {
        const conn = &self.connections[connection_index];
        if (conn.body_slot) |slot| self.body_owners[slot] = null;
        conn.body_slot = null;
    }

    fn closeConnection(self: *Server, index: usize) void {
        const conn = &self.connections[index];
        if (!conn.active()) return;
        self.releaseBodySlot(index);
        _ = c.close(conn.fd);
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

    fn inputBuffer(self: *Server, index: usize) []u8 {
        const start = index * self.config.max_header_bytes;
        return self.input_buffers[start..][0..self.config.max_header_bytes];
    }

    fn outputBuffer(self: *Server, index: usize) []u8 {
        const start = index * output_capacity;
        return self.output_buffers[start..][0..output_capacity];
    }

    fn bodyBuffer(self: *Server, index: usize) []u8 {
        const start = index * self.config.max_request_bytes;
        return self.body_buffers[start..][0..self.config.max_request_bytes];
    }

    fn nowMs(self: *Server) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }
};

fn writeResponseHead(writer: *std.Io.Writer, status: []const u8, content_type: []const u8, content_length: usize, keep_alive: bool) !void {
    try writer.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: {s}\r\nCache-Control: no-store\r\n\r\n", .{ status, content_type, content_length, if (keep_alive) "keep-alive" else "close" });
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

fn openListener(address: config_mod.Listener) !c.fd_t {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.CLOEXEC | c.SOCK.NONBLOCK, 0);
    if (fd < 0) return error.SocketCreateFailed;
    errdefer _ = c.close(fd);
    var one: c_int = 1;
    if (c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int)) != 0) return error.SetSocketOptionFailed;
    var socket_address: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, address.port), .addr = @bitCast(address.host) };
    if (c.bind(fd, @ptrCast(&socket_address), @sizeOf(c.sockaddr.in)) != 0) return error.BindFailed;
    if (c.listen(fd, 128) != 0) return error.ListenFailed;
    return fd;
}

fn sendBestEffort(fd: c.fd_t, bytes: []const u8) void {
    _ = c.send(fd, bytes.ptr, bytes.len, c.MSG.NOSIGNAL);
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
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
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
