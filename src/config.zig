const std = @import("std");
const memory = @import("memory.zig");

pub const minimum_storage_bytes = 512 * 1024;
pub const minimum_signal_storage_bytes = 64 * 1024;
pub const oidc_scratch_bytes = 4 * 1024 * 1024;

pub const UiAuth = enum {
    none,
    oidc,
};

pub const OtlpAuth = enum {
    none,
    bearer,
};

pub const Listener = struct {
    host: [4]u8,
    port: u16,

    pub fn parse(text: []const u8) !Listener {
        const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.InvalidListener;
        const host_text = text[0..colon];
        const port_text = text[colon + 1 ..];
        if (host_text.len == 0 or port_text.len == 0) return error.InvalidListener;
        return .{
            .host = try parseIpv4(host_text),
            .port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidListener,
        };
    }

    pub fn format(self: Listener, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}.{d}.{d}.{d}:{d}", .{ self.host[0], self.host[1], self.host[2], self.host[3], self.port });
    }
};

pub const Config = struct {
    storage_memory_bytes: usize = 256 * 1024 * 1024,
    logs_memory_bytes: usize = 96 * 1024 * 1024,
    traces_memory_bytes: usize = 128 * 1024 * 1024,
    metrics_memory_bytes: usize = 32 * 1024 * 1024,
    otlp_http: Listener = .{ .host = .{ 127, 0, 0, 1 }, .port = 4318 },
    http: Listener = .{ .host = .{ 127, 0, 0, 1 }, .port = 18888 },
    max_request_bytes: usize = 4 * 1024 * 1024,
    max_clients: usize = 64,
    max_header_bytes: usize = 16 * 1024,
    otlp_auth: OtlpAuth = .none,
    otlp_auth_token: ?[]const u8 = null,
    ui_auth: UiAuth = .none,
    public_url: ?[]const u8 = null,
    oidc_authority: ?[]const u8 = null,
    oidc_client_id: ?[]const u8 = null,
    oidc_client_secret: ?[]const u8 = null,

    pub fn parse(args: []const []const u8) !Config {
        var result: Config = .{};
        var total_storage_seen = false;
        var signal_storage_mask: u3 = 0;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return error.HelpRequested;
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            const value = args[i];
            if (std.mem.eql(u8, arg, "--storage-memory") or std.mem.eql(u8, arg, "--memory")) {
                result.storage_memory_bytes = try parseByteSize(value);
                total_storage_seen = true;
            } else if (std.mem.eql(u8, arg, "--logs-memory")) {
                result.logs_memory_bytes = try parseByteSize(value);
                signal_storage_mask |= 0b001;
            } else if (std.mem.eql(u8, arg, "--traces-memory")) {
                result.traces_memory_bytes = try parseByteSize(value);
                signal_storage_mask |= 0b010;
            } else if (std.mem.eql(u8, arg, "--metrics-memory")) {
                result.metrics_memory_bytes = try parseByteSize(value);
                signal_storage_mask |= 0b100;
            } else if (std.mem.eql(u8, arg, "--otlp-http")) {
                result.otlp_http = try Listener.parse(value);
            } else if (std.mem.eql(u8, arg, "--http")) {
                result.http = try Listener.parse(value);
            } else if (std.mem.eql(u8, arg, "--max-request")) {
                result.max_request_bytes = try parseByteSize(value);
            } else if (std.mem.eql(u8, arg, "--max-clients")) {
                result.max_clients = std.fmt.parseInt(usize, value, 10) catch return error.InvalidValue;
            } else if (std.mem.eql(u8, arg, "--max-header")) {
                result.max_header_bytes = try parseByteSize(value);
            } else if (std.mem.eql(u8, arg, "--otlp-auth")) {
                if (!std.mem.eql(u8, value, "bearer")) return error.InvalidOtlpAuth;
                result.otlp_auth = .bearer;
            } else if (std.mem.eql(u8, arg, "--ui-auth")) {
                result.ui_auth = std.meta.stringToEnum(UiAuth, value) orelse return error.InvalidUiAuth;
            } else return error.UnknownOption;
        }
        if (signal_storage_mask != 0) {
            if (total_storage_seen) return error.ConflictingStorageSettings;
            if (signal_storage_mask != 0b111) return error.IncompleteSignalStorageSettings;
            result.storage_memory_bytes = result.storageBudget().total() catch return error.MemorySizeOverflow;
        } else if (total_storage_seen) {
            const split = memory.StorageBudget.split(result.storage_memory_bytes);
            result.logs_memory_bytes = split.logs;
            result.traces_memory_bytes = split.traces;
            result.metrics_memory_bytes = split.metrics;
        }
        try result.validate();
        return result;
    }

    pub fn validate(self: Config) !void {
        if (self.storage_memory_bytes < minimum_storage_bytes) return error.StorageBudgetTooSmall;
        if (self.logs_memory_bytes < minimum_signal_storage_bytes or self.traces_memory_bytes < minimum_signal_storage_bytes or self.metrics_memory_bytes < minimum_signal_storage_bytes) return error.SignalStorageBudgetTooSmall;
        if ((self.storageBudget().total() catch return error.MemorySizeOverflow) != self.storage_memory_bytes) return error.InvalidStorageSplit;
        if (self.max_clients == 0 or self.max_clients > 4096) return error.InvalidClientLimit;
        if (self.max_header_bytes < 1024 or self.max_header_bytes > 64 * 1024) return error.InvalidHeaderLimit;
        if (self.max_request_bytes < self.max_header_bytes) return error.InvalidRequestLimit;
        _ = self.memoryLayout() catch return error.MemorySizeOverflow;
        if (self.http.port == self.otlp_http.port and std.mem.eql(u8, &self.http.host, &self.otlp_http.host)) return error.ListenerConflict;
    }

    pub fn loadEnvironment(self: *Config, environ: *const std.process.Environ.Map) !void {
        self.public_url = environ.get("SIGNALPOND_PUBLIC_URL");
        if (self.otlp_auth == .bearer) {
            self.otlp_auth_token = environ.get("SIGNALPOND_OTLP_AUTH_TOKEN") orelse return error.MissingOtlpAuthToken;
            if (self.otlp_auth_token.?.len == 0) return error.MissingOtlpAuthToken;
        }
        if (self.ui_auth == .oidc) {
            if (self.public_url == null) return error.MissingPublicUrl;
            self.oidc_authority = environ.get("SIGNALPOND_OIDC_AUTHORITY") orelse return error.MissingOidcAuthority;
            self.oidc_client_id = environ.get("SIGNALPOND_OIDC_CLIENT_ID") orelse return error.MissingOidcClientId;
            if (self.public_url.?.len == 0) return error.MissingPublicUrl;
            if (self.oidc_authority.?.len == 0) return error.MissingOidcAuthority;
            if (self.oidc_client_id.?.len == 0) return error.MissingOidcClientId;
            const secret = environ.get("SIGNALPOND_OIDC_CLIENT_SECRET");
            self.oidc_client_secret = if (secret != null and secret.?.len != 0) secret else null;
        }
    }

    pub fn storageBudget(self: Config) memory.StorageBudget {
        return .{ .logs = self.logs_memory_bytes, .traces = self.traces_memory_bytes, .metrics = self.metrics_memory_bytes };
    }

    pub fn memoryLayout(self: Config) !memory.Layout {
        return memory.Layout.calculate(self.storageBudget(), .{
            .max_clients = self.max_clients,
            .max_header_bytes = self.max_header_bytes,
            .max_request_bytes = self.max_request_bytes,
            .runtime_bytes = memory.runtime_capacity + @as(usize, if (self.ui_auth == .oidc) oidc_scratch_bytes else 0),
        });
    }
};

