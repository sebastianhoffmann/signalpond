const std = @import("std");
const resources = @import("resources.zig");
const scopes = @import("scopes.zig");

pub const response_bytes_per_client = 12 * 1024;
pub const connection_state_reservation = 256;
pub const pollfd_reservation = 16;
pub const max_inflight_request_slots = 4;
pub const runtime_capacity = 64 * 1024;
const pool_slack = 4096;

pub const Pool = struct {
    offset: usize,
    capacity: usize,
    used: usize = 0,
    high_water: usize = 0,

    pub fn slice(self: Pool, heap: []u8) []u8 {
        return heap[self.offset..][0..self.capacity];
    }
};

pub const StorageBudget = struct {
    logs: usize,
    traces: usize,
    metrics: usize,

    pub fn total(self: StorageBudget) !usize {
        return add(try add(self.logs, self.traces), self.metrics);
    }

    pub fn split(total_bytes: usize) StorageBudget {
        const logs = fraction(total_bytes, 3, 8);
        const traces = total_bytes / 2;
        return .{ .logs = logs, .traces = traces, .metrics = total_bytes - logs - traces };
    }
};

pub const OperationalLimits = struct {
    max_clients: usize,
    max_header_bytes: usize,
    max_request_bytes: usize,
    runtime_bytes: usize = runtime_capacity,
};

pub const Layout = struct {
    /// Bytes allocated from the process allocator for metadata, metrics, and
    /// operational pools. Mirrored log/trace payload mappings are separate.
    total: usize,
    /// Total configured signal storage, including mirrored payload mappings.
    storage: Pool,
    /// Fixed log descriptors. The remainder of the log budget is payload.
    logs: Pool,
    logs_payload_capacity: usize,
    /// Fixed span descriptors and trace index. The remainder is payload.
    traces: Pool,
    traces_payload_capacity: usize,
    /// Fixed metric series, indexes, and point descriptors.
    metrics: Pool,
    metrics_payload_capacity: usize,
    /// Global resource descriptors plus exactly 2 MiB of resource attributes.
    resources: Pool,
    /// Global scope descriptors plus exactly 1 MiB of normalized scope data.
    scopes: Pool,
    ingestion: Pool,
    serving: Pool,
    runtime: Pool,
    ingestion_slots: usize,

    pub fn calculate(budget: StorageBudget, limits: OperationalLimits) !Layout {
        const storage_capacity = try budget.total();
        const ingestion_slots = @min(limits.max_clients, max_inflight_request_slots);

        const page_size = std.heap.pageSize();
        const logs_payload_capacity = std.mem.alignBackward(usize, fraction(budget.logs, 3, 4), page_size);
        const traces_payload_capacity = std.mem.alignBackward(usize, fraction(budget.traces, 3, 4), page_size);
        const metrics_payload_capacity = std.mem.alignBackward(usize, fraction(budget.metrics, 3, 4), page_size);
        if (logs_payload_capacity == 0 or traces_payload_capacity == 0 or metrics_payload_capacity == 0) return error.MemoryBudgetTooSmall;
        const logs_metadata_capacity = budget.logs - logs_payload_capacity;
        const traces_metadata_capacity = budget.traces - traces_payload_capacity;
        const metrics_metadata_capacity = budget.metrics - metrics_payload_capacity;

        var ingestion_capacity: usize = pool_slack;
        ingestion_capacity = try add(ingestion_capacity, try mul(ingestion_slots, @sizeOf(?usize)));
        ingestion_capacity = try add(ingestion_capacity, try mul(ingestion_slots, try mul(limits.max_request_bytes, 2)));

        var per_client: usize = connection_state_reservation;
        per_client = try add(per_client, limits.max_header_bytes);
        per_client = try add(per_client, response_bytes_per_client);
        per_client = try add(per_client, pollfd_reservation);
        var serving_capacity = try add(pool_slack, try mul(limits.max_clients, per_client));
        serving_capacity = try add(serving_capacity, 3 * pollfd_reservation);

        const heap_storage_capacity = try add(try add(logs_metadata_capacity, traces_metadata_capacity), metrics_metadata_capacity);
        const resource_capacity = resources.memoryCapacity();
        const scope_capacity = scopes.memoryCapacity();
        const global_capacity = try add(resource_capacity, scope_capacity);
        const operational_capacity = try add(try add(ingestion_capacity, serving_capacity), limits.runtime_bytes);
        const total = try add(heap_storage_capacity, try add(global_capacity, operational_capacity));

        const logs_offset: usize = 0;
        const traces_offset = try add(logs_offset, logs_metadata_capacity);
        const metrics_offset = try add(traces_offset, traces_metadata_capacity);
        const resources_offset = try add(metrics_offset, metrics_metadata_capacity);
        const scopes_offset = try add(resources_offset, resource_capacity);
        const ingestion_offset = try add(scopes_offset, scope_capacity);
        const serving_offset = try add(ingestion_offset, ingestion_capacity);
        const runtime_offset = try add(serving_offset, serving_capacity);

        return .{
            .total = total,
            .storage = .{ .offset = 0, .capacity = storage_capacity },
            .logs = .{ .offset = logs_offset, .capacity = logs_metadata_capacity },
            .logs_payload_capacity = logs_payload_capacity,
            .traces = .{ .offset = traces_offset, .capacity = traces_metadata_capacity },
            .traces_payload_capacity = traces_payload_capacity,
            .metrics = .{ .offset = metrics_offset, .capacity = metrics_metadata_capacity },
            .metrics_payload_capacity = metrics_payload_capacity,
            .resources = .{ .offset = resources_offset, .capacity = resource_capacity },
            .scopes = .{ .offset = scopes_offset, .capacity = scope_capacity },
            .ingestion = .{ .offset = ingestion_offset, .capacity = ingestion_capacity },
            .serving = .{ .offset = serving_offset, .capacity = serving_capacity },
            .runtime = .{ .offset = runtime_offset, .capacity = limits.runtime_bytes },
            .ingestion_slots = ingestion_slots,
        };
    }

    pub fn operationalCapacity(self: Layout) usize {
        return self.ingestion.capacity + self.serving.capacity + self.runtime.capacity;
    }

    pub fn totalMemoryCapacity(self: Layout) usize {
        return self.storage.capacity + self.resources.capacity + self.scopes.capacity + self.operationalCapacity();
    }
};

