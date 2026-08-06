const std = @import("std");
const config_mod = @import("config.zig");
const html = @import("ui/html.zig");
const logs = @import("logs.zig");
const memory = @import("memory.zig");
const metrics = @import("metrics.zig");
const server_mod = @import("server.zig");
const scopes = @import("scopes.zig");
const oidc = @import("ui/oidc.zig");
const templates = @import("ui/templates.zig");
const traces = @import("traces.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var config = config_mod.Config.parse(args) catch |err| switch (err) {
        error.HelpRequested => {
            printUsage(init.io);
            return;
        },
        else => {
            std.debug.print("signalpond: invalid configuration: {t}\n", .{err});
            printUsage(init.io);
            return err;
        },
    };
    config.loadEnvironment(init.environ_map) catch |err| {
        std.debug.print("signalpond: invalid configuration: {t}\n", .{err});
        printUsage(init.io);
        return err;
    };

    const layout = try config.memoryLayout();

    // Fixed descriptors, indexes, metric series, and operational pools live
    // here. Variable signal payload bytes use separately owned mappings.
    const heap = try init.gpa.alloc(u8, layout.total);
    defer init.gpa.free(heap);
    @memset(heap, 0);

    var server = try server_mod.Server.init(init.gpa, init.io, config, heap);
    defer server.deinit();

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file: std.Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file.interface;
    try stderr.print(
        "Signalpond 0.1.0-dev\nfixed heap: {d} bytes at 0x{x}\nstorage:    {d} bytes (logs {d}, traces {d}, metrics {d})\nresources:  {d} bytes (2 MiB attributes)\nscopes:     {d} bytes (1 MiB data)\noperational:{d} bytes\notlp/http: {d}.{d}.{d}.{d}:{d}\nui/http:   {d}.{d}.{d}.{d}:{d}\nconnection slots: {d}; ingestion slots: {d}\n",
        .{ heap.len, @intFromPtr(heap.ptr), layout.storage.capacity, config.logs_memory_bytes, config.traces_memory_bytes, config.metrics_memory_bytes, layout.resources.capacity, layout.scopes.capacity, layout.operationalCapacity(), config.otlp_http.host[0], config.otlp_http.host[1], config.otlp_http.host[2], config.otlp_http.host[3], config.otlp_http.port, config.http.host[0], config.http.host[1], config.http.host[2], config.http.host[3], config.http.port, config.max_clients, layout.ingestion_slots },
    );
    if (config.public_url) |public_url| try stderr.print("ui/public: {s}\n", .{public_url});
    try stderr.flush();

    try server.run();
}

fn printUsage(io: std.Io) void {
    var buffer: [2048]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    const writer = &file_writer.interface;
    writer.writeAll(
        "usage: signalpond [options]\n\n" ++
            "  --storage-memory SIZE telemetry storage (default 256MiB; minimum 512KiB)\n" ++
            "  --logs-memory SIZE    explicit log storage; minimum 64KiB; requires all signal sizes\n" ++
            "  --traces-memory SIZE  explicit trace storage; minimum 64KiB; requires all signal sizes\n" ++
            "  --metrics-memory SIZE explicit metric storage; minimum 64KiB; requires all signal sizes\n" ++
            "  --memory SIZE         compatibility alias for --storage-memory\n" ++
            "  --otlp-http IP:PORT   OTLP listener (default 127.0.0.1:4318)\n" ++
            "  --http IP:PORT        UI/API listener (default 127.0.0.1:18888)\n" ++
            "  --max-request SIZE    maximum OTLP request body (default 4MiB)\n" ++
            "  --max-clients N       bounded connection slots (default 64)\n" ++
            "  --max-header SIZE     bytes per HTTP header buffer (default 16KiB)\n" ++
            "  --otlp-auth bearer    require an OTLP bearer token\n" ++
            "  --ui-auth MODE        UI authentication: none or oidc (default none)\n" ++
            "  -h, --help            show this help\n\n" ++
            "Authentication environment:\n" ++
            "  SIGNALPOND_OTLP_AUTH_TOKEN    OTLP bearer token\n" ++
            "  SIGNALPOND_PUBLIC_URL         external UI URL\n" ++
            "  SIGNALPOND_OIDC_AUTHORITY      OIDC issuer URL used for discovery\n" ++
            "  SIGNALPOND_OIDC_CLIENT_ID      OIDC client identifier\n" ++
            "  SIGNALPOND_OIDC_CLIENT_SECRET  optional confidential-client secret\n",
    ) catch return;
    writer.flush() catch {};
}

test {
    _ = config_mod;
    _ = html;
    _ = memory;
    _ = server_mod;
    _ = templates;
    _ = logs;
    _ = traces;
    _ = metrics;
    _ = scopes;
    _ = oidc;
}