pub fn parseByteSize(text: []const u8) !usize {
    const suffixes = [_]struct { suffix: []const u8, factor: usize }{
        .{ .suffix = "GiB", .factor = 1024 * 1024 * 1024 },
        .{ .suffix = "MiB", .factor = 1024 * 1024 },
        .{ .suffix = "KiB", .factor = 1024 },
        .{ .suffix = "GB", .factor = 1000 * 1000 * 1000 },
        .{ .suffix = "MB", .factor = 1000 * 1000 },
        .{ .suffix = "KB", .factor = 1000 },
        .{ .suffix = "B", .factor = 1 },
    };
    for (suffixes) |entry| {
        if (std.mem.endsWith(u8, text, entry.suffix)) {
            const digits = text[0 .. text.len - entry.suffix.len];
            const value = std.fmt.parseInt(usize, digits, 10) catch return error.InvalidByteSize;
            return std.math.mul(usize, value, entry.factor) catch return error.InvalidByteSize;
        }
    }
    return std.fmt.parseInt(usize, text, 10) catch error.InvalidByteSize;
}

fn parseIpv4(text: []const u8) ![4]u8 {
    var result: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&result) |*octet| {
        const part = parts.next() orelse return error.InvalidListener;
        octet.* = std.fmt.parseInt(u8, part, 10) catch return error.InvalidListener;
    }
    if (parts.next() != null) return error.InvalidListener;
    return result;
}

