const std = @import("std");
const build_options = @import("build_options");
const templates = @import("templates.zig");

const linux = std.os.linux;
const posix = std.posix;
const max_asset_bytes = 4 * 1024 * 1024;

fn Template(comptime Part: type) type {
    return struct {
        source: []u8 = &.{},
        parts: []Part = &.{},
        dirty: bool = true,

        fn replace(self: *@This(), allocator: std.mem.Allocator, source: []u8, parts: []Part) void {
            self.release(allocator);
            self.source = source;
            self.parts = parts;
            self.dirty = false;
        }

        fn release(self: *@This(), allocator: std.mem.Allocator) void {
            if (self.parts.len != 0) allocator.free(self.parts);
            if (self.source.len != 0) allocator.free(self.source);
            self.source = &.{};
            self.parts = &.{};
        }
    };
}

const BlobAsset = struct {
    bytes: []u8 = &.{},
    dirty: bool = true,

    fn replace(self: *BlobAsset, allocator: std.mem.Allocator, bytes: []u8) void {
        if (self.bytes.len != 0) allocator.free(self.bytes);
        self.bytes = bytes;
        self.dirty = false;
    }

    fn release(self: *BlobAsset, allocator: std.mem.Allocator) void {
        if (self.bytes.len != 0) allocator.free(self.bytes);
        self.* = .{};
    }
};

