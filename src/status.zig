const std = @import("std");
const html = @import("html.zig");
const templates = @import("templates.zig");

pub const Values = struct {
    build_version: []const u8 = "",
    zig_version: []const u8 = "",
    uptime_ms: u64 = 0,
    total_memory_bytes: usize = 0,
    log_payload_used: usize,
    log_payload_capacity: usize,
    retained_logs: usize,
    log_descriptor_capacity: usize,
    log_oldest_sequence: u64,
    log_newest_sequence: u64,
    log_evictions: u64,
    trace_payload_used: usize,
    trace_payload_capacity: usize,
    retained_spans: usize,
    trace_descriptor_capacity: usize,
    trace_oldest_sequence: u64,
    trace_newest_sequence: u64,
    trace_evictions: u64,
    metric_payload_used: usize,
    metric_payload_capacity: usize,
    retained_metric_points: usize,
    metric_point_capacity: usize,
    retained_metric_series: usize,
    metric_series_capacity: usize,
    metric_oldest_sequence: u64,
    metric_newest_sequence: u64,
    metric_evictions: u64,
    resource_data_used: usize,
    resource_data_capacity: usize,
    retained_resources: usize,
    resource_descriptor_capacity: usize,
    resource_evictions: u64,
    resource_rejections: u64,
    scope_data_used: usize,
    scope_data_capacity: usize,
    retained_scopes: usize,
    scope_descriptor_capacity: usize,
    scope_evictions: u64,
    scope_rejections: u64,
    ingestion_used: usize,
    ingestion_capacity: usize,
    ingestion_slots: usize,
    serving_used: usize,
    serving_capacity: usize,
    serving_high_water: usize,
    runtime_used: usize,
    runtime_capacity: usize,
    active_connections: usize,
    connection_capacity: usize,
    accepted_connections: u64,
    accepted_logs: u64,
    accepted_spans: u64,
    accepted_metric_points: u64,
    rejected_logs: u64,
    rejected_spans: u64,
    rejected_metric_points: u64,
    rejected_connections: u64,
    rejected_requests: u64,
};

pub const RenderState = struct {
    part: usize = 0,
    source_index: usize = 0,
};

pub fn render(assets: *templates.Assets, values: Values, state: *RenderState, output: []u8) !struct { length: usize, done: bool } {
    try assets.ensureStatus();
    var length: usize = 0;
    while (state.part < assets.status.parts.len) {
        const part = assets.status.parts[state.part];
        const complete = switch (part) {
            .blob => |blob| html.copyBytes(blob, &state.source_index, output, &length),
            .build_version => html.copyEscaped(values.build_version, &state.source_index, output, &length),
            .zig_version => html.copyEscaped(values.zig_version, &state.source_index, output, &length),
            .uptime_ms => copyDuration(values.uptime_ms, state, output, &length),
            .log_descriptor_fill,
            .log_payload_fill,
            .trace_descriptor_fill,
            .trace_payload_fill,
            .metric_point_fill,
            .metric_series_fill,
            .metric_payload_fill,
            .resource_descriptor_fill,
            .resource_data_fill,
            .scope_descriptor_fill,
            .scope_data_fill,
            .ingestion_fill,
            .serving_fill,
            .runtime_fill,
            => blk: {
                const fill = fillValues(part, values);
                break :blk copyPercentage(fill.used, fill.capacity, state, output, &length);
            },
            else => if (isByteValue(part))
                copyBytesValue(numericValue(part, values), state, output, &length)
            else
                copyDecimal(numericValue(part, values), state, output, &length),
        };
        if (!complete) return .{ .length = length, .done = false };
        state.part += 1;
    }
    return .{ .length = length, .done = true };
}