test "byte sizes and listeners" {
    try std.testing.expectEqual(@as(usize, 256 * 1024 * 1024), try parseByteSize("256MiB"));
    try std.testing.expectEqual(@as(u16, 4318), (try Listener.parse("0.0.0.0:4318")).port);
    try std.testing.expectError(error.InvalidListener, Listener.parse("localhost:80"));
}

test "listeners default to localhost" {
    const config: Config = .{};
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, config.http.host);
    try std.testing.expectEqual(@as(u16, 18888), config.http.port);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, config.otlp_http.host);
    try std.testing.expectEqual(@as(u16, 4318), config.otlp_http.port);
}

test "public URL is loaded independently of UI authentication" {
    var config: Config = .{};
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("SIGNALPOND_PUBLIC_URL", "http://localhost:18888");
    try config.loadEnvironment(&environ);
    try std.testing.expectEqualStrings("http://localhost:18888", config.public_url.?);
}

test "storage memory is split while operational memory is added" {
    const args = [_][]const u8{ "signalpond", "--storage-memory", "160MiB", "--max-request", "1MiB" };
    const config = try Config.parse(&args);
    try std.testing.expectEqual(@as(usize, 60 * 1024 * 1024), config.logs_memory_bytes);
    try std.testing.expectEqual(@as(usize, 80 * 1024 * 1024), config.traces_memory_bytes);
    try std.testing.expectEqual(@as(usize, 20 * 1024 * 1024), config.metrics_memory_bytes);
    const layout = try config.memoryLayout();
    try std.testing.expect(layout.totalMemoryCapacity() > config.storage_memory_bytes);
    try std.testing.expect(layout.total < layout.totalMemoryCapacity());
}

test "signal storage may be configured explicitly" {
    const args = [_][]const u8{ "signalpond", "--logs-memory", "48MiB", "--traces-memory", "96MiB", "--metrics-memory", "16MiB" };
    const config = try Config.parse(&args);
    try std.testing.expectEqual(@as(usize, 160 * 1024 * 1024), config.storage_memory_bytes);
}

test "aggregate and per-signal storage settings do not mix" {
    const args = [_][]const u8{ "signalpond", "--storage-memory", "64MiB", "--logs-memory", "16MiB", "--traces-memory", "32MiB", "--metrics-memory", "16MiB" };
    try std.testing.expectError(error.ConflictingStorageSettings, Config.parse(&args));
}

test "legacy memory alias configures storage" {
    const args = [_][]const u8{ "signalpond", "--memory", "128MiB" };
    const config = try Config.parse(&args);
    try std.testing.expectEqual(@as(usize, 128 * 1024 * 1024), config.storage_memory_bytes);
}

