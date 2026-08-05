const std = @import("std");
const build_options = @import("build_options");

const linux = std.os.linux;
const posix = std.posix;
const max_asset_bytes = 4 * 1024 * 1024;

pub const LayoutPart = union(enum) {
    blob: []const u8,
    title,
    main,
};

pub const TracesPart = union(enum) {
    blob: []const u8,
    trace_loop,
};

pub const TraceItemPart = union(enum) {
    blob: []const u8,
    sequence,
    name,
    start_timestamp,
    end_timestamp,
    duration_ms,
    kind,
    service_name,
    service_instance,
    resource_id,
    scope_id,
    scope_name,
    scope_version,
    status,
    http_status,
    http_method,
    http_route,
    db_system,
    db_operation,
    db_namespace,
    db_query,
    events,
    attribute_bags,
    trace_id,
    span_id,
    parent_span_id,
};

pub const TraceDetailPart = union(enum) {
    blob: []const u8,
    span_loop,
};

pub const ResourceDetailPart = union(enum) {
    blob: []const u8,
    resource_id,
    service_namespace,
    service_name,
    service_instance,
    service_version,
    attribute_bag,
};

pub const ScopeDetailPart = union(enum) {
    blob: []const u8,
    scope_id,
    scope_name,
    scope_version,
    schema_url,
    attribute_bag,
};

pub const LogsPart = union(enum) {
    blob: []const u8,
    log_loop,
};

pub const LogItemPart = union(enum) {
    blob: []const u8,
    sequence,
    body,
    timestamp,
    observed_timestamp,
    severity,
    event_name,
    trace_id,
    span_id,
    resource_id,
    service_name,
    service_instance,
    scope_id,
    scope_name,
    scope_version,
    attribute_bag,
};

pub const MetricsPart = union(enum) {
    blob: []const u8,
    metric_loop,
};

pub const MetricItemPart = union(enum) {
    blob: []const u8,
    series_slot,
    sequence,
    name,
    description,
    unit,
    timestamp,
    start_timestamp,
    kind,
    temporality,
    monotonic,
    series_key,
    resource_hex,
    scope_hex,
    service_name,
    service_instance,
    scope_name,
    scope_version,
    last_value,
    point_count,
};

pub const MetricDetailPart = union(enum) {
    blob: []const u8,
    name,
    description,
    unit,
    kind,
    temporality,
    monotonic,
    series_key,
    resource_id,
    service_name,
    service_instance,
    scope_id,
    scope_name,
    scope_version,
    attribute_bag,
    point_loop,
};

pub const MetricDetailPointPart = union(enum) {
    blob: []const u8,
    sequence,
    timestamp,
    start_timestamp,
    value,
    point_data,
};

pub const StatusPart = union(enum) {
    blob: []const u8,
    build_version,
    zig_version,
    uptime_ms,
    total_memory_bytes,
    log_payload_used,
    log_payload_capacity,
    retained_logs,
    log_descriptor_capacity,
    log_descriptor_fill,
    log_payload_fill,
    log_oldest_sequence,
    log_newest_sequence,
    log_evictions,
    trace_payload_used,
    trace_payload_capacity,
    retained_spans,
    trace_descriptor_capacity,
    trace_descriptor_fill,
    trace_payload_fill,
    trace_oldest_sequence,
    trace_newest_sequence,
    trace_evictions,
    metric_payload_used,
    metric_payload_capacity,
    retained_metric_points,
    metric_point_capacity,
    retained_metric_series,
    metric_series_capacity,
    metric_point_fill,
    metric_series_fill,
    metric_payload_fill,
    metric_oldest_sequence,
    metric_newest_sequence,
    metric_evictions,
    resource_data_used,
    resource_data_capacity,
    retained_resources,
    resource_descriptor_capacity,
    resource_descriptor_fill,
    resource_data_fill,
    resource_evictions,
    resource_rejections,
    scope_data_used,
    scope_data_capacity,
    retained_scopes,
    scope_descriptor_capacity,
    scope_descriptor_fill,
    scope_data_fill,
    scope_evictions,
    scope_rejections,
    ingestion_used,
    ingestion_capacity,
    ingestion_slots,
    serving_used,
    serving_capacity,
    serving_high_water,
    runtime_used,
    runtime_capacity,
    ingestion_fill,
    serving_fill,
    runtime_fill,
    active_connections,
    connection_capacity,
    accepted_connections,
    accepted_logs,
    accepted_spans,
    accepted_metric_points,
    rejected_logs,
    rejected_spans,
    rejected_metric_points,
    rejected_connections,
    rejected_requests,
};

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