const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: Template(templates.LayoutPart) = .{},
    traces: Template(templates.TracesPart) = .{},
    trace_item: Template(templates.TraceItemPart) = .{},
    trace_detail: Template(templates.TraceDetailPart) = .{},
    trace_detail_span: Template(templates.TraceItemPart) = .{},
    resource_detail: Template(templates.ResourceDetailPart) = .{},
    scope_detail: Template(templates.ScopeDetailPart) = .{},
    logs: Template(templates.LogsPart) = .{},
    log_item: Template(templates.LogItemPart) = .{},
    log_detail: Template(templates.LogItemPart) = .{},
    metrics: Template(templates.MetricsPart) = .{},
    metric_item: Template(templates.MetricItemPart) = .{},
    metric_detail: Template(templates.MetricDetailPart) = .{},
    metric_detail_point: Template(templates.MetricDetailPointPart) = .{},
    status: Template(templates.StatusPart) = .{},
    css: BlobAsset = .{},
    js: BlobAsset = .{},
    generation: u64 = 1,
    inotify_fd: posix.fd_t = -1,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !State {
        var result: State = .{ .allocator = allocator, .io = io };
        errdefer result.deinit();
        result.inotify_fd = try openInotify(allocator);
        return result;
    }

    pub fn deinit(self: *State) void {
        if (self.inotify_fd >= 0) _ = linux.close(self.inotify_fd);
        self.layout.release(self.allocator);
        self.traces.release(self.allocator);
        self.trace_item.release(self.allocator);
        self.trace_detail.release(self.allocator);
        self.trace_detail_span.release(self.allocator);
        self.resource_detail.release(self.allocator);
        self.scope_detail.release(self.allocator);
        self.logs.release(self.allocator);
        self.log_item.release(self.allocator);
        self.log_detail.release(self.allocator);
        self.metrics.release(self.allocator);
        self.metric_item.release(self.allocator);
        self.metric_detail.release(self.allocator);
        self.metric_detail_point.release(self.allocator);
        self.status.release(self.allocator);
        self.css.release(self.allocator);
        self.js.release(self.allocator);
        self.* = undefined;
    }

    pub fn watcherFd(self: *const State) posix.fd_t {
        return self.inotify_fd;
    }

    pub fn processInotify(self: *State) void {
        var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const length = posix.read(self.inotify_fd, &buffer) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return,
            };
            if (length == 0) return;
            var offset: usize = 0;
            while (offset + @sizeOf(linux.inotify_event) <= length) {
                const event: *const linux.inotify_event = @ptrCast(@alignCast(buffer[offset..].ptr));
                const event_length = @sizeOf(linux.inotify_event) + event.len;
                if (event_length > length - offset) return;
                if ((event.mask & linux.IN.Q_OVERFLOW) != 0) {
                    self.layout.dirty = true;
                    self.traces.dirty = true;
                    self.trace_item.dirty = true;
                    self.trace_detail.dirty = true;
                    self.trace_detail_span.dirty = true;
                    self.resource_detail.dirty = true;
                    self.scope_detail.dirty = true;
                    self.logs.dirty = true;
                    self.log_item.dirty = true;
                    self.log_detail.dirty = true;
                    self.metrics.dirty = true;
                    self.metric_item.dirty = true;
                    self.metric_detail.dirty = true;
                    self.metric_detail_point.dirty = true;
                    self.status.dirty = true;
                    self.css.dirty = true;
                    self.js.dirty = true;
                    self.generation +%= 1;
                } else if (event.getName()) |name| {
                    self.markDirty(name);
                }
                offset += event_length;
            }
        }
    }

    pub fn ensureLayout(self: *State) !void {
        if (!self.layout.dirty) return;
        self.layout.dirty = false;
        const source = self.load("layout.html") catch |err| {
            if (self.layout.parts.len == 0) return err;
            reportReloadFailure("layout.html", err);
            return;
        };
        const parts = templates.parseLayout(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.layout.parts.len == 0) return err;
            reportReloadFailure("layout.html", err);
            return;
        };
        self.layout.replace(self.allocator, source, parts);
    }

    pub fn ensureTraces(self: *State) !void {
        if (!self.traces.dirty) return;
        self.traces.dirty = false;
        const source = self.load("traces.html") catch |err| {
            if (self.traces.parts.len == 0) return err;
            reportReloadFailure("traces.html", err);
            return;
        };
        const parts = templates.parseTraces(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.traces.parts.len == 0) return err;
            reportReloadFailure("traces.html", err);
            return;
        };
        self.traces.replace(self.allocator, source, parts);
    }

    pub fn ensureTraceItem(self: *State) !void {
        if (!self.trace_item.dirty) return;
        self.trace_item.dirty = false;
        const source = self.load("trace_list_item.html") catch |err| {
            if (self.trace_item.parts.len == 0) return err;
            reportReloadFailure("trace_list_item.html", err);
            return;
        };
        const parts = templates.parseTraceItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.trace_item.parts.len == 0) return err;
            reportReloadFailure("trace_list_item.html", err);
            return;
        };
        self.trace_item.replace(self.allocator, source, parts);
    }

    pub fn ensureTraceDetail(self: *State) !void {
        if (!self.trace_detail.dirty) return;
        self.trace_detail.dirty = false;
        const source = self.load("trace_detail.html") catch |err| {
            if (self.trace_detail.parts.len == 0) return err;
            reportReloadFailure("trace_detail.html", err);
            return;
        };
        const parts = templates.parseTraceDetail(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.trace_detail.parts.len == 0) return err;
            reportReloadFailure("trace_detail.html", err);
            return;
        };
        self.trace_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureTraceDetailSpan(self: *State) !void {
        if (!self.trace_detail_span.dirty) return;
        self.trace_detail_span.dirty = false;
        const source = self.load("trace_detail_span.html") catch |err| {
            if (self.trace_detail_span.parts.len == 0) return err;
            reportReloadFailure("trace_detail_span.html", err);
            return;
        };
        const parts = templates.parseTraceItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.trace_detail_span.parts.len == 0) return err;
            reportReloadFailure("trace_detail_span.html", err);
            return;
        };
        self.trace_detail_span.replace(self.allocator, source, parts);
    }

    pub fn ensureResourceDetail(self: *State) !void {
        if (!self.resource_detail.dirty) return;
        self.resource_detail.dirty = false;
        const source = self.load("resource_detail.html") catch |err| {
            if (self.resource_detail.parts.len == 0) return err;
            reportReloadFailure("resource_detail.html", err);
            return;
        };
        const parts = templates.parseResourceDetail(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.resource_detail.parts.len == 0) return err;
            reportReloadFailure("resource_detail.html", err);
            return;
        };
        self.resource_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureScopeDetail(self: *State) !void {
        if (!self.scope_detail.dirty) return;
        self.scope_detail.dirty = false;
        const source = self.load("scope_detail.html") catch |err| {
            if (self.scope_detail.parts.len == 0) return err;
            reportReloadFailure("scope_detail.html", err);
            return;
        };
        const parts = templates.parseScopeDetail(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.scope_detail.parts.len == 0) return err;
            reportReloadFailure("scope_detail.html", err);
            return;
        };
        self.scope_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureLogs(self: *State) !void {
        if (!self.logs.dirty) return;
        self.logs.dirty = false;
        const source = self.load("logs.html") catch |err| {
            if (self.logs.parts.len == 0) return err;
            reportReloadFailure("logs.html", err);
            return;
        };
        const parts = templates.parseLogs(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.logs.parts.len == 0) return err;
            reportReloadFailure("logs.html", err);
            return;
        };
        self.logs.replace(self.allocator, source, parts);
    }

    pub fn ensureLogItem(self: *State) !void {
        if (!self.log_item.dirty) return;
        self.log_item.dirty = false;
        const source = self.load("log_list_item.html") catch |err| {
            if (self.log_item.parts.len == 0) return err;
            reportReloadFailure("log_list_item.html", err);
            return;
        };
        const parts = templates.parseLogItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.log_item.parts.len == 0) return err;
            reportReloadFailure("log_list_item.html", err);
            return;
        };
        self.log_item.replace(self.allocator, source, parts);
    }

    pub fn ensureLogDetail(self: *State) !void {
        if (!self.log_detail.dirty) return;
        self.log_detail.dirty = false;
        const source = self.load("log_detail.html") catch |err| {
            if (self.log_detail.parts.len == 0) return err;
            reportReloadFailure("log_detail.html", err);
            return;
        };
        const parts = templates.parseLogItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.log_detail.parts.len == 0) return err;
            reportReloadFailure("log_detail.html", err);
            return;
        };
        self.log_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureMetrics(self: *State) !void {
        if (!self.metrics.dirty) return;
        self.metrics.dirty = false;
        const source = self.load("metrics.html") catch |err| {
            if (self.metrics.parts.len == 0) return err;
            reportReloadFailure("metrics.html", err);
            return;
        };
        const parts = templates.parseMetrics(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.metrics.parts.len == 0) return err;
            reportReloadFailure("metrics.html", err);
            return;
        };
        self.metrics.replace(self.allocator, source, parts);
    }

    pub fn ensureMetricItem(self: *State) !void {
        if (!self.metric_item.dirty) return;
        self.metric_item.dirty = false;
        const source = self.load("metric_list_item.html") catch |err| {
            if (self.metric_item.parts.len == 0) return err;
            reportReloadFailure("metric_list_item.html", err);
            return;
        };
        const parts = templates.parseMetricItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.metric_item.parts.len == 0) return err;
            reportReloadFailure("metric_list_item.html", err);
            return;
        };
        self.metric_item.replace(self.allocator, source, parts);
    }

    pub fn ensureMetricDetail(self: *State) !void {
        if (!self.metric_detail.dirty) return;
        self.metric_detail.dirty = false;
        const source = self.load("metric_detail.html") catch |err| {
            if (self.metric_detail.parts.len == 0) return err;
            reportReloadFailure("metric_detail.html", err);
            return;
        };
        const parts = templates.parseMetricDetail(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.metric_detail.parts.len == 0) return err;
            reportReloadFailure("metric_detail.html", err);
            return;
        };
        self.metric_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureMetricDetailPoint(self: *State) !void {
        if (!self.metric_detail_point.dirty) return;
        self.metric_detail_point.dirty = false;
        const source = self.load("metric_detail_point.html") catch |err| {
            if (self.metric_detail_point.parts.len == 0) return err;
            reportReloadFailure("metric_detail_point.html", err);
            return;
        };
        const parts = templates.parseMetricDetailPoint(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.metric_detail_point.parts.len == 0) return err;
            reportReloadFailure("metric_detail_point.html", err);
            return;
        };
        self.metric_detail_point.replace(self.allocator, source, parts);
    }

    pub fn ensureStatus(self: *State) !void {
        if (!self.status.dirty) return;
        self.status.dirty = false;
        const source = self.load("status.html") catch |err| {
            if (self.status.parts.len == 0) return err;
            reportReloadFailure("status.html", err);
            return;
        };
        const parts = templates.parseStatus(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.status.parts.len == 0) return err;
            reportReloadFailure("status.html", err);
            return;
        };
        self.status.replace(self.allocator, source, parts);
    }

    pub fn ensureCss(self: *State) ![]const u8 {
        if (self.css.dirty) {
            self.css.dirty = false;
            const bytes = self.load("app.css") catch |err| {
                if (self.css.bytes.len == 0) return err;
                reportReloadFailure("app.css", err);
                return self.css.bytes;
            };
            self.css.replace(self.allocator, bytes);
        }
        return self.css.bytes;
    }

    pub fn ensureJs(self: *State) ![]const u8 {
        if (self.js.dirty) {
            self.js.dirty = false;
            const bytes = self.load("app.js") catch |err| {
                if (self.js.bytes.len == 0) return err;
                reportReloadFailure("app.js", err);
                return self.js.bytes;
            };
            self.js.replace(self.allocator, bytes);
        }
        return self.js.bytes;
    }

    fn load(self: *State, file_name: []const u8) ![]u8 {
        const path = try std.fs.path.join(self.allocator, &.{ build_options.asset_directory, file_name });
        defer self.allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(max_asset_bytes));
    }

    fn markDirty(self: *State, name: []const u8) void {
        const matched = if (std.mem.eql(u8, name, "layout.html")) blk: {
            self.layout.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "traces.html")) blk: {
            self.traces.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "trace_list_item.html")) blk: {
            self.trace_item.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "trace_detail.html")) blk: {
            self.trace_detail.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "trace_detail_span.html")) blk: {
            self.trace_detail_span.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "resource_detail.html")) blk: {
            self.resource_detail.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "scope_detail.html")) blk: {
            self.scope_detail.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "logs.html")) blk: {
            self.logs.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "log_list_item.html")) blk: {
            self.log_item.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "log_detail.html")) blk: {
            self.log_detail.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "metrics.html")) blk: {
            self.metrics.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "metric_list_item.html")) blk: {
            self.metric_item.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "metric_detail.html")) blk: {
            self.metric_detail.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "metric_detail_point.html")) blk: {
            self.metric_detail_point.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "status.html")) blk: {
            self.status.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "app.css")) blk: {
            self.css.dirty = true;
            break :blk true;
        } else if (std.mem.eql(u8, name, "app.js")) blk: {
            self.js.dirty = true;
            break :blk true;
        } else false;
        if (matched) self.generation +%= 1;
    }
};