fn fillValues(part: templates.StatusPart, v: Values) struct { used: u64, capacity: u64 } {
    return switch (part) {
        .log_descriptor_fill => .{ .used = v.retained_logs, .capacity = v.log_descriptor_capacity },
        .log_payload_fill => .{ .used = v.log_payload_used, .capacity = v.log_payload_capacity },
        .trace_descriptor_fill => .{ .used = v.retained_spans, .capacity = v.trace_descriptor_capacity },
        .trace_payload_fill => .{ .used = v.trace_payload_used, .capacity = v.trace_payload_capacity },
        .metric_point_fill => .{ .used = v.retained_metric_points, .capacity = v.metric_point_capacity },
        .metric_series_fill => .{ .used = v.retained_metric_series, .capacity = v.metric_series_capacity },
        .metric_payload_fill => .{ .used = v.metric_payload_used, .capacity = v.metric_payload_capacity },
        .resource_descriptor_fill => .{ .used = v.retained_resources, .capacity = v.resource_descriptor_capacity },
        .resource_data_fill => .{ .used = v.resource_data_used, .capacity = v.resource_data_capacity },
        .scope_descriptor_fill => .{ .used = v.retained_scopes, .capacity = v.scope_descriptor_capacity },
        .scope_data_fill => .{ .used = v.scope_data_used, .capacity = v.scope_data_capacity },
        .ingestion_fill => .{ .used = v.ingestion_used, .capacity = v.ingestion_capacity },
        .serving_fill => .{ .used = v.serving_used, .capacity = v.serving_capacity },
        .runtime_fill => .{ .used = v.runtime_used, .capacity = v.runtime_capacity },
        else => unreachable,
    };
}

fn copyPercentage(used: u64, capacity: u64, state: *RenderState, output: []u8, length: *usize) bool {
    const tenths: u64 = if (capacity == 0) 0 else @intCast(@as(u128, used) * 1000 / capacity);
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    if (tenths % 10 == 0)
        writer.print("{d}%", .{tenths / 10}) catch unreachable
    else
        writer.print("{d}.{d}%", .{ tenths / 10, tenths % 10 }) catch unreachable;
    return html.copyBytes(writer.buffered(), &state.source_index, output, length);
}

fn copyDuration(milliseconds: u64, state: *RenderState, output: []u8, length: *usize) bool {
    var seconds = milliseconds / 1000;
    const days = seconds / (24 * 60 * 60);
    seconds %= 24 * 60 * 60;
    const hours = seconds / (60 * 60);
    seconds %= 60 * 60;
    const minutes = seconds / 60;
    seconds %= 60;
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    if (days != 0)
        writer.print("{d}d {d}h {d}m {d}s", .{ days, hours, minutes, seconds }) catch unreachable
    else if (hours != 0)
        writer.print("{d}h {d}m {d}s", .{ hours, minutes, seconds }) catch unreachable
    else if (minutes != 0)
        writer.print("{d}m {d}s", .{ minutes, seconds }) catch unreachable
    else
        writer.print("{d}s", .{seconds}) catch unreachable;
    return html.copyBytes(writer.buffered(), &state.source_index, output, length);
}

fn isByteValue(part: templates.StatusPart) bool {
    return switch (part) {
        .total_memory_bytes,
        .log_payload_used,
        .log_payload_capacity,
        .trace_payload_used,
        .trace_payload_capacity,
        .metric_payload_used,
        .metric_payload_capacity,
        .resource_data_used,
        .resource_data_capacity,
        .scope_data_used,
        .scope_data_capacity,
        .ingestion_used,
        .ingestion_capacity,
        .serving_used,
        .serving_capacity,
        .serving_high_water,
        .runtime_used,
        .runtime_capacity,
        => true,
        else => false,
    };
}

fn copyBytesValue(value: u64, state: *RenderState, output: []u8, length: *usize) bool {
    var buffer: [64]u8 = undefined;
    return html.copyBytes(html.formatByteSize(@floatFromInt(value), &buffer), &state.source_index, output, length);
}