pub const Assets = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: Template(LayoutPart) = .{},
    traces: Template(TracesPart) = .{},
    trace_item: Template(TraceItemPart) = .{},
    trace_detail: Template(TraceDetailPart) = .{},
    trace_detail_span: Template(TraceItemPart) = .{},
    resource_detail: Template(ResourceDetailPart) = .{},
    scope_detail: Template(ScopeDetailPart) = .{},
    logs: Template(LogsPart) = .{},
    log_item: Template(LogItemPart) = .{},
    log_detail: Template(LogItemPart) = .{},
    metrics: Template(MetricsPart) = .{},
    metric_item: Template(MetricItemPart) = .{},
    metric_detail: Template(MetricDetailPart) = .{},
    metric_detail_point: Template(MetricDetailPointPart) = .{},
    status: Template(StatusPart) = .{},
    css: BlobAsset = .{},
    js: BlobAsset = .{},
    generation: u64 = 1,
    inotify_fd: posix.fd_t = -1,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Assets {
        var result: Assets = .{ .allocator = allocator, .io = io };
        errdefer result.deinit();
        if (build_options.development_assets) {
            result.inotify_fd = try openInotify(allocator);
        } else {
            try result.ensureLayout();
            try result.ensureTraces();
            try result.ensureTraceItem();
            try result.ensureTraceDetail();
            try result.ensureTraceDetailSpan();
            try result.ensureResourceDetail();
            try result.ensureScopeDetail();
            try result.ensureLogs();
            try result.ensureLogItem();
            try result.ensureLogDetail();
            try result.ensureMetrics();
            try result.ensureMetricItem();
            try result.ensureMetricDetail();
            try result.ensureMetricDetailPoint();
            try result.ensureStatus();
            _ = try result.ensureCss();
            _ = try result.ensureJs();
        }
        return result;
    }

    pub fn deinit(self: *Assets) void {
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

    pub fn watcherFd(self: *const Assets) posix.fd_t {
        return self.inotify_fd;
    }

    pub fn processInotify(self: *Assets) void {
        if (!build_options.development_assets or self.inotify_fd < 0) return;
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

    pub fn ensureLayout(self: *Assets) !void {
        if (!self.layout.dirty) return;
        self.layout.dirty = false;
        const source = self.load("layout.html", build_options.layout_html) catch |err| {
            if (self.layout.parts.len == 0) return err;
            reportReloadFailure("layout.html", err);
            return;
        };
        const parts = parseLayout(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.layout.parts.len == 0) return err;
            reportReloadFailure("layout.html", err);
            return;
        };
        self.layout.replace(self.allocator, source, parts);
    }

    pub fn ensureTraces(self: *Assets) !void {
        if (!self.traces.dirty) return;
        self.traces.dirty = false;
        const source = self.load("traces.html", build_options.traces_html) catch |err| {
            if (self.traces.parts.len == 0) return err;
            reportReloadFailure("traces.html", err);
            return;
        };
        const parts = parseTraces(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.traces.parts.len == 0) return err;
            reportReloadFailure("traces.html", err);
            return;
        };
        self.traces.replace(self.allocator, source, parts);
    }

    pub fn ensureTraceItem(self: *Assets) !void {
        if (!self.trace_item.dirty) return;
        self.trace_item.dirty = false;
        const source = self.load("trace_list_item.html", build_options.trace_list_item_html) catch |err| {
            if (self.trace_item.parts.len == 0) return err;
            reportReloadFailure("trace_list_item.html", err);
            return;
        };
        const parts = parseTraceItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.trace_item.parts.len == 0) return err;
            reportReloadFailure("trace_list_item.html", err);
            return;
        };
        self.trace_item.replace(self.allocator, source, parts);
    }

    pub fn ensureTraceDetail(self: *Assets) !void {
        if (!self.trace_detail.dirty) return;
        self.trace_detail.dirty = false;
        const source = self.load("trace_detail.html", build_options.trace_detail_html) catch |err| {
            if (self.trace_detail.parts.len == 0) return err;
            reportReloadFailure("trace_detail.html", err);
            return;
        };
        const parts = parseTraceDetail(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.trace_detail.parts.len == 0) return err;
            reportReloadFailure("trace_detail.html", err);
            return;
        };
        self.trace_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureTraceDetailSpan(self: *Assets) !void {
        if (!self.trace_detail_span.dirty) return;
        self.trace_detail_span.dirty = false;
        const source = self.load("trace_detail_span.html", build_options.trace_detail_span_html) catch |err| {
            if (self.trace_detail_span.parts.len == 0) return err;
            reportReloadFailure("trace_detail_span.html", err);
            return;
        };
        const parts = parseTraceItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.trace_detail_span.parts.len == 0) return err;
            reportReloadFailure("trace_detail_span.html", err);
            return;
        };
        self.trace_detail_span.replace(self.allocator, source, parts);
    }

    pub fn ensureResourceDetail(self: *Assets) !void {
        if (!self.resource_detail.dirty) return;
        self.resource_detail.dirty = false;
        const source = self.load("resource_detail.html", build_options.resource_detail_html) catch |err| {
            if (self.resource_detail.parts.len == 0) return err;
            reportReloadFailure("resource_detail.html", err);
            return;
        };
        const parts = parseResourceDetail(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.resource_detail.parts.len == 0) return err;
            reportReloadFailure("resource_detail.html", err);
            return;
        };
        self.resource_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureScopeDetail(self: *Assets) !void {
        if (!self.scope_detail.dirty) return;
        self.scope_detail.dirty = false;
        const source = self.load("scope_detail.html", build_options.scope_detail_html) catch |err| {
            if (self.scope_detail.parts.len == 0) return err;
            reportReloadFailure("scope_detail.html", err);
            return;
        };
        const parts = parseScopeDetail(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.scope_detail.parts.len == 0) return err;
            reportReloadFailure("scope_detail.html", err);
            return;
        };
        self.scope_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureLogs(self: *Assets) !void {
        if (!self.logs.dirty) return;
        self.logs.dirty = false;
        const source = self.load("logs.html", build_options.logs_html) catch |err| {
            if (self.logs.parts.len == 0) return err;
            reportReloadFailure("logs.html", err);
            return;
        };
        const parts = parseLogs(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.logs.parts.len == 0) return err;
            reportReloadFailure("logs.html", err);
            return;
        };
        self.logs.replace(self.allocator, source, parts);
    }

    pub fn ensureLogItem(self: *Assets) !void {
        if (!self.log_item.dirty) return;
        self.log_item.dirty = false;
        const source = self.load("log_list_item.html", build_options.log_list_item_html) catch |err| {
            if (self.log_item.parts.len == 0) return err;
            reportReloadFailure("log_list_item.html", err);
            return;
        };
        const parts = parseLogItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.log_item.parts.len == 0) return err;
            reportReloadFailure("log_list_item.html", err);
            return;
        };
        self.log_item.replace(self.allocator, source, parts);
    }

    pub fn ensureLogDetail(self: *Assets) !void {
        if (!self.log_detail.dirty) return;
        self.log_detail.dirty = false;
        const source = self.load("log_detail.html", build_options.log_detail_html) catch |err| {
            if (self.log_detail.parts.len == 0) return err;
            reportReloadFailure("log_detail.html", err);
            return;
        };
        const parts = parseLogItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.log_detail.parts.len == 0) return err;
            reportReloadFailure("log_detail.html", err);
            return;
        };
        self.log_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureMetrics(self: *Assets) !void {
        if (!self.metrics.dirty) return;
        self.metrics.dirty = false;
        const source = self.load("metrics.html", build_options.metrics_html) catch |err| {
            if (self.metrics.parts.len == 0) return err;
            reportReloadFailure("metrics.html", err);
            return;
        };
        const parts = parseMetrics(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.metrics.parts.len == 0) return err;
            reportReloadFailure("metrics.html", err);
            return;
        };
        self.metrics.replace(self.allocator, source, parts);
    }

    pub fn ensureMetricItem(self: *Assets) !void {
        if (!self.metric_item.dirty) return;
        self.metric_item.dirty = false;
        const source = self.load("metric_list_item.html", build_options.metric_list_item_html) catch |err| {
            if (self.metric_item.parts.len == 0) return err;
            reportReloadFailure("metric_list_item.html", err);
            return;
        };
        const parts = parseMetricItem(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.metric_item.parts.len == 0) return err;
            reportReloadFailure("metric_list_item.html", err);
            return;
        };
        self.metric_item.replace(self.allocator, source, parts);
    }

    pub fn ensureMetricDetail(self: *Assets) !void {
        if (!self.metric_detail.dirty) return;
        self.metric_detail.dirty = false;
        const source = self.load("metric_detail.html", build_options.metric_detail_html) catch |err| {
            if (self.metric_detail.parts.len == 0) return err;
            reportReloadFailure("metric_detail.html", err);
            return;
        };
        const parts = parseMetricDetail(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.metric_detail.parts.len == 0) return err;
            reportReloadFailure("metric_detail.html", err);
            return;
        };
        self.metric_detail.replace(self.allocator, source, parts);
    }

    pub fn ensureMetricDetailPoint(self: *Assets) !void {
        if (!self.metric_detail_point.dirty) return;
        self.metric_detail_point.dirty = false;
        const source = self.load("metric_detail_point.html", build_options.metric_detail_point_html) catch |err| {
            if (self.metric_detail_point.parts.len == 0) return err;
            reportReloadFailure("metric_detail_point.html", err);
            return;
        };
        const parts = parseMetricDetailPoint(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.metric_detail_point.parts.len == 0) return err;
            reportReloadFailure("metric_detail_point.html", err);
            return;
        };
        self.metric_detail_point.replace(self.allocator, source, parts);
    }

    pub fn ensureStatus(self: *Assets) !void {
        if (!self.status.dirty) return;
        self.status.dirty = false;
        const source = self.load("status.html", build_options.status_html) catch |err| {
            if (self.status.parts.len == 0) return err;
            reportReloadFailure("status.html", err);
            return;
        };
        const parts = parseStatus(self.allocator, source) catch |err| {
            self.allocator.free(source);
            if (self.status.parts.len == 0) return err;
            reportReloadFailure("status.html", err);
            return;
        };
        self.status.replace(self.allocator, source, parts);
    }

    pub fn ensureCss(self: *Assets) ![]const u8 {
        if (self.css.dirty) {
            self.css.dirty = false;
            const bytes = self.load("app.css", build_options.app_css) catch |err| {
                if (self.css.bytes.len == 0) return err;
                reportReloadFailure("app.css", err);
                return self.css.bytes;
            };
            self.css.replace(self.allocator, bytes);
        }
        return self.css.bytes;
    }

    pub fn ensureJs(self: *Assets) ![]const u8 {
        if (self.js.dirty) {
            self.js.dirty = false;
            const bytes = self.load("app.js", build_options.app_js) catch |err| {
                if (self.js.bytes.len == 0) return err;
                reportReloadFailure("app.js", err);
                return self.js.bytes;
            };
            self.js.replace(self.allocator, bytes);
        }
        return self.js.bytes;
    }

    fn load(self: *Assets, file_name: []const u8, embedded: []const u8) ![]u8 {
        if (!build_options.development_assets) return self.allocator.dupe(u8, embedded);
        const path = try std.fs.path.join(self.allocator, &.{ build_options.asset_directory, file_name });
        defer self.allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(max_asset_bytes));
    }

    fn markDirty(self: *Assets, name: []const u8) void {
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

fn Slot(comptime Part: type) type {
    return struct { name: []const u8, part: Part };
}

fn parseParts(comptime Part: type, allocator: std.mem.Allocator, source: []const u8, comptime slots: []const Slot(Part)) ![]Part {
    var parts = std.array_list.Managed(Part).init(allocator);
    errdefer parts.deinit();
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, "##")) |start| {
        const name_start = start + 2;
        const end = std.mem.indexOfPos(u8, source, name_start, "##") orelse return error.UnterminatedPlaceholder;
        if (start != cursor) try parts.append(@unionInit(Part, "blob", source[cursor..start]));
        const name = source[name_start..end];
        const part = inline for (slots) |slot| {
            if (std.mem.eql(u8, name, slot.name)) break slot.part;
        } else return error.UnknownPlaceholder;
        try parts.append(part);
        cursor = end + 2;
    }
    if (cursor != source.len) try parts.append(@unionInit(Part, "blob", source[cursor..]));
    return parts.toOwnedSlice();
}