fn reportReloadFailure(file_name: []const u8, err: anyerror) void {
    std.debug.print("asset reload failed for {s}: {t}; keeping previous contents\n", .{ file_name, err });
}

fn openInotify(allocator: std.mem.Allocator) !posix.fd_t {
    const init_result = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    if (linux.errno(init_result) != .SUCCESS) return error.InotifyInitFailed;
    const fd: posix.fd_t = @intCast(init_result);
    errdefer _ = linux.close(fd);
    const directory = try std.fmt.allocPrintSentinel(allocator, "{s}", .{build_options.asset_directory}, 0);
    defer allocator.free(directory);
    const mask = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE | linux.IN.DELETE;
    const watch_result = linux.inotify_add_watch(fd, directory.ptr, mask);
    if (linux.errno(watch_result) != .SUCCESS) return error.InotifyWatchFailed;
    return fd;
}

test "known inotify names dirty only their file and invalidate asset responses" {
    var assets: State = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer assets.deinit();
    assets.layout.dirty = false;
    assets.traces.dirty = false;
    assets.trace_item.dirty = false;
    assets.trace_detail.dirty = false;
    assets.trace_detail_span.dirty = false;
    assets.resource_detail.dirty = false;
    assets.logs.dirty = false;
    assets.log_item.dirty = false;
    assets.metrics.dirty = false;
    assets.metric_item.dirty = false;
    assets.status.dirty = false;
    assets.css.dirty = false;
    assets.js.dirty = false;
    const initial_generation = assets.generation;
    assets.markDirty("traces.html");
    try std.testing.expect(assets.traces.dirty);
    try std.testing.expect(!assets.layout.dirty);
    try std.testing.expectEqual(initial_generation +% 1, assets.generation);
    assets.markDirty("status.html");
    try std.testing.expect(assets.status.dirty);
    try std.testing.expectEqual(initial_generation +% 2, assets.generation);
    assets.markDirty("trace_detail.html");
    try std.testing.expect(assets.trace_detail.dirty);
    try std.testing.expectEqual(initial_generation +% 3, assets.generation);
    assets.markDirty("trace_detail_span.html");
    try std.testing.expect(assets.trace_detail_span.dirty);
    try std.testing.expectEqual(initial_generation +% 4, assets.generation);
    assets.markDirty("resource_detail.html");
    try std.testing.expect(assets.resource_detail.dirty);
    try std.testing.expectEqual(initial_generation +% 5, assets.generation);
    assets.markDirty("logs.html");
    try std.testing.expect(assets.logs.dirty);
    try std.testing.expectEqual(initial_generation +% 6, assets.generation);
    assets.markDirty("log_list_item.html");
    try std.testing.expect(assets.log_item.dirty);
    try std.testing.expectEqual(initial_generation +% 7, assets.generation);
    assets.markDirty("metrics.html");
    try std.testing.expect(assets.metrics.dirty);
    try std.testing.expectEqual(initial_generation +% 8, assets.generation);
    assets.markDirty("metric_list_item.html");
    try std.testing.expect(assets.metric_item.dirty);
    try std.testing.expectEqual(initial_generation +% 9, assets.generation);
    assets.markDirty("app.js");
    try std.testing.expect(assets.js.dirty);
    try std.testing.expectEqual(initial_generation +% 10, assets.generation);
    assets.markDirty("unrelated.txt");
    try std.testing.expectEqual(initial_generation +% 10, assets.generation);
}