test "partial per-signal storage configuration is rejected" {
    const args = [_][]const u8{ "signalpond", "--logs-memory", "16MiB" };
    try std.testing.expectError(error.IncompleteSignalStorageSettings, Config.parse(&args));
}

test "512 KiB storage initializes a usable default split" {
    const args = [_][]const u8{ "signalpond", "--storage-memory", "512KiB" };
    const config = try Config.parse(&args);
    try std.testing.expectEqual(@as(usize, 192 * 1024), config.logs_memory_bytes);
    try std.testing.expectEqual(@as(usize, 256 * 1024), config.traces_memory_bytes);
    try std.testing.expectEqual(@as(usize, 64 * 1024), config.metrics_memory_bytes);
    const layout = try config.memoryLayout();
    try std.testing.expect(layout.logs.capacity != 0 and layout.logs_payload_capacity != 0);
    try std.testing.expect(layout.traces.capacity != 0 and layout.traces_payload_capacity != 0);
    try std.testing.expect(layout.metrics.capacity != 0 and layout.metrics_payload_capacity != 0);

    const heap = try std.testing.allocator.alloc(u8, layout.total);
    defer std.testing.allocator.free(heap);
    var logs = try @import("logs.zig").Store.init(layout.logs.slice(heap), layout.logs_payload_capacity);
    defer logs.deinit();
    var traces = try @import("traces.zig").Store.init(layout.traces.slice(heap), layout.traces_payload_capacity);
    defer traces.deinit();
    var metrics = try @import("metrics.zig").Store.init(layout.metrics.slice(heap), layout.metrics_payload_capacity);
    defer metrics.deinit();
}

test "storage below 512 KiB is rejected" {
    const args = [_][]const u8{ "signalpond", "--storage-memory", "511KiB" };
    try std.testing.expectError(error.StorageBudgetTooSmall, Config.parse(&args));
}

test "each explicit signal store has a practical minimum" {
    const args = [_][]const u8{ "signalpond", "--logs-memory", "385KiB", "--traces-memory", "64KiB", "--metrics-memory", "63KiB" };
    try std.testing.expectError(error.SignalStorageBudgetTooSmall, Config.parse(&args));
}

test "OIDC requires its startup configuration" {
    const args = [_][]const u8{ "signalpond", "--ui-auth", "oidc" };
    var config = try Config.parse(&args);
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try std.testing.expectError(error.MissingPublicUrl, config.loadEnvironment(&environ));
    try environ.put("SIGNALPOND_PUBLIC_URL", "https://signalpond.example");
    try environ.put("SIGNALPOND_OIDC_AUTHORITY", "https://id.example");
    try environ.put("SIGNALPOND_OIDC_CLIENT_ID", "signalpond");
    try environ.put("SIGNALPOND_OIDC_CLIENT_SECRET", "secret");
    try config.loadEnvironment(&environ);
    try std.testing.expectEqual(UiAuth.oidc, config.ui_auth);
    try std.testing.expectEqualStrings("secret", config.oidc_client_secret.?);
}

test "OTLP bearer authentication requires its startup token" {
    const args = [_][]const u8{ "signalpond", "--otlp-auth", "bearer" };
    var config = try Config.parse(&args);
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try std.testing.expectError(error.MissingOtlpAuthToken, config.loadEnvironment(&environ));
    try environ.put("SIGNALPOND_OTLP_AUTH_TOKEN", "");
    try std.testing.expectError(error.MissingOtlpAuthToken, config.loadEnvironment(&environ));
    try environ.put("SIGNALPOND_OTLP_AUTH_TOKEN", "secret-token");
    try config.loadEnvironment(&environ);
    try std.testing.expectEqual(OtlpAuth.bearer, config.otlp_auth);
    try std.testing.expectEqualStrings("secret-token", config.otlp_auth_token.?);
}

test "OTLP authentication does not need an explicit none mode" {
    const args = [_][]const u8{ "signalpond", "--otlp-auth", "none" };
    try std.testing.expectError(error.InvalidOtlpAuth, Config.parse(&args));
}