fn parseLayout(allocator: std.mem.Allocator, source: []const u8) ![]LayoutPart {
    const parts = try parseParts(LayoutPart, allocator, source, &.{
        .{ .name = "TITLE", .part = .title },
        .{ .name = "MAIN", .part = .main },
    });
    errdefer allocator.free(parts);
    var main_count: usize = 0;
    for (parts) |part| switch (part) {
        .main => main_count += 1,
        else => {},
    };
    if (main_count != 1) return error.ExpectedOneMainPlaceholder;
    return parts;
}

fn parseTraces(allocator: std.mem.Allocator, source: []const u8) ![]TracesPart {
    const parts = try parseParts(TracesPart, allocator, source, &.{
        .{ .name = "TRACE_LOOP", .part = .trace_loop },
    });
    errdefer allocator.free(parts);
    var loop_count: usize = 0;
    for (parts) |part| switch (part) {
        .trace_loop => loop_count += 1,
        else => {},
    };
    if (loop_count != 1) return error.ExpectedOneTraceLoopPlaceholder;
    return parts;
}

fn parseTraceDetail(allocator: std.mem.Allocator, source: []const u8) ![]TraceDetailPart {
    const parts = try parseParts(TraceDetailPart, allocator, source, &.{
        .{ .name = "SPAN_LOOP", .part = .span_loop },
    });
    errdefer allocator.free(parts);
    var loop_count: usize = 0;
    for (parts) |part| switch (part) {
        .span_loop => loop_count += 1,
        else => {},
    };
    if (loop_count != 1) return error.ExpectedOneSpanLoopPlaceholder;
    return parts;
}

