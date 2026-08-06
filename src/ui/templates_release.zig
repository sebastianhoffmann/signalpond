const std = @import("std");
const templates = @import("templates.zig");

const State = struct {
    allocator: std.mem.Allocator,
    layout: []templates.LayoutPart = &.{},
    traces_page: []templates.TracesPart = &.{},
    trace_list_item: []templates.TraceItemPart = &.{},
    trace_detail: []templates.TraceDetailPart = &.{},
    trace_detail_span: []templates.TraceItemPart = &.{},
    resource_detail: []templates.ResourceDetailPart = &.{},
    scope_detail: []templates.ScopeDetailPart = &.{},
    logs_page: []templates.LogsPart = &.{},
    log_list_item: []templates.LogItemPart = &.{},
    log_detail: []templates.LogItemPart = &.{},
    metrics_page: []templates.MetricsPart = &.{},
    metric_list_item: []templates.MetricItemPart = &.{},
    metric_detail: []templates.MetricDetailPart = &.{},
    metric_detail_point: []templates.MetricDetailPointPart = &.{},
    status: []templates.StatusPart = &.{},

    fn deinit(self: *State) void {
        inline for (.{
            "layout",
            "traces_page",
            "trace_list_item",
            "trace_detail",
            "trace_detail_span",
            "resource_detail",
            "scope_detail",
            "logs_page",
            "log_list_item",
            "log_detail",
            "metrics_page",
            "metric_list_item",
            "metric_detail",
            "metric_detail_point",
            "status",
        }) |field_name| {
            const parts = @field(self, field_name);
            if (parts.len != 0) self.allocator.free(parts);
        }
        self.* = undefined;
    }
};

var state: State = undefined;

pub fn init(allocator: std.mem.Allocator, _: std.Io) !void {
    var initialized: State = .{ .allocator = allocator };
    errdefer initialized.deinit();
    initialized.layout = try templates.parseLayout(allocator, @embedFile("web/layout.html"));
    initialized.traces_page = try templates.parseTraces(allocator, @embedFile("web/traces.html"));
    initialized.trace_list_item = try templates.parseTraceItem(allocator, @embedFile("web/trace_list_item.html"));
    initialized.trace_detail = try templates.parseTraceDetail(allocator, @embedFile("web/trace_detail.html"));
    initialized.trace_detail_span = try templates.parseTraceItem(allocator, @embedFile("web/trace_detail_span.html"));
    initialized.resource_detail = try templates.parseResourceDetail(allocator, @embedFile("web/resource_detail.html"));
    initialized.scope_detail = try templates.parseScopeDetail(allocator, @embedFile("web/scope_detail.html"));
    initialized.logs_page = try templates.parseLogs(allocator, @embedFile("web/logs.html"));
    initialized.log_list_item = try templates.parseLogItem(allocator, @embedFile("web/log_list_item.html"));
    initialized.log_detail = try templates.parseLogItem(allocator, @embedFile("web/log_detail.html"));
    initialized.metrics_page = try templates.parseMetrics(allocator, @embedFile("web/metrics.html"));
    initialized.metric_list_item = try templates.parseMetricItem(allocator, @embedFile("web/metric_list_item.html"));
    initialized.metric_detail = try templates.parseMetricDetail(allocator, @embedFile("web/metric_detail.html"));
    initialized.metric_detail_point = try templates.parseMetricDetailPoint(allocator, @embedFile("web/metric_detail_point.html"));
    initialized.status = try templates.parseStatus(allocator, @embedFile("web/status.html"));
    state = initialized;
}

pub fn deinit() void {
    state.deinit();
}

pub fn getLayout() ![]const templates.LayoutPart {
    return state.layout;
}

pub fn getTracesPage() ![]const templates.TracesPart {
    return state.traces_page;
}

pub fn getTraceListItem() ![]const templates.TraceItemPart {
    return state.trace_list_item;
}

pub fn getTraceDetail() ![]const templates.TraceDetailPart {
    return state.trace_detail;
}

pub fn getTraceDetailSpan() ![]const templates.TraceItemPart {
    return state.trace_detail_span;
}

pub fn getResourceDetail() ![]const templates.ResourceDetailPart {
    return state.resource_detail;
}

pub fn getScopeDetail() ![]const templates.ScopeDetailPart {
    return state.scope_detail;
}

pub fn getLogsPage() ![]const templates.LogsPart {
    return state.logs_page;
}

pub fn getLogListItem() ![]const templates.LogItemPart {
    return state.log_list_item;
}

pub fn getLogDetail() ![]const templates.LogItemPart {
    return state.log_detail;
}

pub fn getMetricsPage() ![]const templates.MetricsPart {
    return state.metrics_page;
}

pub fn getMetricListItem() ![]const templates.MetricItemPart {
    return state.metric_list_item;
}

pub fn getMetricDetail() ![]const templates.MetricDetailPart {
    return state.metric_detail;
}

pub fn getMetricDetailPoint() ![]const templates.MetricDetailPointPart {
    return state.metric_detail_point;
}

pub fn getStatus() ![]const templates.StatusPart {
    return state.status;
}

pub fn getCss() ![]const u8 {
    return @embedFile("web/app.css");
}

pub fn getJs() ![]const u8 {
    return @embedFile("web/app.js");
}

pub fn watcherFd() std.posix.fd_t {
    return -1;
}

pub fn processEvents() void {}

pub fn generation() u64 {
    return 1;
}