var state: State = undefined;

pub fn init(allocator: std.mem.Allocator, io: std.Io) !void {
    state = try State.init(allocator, io);
}

pub fn deinit() void {
    state.deinit();
    state = undefined;
}

pub fn getLayout() ![]const templates.LayoutPart {
    try state.ensureLayout();
    return state.layout.parts;
}

pub fn getTracesPage() ![]const templates.TracesPart {
    try state.ensureTraces();
    return state.traces.parts;
}

pub fn getTraceListItem() ![]const templates.TraceItemPart {
    try state.ensureTraceItem();
    return state.trace_item.parts;
}

pub fn getTraceDetail() ![]const templates.TraceDetailPart {
    try state.ensureTraceDetail();
    return state.trace_detail.parts;
}

pub fn getTraceDetailSpan() ![]const templates.TraceItemPart {
    try state.ensureTraceDetailSpan();
    return state.trace_detail_span.parts;
}

pub fn getResourceDetail() ![]const templates.ResourceDetailPart {
    try state.ensureResourceDetail();
    return state.resource_detail.parts;
}

pub fn getScopeDetail() ![]const templates.ScopeDetailPart {
    try state.ensureScopeDetail();
    return state.scope_detail.parts;
}

pub fn getLogsPage() ![]const templates.LogsPart {
    try state.ensureLogs();
    return state.logs.parts;
}