fn parseTraceItem(allocator: std.mem.Allocator, source: []const u8) ![]TraceItemPart {
    return parseParts(TraceItemPart, allocator, source, &.{
        .{ .name = "SEQUENCE", .part = .sequence },
        .{ .name = "NAME", .part = .name },
        .{ .name = "START_TIMESTAMP", .part = .start_timestamp },
        .{ .name = "END_TIMESTAMP", .part = .end_timestamp },
        .{ .name = "DURATION_MS", .part = .duration_ms },
        .{ .name = "KIND", .part = .kind },
        .{ .name = "SERVICE_NAME", .part = .service_name },
        .{ .name = "SERVICE_INSTANCE", .part = .service_instance },
        .{ .name = "RESOURCE_ID", .part = .resource_id },
        .{ .name = "SCOPE_ID", .part = .scope_id },
        .{ .name = "SCOPE_NAME", .part = .scope_name },
        .{ .name = "SCOPE_VERSION", .part = .scope_version },
        .{ .name = "STATUS", .part = .status },
        .{ .name = "HTTP_STATUS", .part = .http_status },
        .{ .name = "HTTP_METHOD", .part = .http_method },
        .{ .name = "HTTP_ROUTE", .part = .http_route },
        .{ .name = "DB_SYSTEM", .part = .db_system },
        .{ .name = "DB_OPERATION", .part = .db_operation },
        .{ .name = "DB_NAMESPACE", .part = .db_namespace },
        .{ .name = "DB_QUERY", .part = .db_query },
        .{ .name = "EVENTS", .part = .events },
        .{ .name = "ATTRIBUTE_BAGS", .part = .attribute_bags },
        .{ .name = "TRACE_ID", .part = .trace_id },
        .{ .name = "SPAN_ID", .part = .span_id },
        .{ .name = "PARENT_SPAN_ID", .part = .parent_span_id },
    });
}

