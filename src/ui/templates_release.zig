const std = @import("std");
const build_options = @import("build_options");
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
    initialized.layout = try templates.parseLayout(allocator, build_options.layout_html);
    initialized.traces_page = try templates.parseTraces(allocator, build_options.traces_html);
    initialized.trace_list_item = try templates.parseTraceItem(allocator, build_options.trace_list_item_html);
    initialized.trace_detail = try templates.parseTraceDetail(allocator, build_options.trace_detail_html);
    initialized.trace_detail_span = try templates.parseTraceItem(allocator, build_options.trace_detail_span_html);
    initialized.resource_detail = try templates.parseResourceDetail(allocator, build_options.resource_detail_html);
    initialized.scope_detail = try templates.parseScopeDetail(allocator, build_options.scope_detail_html);
    initialized.logs_page = try templates.parseLogs(allocator, build_options.logs_html);
    initialized.log_list_item = try templates.parseLogItem(allocator, build_options.log_list_item_html);
    initialized.log_detail = try templates.parseLogItem(allocator, build_options.log_detail_html);
    initialized.metrics_page = try templates.parseMetrics(allocator, build_options.metrics_html);
    initialized.metric_list_item = try templates.parseMetricItem(allocator, build_options.metric_list_item_html);
    initialized.metric_detail = try templates.parseMetricDetail(allocator, build_options.metric_detail_html);
    initialized.metric_detail_point = try templates.parseMetricDetailPoint(allocator, build_options.metric_detail_point_html);
    initialized.status = try templates.parseStatus(allocator, build_options.status_html);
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
    return build_options.app_css;
}

pub fn getJs() ![]const u8 {
    return build_options.app_js;
}

pub fn watcherFd() std.posix.fd_t {
    return -1;
}

pub fn processEvents() void {}

pub fn generation() u64 {
    return 1;
}