fn fraction(total: usize, numerator: usize, denominator: usize) usize {
    return total / denominator * numerator + total % denominator * numerator / denominator;
}

fn mul(a: usize, b: usize) !usize {
    return std.math.mul(usize, a, b) catch error.MemorySizeOverflow;
}

fn add(a: usize, b: usize) !usize {
    return std.math.add(usize, a, b) catch error.MemorySizeOverflow;
}

test "layout adds derived operational memory to signal storage" {
    const budget = StorageBudget.split(256 * 1024 * 1024);
    const layout = try Layout.calculate(budget, .{
        .max_clients = 64,
        .max_header_bytes = 16 * 1024,
        .max_request_bytes = 4 * 1024 * 1024,
    });
    try std.testing.expectEqual(@as(usize, 256 * 1024 * 1024), layout.storage.capacity);
    try std.testing.expectEqual(layout.total, layout.runtime.offset + layout.runtime.capacity);
    try std.testing.expectEqual(@as(usize, 72 * 1024 * 1024), layout.logs_payload_capacity);
    try std.testing.expectEqual(@as(usize, 96 * 1024 * 1024), layout.traces_payload_capacity);
    try std.testing.expectEqual(@as(usize, 24 * 1024 * 1024), layout.metrics_payload_capacity);
    try std.testing.expectEqual(budget.logs, layout.logs.capacity + layout.logs_payload_capacity);
    try std.testing.expectEqual(budget.traces, layout.traces.capacity + layout.traces_payload_capacity);
    try std.testing.expectEqual(budget.metrics, layout.metrics.capacity + layout.metrics_payload_capacity);
    try std.testing.expectEqual(resources.memoryCapacity(), layout.resources.capacity);
    try std.testing.expectEqual(scopes.memoryCapacity(), layout.scopes.capacity);
    try std.testing.expect(layout.resources.capacity > resources.attribute_capacity);
    try std.testing.expectEqual(@as(usize, 256 * 1024 * 1024) + layout.resources.capacity + layout.scopes.capacity + layout.operationalCapacity(), layout.totalMemoryCapacity());
    try std.testing.expect(layout.total < layout.totalMemoryCapacity());
    try std.testing.expectEqual(@as(usize, 4), layout.ingestion_slots);
    try std.testing.expectEqual(pool_slack + 4 * @sizeOf(?usize) + 4 * 2 * 4 * 1024 * 1024, layout.ingestion.capacity);
    try std.testing.expect(layout.operationalCapacity() > 16 * 1024 * 1024);
}

test "storage split assigns three eighths, one half, and one eighth" {
    const budget = StorageBudget.split(256 * 1024 * 1024);
    try std.testing.expectEqual(@as(usize, 96 * 1024 * 1024), budget.logs);
    try std.testing.expectEqual(@as(usize, 128 * 1024 * 1024), budget.traces);
    try std.testing.expectEqual(@as(usize, 32 * 1024 * 1024), budget.metrics);
}