fn parseResourceDetail(allocator: std.mem.Allocator, source: []const u8) ![]ResourceDetailPart {
    return parseParts(ResourceDetailPart, allocator, source, &.{
        .{ .name = "RESOURCE_ID", .part = .resource_id },
        .{ .name = "SERVICE_NAMESPACE", .part = .service_namespace },
        .{ .name = "SERVICE_NAME", .part = .service_name },
        .{ .name = "SERVICE_INSTANCE", .part = .service_instance },
        .{ .name = "SERVICE_VERSION", .part = .service_version },
        .{ .name = "ATTRIBUTE_BAG", .part = .attribute_bag },
    });
}

fn parseScopeDetail(allocator: std.mem.Allocator, source: []const u8) ![]ScopeDetailPart {
    return parseParts(ScopeDetailPart, allocator, source, &.{
        .{ .name = "SCOPE_ID", .part = .scope_id },
        .{ .name = "SCOPE_NAME", .part = .scope_name },
        .{ .name = "SCOPE_VERSION", .part = .scope_version },
        .{ .name = "SCHEMA_URL", .part = .schema_url },
        .{ .name = "ATTRIBUTE_BAG", .part = .attribute_bag },
    });
}

fn parseLogs(allocator: std.mem.Allocator, source: []const u8) ![]LogsPart {
    const parts = try parseParts(LogsPart, allocator, source, &.{
        .{ .name = "LOG_LOOP", .part = .log_loop },
    });
    errdefer allocator.free(parts);
    var loop_count: usize = 0;
    for (parts) |part| switch (part) {
        .log_loop => loop_count += 1,
        else => {},
    };
    if (loop_count != 1) return error.ExpectedOneLogLoopPlaceholder;
    return parts;
}

fn parseLogItem(allocator: std.mem.Allocator, source: []const u8) ![]LogItemPart {
    return parseParts(LogItemPart, allocator, source, &.{
        .{ .name = "SEQUENCE", .part = .sequence },
        .{ .name = "BODY", .part = .body },
        .{ .name = "TIMESTAMP", .part = .timestamp },
        .{ .name = "OBSERVED_TIMESTAMP", .part = .observed_timestamp },
        .{ .name = "SEVERITY", .part = .severity },
        .{ .name = "EVENT_NAME", .part = .event_name },
        .{ .name = "TRACE_ID", .part = .trace_id },
        .{ .name = "SPAN_ID", .part = .span_id },
        .{ .name = "RESOURCE_ID", .part = .resource_id },
        .{ .name = "SERVICE_NAME", .part = .service_name },
        .{ .name = "SERVICE_INSTANCE", .part = .service_instance },
        .{ .name = "SCOPE_ID", .part = .scope_id },
        .{ .name = "SCOPE_NAME", .part = .scope_name },
        .{ .name = "SCOPE_VERSION", .part = .scope_version },
        .{ .name = "ATTRIBUTE_BAG", .part = .attribute_bag },
    });
}

