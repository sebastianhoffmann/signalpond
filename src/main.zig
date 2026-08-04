const std = @import("std");
const config_mod = @import("config.zig");
const memory = @import("memory.zig");
const server_mod = @import("server.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const config = config_mod.Config.parse(args) catch |err| switch (err) {
        error.HelpRequested => {
            printUsage(init.io);
            return;
        },
        else => {
            std.debug.print("monit: invalid configuration: {t}\n", .{err});
            printUsage(init.io);
            return err;
        },
    };

    const layout = try config.memoryLayout();

    // This is the only application allocation after argument parsing. It is
    // the requested retention storage plus operational memory derived from
    // the configured request and connection limits.
    const heap = try init.gpa.alloc(u8, layout.total);
    defer init.gpa.free(heap);
    @memset(heap, 0);

    var server = try server_mod.Server.init(init.io, config, heap);
    defer server.deinit();

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file: std.Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file.interface;
    try stderr.print(
        "Monit 0.1.0-dev\nfixed heap: {d} bytes at 0x{x}\nstorage:    {d} bytes (logs {d}, traces {d}, metrics {d})\noperational:{d} bytes\notlp/http: {d}.{d}.{d}.{d}:{d}\nui/http:   {d}.{d}.{d}.{d}:{d}\nconnection slots: {d}; ingestion slots: {d}\n",
        .{ heap.len, @intFromPtr(heap.ptr), layout.storage.capacity, layout.logs.capacity, layout.traces.capacity, layout.metrics.capacity, layout.operationalCapacity(), config.otlp_http.host[0], config.otlp_http.host[1], config.otlp_http.host[2], config.otlp_http.host[3], config.otlp_http.port, config.http.host[0], config.http.host[1], config.http.host[2], config.http.host[3], config.http.port, config.max_clients, layout.ingestion_slots },
    );
    try stderr.flush();

    try server.run();
    std.debug.print("Monit: shutdown complete\n", .{});
}

fn printUsage(io: std.Io) void {
    var buffer: [2048]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    const writer = &file_writer.interface;
    writer.writeAll(
        "usage: monit [options]\n\n" ++
            "  --storage-memory SIZE configurable telemetry storage (default 256MiB)\n" ++
            "  --logs-memory SIZE    explicit log storage; requires all signal sizes\n" ++
            "  --traces-memory SIZE  explicit trace storage; requires all signal sizes\n" ++
            "  --metrics-memory SIZE explicit metric storage; requires all signal sizes\n" ++
            "  --memory SIZE         compatibility alias for --storage-memory\n" ++
            "  --otlp-http IP:PORT   OTLP listener (default 0.0.0.0:4318)\n" ++
            "  --http IP:PORT        UI/API listener (default 127.0.0.1:18888)\n" ++
            "  --max-request SIZE    maximum OTLP request body (default 4MiB)\n" ++
            "  --max-clients N       bounded connection slots (default 64)\n" ++
            "  --max-header SIZE     bytes per HTTP header buffer (default 16KiB)\n" ++
            "  -h, --help            show this help\n",
    ) catch return;
    writer.flush() catch {};
}

test {
    _ = config_mod;
    _ = memory;
    _ = server_mod;
}
