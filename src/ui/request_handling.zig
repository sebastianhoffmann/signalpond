const std = @import("std");
const build_options = @import("build_options");
const http1 = @import("../http1.zig");
const server_mod = @import("../server.zig");
const storage_types = @import("../storage_types.zig");
const log_rendering = @import("log_rendering.zig");
const metric_rendering = @import("metric_rendering.zig");
const oidc = @import("oidc.zig");
const resource_rendering = @import("resource_rendering.zig");
const scope_rendering = @import("scope_rendering.zig");
const status_rendering = @import("status_rendering.zig");
const templates = @import("templates.zig");
const trace_rendering = @import("trace_rendering.zig");

const index_html = build_options.index_html;

pub fn handleHead(self: *server_mod.Server, index: usize, head: http1.Head, head_len: usize) void {
    if (head.has_transfer_encoding or (head.content_length orelse 0) != 0) {
        self.discardInput(index, head_len, 0);
        self.preparePlain(index, "400 Bad Request", "request body not allowed\n", false, .close);
        return;
    }
    const auth = oidc.authenticate(head.target, head.cookie, self.outputBuffer(index)) catch |err| {
        std.debug.print("OIDC request failed: {t}\n", .{err});
        self.discardInput(index, head_len, 0);
        self.preparePlain(index, "500 Internal Server Error", "authentication failed\n", false, .close);
        return;
    };
    switch (auth) {
        .allow => |headers| self.setExtraResponseHeaders(index, headers),
        .respond => |response| {
            self.discardInput(index, head_len, 0);
            if (response.head_len == 0 or response.total_len < response.head_len) return self.closeConnection(index);
            const output = self.outputBuffer(index);
            self.prepareRaw(index, output[0..response.head_len], output[response.head_len..response.total_len], .close);
            return;
        },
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
    } else if (std.mem.eql(u8, head.target, "/partials/status")) {
        self.discardInput(index, head_len, 0);
        if (send_body) prepareStatusPartial(self, index, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseAfterTarget(head.target, "/partials/logs")) |after_sequence| {
        self.discardInput(index, head_len, 0);
        if (send_body) prepareUpdates(self, index, .logs, after_sequence, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseAfterTarget(head.target, "/partials/traces")) |after_sequence| {
        self.discardInput(index, head_len, 0);
        if (send_body) prepareUpdates(self, index, .traces, after_sequence, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseAfterTarget(head.target, "/partials/metrics")) |after_sequence| {
        self.discardInput(index, head_len, 0);
        if (send_body) prepareUpdates(self, index, .metrics, after_sequence, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseTraceLogsTarget(head.target)) |trace_id| {
        self.discardInput(index, head_len, 0);
        if (send_body) prepareTraceLogs(self, index, trace_id, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseLogDetailTarget(head.target)) |sequence| {
        self.discardInput(index, head_len, 0);
        const state = log_rendering.beginDetail(&self.logs_store, sequence) orelse {
            self.preparePlain(index, "404 Not Found", "log entry not retained\n", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
            return;
        };
        if (send_body) prepareLogDetail(self, index, state, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseTraceDetailTarget(head.target)) |trace_id| {
        self.discardInput(index, head_len, 0);
        const state = trace_rendering.beginDetail(&self.traces_store, trace_id) orelse {
            self.preparePlain(index, "404 Not Found", "trace not retained\n", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
            return;
        };
        if (send_body) prepareTraceDetail(self, index, state, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseResourceDetailTarget(head.target)) |resource_id| {
        self.discardInput(index, head_len, 0);
        if (!self.resources.contains(resource_id)) {
            self.preparePlain(index, "404 Not Found", "resource not retained\n", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
            return;
        }
        if (send_body) prepareResourceDetail(self, index, resource_id, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseScopeDetailTarget(head.target)) |scope_id| {
        self.discardInput(index, head_len, 0);
        if (!self.scopes.contains(scope_id)) {
            self.preparePlain(index, "404 Not Found", "scope not retained\n", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
            return;
        }
        if (send_body) prepareScopeDetail(self, index, scope_id, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (parseMetricDetailTarget(head.target)) |series_key| {
        self.discardInput(index, head_len, 0);
        const state = metric_rendering.beginDetail(&self.metrics_store, series_key) orelse {
            self.preparePlain(index, "404 Not Found", "metric series not retained\n", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
            return;
        };
        if (send_body) prepareMetricDetail(self, index, state, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (std.mem.eql(u8, head.target, "/")) {
        self.discardInput(index, head_len, 0);
        self.prepareRedirect(index, "/traces", head.keep_alive);
    } else if (std.mem.eql(u8, head.target, "/logs")) {
        self.discardInput(index, head_len, 0);
        if (send_body) prepareHtmlPage(self, index, .logs, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (std.mem.eql(u8, head.target, "/traces")) {
        self.discardInput(index, head_len, 0);
        if (send_body) prepareHtmlPage(self, index, .traces, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (std.mem.eql(u8, head.target, "/metrics")) {
        self.discardInput(index, head_len, 0);
        if (send_body) prepareHtmlPage(self, index, .metrics, head.keep_alive) else self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", &.{}, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else if (std.mem.eql(u8, head.target, "/app.css")) {
        self.discardInput(index, head_len, 0);
        if (send_body) {
            prepareCss(self, index, head.keep_alive);
        } else {
            const css = templates.getCss() catch return self.preparePlain(index, "500 Internal Server Error", "", false, .close);
            self.prepareResponse(index, "200 OK", "text/css; charset=utf-8", css, false, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
        }
    } else if (std.mem.eql(u8, head.target, "/app.js")) {
        self.discardInput(index, head_len, 0);
        const js = templates.getJs() catch return self.preparePlain(index, "500 Internal Server Error", "", false, .close);
        self.prepareResponse(index, "200 OK", "text/javascript; charset=utf-8", js, send_body, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
        self.connections[index].asset_generation = templates.generation();
    } else if (std.mem.eql(u8, head.target, "/index.html")) {
        self.discardInput(index, head_len, 0);
        self.prepareResponse(index, "200 OK", "text/html; charset=utf-8", index_html, send_body, head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    } else {
        self.discardInput(index, head_len, 0);
        self.preparePlain(index, "404 Not Found", "", head.keep_alive, if (head.keep_alive) .keep_alive else .close);
    }
}

fn prepareHtmlPage(self: *server_mod.Server, index: usize, signal: storage_types.Signal, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/html; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = switch (signal) {
        .logs => .{ .logs = log_rendering.beginPage(&self.logs_store) },
        .traces => .{ .traces = trace_rendering.beginPage(&self.traces_store) },
        .metrics => .{ .metrics = metric_rendering.beginPage(&self.metrics_store) },
    };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

fn prepareStatusPartial(self: *server_mod.Server, index: usize, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/html; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = .{ .status = .{} };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

fn prepareUpdates(self: *server_mod.Server, index: usize, signal: storage_types.Signal, after_sequence: u64, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    const sequences: struct { oldest: u64, newest: u64 } = switch (signal) {
        .logs => .{ .oldest = self.logs_store.oldestSequence(), .newest = self.logs_store.newestSequence() },
        .traces => .{ .oldest = self.traces_store.oldestSequence(), .newest = self.traces_store.newestSequence() },
        .metrics => .{ .oldest = self.metrics_store.oldestSequence(), .newest = self.metrics_store.newestSequence() },
    };
    server_mod.writeChunkedSequenceResponseHead(&writer, keep_alive, sequences.oldest, sequences.newest) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = switch (signal) {
        .logs => .{ .log_updates = log_rendering.beginUpdates(&self.logs_store, after_sequence) },
        .traces => .{ .trace_updates = trace_rendering.beginUpdates(&self.traces_store, after_sequence) },
        .metrics => .{ .metric_updates = metric_rendering.beginUpdates(after_sequence) },
    };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

fn prepareTraceDetail(self: *server_mod.Server, index: usize, state: trace_rendering.DetailRenderState, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/html; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = .{ .trace_detail = state };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

fn prepareLogDetail(self: *server_mod.Server, index: usize, state: log_rendering.DetailRenderState, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/html; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = .{ .log_detail = state };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

fn prepareTraceLogs(self: *server_mod.Server, index: usize, trace_id: [16]u8, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/html; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = .{ .trace_logs = log_rendering.beginTraceLogs(&self.logs_store, trace_id) };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

fn prepareResourceDetail(self: *server_mod.Server, index: usize, resource_id: u8, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/html; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = .{ .resource_detail = resource_rendering.beginDetail(resource_id) };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

fn prepareScopeDetail(self: *server_mod.Server, index: usize, scope_id: u8, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/html; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = .{ .scope_detail = scope_rendering.beginDetail(scope_id) };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

fn prepareMetricDetail(self: *server_mod.Server, index: usize, state: metric_rendering.DetailRenderState, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/html; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.html_render_state = .{ .metric_detail = state };
    conn.html_finished = false;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .html_next);
}

pub fn prepareChunk(self: *server_mod.Server, index: usize) void {
    const conn = &self.connections[index];
    if (conn.html_finished) {
        conn.html_render_state = .none;
        self.prepareRaw(index, "0\r\n\r\n", &.{}, if (conn.keep_alive) .keep_alive else .close);
        return;
    }
    const output = self.outputBuffer(index);
    const payload_offset = 8;
    var length: usize = undefined;
    var done: bool = undefined;
    switch (conn.html_render_state) {
        .none => return self.closeConnection(index),
        .logs => {
            const result = log_rendering.renderPage(&self.logs_store, &self.resources, &self.scopes, &conn.html_render_state.logs, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .log_updates => {
            const result = log_rendering.renderUpdates(&self.logs_store, &self.resources, &self.scopes, &conn.html_render_state.log_updates, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("log update rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .log_detail => {
            const result = log_rendering.renderDetail(&self.logs_store, &self.resources, &self.scopes, &conn.html_render_state.log_detail, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("log detail template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .trace_logs => {
            const result = log_rendering.renderTraceLogs(&self.logs_store, &self.resources, &self.scopes, &conn.html_render_state.trace_logs, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("trace log rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .traces => {
            const result = trace_rendering.renderPage(&self.traces_store, &self.resources, &self.scopes, &conn.html_render_state.traces, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .trace_updates => {
            const result = trace_rendering.renderUpdates(&self.traces_store, &self.resources, &self.scopes, &conn.html_render_state.trace_updates, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("trace update rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .trace_detail => {
            const result = trace_rendering.renderDetail(&self.traces_store, &self.resources, &self.scopes, &conn.html_render_state.trace_detail, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("trace detail template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .resource_detail => {
            const result = resource_rendering.renderDetail(&self.resources, &conn.html_render_state.resource_detail, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("resource detail template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .scope_detail => {
            const result = scope_rendering.renderDetail(&self.scopes, &conn.html_render_state.scope_detail, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("scope detail template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .metrics => {
            const result = metric_rendering.renderPage(&self.metrics_store, &self.resources, &self.scopes, &conn.html_render_state.metrics, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .metric_updates => {
            const result = metric_rendering.renderUpdates(&self.metrics_store, &self.resources, &self.scopes, &conn.html_render_state.metric_updates, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("metric update rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .metric_detail => {
            const result = metric_rendering.renderDetail(&self.metrics_store, &self.resources, &self.scopes, &conn.html_render_state.metric_detail, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("metric detail template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
        .status => {
            const result = status_rendering.render(self.statusValues(), &conn.html_render_state.status, output[payload_offset .. output.len - 2]) catch |err| {
                std.debug.print("status template rendering failed: {t}\n", .{err});
                return self.closeConnection(index);
            };
            length = result.length;
            done = result.done;
        },
    }
    if (length == 0 and done) {
        conn.html_finished = true;
        return prepareChunk(self, index);
    }
    var chunk_head_buffer: [8]u8 = undefined;
    var chunk_head_writer: std.Io.Writer = .fixed(&chunk_head_buffer);
    chunk_head_writer.print("{x}\r\n", .{length}) catch return self.closeConnection(index);
    const head = chunk_head_writer.buffered();
    std.mem.copyForwards(u8, output[head.len..][0..length], output[payload_offset..][0..length]);
    @memcpy(output[0..head.len], head);
    @memcpy(output[head.len + length ..][0..2], "\r\n");
    conn.html_finished = done;
    self.prepareRaw(index, output[0 .. head.len + length + 2], &.{}, .html_next);
}

fn prepareCss(self: *server_mod.Server, index: usize, keep_alive: bool) void {
    const output = self.outputBuffer(index);
    var writer: std.Io.Writer = .fixed(output);
    server_mod.writeChunkedResponseHead(&writer, "200 OK", "text/css; charset=utf-8", keep_alive) catch return self.closeConnection(index);
    const conn = &self.connections[index];
    conn.css_offset = 0;
    conn.asset_generation = templates.generation();
    self.prepareRaw(index, writer.buffered(), &.{}, .css_next);
}

pub fn prepareCssChunk(self: *server_mod.Server, index: usize) void {
    const conn = &self.connections[index];
    const css = templates.getCss() catch |err| {
        std.debug.print("CSS reload failed: {t}\n", .{err});
        return self.closeConnection(index);
    };
    if (conn.css_offset >= css.len) {
        conn.asset_generation = null;
        self.prepareRaw(index, "0\r\n\r\n", &.{}, if (conn.keep_alive) .keep_alive else .close);
        return;
    }
    const output = self.outputBuffer(index);
    const payload_offset = 8;
    const length = @min(css.len - conn.css_offset, output.len - payload_offset - 2);
    @memcpy(output[payload_offset..][0..length], css[conn.css_offset..][0..length]);
    conn.css_offset += length;
    var chunk_head_buffer: [8]u8 = undefined;
    var chunk_head_writer: std.Io.Writer = .fixed(&chunk_head_buffer);
    chunk_head_writer.print("{x}\r\n", .{length}) catch return self.closeConnection(index);
    const head = chunk_head_writer.buffered();
    std.mem.copyForwards(u8, output[head.len..][0..length], output[payload_offset..][0..length]);
    @memcpy(output[0..head.len], head);
    @memcpy(output[head.len + length ..][0..2], "\r\n");
    self.prepareRaw(index, output[0 .. head.len + length + 2], &.{}, .css_next);
}

fn parseTraceDetailTarget(target: []const u8) ?[16]u8 {
    const prefix = "/partials/traces/";
    if (!std.mem.startsWith(u8, target, prefix) or target.len != prefix.len + 32) return null;
    var trace_id: [16]u8 = undefined;
    for (&trace_id, 0..) |*byte, index| {
        const high = hexNibble(target[prefix.len + index * 2]) orelse return null;
        const low = hexNibble(target[prefix.len + index * 2 + 1]) orelse return null;
        byte.* = high << 4 | low;
    }
    return trace_id;
}

fn parseTraceLogsTarget(target: []const u8) ?[16]u8 {
    const prefix = "/partials/traces/";
    const suffix = "/logs";
    if (!std.mem.startsWith(u8, target, prefix) or !std.mem.endsWith(u8, target, suffix) or target.len != prefix.len + 32 + suffix.len) return null;
    var trace_id: [16]u8 = undefined;
    for (&trace_id, 0..) |*byte, index| {
        const high = hexNibble(target[prefix.len + index * 2]) orelse return null;
        const low = hexNibble(target[prefix.len + index * 2 + 1]) orelse return null;
        byte.* = high << 4 | low;
    }
    return trace_id;
}

fn parseAfterTarget(target: []const u8, path: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, target, path) or target.len <= path.len) return null;
    const query = target[path.len..];
    const prefix = "?after=";
    if (!std.mem.startsWith(u8, query, prefix)) return null;
    const raw = query[prefix.len..];
    if (raw.len == 0 or raw.len > 20) return null;
    return std.fmt.parseInt(u64, raw, 10) catch null;
}

fn parseLogDetailTarget(target: []const u8) ?u64 {
    const prefix = "/partials/logs/";
    if (!std.mem.startsWith(u8, target, prefix)) return null;
    const raw = target[prefix.len..];
    if (raw.len == 0 or raw.len > 20) return null;
    const sequence = std.fmt.parseInt(u64, raw, 10) catch return null;
    return if (sequence == 0) null else sequence;
}

fn parseResourceDetailTarget(target: []const u8) ?u8 {
    const prefix = "/partials/resources/";
    if (!std.mem.startsWith(u8, target, prefix)) return null;
    const raw = target[prefix.len..];
    if (raw.len == 0 or raw.len > 3) return null;
    const value = std.fmt.parseInt(u8, raw, 10) catch return null;
    return if (value == 0) null else value;
}

fn parseScopeDetailTarget(target: []const u8) ?u8 {
    const prefix = "/partials/scopes/";
    if (!std.mem.startsWith(u8, target, prefix)) return null;
    const raw = target[prefix.len..];
    if (raw.len == 0 or raw.len > 3) return null;
    const value = std.fmt.parseInt(u8, raw, 10) catch return null;
    return if (value == 0) null else value;
}

fn parseMetricDetailTarget(target: []const u8) ?[16]u8 {
    const prefix = "/partials/metrics/";
    if (!std.mem.startsWith(u8, target, prefix) or target.len != prefix.len + 32) return null;
    var key: [16]u8 = undefined;
    for (&key, 0..) |*byte, index| {
        const high = hexNibble(target[prefix.len + index * 2]) orelse return null;
        const low = hexNibble(target[prefix.len + index * 2 + 1]) orelse return null;
        byte.* = high << 4 | low;
    }
    return key;
}

fn hexNibble(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

test "trace detail target requires one hexadecimal trace id" {
    const parsed = parseTraceDetailTarget("/partials/traces/0123456789abcdefABCDEF0123456789").?;
    try std.testing.expectEqual(@as(u8, 0x01), parsed[0]);
    try std.testing.expectEqual(@as(u8, 0x89), parsed[15]);
    try std.testing.expect(parseTraceDetailTarget("/partials/traces/not-a-trace") == null);
    try std.testing.expect(parseTraceDetailTarget("/partials/traces/0123456789abcdefABCDEF0123456789/more") == null);
}

test "trace log target requires one hexadecimal trace id and logs suffix" {
    const parsed = parseTraceLogsTarget("/partials/traces/0123456789abcdefABCDEF0123456789/logs").?;
    try std.testing.expectEqual(@as(u8, 0x01), parsed[0]);
    try std.testing.expectEqual(@as(u8, 0x89), parsed[15]);
    try std.testing.expect(parseTraceLogsTarget("/partials/traces/0123456789abcdefABCDEF0123456789") == null);
    try std.testing.expect(parseTraceLogsTarget("/partials/traces/not-a-trace/logs") == null);
    try std.testing.expect(parseTraceLogsTarget("/partials/traces/0123456789abcdefABCDEF0123456789/logs/more") == null);
}

test "resource detail target requires a nonzero byte id" {
    try std.testing.expectEqual(@as(?u8, 1), parseResourceDetailTarget("/partials/resources/1"));
    try std.testing.expectEqual(@as(?u8, 255), parseResourceDetailTarget("/partials/resources/255"));
    try std.testing.expect(parseResourceDetailTarget("/partials/resources/0") == null);
    try std.testing.expect(parseResourceDetailTarget("/partials/resources/256") == null);
    try std.testing.expect(parseResourceDetailTarget("/partials/resources/1/more") == null);
}

test "log detail target requires a nonzero sequence" {
    try std.testing.expectEqual(@as(?u64, 1), parseLogDetailTarget("/partials/logs/1"));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseLogDetailTarget("/partials/logs/18446744073709551615"));
    try std.testing.expect(parseLogDetailTarget("/partials/logs/0") == null);
    try std.testing.expect(parseLogDetailTarget("/partials/logs/not-a-sequence") == null);
    try std.testing.expect(parseLogDetailTarget("/partials/logs/1/more") == null);
}

test "live update targets require one decimal after cursor" {
    try std.testing.expectEqual(@as(?u64, 0), parseAfterTarget("/partials/logs?after=0", "/partials/logs"));
    try std.testing.expectEqual(@as(?u64, 42), parseAfterTarget("/partials/traces?after=42", "/partials/traces"));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseAfterTarget("/partials/metrics?after=18446744073709551615", "/partials/metrics"));
    try std.testing.expect(parseAfterTarget("/partials/logs", "/partials/logs") == null);
    try std.testing.expect(parseAfterTarget("/partials/logs?after=nope", "/partials/logs") == null);
    try std.testing.expect(parseAfterTarget("/partials/logs?after=1&more=2", "/partials/logs") == null);
}

test "scope detail target requires a nonzero byte id" {
    try std.testing.expectEqual(@as(?u8, 1), parseScopeDetailTarget("/partials/scopes/1"));
    try std.testing.expectEqual(@as(?u8, 255), parseScopeDetailTarget("/partials/scopes/255"));
    try std.testing.expect(parseScopeDetailTarget("/partials/scopes/0") == null);
    try std.testing.expect(parseScopeDetailTarget("/partials/scopes/256") == null);
}

test "metric detail target requires one hexadecimal series key" {
    const parsed = parseMetricDetailTarget("/partials/metrics/0123456789abcdefABCDEF0123456789").?;
    try std.testing.expectEqual(@as(u8, 0x01), parsed[0]);
    try std.testing.expectEqual(@as(u8, 0x89), parsed[15]);
    try std.testing.expect(parseMetricDetailTarget("/partials/metrics/not-a-key") == null);
}