fn parseMetrics(allocator: std.mem.Allocator, source: []const u8) ![]MetricsPart {
    const parts = try parseParts(MetricsPart, allocator, source, &.{
        .{ .name = "METRIC_LOOP", .part = .metric_loop },
    });
    errdefer allocator.free(parts);
    var loop_count: usize = 0;
    for (parts) |part| switch (part) {
        .metric_loop => loop_count += 1,
        else => {},
    };
    if (loop_count != 1) return error.ExpectedOneMetricLoopPlaceholder;
    return parts;
}

fn parseMetricItem(allocator: std.mem.Allocator, source: []const u8) ![]MetricItemPart {
    return parseParts(MetricItemPart, allocator, source, &.{
        .{ .name = "SERIES_SLOT", .part = .series_slot },
        .{ .name = "SEQUENCE", .part = .sequence },
        .{ .name = "NAME", .part = .name },
        .{ .name = "DESCRIPTION", .part = .description },
        .{ .name = "UNIT", .part = .unit },
        .{ .name = "TIMESTAMP", .part = .timestamp },
        .{ .name = "START_TIMESTAMP", .part = .start_timestamp },
        .{ .name = "KIND", .part = .kind },
        .{ .name = "TEMPORALITY", .part = .temporality },
        .{ .name = "MONOTONIC", .part = .monotonic },
        .{ .name = "SERIES_KEY", .part = .series_key },
        .{ .name = "RESOURCE_HEX", .part = .resource_hex },
        .{ .name = "SCOPE_HEX", .part = .scope_hex },
        .{ .name = "SERVICE_NAME", .part = .service_name },
        .{ .name = "SERVICE_INSTANCE", .part = .service_instance },
        .{ .name = "SCOPE_NAME", .part = .scope_name },
        .{ .name = "SCOPE_VERSION", .part = .scope_version },
        .{ .name = "LAST_VALUE", .part = .last_value },
        .{ .name = "POINT_COUNT", .part = .point_count },
    });
}

fn parseMetricDetail(allocator: std.mem.Allocator, source: []const u8) ![]MetricDetailPart {
    const parts = try parseParts(MetricDetailPart, allocator, source, &.{
        .{ .name = "NAME", .part = .name },
        .{ .name = "DESCRIPTION", .part = .description },
        .{ .name = "UNIT", .part = .unit },
        .{ .name = "KIND", .part = .kind },
        .{ .name = "TEMPORALITY", .part = .temporality },
        .{ .name = "MONOTONIC", .part = .monotonic },
        .{ .name = "SERIES_KEY", .part = .series_key },
        .{ .name = "RESOURCE_ID", .part = .resource_id },
        .{ .name = "SERVICE_NAME", .part = .service_name },
        .{ .name = "SERVICE_INSTANCE", .part = .service_instance },
        .{ .name = "SCOPE_ID", .part = .scope_id },
        .{ .name = "SCOPE_NAME", .part = .scope_name },
        .{ .name = "SCOPE_VERSION", .part = .scope_version },
        .{ .name = "ATTRIBUTE_BAG", .part = .attribute_bag },
        .{ .name = "POINT_LOOP", .part = .point_loop },
    });
    errdefer allocator.free(parts);
    var loop_count: usize = 0;
    for (parts) |part| switch (part) {
        .point_loop => loop_count += 1,
        else => {},
    };
    if (loop_count != 1) return error.ExpectedOneMetricPointLoopPlaceholder;
    return parts;
}

fn parseMetricDetailPoint(allocator: std.mem.Allocator, source: []const u8) ![]MetricDetailPointPart {
    return parseParts(MetricDetailPointPart, allocator, source, &.{
        .{ .name = "SEQUENCE", .part = .sequence },
        .{ .name = "TIMESTAMP", .part = .timestamp },
        .{ .name = "START_TIMESTAMP", .part = .start_timestamp },
        .{ .name = "VALUE", .part = .value },
        .{ .name = "POINT_DATA", .part = .point_data },
    });
}