pub fn getLogListItem() ![]const templates.LogItemPart {
    try state.ensureLogItem();
    return state.log_item.parts;
}

pub fn getLogDetail() ![]const templates.LogItemPart {
    try state.ensureLogDetail();
    return state.log_detail.parts;
}

pub fn getMetricsPage() ![]const templates.MetricsPart {
    try state.ensureMetrics();
    return state.metrics.parts;
}

pub fn getMetricListItem() ![]const templates.MetricItemPart {
    try state.ensureMetricItem();
    return state.metric_item.parts;
}

pub fn getMetricDetail() ![]const templates.MetricDetailPart {
    try state.ensureMetricDetail();
    return state.metric_detail.parts;
}

pub fn getMetricDetailPoint() ![]const templates.MetricDetailPointPart {
    try state.ensureMetricDetailPoint();
    return state.metric_detail_point.parts;
}

pub fn getStatus() ![]const templates.StatusPart {
    try state.ensureStatus();
    return state.status.parts;
}

pub fn getCss() ![]const u8 {
    return state.ensureCss();
}

pub fn getJs() ![]const u8 {
    return state.ensureJs();
}

pub fn watcherFd() std.posix.fd_t {
    return state.watcherFd();
}

pub fn processEvents() void {
    state.processInotify();
}

pub fn generation() u64 {
    return state.generation;
}
