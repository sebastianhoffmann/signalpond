const std = @import("std");
const build_options = @import("build_options");
const provider = if (build_options.development_assets)
    @import("templates_dev.zig")
else
    @import("templates_release.zig");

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

pub fn parseLayout(allocator: std.mem.Allocator, source: []const u8) ![]LayoutPart {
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

pub fn parseTraces(allocator: std.mem.Allocator, source: []const u8) ![]TracesPart {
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

pub fn parseTraceDetail(allocator: std.mem.Allocator, source: []const u8) ![]TraceDetailPart {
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

pub fn parseTraceItem(allocator: std.mem.Allocator, source: []const u8) ![]TraceItemPart {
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

pub fn parseResourceDetail(allocator: std.mem.Allocator, source: []const u8) ![]ResourceDetailPart {
    return parseParts(ResourceDetailPart, allocator, source, &.{
        .{ .name = "RESOURCE_ID", .part = .resource_id },
        .{ .name = "SERVICE_NAMESPACE", .part = .service_namespace },
        .{ .name = "SERVICE_NAME", .part = .service_name },
        .{ .name = "SERVICE_INSTANCE", .part = .service_instance },
        .{ .name = "SERVICE_VERSION", .part = .service_version },
        .{ .name = "ATTRIBUTE_BAG", .part = .attribute_bag },
    });
}

pub fn parseScopeDetail(allocator: std.mem.Allocator, source: []const u8) ![]ScopeDetailPart {
    return parseParts(ScopeDetailPart, allocator, source, &.{
        .{ .name = "SCOPE_ID", .part = .scope_id },
        .{ .name = "SCOPE_NAME", .part = .scope_name },
        .{ .name = "SCOPE_VERSION", .part = .scope_version },
        .{ .name = "SCHEMA_URL", .part = .schema_url },
        .{ .name = "ATTRIBUTE_BAG", .part = .attribute_bag },
    });
}

pub fn parseLogs(allocator: std.mem.Allocator, source: []const u8) ![]LogsPart {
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

pub fn parseLogItem(allocator: std.mem.Allocator, source: []const u8) ![]LogItemPart {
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

pub fn parseMetrics(allocator: std.mem.Allocator, source: []const u8) ![]MetricsPart {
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

pub fn parseMetricItem(allocator: std.mem.Allocator, source: []const u8) ![]MetricItemPart {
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

pub fn parseMetricDetail(allocator: std.mem.Allocator, source: []const u8) ![]MetricDetailPart {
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

pub fn parseMetricDetailPoint(allocator: std.mem.Allocator, source: []const u8) ![]MetricDetailPointPart {
    return parseParts(MetricDetailPointPart, allocator, source, &.{
        .{ .name = "SEQUENCE", .part = .sequence },
        .{ .name = "TIMESTAMP", .part = .timestamp },
        .{ .name = "START_TIMESTAMP", .part = .start_timestamp },
        .{ .name = "VALUE", .part = .value },
        .{ .name = "POINT_DATA", .part = .point_data },
    });
}

pub fn parseStatus(allocator: std.mem.Allocator, source: []const u8) ![]StatusPart {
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

pub fn init(allocator: std.mem.Allocator, io: std.Io) !void {
    try provider.init(allocator, io);
}

pub fn deinit() void {
    provider.deinit();
}

pub fn getLayout() ![]const LayoutPart {
    return provider.getLayout();
}

pub fn getTracesPage() ![]const TracesPart {
    return provider.getTracesPage();
}

pub fn getTraceListItem() ![]const TraceItemPart {
    return provider.getTraceListItem();
}

pub fn getTraceDetail() ![]const TraceDetailPart {
    return provider.getTraceDetail();
}

pub fn getTraceDetailSpan() ![]const TraceItemPart {
    return provider.getTraceDetailSpan();
}

pub fn getResourceDetail() ![]const ResourceDetailPart {
    return provider.getResourceDetail();
}

pub fn getScopeDetail() ![]const ScopeDetailPart {
    return provider.getScopeDetail();
}

pub fn getLogsPage() ![]const LogsPart {
    return provider.getLogsPage();
}

pub fn getLogListItem() ![]const LogItemPart {
    return provider.getLogListItem();
}

pub fn getLogDetail() ![]const LogItemPart {
    return provider.getLogDetail();
}

pub fn getMetricsPage() ![]const MetricsPart {
    return provider.getMetricsPage();
}

pub fn getMetricListItem() ![]const MetricItemPart {
    return provider.getMetricListItem();
}

pub fn getMetricDetail() ![]const MetricDetailPart {
    return provider.getMetricDetail();
}

pub fn getMetricDetailPoint() ![]const MetricDetailPointPart {
    return provider.getMetricDetailPoint();
}

pub fn getStatus() ![]const StatusPart {
    return provider.getStatus();
}

pub fn getCss() ![]const u8 {
    return provider.getCss();
}

pub fn getJs() ![]const u8 {
    return provider.getJs();
}

pub fn watcherFd() std.posix.fd_t {
    return provider.watcherFd();
}

pub fn processEvents() void {
    provider.processEvents();
}

pub fn generation() u64 {
    return provider.generation();
}