fn numericValue(part: templates.StatusPart, v: Values) u64 {
    return switch (part) {
        .blob,
        .build_version,
        .zig_version,
        .log_descriptor_fill,
        .log_payload_fill,
        .trace_descriptor_fill,
        .trace_payload_fill,
        .metric_point_fill,
        .metric_series_fill,
        .metric_payload_fill,
        .resource_descriptor_fill,
        .resource_data_fill,
        .scope_descriptor_fill,
        .scope_data_fill,
        .ingestion_fill,
        .serving_fill,
        .runtime_fill,
        => unreachable,
        .uptime_ms => v.uptime_ms,
        .total_memory_bytes => v.total_memory_bytes,
        .log_payload_used => v.log_payload_used,
        .log_payload_capacity => v.log_payload_capacity,
        .retained_logs => v.retained_logs,
        .log_descriptor_capacity => v.log_descriptor_capacity,
        .log_oldest_sequence => v.log_oldest_sequence,
        .log_newest_sequence => v.log_newest_sequence,
        .log_evictions => v.log_evictions,
        .trace_payload_used => v.trace_payload_used,
        .trace_payload_capacity => v.trace_payload_capacity,
        .retained_spans => v.retained_spans,
        .trace_descriptor_capacity => v.trace_descriptor_capacity,
        .trace_oldest_sequence => v.trace_oldest_sequence,
        .trace_newest_sequence => v.trace_newest_sequence,
        .trace_evictions => v.trace_evictions,
        .metric_payload_used => v.metric_payload_used,
        .metric_payload_capacity => v.metric_payload_capacity,
        .retained_metric_points => v.retained_metric_points,
        .metric_point_capacity => v.metric_point_capacity,
        .retained_metric_series => v.retained_metric_series,
        .metric_series_capacity => v.metric_series_capacity,
        .metric_oldest_sequence => v.metric_oldest_sequence,
        .metric_newest_sequence => v.metric_newest_sequence,
        .metric_evictions => v.metric_evictions,
        .resource_data_used => v.resource_data_used,
        .resource_data_capacity => v.resource_data_capacity,
        .retained_resources => v.retained_resources,
        .resource_descriptor_capacity => v.resource_descriptor_capacity,
        .resource_evictions => v.resource_evictions,
        .resource_rejections => v.resource_rejections,
        .scope_data_used => v.scope_data_used,
        .scope_data_capacity => v.scope_data_capacity,
        .retained_scopes => v.retained_scopes,
        .scope_descriptor_capacity => v.scope_descriptor_capacity,
        .scope_evictions => v.scope_evictions,
        .scope_rejections => v.scope_rejections,
        .ingestion_used => v.ingestion_used,
        .ingestion_capacity => v.ingestion_capacity,
        .ingestion_slots => v.ingestion_slots,
        .serving_used => v.serving_used,
        .serving_capacity => v.serving_capacity,
        .serving_high_water => v.serving_high_water,
        .runtime_used => v.runtime_used,
        .runtime_capacity => v.runtime_capacity,
        .active_connections => v.active_connections,
        .connection_capacity => v.connection_capacity,
        .accepted_connections => v.accepted_connections,
        .accepted_logs => v.accepted_logs,
        .accepted_spans => v.accepted_spans,
        .accepted_metric_points => v.accepted_metric_points,
        .rejected_logs => v.rejected_logs,
        .rejected_spans => v.rejected_spans,
        .rejected_metric_points => v.rejected_metric_points,
        .rejected_connections => v.rejected_connections,
        .rejected_requests => v.rejected_requests,
    };
}

fn copyDecimal(value: u64, state: *RenderState, output: []u8, length: *usize) bool {
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("{d}", .{value}) catch unreachable;
    return html.copyBytes(writer.buffered(), &state.source_index, output, length);
}

test "status partial renders typed values across small chunks" {
    var assets = try templates.Assets.init(std.testing.allocator, std.testing.io);
    defer assets.deinit();
    var values: Values = std.mem.zeroes(Values);
    values.build_version = "test-version";
    values.zig_version = "test-zig";
    values.trace_payload_used = 1536;
    values.trace_payload_capacity = 2 * 1024 * 1024;
    values.retained_spans = 7;
    values.trace_evictions = 3;
    values.trace_descriptor_capacity = 10;
    values.resource_data_used = 1536;
    values.resource_data_capacity = 2 * 1024 * 1024;
    values.retained_resources = 3;
    values.resource_descriptor_capacity = 255;
    values.resource_evictions = 2;
    values.scope_data_used = 1024;
    values.scope_data_capacity = 1024 * 1024;
    values.retained_scopes = 4;
    values.scope_descriptor_capacity = 255;
    values.scope_rejections = 1;
    values.uptime_ms = 90_061_000;

    var state: RenderState = .{};
    var complete: [16 * 1024]u8 = undefined;
    var complete_len: usize = 0;
    var chunk: [73]u8 = undefined;
    while (true) {
        const result = try render(&assets, values, &state, &chunk);
        @memcpy(complete[complete_len..][0..result.length], chunk[0..result.length]);
        complete_len += result.length;
        if (result.done) break;
    }
    const rendered = complete[0..complete_len];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "id=\"status-dialog\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "data-status-open") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "1d 1h 1m 1s") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "1.5 KB") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "70%") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">Resources</h3>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ">Scopes</h3>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "2 evictions") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "1 rejected") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Operational memory") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "##") == null);
}