fn parseStatus(allocator: std.mem.Allocator, source: []const u8) ![]StatusPart {
    return parseParts(StatusPart, allocator, source, &.{
        .{ .name = "BUILD_VERSION", .part = .build_version },                         .{ .name = "ZIG_VERSION", .part = .zig_version },
        .{ .name = "UPTIME_MS", .part = .uptime_ms },                                 .{ .name = "TOTAL_MEMORY_BYTES", .part = .total_memory_bytes },
        .{ .name = "LOG_PAYLOAD_USED", .part = .log_payload_used },                   .{ .name = "LOG_PAYLOAD_CAPACITY", .part = .log_payload_capacity },
        .{ .name = "RETAINED_LOGS", .part = .retained_logs },                         .{ .name = "LOG_DESCRIPTOR_CAPACITY", .part = .log_descriptor_capacity },
        .{ .name = "LOG_OLDEST_SEQUENCE", .part = .log_oldest_sequence },             .{ .name = "LOG_DESCRIPTOR_FILL", .part = .log_descriptor_fill },
        .{ .name = "LOG_PAYLOAD_FILL", .part = .log_payload_fill },                   .{ .name = "LOG_NEWEST_SEQUENCE", .part = .log_newest_sequence },
        .{ .name = "LOG_EVICTIONS", .part = .log_evictions },                         .{ .name = "TRACE_PAYLOAD_USED", .part = .trace_payload_used },
        .{ .name = "TRACE_PAYLOAD_CAPACITY", .part = .trace_payload_capacity },       .{ .name = "RETAINED_SPANS", .part = .retained_spans },
        .{ .name = "TRACE_DESCRIPTOR_CAPACITY", .part = .trace_descriptor_capacity }, .{ .name = "TRACE_DESCRIPTOR_FILL", .part = .trace_descriptor_fill },
        .{ .name = "TRACE_PAYLOAD_FILL", .part = .trace_payload_fill },               .{ .name = "TRACE_OLDEST_SEQUENCE", .part = .trace_oldest_sequence },
        .{ .name = "TRACE_NEWEST_SEQUENCE", .part = .trace_newest_sequence },         .{ .name = "TRACE_EVICTIONS", .part = .trace_evictions },
        .{ .name = "METRIC_PAYLOAD_USED", .part = .metric_payload_used },             .{ .name = "METRIC_PAYLOAD_CAPACITY", .part = .metric_payload_capacity },
        .{ .name = "RETAINED_METRIC_POINTS", .part = .retained_metric_points },       .{ .name = "METRIC_POINT_CAPACITY", .part = .metric_point_capacity },
        .{ .name = "RETAINED_METRIC_SERIES", .part = .retained_metric_series },       .{ .name = "METRIC_SERIES_CAPACITY", .part = .metric_series_capacity },
        .{ .name = "METRIC_POINT_FILL", .part = .metric_point_fill },                 .{ .name = "METRIC_SERIES_FILL", .part = .metric_series_fill },
        .{ .name = "METRIC_PAYLOAD_FILL", .part = .metric_payload_fill },             .{ .name = "METRIC_OLDEST_SEQUENCE", .part = .metric_oldest_sequence },
        .{ .name = "METRIC_NEWEST_SEQUENCE", .part = .metric_newest_sequence },       .{ .name = "METRIC_EVICTIONS", .part = .metric_evictions },
        .{ .name = "RESOURCE_DATA_USED", .part = .resource_data_used },               .{ .name = "RESOURCE_DATA_CAPACITY", .part = .resource_data_capacity },
        .{ .name = "RETAINED_RESOURCES", .part = .retained_resources },               .{ .name = "RESOURCE_DESCRIPTOR_CAPACITY", .part = .resource_descriptor_capacity },
        .{ .name = "RESOURCE_DESCRIPTOR_FILL", .part = .resource_descriptor_fill },   .{ .name = "RESOURCE_DATA_FILL", .part = .resource_data_fill },
        .{ .name = "RESOURCE_EVICTIONS", .part = .resource_evictions },               .{ .name = "RESOURCE_REJECTIONS", .part = .resource_rejections },
        .{ .name = "SCOPE_DATA_USED", .part = .scope_data_used },                     .{ .name = "SCOPE_DATA_CAPACITY", .part = .scope_data_capacity },
        .{ .name = "RETAINED_SCOPES", .part = .retained_scopes },                     .{ .name = "SCOPE_DESCRIPTOR_CAPACITY", .part = .scope_descriptor_capacity },
        .{ .name = "SCOPE_DESCRIPTOR_FILL", .part = .scope_descriptor_fill },         .{ .name = "SCOPE_DATA_FILL", .part = .scope_data_fill },
        .{ .name = "SCOPE_EVICTIONS", .part = .scope_evictions },                     .{ .name = "SCOPE_REJECTIONS", .part = .scope_rejections },
        .{ .name = "INGESTION_USED", .part = .ingestion_used },                       .{ .name = "INGESTION_CAPACITY", .part = .ingestion_capacity },
        .{ .name = "INGESTION_SLOTS", .part = .ingestion_slots },                     .{ .name = "SERVING_USED", .part = .serving_used },
        .{ .name = "SERVING_CAPACITY", .part = .serving_capacity },                   .{ .name = "SERVING_HIGH_WATER", .part = .serving_high_water },
        .{ .name = "RUNTIME_USED", .part = .runtime_used },                           .{ .name = "RUNTIME_CAPACITY", .part = .runtime_capacity },
        .{ .name = "ACTIVE_CONNECTIONS", .part = .active_connections },               .{ .name = "INGESTION_FILL", .part = .ingestion_fill },
        .{ .name = "SERVING_FILL", .part = .serving_fill },                           .{ .name = "RUNTIME_FILL", .part = .runtime_fill },
        .{ .name = "CONNECTION_CAPACITY", .part = .connection_capacity },             .{ .name = "ACCEPTED_CONNECTIONS", .part = .accepted_connections },
        .{ .name = "ACCEPTED_LOGS", .part = .accepted_logs },                         .{ .name = "ACCEPTED_SPANS", .part = .accepted_spans },
        .{ .name = "ACCEPTED_METRIC_POINTS", .part = .accepted_metric_points },       .{ .name = "REJECTED_LOGS", .part = .rejected_logs },
        .{ .name = "REJECTED_SPANS", .part = .rejected_spans },                       .{ .name = "REJECTED_METRIC_POINTS", .part = .rejected_metric_points },
        .{ .name = "REJECTED_CONNECTIONS", .part = .rejected_connections },           .{ .name = "REJECTED_REQUESTS", .part = .rejected_requests },
    });
}

test "layout preprocessing produces typed parts" {
    const source = try std.testing.allocator.dupe(u8, "<title>##TITLE##</title>##MAIN##");
    defer std.testing.allocator.free(source);
    const parts = try parseLayout(std.testing.allocator, source);
    defer std.testing.allocator.free(parts);
    try std.testing.expectEqual(@as(usize, 4), parts.len);
    try std.testing.expectEqualStrings("<title>", parts[0].blob);
    try std.testing.expect(parts[1] == .title);
    try std.testing.expect(parts[3] == .main);
}

test "template preprocessing rejects unknown placeholders" {
    try std.testing.expectError(error.UnknownPlaceholder, parseLayout(std.testing.allocator, "##WAT####MAIN##"));
}

test "known inotify names dirty only their file and invalidate asset responses" {
    var assets: Assets = .{ .allocator = std.testing.allocator, .io = std.testing.io };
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
    const generation = assets.generation;
    assets.markDirty("traces.html");
    try std.testing.expect(assets.traces.dirty);
    try std.testing.expect(!assets.layout.dirty);
    try std.testing.expectEqual(generation +% 1, assets.generation);
    assets.markDirty("status.html");
    try std.testing.expect(assets.status.dirty);
    try std.testing.expectEqual(generation +% 2, assets.generation);
    assets.markDirty("trace_detail.html");
    try std.testing.expect(assets.trace_detail.dirty);
    try std.testing.expectEqual(generation +% 3, assets.generation);
    assets.markDirty("trace_detail_span.html");
    try std.testing.expect(assets.trace_detail_span.dirty);
    try std.testing.expectEqual(generation +% 4, assets.generation);
    assets.markDirty("resource_detail.html");
    try std.testing.expect(assets.resource_detail.dirty);
    try std.testing.expectEqual(generation +% 5, assets.generation);
    assets.markDirty("logs.html");
    try std.testing.expect(assets.logs.dirty);
    try std.testing.expectEqual(generation +% 6, assets.generation);
    assets.markDirty("log_list_item.html");
    try std.testing.expect(assets.log_item.dirty);
    try std.testing.expectEqual(generation +% 7, assets.generation);
    assets.markDirty("metrics.html");
    try std.testing.expect(assets.metrics.dirty);
    try std.testing.expectEqual(generation +% 8, assets.generation);
    assets.markDirty("metric_list_item.html");
    try std.testing.expect(assets.metric_item.dirty);
    try std.testing.expectEqual(generation +% 9, assets.generation);
    assets.markDirty("app.js");
    try std.testing.expect(assets.js.dirty);
    try std.testing.expectEqual(generation +% 10, assets.generation);
    assets.markDirty("unrelated.txt");
    try std.testing.expectEqual(generation +% 10, assets.generation);
}
