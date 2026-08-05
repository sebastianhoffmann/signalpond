const std = @import("std");
const config_mod = @import("../config.zig");

const base64url = std.base64.url_safe_no_pad;
const base64 = std.base64.standard;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Sha256 = std.crypto.hash.sha2.Sha256;
const callback_path = "/auth/oidc/callback";
const reauthenticate_path = "/auth/oidc/reauthenticate";
const flow_cookie_name = "signalpond_oidc_flow";
const session_cookie_name = "signalpond_session";
const refresh_cookie_name = "signalpond_oidc_refresh";
const flow_lifetime_seconds: i64 = 5 * 60;
const session_lifetime_seconds: i64 = 8 * 60 * 60;
const max_http_response_bytes = 64 * 1024;
const max_url_bytes = 4096;
const max_original_target_bytes = 1024;
const max_cookie_path_bytes = 1024;
const max_cookie_value_bytes = 4096;
const max_refresh_token_bytes = 2048;
const max_cookie_headers_bytes = 6 * 1024;
const max_client_secret_bytes = 1024;
const max_jwks = 8;

const Text = struct {
    bytes: [max_url_bytes]u8 = undefined,
    len: usize = 0,

    fn set(self: *Text, value: []const u8) !void {
        if (value.len == 0 or value.len > self.bytes.len) return error.InvalidOidcText;
        if (std.mem.indexOfAny(u8, value, "\r\n") != null) return error.InvalidOidcText;
        @memcpy(self.bytes[0..value.len], value);
        self.len = value.len;
    }

    fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};

const Key = struct {
    kid: [128]u8 = undefined,
    kid_len: usize = 0,
    material: union(enum) {
        rsa: struct {
            modulus: [512]u8,
            modulus_len: usize,
            exponent: [4]u8,
            exponent_len: usize,
        },
        es256: [65]u8,
    },

    fn kidSlice(self: *const Key) []const u8 {
        return self.kid[0..self.kid_len];
    }
};

const Active = struct {
    io: std.Io,
    scratch: []u8,
    public_url: Text = .{},
    authority: Text = .{},
    client_id: Text = .{},
    client_secret: [max_client_secret_bytes]u8 = undefined,
    client_secret_len: usize = 0,
    secure_cookies: bool = false,
    authorization_endpoint: Text = .{},
    token_endpoint: Text = .{},
    jwks_uri: Text = .{},
    callback_url: Text = .{},
    cookie_path: Text = .{},
    callback_cookie_path: Text = .{},
    cookie_key: [Aead.key_length]u8 = undefined,
    keys: [max_jwks]Key = undefined,
    key_count: usize = 0,
    response: [max_http_response_bytes]u8 = undefined,
    token: [max_http_response_bytes]u8 = undefined,
    cookie_headers: [max_cookie_headers_bytes]u8 = undefined,
};

const State = union(enum) {
    none,
    oidc: Active,
};

var state: State = .none;
var request_offline_access = true;

pub const PreparedResponse = struct {
    head_len: usize,
    total_len: usize,
};

pub const Decision = union(enum) {
    allow: []const u8,
    respond: PreparedResponse,
};

pub fn init(io: std.Io, config: config_mod.Config, scratch: []u8) !void {
    state = .none;
    request_offline_access = true;
    if (config.ui_auth == .none) return;

    var active: Active = .{
        .io = io,
        .scratch = scratch,
    };
    if (scratch.len != config_mod.oidc_scratch_bytes) return error.InvalidOidcScratch;

    try setBaseUrl(&active.public_url, config.public_url.?, true);
    try setBaseUrl(&active.authority, config.oidc_authority.?, false);
    try active.client_id.set(config.oidc_client_id.?);
    active.secure_cookies = std.mem.startsWith(u8, active.public_url.slice(), "https://");
    try setCallbackAndCookiePath(&active);
    try setClientSecret(&active, config.oidc_client_secret);
    try io.randomSecure(&active.cookie_key);
    try discover(&active);
    try refreshKeys(&active);

    state = .{ .oidc = active };
}

pub fn deinit() void {
    state = .none;
}

pub fn authenticate(target: []const u8, cookie_header: ?[]const u8, output: []u8) !Decision {
    const active = switch (state) {
        .none => return .{ .allow = &.{} },
        .oidc => |*value| value,
    };

    if (std.mem.eql(u8, targetPath(target), active.callback_cookie_path.slice())) {
        return .{ .respond = handleCallback(active, target, cookie_header, output) catch |err|
            prepareError(output, "400 Bad Request", @errorName(err), active) };
    }

    const session_cookie = if (cookie_header) |header| findCookie(header, session_cookie_name) else null;
    const authenticated = if (session_cookie) |cookie| validSession(active, cookie) else false;

    if (std.mem.eql(u8, targetPath(target), reauthenticate_path)) {
        if (authenticated) return .{ .respond = prepareReauthenticated(output, &.{}) };
    } else if (authenticated) return .{ .allow = &.{} };

    if (cookie_header) |header| {
        if (findCookie(header, refresh_cookie_name)) |cookie| {
            const refresh = refreshSession(active, cookie) catch |err| switch (err) {
                error.InvalidRefreshCookie, error.RefreshTokenRejected => {
                    const clear_headers = try prepareClearAuthHeaders(active);
                    if (isPartialTarget(target)) return .{ .respond = prepareUnauthorized(output, clear_headers) };
                    return .{ .respond = try prepareChallenge(active, target, output, clear_headers) };
                },
                else => return err,
            };
            if (std.mem.eql(u8, targetPath(target), reauthenticate_path)) {
                return .{ .respond = prepareReauthenticated(output, refresh) };
            }
            return .{ .allow = refresh };
        }
    }

    const clear_headers = if (session_cookie != null) try prepareClearAuthHeaders(active) else &.{};
    if (std.mem.eql(u8, targetPath(target), reauthenticate_path)) {
        return .{ .respond = try prepareChallenge(active, reauthenticate_path, output, clear_headers) };
    }
    if (isPartialTarget(target)) return .{ .respond = prepareUnauthorized(output, clear_headers) };

    return .{ .respond = try prepareChallenge(active, target, output, clear_headers) };
}

fn isPartialTarget(target: []const u8) bool {
    const path = targetPath(target);
    return std.mem.startsWith(u8, path, "/partials/");
}

fn prepareUnauthorized(output: []u8, extra_headers: []const u8) PreparedResponse {
    var writer: std.Io.Writer = .fixed(output);
    writer.print("HTTP/1.1 401 Unauthorized\r\n{s}Content-Length: 0\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n", .{extra_headers}) catch return .{ .head_len = 0, .total_len = 0 };
    return .{ .head_len = writer.end, .total_len = writer.end };
}

fn prepareReauthenticated(output: []u8, extra_headers: []const u8) PreparedResponse {
    const body = "<!doctype html><meta charset=utf-8><title>Signed in</title><script>if(window.opener)window.opener.postMessage('signalpond:oidc-reauthenticated',window.location.origin);if(typeof BroadcastChannel==='function'){const c=new BroadcastChannel('signalpond-oidc');c.postMessage('reauthenticated');c.close()}window.close()</script>Signed in. You can close this window.\n";
    var writer: std.Io.Writer = .fixed(output);
    writer.print("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Security-Policy: default-src 'none'; script-src 'unsafe-inline'\r\nReferrer-Policy: no-referrer\r\n{s}Content-Length: {d}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n{s}", .{ extra_headers, body.len, body }) catch return .{ .head_len = 0, .total_len = 0 };
    const head_len = std.mem.indexOf(u8, writer.buffered(), "\r\n\r\n").? + 4;
    return .{ .head_len = head_len, .total_len = writer.end };
}

fn setBaseUrl(destination: *Text, input: []const u8, trim_trailing_slash: bool) !void {
    const uri = std.Uri.parse(input) catch return error.InvalidOidcUrl;
    if ((!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) or uri.host == null or uri.query != null or uri.fragment != null) return error.InvalidOidcUrl;
    const normalized = if (trim_trailing_slash and input.len > 0 and input[input.len - 1] == '/') input[0 .. input.len - 1] else input;
    try destination.set(normalized);
}

fn setCallbackAndCookiePath(active: *Active) !void {
    var writer: std.Io.Writer = .fixed(&active.callback_url.bytes);
    try writer.print("{s}{s}", .{ active.public_url.slice(), callback_path });
    active.callback_url.len = writer.end;

    const uri = try std.Uri.parse(active.public_url.slice());
    var path_buffer: [max_url_bytes]u8 = undefined;
    const path = try uri.path.toRaw(&path_buffer);
    if (path.len > max_cookie_path_bytes) return error.InvalidOidcUrl;
    for (path) |byte| {
        if (byte == ';' or byte < 0x20 or byte == 0x7f) return error.InvalidOidcUrl;
    }
    if (path.len == 0 or std.mem.eql(u8, path, "/")) {
        try active.cookie_path.set("/");
    } else {
        try active.cookie_path.set(path);
    }
    var callback_cookie_writer: std.Io.Writer = .fixed(&active.callback_cookie_path.bytes);
    if (std.mem.eql(u8, active.cookie_path.slice(), "/")) {
        try callback_cookie_writer.writeAll(callback_path);
    } else {
        try callback_cookie_writer.print("{s}{s}", .{ active.cookie_path.slice(), callback_path });
    }
    active.callback_cookie_path.len = callback_cookie_writer.end;
}

fn setClientSecret(active: *Active, value: ?[]const u8) !void {
    const secret = value orelse return;
    if (secret.len == 0 or secret.len > active.client_secret.len) return error.InvalidOidcClientSecret;
    @memcpy(active.client_secret[0..secret.len], secret);
    active.client_secret_len = secret.len;
}

const Discovery = struct {
    issuer: []const u8,
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    jwks_uri: []const u8,
};

fn discover(active: *Active) !void {
    var url_buffer: [max_url_bytes]u8 = undefined;
    const separator: []const u8 = if (std.mem.endsWith(u8, active.authority.slice(), "/")) "" else "/";
    const url = try std.fmt.bufPrint(&url_buffer, "{s}{s}.well-known/openid-configuration", .{ active.authority.slice(), separator });
    const response = try fetch(active, url, null, .{});
    var fba = std.heap.FixedBufferAllocator.init(active.scratch);
    const document = try std.json.parseFromSliceLeaky(Discovery, fba.allocator(), response, .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, document.issuer, active.authority.slice())) return error.OidcIssuerMismatch;
    try validateEndpoint(document.authorization_endpoint);
    try validateEndpoint(document.token_endpoint);
    try validateEndpoint(document.jwks_uri);
    try active.authorization_endpoint.set(document.authorization_endpoint);
    try active.token_endpoint.set(document.token_endpoint);
    try active.jwks_uri.set(document.jwks_uri);
}

fn validateEndpoint(value: []const u8) !void {
    const uri = std.Uri.parse(value) catch return error.InvalidOidcEndpoint;
    if ((!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) or uri.host == null or uri.fragment != null) return error.InvalidOidcEndpoint;
    if (std.mem.indexOfAny(u8, value, "\r\n") != null) return error.InvalidOidcEndpoint;
}

const Jwks = struct { keys: []const Jwk };
const Jwk = struct {
    kid: ?[]const u8 = null,
    kty: []const u8,
    use: ?[]const u8 = null,
    alg: ?[]const u8 = null,
    n: ?[]const u8 = null,
    e: ?[]const u8 = null,
    crv: ?[]const u8 = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
};

fn refreshKeys(active: *Active) !void {
    const response = try fetch(active, active.jwks_uri.slice(), null, .{});
    var fba = std.heap.FixedBufferAllocator.init(active.scratch);
    const document = try std.json.parseFromSliceLeaky(Jwks, fba.allocator(), response, .{ .ignore_unknown_fields = true });
    active.key_count = 0;
    for (document.keys) |jwk| {
        if (active.key_count == active.keys.len) break;
        if (jwk.use) |usage| if (!std.mem.eql(u8, usage, "sig")) continue;
        var key: Key = undefined;
        const kid = jwk.kid orelse "";
        if (kid.len > key.kid.len) continue;
        @memcpy(key.kid[0..kid.len], kid);
        key.kid_len = kid.len;

        if (std.mem.eql(u8, jwk.kty, "RSA") and (jwk.alg == null or std.mem.eql(u8, jwk.alg.?, "RS256"))) {
            const n = jwk.n orelse continue;
            const e = jwk.e orelse continue;
            var rsa: @TypeOf(key.material.rsa) = undefined;
            rsa.modulus_len = decodeBase64Url(&rsa.modulus, n) catch continue;
            rsa.exponent_len = decodeBase64Url(&rsa.exponent, e) catch continue;
            if (rsa.modulus_len != 128 and rsa.modulus_len != 256 and rsa.modulus_len != 384 and rsa.modulus_len != 512) continue;
            if (rsa.exponent_len == 0 or rsa.exponent_len > 4) continue;
            key.material = .{ .rsa = rsa };
        } else if (std.mem.eql(u8, jwk.kty, "EC") and (jwk.alg == null or std.mem.eql(u8, jwk.alg.?, "ES256")) and jwk.crv != null and std.mem.eql(u8, jwk.crv.?, "P-256")) {
            const x = jwk.x orelse continue;
            const y = jwk.y orelse continue;
            var sec1: [65]u8 = undefined;
            sec1[0] = 4;
            if ((decodeBase64Url(sec1[1..33], x) catch continue) != 32) continue;
            if ((decodeBase64Url(sec1[33..65], y) catch continue) != 32) continue;
            key.material = .{ .es256 = sec1 };
        } else continue;

        active.keys[active.key_count] = key;
        active.key_count += 1;
    }
    if (active.key_count == 0) return error.NoSupportedOidcSigningKeys;
}

const HttpResponse = struct {
    status: std.http.Status,
    body: []const u8,
};

fn fetchResponse(active: *Active, url: []const u8, payload: ?[]const u8, headers: std.http.Client.Request.Headers) !HttpResponse {
    var fba = std.heap.FixedBufferAllocator.init(active.scratch);
    var client: std.http.Client = .{ .allocator = fba.allocator(), .io = active.io };
    defer client.deinit();
    var writer: std.Io.Writer = .fixed(&active.response);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = if (payload == null) .GET else .POST,
        .payload = payload,
        .headers = headers,
        .response_writer = &writer,
        .redirect_behavior = .not_allowed,
        .keep_alive = false,
    });
    return .{ .status = result.status, .body = writer.buffered() };
}

fn fetch(active: *Active, url: []const u8, payload: ?[]const u8, headers: std.http.Client.Request.Headers) ![]const u8 {
    const response = try fetchResponse(active, url, payload, headers);
    if (response.status != .ok) return error.OidcHttpFailure;
    return response.body;
}

fn prepareChallenge(active: *Active, target: []const u8, output: []u8, extra_headers: []const u8) !PreparedResponse {
    if (!validReturnTarget(target)) return error.InvalidReturnTarget;

    var verifier_raw: [32]u8 = undefined;
    var state_raw: [32]u8 = undefined;
    var nonce_raw: [32]u8 = undefined;
    try active.io.randomSecure(&verifier_raw);
    try active.io.randomSecure(&state_raw);
    try active.io.randomSecure(&nonce_raw);

    var verifier_text: [base64url.Encoder.calcSize(32)]u8 = undefined;
    _ = base64url.Encoder.encode(&verifier_text, &verifier_raw);
    var challenge_hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&verifier_text, &challenge_hash, .{});
    var challenge_text: [base64url.Encoder.calcSize(challenge_hash.len)]u8 = undefined;
    _ = base64url.Encoder.encode(&challenge_text, &challenge_hash);
    var state_text: [base64url.Encoder.calcSize(state_raw.len)]u8 = undefined;
    _ = base64url.Encoder.encode(&state_text, &state_raw);
    var nonce_text: [base64url.Encoder.calcSize(nonce_raw.len)]u8 = undefined;
    _ = base64url.Encoder.encode(&nonce_text, &nonce_raw);

    var flow_plain: [1 + 8 + 32 + 32 + 32 + 2 + max_original_target_bytes]u8 = undefined;
    flow_plain[0] = 1;
    std.mem.writeInt(u64, flow_plain[1..9], @bitCast(nowSeconds(active) + flow_lifetime_seconds), .big);
    @memcpy(flow_plain[9..41], &state_raw);
    @memcpy(flow_plain[41..73], &verifier_raw);
    @memcpy(flow_plain[73..105], &nonce_raw);
    std.mem.writeInt(u16, flow_plain[105..107], @intCast(target.len), .big);
    @memcpy(flow_plain[107..][0..target.len], target);
    const flow = flow_plain[0 .. 107 + target.len];

    var cookie_value: [max_cookie_value_bytes]u8 = undefined;
    const sealed_cookie = try seal(active, flow_cookie_name, flow, &cookie_value);

    var location_buffer: [max_url_bytes * 2]u8 = undefined;
    var location_writer: std.Io.Writer = .fixed(&location_buffer);
    try location_writer.print("{s}?response_type=code&scope={s}&client_id=", .{
        active.authorization_endpoint.slice(),
        if (request_offline_access) "openid%20offline_access" else "openid",
    });
    try writeUrlEncoded(&location_writer, active.client_id.slice());
    try location_writer.writeAll("&redirect_uri=");
    try writeUrlEncoded(&location_writer, active.callback_url.slice());
    try location_writer.writeAll("&code_challenge=");
    try writeUrlEncoded(&location_writer, &challenge_text);
    try location_writer.writeAll("&code_challenge_method=S256&state=");
    try writeUrlEncoded(&location_writer, &state_text);
    try location_writer.writeAll("&nonce=");
    try writeUrlEncoded(&location_writer, &nonce_text);

    var writer: std.Io.Writer = .fixed(output);
    try writer.print("HTTP/1.1 302 Found\r\nLocation: {s}\r\nSet-Cookie: {s}={s}; Path={s}{s}; HttpOnly; SameSite=Lax; Max-Age={d}\r\n{s}Content-Length: 0\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n", .{
        location_writer.buffered(),
        flow_cookie_name,
        sealed_cookie,
        callbackCookiePath(active),
        if (active.secure_cookies) "; Secure" else "",
        flow_lifetime_seconds,
        extra_headers,
    });
    return .{ .head_len = writer.end, .total_len = writer.end };
}

const Flow = struct {
    state_value: [32]u8,
    verifier: [32]u8,
    nonce: [32]u8,
    target: []const u8,
};

fn handleCallback(active: *Active, target: []const u8, cookie_header: ?[]const u8, output: []u8) !PreparedResponse {
    const cookie = findCookie(cookie_header orelse return error.MissingOidcFlowCookie, flow_cookie_name) orelse return error.MissingOidcFlowCookie;
    var flow_plain: [1 + 8 + 32 + 32 + 32 + 2 + max_original_target_bytes]u8 = undefined;
    const opened = try open(active, flow_cookie_name, cookie, &flow_plain);
    const flow = try parseFlow(active, opened);

    var returned_state_buffer: [128]u8 = undefined;
    const query = queryPart(target) orelse return error.MissingOidcQuery;
    const returned_state_text = try queryValue(query, "state", &returned_state_buffer) orelse return error.MissingOidcState;
    var returned_state: [32]u8 = undefined;
    if (try decodeBase64Url(&returned_state, returned_state_text) != returned_state.len) return error.InvalidOidcState;
    if (!std.crypto.timing_safe.eql([32]u8, returned_state, flow.state_value)) return error.InvalidOidcState;

    var error_buffer: [128]u8 = undefined;
    if (try queryValue(query, "error", &error_buffer)) |authorization_error| {
        if (request_offline_access and std.mem.eql(u8, authorization_error, "invalid_scope")) {
            request_offline_access = false;
            return prepareChallenge(active, flow.target, output, &.{});
        }
        return error.OidcAuthorizationFailed;
    }

    var code_buffer: [2048]u8 = undefined;
    const code = try queryValue(query, "code", &code_buffer) orelse return error.MissingAuthorizationCode;

    var verifier_text: [base64url.Encoder.calcSize(32)]u8 = undefined;
    _ = base64url.Encoder.encode(&verifier_text, &flow.verifier);
    var form_buffer: [max_url_bytes]u8 = undefined;
    var form: std.Io.Writer = .fixed(&form_buffer);
    try form.writeAll("grant_type=authorization_code&code=");
    try writeUrlEncoded(&form, code);
    try form.writeAll("&redirect_uri=");
    try writeUrlEncoded(&form, active.callback_url.slice());
    try form.writeAll("&code_verifier=");
    try writeUrlEncoded(&form, &verifier_text);
    if (active.client_secret_len == 0) {
        try form.writeAll("&client_id=");
        try writeUrlEncoded(&form, active.client_id.slice());
    }

    var headers: std.http.Client.Request.Headers = .{};
    headers.content_type = .{ .override = "application/x-www-form-urlencoded" };
    var authorization_buffer: [3072]u8 = undefined;
    try setClientAuthorization(active, &headers, &authorization_buffer);

    const token_response = try fetch(active, active.token_endpoint.slice(), form.buffered(), headers);
    const TokenResponse = struct {
        access_token: []const u8,
        id_token: []const u8,
        expires_in: u64,
        refresh_token: ?[]const u8 = null,
    };
    var fba = std.heap.FixedBufferAllocator.init(active.scratch);
    const document = try std.json.parseFromSliceLeaky(TokenResponse, fba.allocator(), token_response, .{ .ignore_unknown_fields = true });
    if (document.access_token.len == 0) return error.InvalidAccessToken;
    if (document.id_token.len == 0 or document.id_token.len > active.token.len) return error.InvalidIdToken;
    @memcpy(active.token[0..document.id_token.len], document.id_token);
    const id_token = active.token[0..document.id_token.len];
    var refresh_token_buffer: [max_refresh_token_bytes]u8 = undefined;
    const refresh_token: ?[]const u8 = if (document.refresh_token) |value| value: {
        if (value.len == 0 or value.len > refresh_token_buffer.len) return error.InvalidRefreshToken;
        @memcpy(refresh_token_buffer[0..value.len], value);
        break :value refresh_token_buffer[0..value.len];
    } else null;

    var nonce_text: [base64url.Encoder.calcSize(32)]u8 = undefined;
    _ = base64url.Encoder.encode(&nonce_text, &flow.nonce);
    try validateIdToken(active, id_token, &nonce_text);
    if (document.expires_in == 0) return error.InvalidTokenLifetime;
    const session_lifetime: i64 = @intCast(@min(document.expires_in, @as(u64, @intCast(session_lifetime_seconds))));
    const session_expiry = std.math.add(i64, nowSeconds(active), session_lifetime) catch return error.InvalidTokenLifetime;

    var session_plain: [1 + 8 + 16]u8 = undefined;
    session_plain[0] = 1;
    std.mem.writeInt(u64, session_plain[1..9], @bitCast(session_expiry), .big);
    try active.io.randomSecure(session_plain[9..25]);
    var session_cookie_value: [max_cookie_value_bytes]u8 = undefined;
    const session_cookie = try seal(active, session_cookie_name, &session_plain, &session_cookie_value);

    var refresh_cookie_value: [max_cookie_value_bytes]u8 = undefined;
    const refresh_cookie: ?[]const u8 = if (refresh_token) |value| value: {
        var refresh_plain: [1 + max_refresh_token_bytes]u8 = undefined;
        refresh_plain[0] = 1;
        @memcpy(refresh_plain[1..][0..value.len], value);
        break :value try seal(active, refresh_cookie_name, refresh_plain[0 .. 1 + value.len], &refresh_cookie_value);
    } else null;

    var writer: std.Io.Writer = .fixed(output);
    try writer.print("HTTP/1.1 302 Found\r\nLocation: {s}\r\nSet-Cookie: {s}=; Path={s}{s}; HttpOnly; SameSite=Lax; Max-Age=0\r\nSet-Cookie: {s}={s}; Path={s}{s}; HttpOnly; SameSite=Lax; Max-Age={d}\r\n", .{
        flow.target,
        flow_cookie_name,
        callbackCookiePath(active),
        if (active.secure_cookies) "; Secure" else "",
        session_cookie_name,
        session_cookie,
        active.cookie_path.slice(),
        if (active.secure_cookies) "; Secure" else "",
        session_expiry - nowSeconds(active),
    });
    if (refresh_cookie) |value| {
        try writer.print("Set-Cookie: {s}={s}; Path={s}{s}; HttpOnly; SameSite=Lax\r\n", .{
            refresh_cookie_name,
            value,
            active.cookie_path.slice(),
            if (active.secure_cookies) "; Secure" else "",
        });
    } else {
        try writer.print("Set-Cookie: {s}=; Path={s}{s}; HttpOnly; SameSite=Lax; Max-Age=0\r\n", .{
            refresh_cookie_name,
            active.cookie_path.slice(),
            if (active.secure_cookies) "; Secure" else "",
        });
    }
    try writer.writeAll("Content-Length: 0\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n");
    return .{ .head_len = writer.end, .total_len = writer.end };
}

fn setClientAuthorization(active: *const Active, headers: *std.http.Client.Request.Headers, authorization_buffer: []u8) !void {
    if (active.client_secret_len == 0) return;
    var credentials_buffer: [max_url_bytes]u8 = undefined;
    var credentials_writer: std.Io.Writer = .fixed(&credentials_buffer);
    try writeUrlEncoded(&credentials_writer, active.client_id.slice());
    try credentials_writer.writeByte(':');
    try writeUrlEncoded(&credentials_writer, active.client_secret[0..active.client_secret_len]);
    const credentials = credentials_writer.buffered();
    const encoded_len = base64.Encoder.calcSize(credentials.len);
    if (6 + encoded_len > authorization_buffer.len) return error.OidcClientCredentialsTooLong;
    @memcpy(authorization_buffer[0..6], "Basic ");
    _ = base64.Encoder.encode(authorization_buffer[6 .. 6 + encoded_len], credentials);
    headers.authorization = .{ .override = authorization_buffer[0 .. 6 + encoded_len] };
}

fn parseFlow(active: *Active, plain: []const u8) !Flow {
    if (plain.len < 107 or plain[0] != 1) return error.InvalidOidcFlowCookie;
    const expiry: i64 = @bitCast(std.mem.readInt(u64, plain[1..9], .big));
    if (expiry < nowSeconds(active)) return error.ExpiredOidcFlow;
    const target_len = std.mem.readInt(u16, plain[105..107], .big);
    if (target_len == 0 or target_len > max_original_target_bytes or plain.len != 107 + target_len) return error.InvalidOidcFlowCookie;
    const target = plain[107..];
    if (!validReturnTarget(target)) return error.InvalidReturnTarget;
    return .{
        .state_value = plain[9..41].*,
        .verifier = plain[41..73].*,
        .nonce = plain[73..105].*,
        .target = target,
    };
}

fn validSession(active: *Active, cookie: []const u8) bool {
    var plain: [64]u8 = undefined;
    const opened = open(active, session_cookie_name, cookie, &plain) catch return false;
    if (opened.len != 25 or opened[0] != 1) return false;
    const expiry: i64 = @bitCast(std.mem.readInt(u64, opened[1..9], .big));
    return expiry >= nowSeconds(active);
}

fn refreshSession(active: *Active, cookie: []const u8) ![]const u8 {
    var refresh_plain: [1 + max_refresh_token_bytes]u8 = undefined;
    const opened = open(active, refresh_cookie_name, cookie, &refresh_plain) catch return error.InvalidRefreshCookie;
    if (opened.len <= 1 or opened[0] != 1) return error.InvalidRefreshCookie;
    const refresh_token = opened[1..];

    var form_buffer: [max_refresh_token_bytes * 3 + 512]u8 = undefined;
    var form: std.Io.Writer = .fixed(&form_buffer);
    try form.writeAll("grant_type=refresh_token&refresh_token=");
    try writeUrlEncoded(&form, refresh_token);
    if (active.client_secret_len == 0) {
        try form.writeAll("&client_id=");
        try writeUrlEncoded(&form, active.client_id.slice());
    }

    var headers: std.http.Client.Request.Headers = .{};
    headers.content_type = .{ .override = "application/x-www-form-urlencoded" };
    var authorization_buffer: [3072]u8 = undefined;
    try setClientAuthorization(active, &headers, &authorization_buffer);

    const response = try fetchResponse(active, active.token_endpoint.slice(), form.buffered(), headers);
    if (response.status != .ok) {
        if (response.status == .bad_request and refreshTokenWasRejected(active, response.body)) return error.RefreshTokenRejected;
        return error.OidcHttpFailure;
    }

    const TokenResponse = struct {
        access_token: []const u8,
        expires_in: u64,
        id_token: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
    };
    var fba = std.heap.FixedBufferAllocator.init(active.scratch);
    const document = try std.json.parseFromSliceLeaky(TokenResponse, fba.allocator(), response.body, .{ .ignore_unknown_fields = true });
    if (document.access_token.len == 0) return error.InvalidAccessToken;
    if (document.expires_in == 0) return error.InvalidTokenLifetime;

    var replacement_buffer: [max_refresh_token_bytes]u8 = undefined;
    const replacement: ?[]const u8 = if (document.refresh_token) |value| value: {
        if (value.len == 0 or value.len > replacement_buffer.len) return error.InvalidRefreshToken;
        @memcpy(replacement_buffer[0..value.len], value);
        break :value replacement_buffer[0..value.len];
    } else null;

    if (document.id_token) |value| {
        if (value.len == 0 or value.len > active.token.len) return error.InvalidIdToken;
        @memcpy(active.token[0..value.len], value);
        try validateIdToken(active, active.token[0..value.len], null);
    }

    const session_lifetime: i64 = @intCast(@min(document.expires_in, @as(u64, @intCast(session_lifetime_seconds))));
    const session_expiry = std.math.add(i64, nowSeconds(active), session_lifetime) catch return error.InvalidTokenLifetime;
    var session_plain: [1 + 8 + 16]u8 = undefined;
    session_plain[0] = 1;
    std.mem.writeInt(u64, session_plain[1..9], @bitCast(session_expiry), .big);
    try active.io.randomSecure(session_plain[9..25]);
    var session_cookie_value: [max_cookie_value_bytes]u8 = undefined;
    const session_cookie = try seal(active, session_cookie_name, &session_plain, &session_cookie_value);

    var writer: std.Io.Writer = .fixed(&active.cookie_headers);
    try writer.print("Set-Cookie: {s}={s}; Path={s}{s}; HttpOnly; SameSite=Lax; Max-Age={d}\r\n", .{
        session_cookie_name,
        session_cookie,
        active.cookie_path.slice(),
        if (active.secure_cookies) "; Secure" else "",
        session_expiry - nowSeconds(active),
    });
    if (replacement) |value| {
        var refresh_cookie_value: [max_cookie_value_bytes]u8 = undefined;
        var replacement_plain: [1 + max_refresh_token_bytes]u8 = undefined;
        replacement_plain[0] = 1;
        @memcpy(replacement_plain[1..][0..value.len], value);
        const replacement_cookie = try seal(active, refresh_cookie_name, replacement_plain[0 .. 1 + value.len], &refresh_cookie_value);
        try writer.print("Set-Cookie: {s}={s}; Path={s}{s}; HttpOnly; SameSite=Lax\r\n", .{
            refresh_cookie_name,
            replacement_cookie,
            active.cookie_path.slice(),
            if (active.secure_cookies) "; Secure" else "",
        });
    }
    return writer.buffered();
}

fn refreshTokenWasRejected(active: *Active, body: []const u8) bool {
    const ErrorResponse = struct { @"error": []const u8 };
    var fba = std.heap.FixedBufferAllocator.init(active.scratch);
    const document = std.json.parseFromSliceLeaky(ErrorResponse, fba.allocator(), body, .{ .ignore_unknown_fields = true }) catch return false;
    return std.mem.eql(u8, document.@"error", "invalid_grant");
}

fn prepareClearAuthHeaders(active: *Active) ![]const u8 {
    var writer: std.Io.Writer = .fixed(&active.cookie_headers);
    try writer.print("Set-Cookie: {s}=; Path={s}{s}; HttpOnly; SameSite=Lax; Max-Age=0\r\nSet-Cookie: {s}=; Path={s}{s}; HttpOnly; SameSite=Lax; Max-Age=0\r\n", .{
        session_cookie_name,
        active.cookie_path.slice(),
        if (active.secure_cookies) "; Secure" else "",
        refresh_cookie_name,
        active.cookie_path.slice(),
        if (active.secure_cookies) "; Secure" else "",
    });
    return writer.buffered();
}

const JwtHeader = struct {
    alg: []const u8,
    kid: ?[]const u8 = null,
};

fn validateIdToken(active: *Active, token: []const u8, expected_nonce: ?[]const u8) !void {
    const first_dot = std.mem.indexOfScalar(u8, token, '.') orelse return error.InvalidIdToken;
    const second_dot = std.mem.indexOfScalarPos(u8, token, first_dot + 1, '.') orelse return error.InvalidIdToken;
    if (std.mem.indexOfScalarPos(u8, token, second_dot + 1, '.') != null) return error.InvalidIdToken;
    const header_part = token[0..first_dot];
    const payload_part = token[first_dot + 1 .. second_dot];
    const signature_part = token[second_dot + 1 ..];
    var header_buffer: [2048]u8 = undefined;
    const header_len = try decodeBase64Url(&header_buffer, header_part);
    var fba = std.heap.FixedBufferAllocator.init(active.scratch);
    const header = try std.json.parseFromSliceLeaky(JwtHeader, fba.allocator(), header_buffer[0..header_len], .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, header.alg, "RS256") and !std.mem.eql(u8, header.alg, "ES256")) return error.UnsupportedIdTokenAlgorithm;

    verifySignature(active, header.alg, header.kid, token[0..second_dot], signature_part) catch |err| switch (err) {
        error.SigningKeyNotFound => {
            try refreshKeys(active);
            try verifySignature(active, header.alg, header.kid, token[0..second_dot], signature_part);
        },
        else => return err,
    };

    var payload_buffer: [16 * 1024]u8 = undefined;
    const payload_len = try decodeBase64Url(&payload_buffer, payload_part);
    fba = std.heap.FixedBufferAllocator.init(active.scratch);
    const claims = try std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), payload_buffer[0..payload_len], .{});
    const object = switch (claims) {
        .object => |value| value,
        else => return error.InvalidIdTokenClaims,
    };
    const issuer = jsonString(object.get("iss") orelse return error.InvalidIdTokenClaims) orelse return error.InvalidIdTokenClaims;
    if (!std.mem.eql(u8, issuer, active.authority.slice())) return error.OidcIssuerMismatch;
    if (!audienceContains(object.get("aud") orelse return error.InvalidIdTokenClaims, active.client_id.slice())) return error.InvalidIdTokenAudience;
    if (object.get("aud").? == .array and object.get("aud").?.array.items.len > 1) {
        const azp = jsonString(object.get("azp") orelse return error.InvalidIdTokenClaims) orelse return error.InvalidIdTokenClaims;
        if (!std.mem.eql(u8, azp, active.client_id.slice())) return error.InvalidIdTokenAudience;
    }
    const expiry = jsonInteger(object.get("exp") orelse return error.InvalidIdTokenClaims) orelse return error.InvalidIdTokenClaims;
    if (expiry <= nowSeconds(active)) return error.ExpiredIdToken;
    const issued = jsonInteger(object.get("iat") orelse return error.InvalidIdTokenClaims) orelse return error.InvalidIdTokenClaims;
    if (issued > nowSeconds(active) + 60) return error.InvalidIdTokenClaims;
    if (object.get("nbf")) |not_before_value| {
        const not_before = jsonInteger(not_before_value) orelse return error.InvalidIdTokenClaims;
        if (not_before > nowSeconds(active) + 60) return error.InvalidIdTokenClaims;
    }
    if (expected_nonce) |expected| {
        const nonce = jsonString(object.get("nonce") orelse return error.InvalidIdTokenClaims) orelse return error.InvalidIdTokenClaims;
        if (!std.mem.eql(u8, nonce, expected)) return error.InvalidIdTokenNonce;
    }
    const subject = jsonString(object.get("sub") orelse return error.InvalidIdTokenClaims) orelse return error.InvalidIdTokenClaims;
    if (subject.len == 0) return error.InvalidIdTokenClaims;
}

fn verifySignature(active: *Active, alg: []const u8, kid: ?[]const u8, signed: []const u8, encoded_signature: []const u8) !void {
    const key = findKey(active, alg, kid) orelse return error.SigningKeyNotFound;
    var signature: [512]u8 = undefined;
    const signature_len = try decodeBase64Url(&signature, encoded_signature);
    switch (key.material) {
        .rsa => |rsa| {
            if (!std.mem.eql(u8, alg, "RS256") or signature_len != rsa.modulus_len) return error.InvalidIdTokenSignature;
            const public_key = std.crypto.Certificate.rsa.PublicKey.fromBytes(rsa.exponent[0..rsa.exponent_len], rsa.modulus[0..rsa.modulus_len]) catch return error.InvalidIdTokenSignature;
            switch (rsa.modulus_len) {
                inline 128, 256, 384, 512 => |length| std.crypto.Certificate.rsa.PKCS1v1_5Signature.verify(length, signature[0..length].*, signed, public_key, Sha256) catch return error.InvalidIdTokenSignature,
                else => return error.InvalidIdTokenSignature,
            }
        },
        .es256 => |sec1| {
            if (!std.mem.eql(u8, alg, "ES256") or signature_len != 64) return error.InvalidIdTokenSignature;
            const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
            const public_key = Ecdsa.PublicKey.fromSec1(&sec1) catch return error.InvalidIdTokenSignature;
            const sig = Ecdsa.Signature.fromBytes(signature[0..64].*);
            sig.verify(signed, public_key) catch return error.InvalidIdTokenSignature;
        },
    }
}

fn findKey(active: *const Active, alg: []const u8, kid: ?[]const u8) ?*const Key {
    var match: ?*const Key = null;
    for (active.keys[0..active.key_count]) |*key| {
        const compatible = switch (key.material) {
            .rsa => std.mem.eql(u8, alg, "RS256"),
            .es256 => std.mem.eql(u8, alg, "ES256"),
        };
        if (!compatible) continue;
        if (kid) |wanted| {
            if (std.mem.eql(u8, wanted, key.kidSlice())) return key;
        } else if (match == null) {
            match = key;
        } else return null;
    }
    return match;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn jsonInteger(value: std.json.Value) ?i64 {
    return switch (value) {
        .integer => |number| number,
        else => null,
    };
}

fn audienceContains(value: std.json.Value, client_id: []const u8) bool {
    return switch (value) {
        .string => |audience| std.mem.eql(u8, audience, client_id),
        .array => |audiences| for (audiences.items) |audience| {
            if (jsonString(audience)) |text| if (std.mem.eql(u8, text, client_id)) break true;
        } else false,
        else => false,
    };
}

fn seal(active: *Active, name: []const u8, plaintext: []const u8, destination: []u8) ![]const u8 {
    var raw: [max_cookie_value_bytes]u8 = undefined;
    const raw_len = Aead.nonce_length + plaintext.len + Aead.tag_length;
    if (raw_len > raw.len) return error.CookieTooLarge;
    var nonce: [Aead.nonce_length]u8 = undefined;
    try active.io.randomSecure(&nonce);
    @memcpy(raw[0..Aead.nonce_length], &nonce);
    var tag: [Aead.tag_length]u8 = undefined;
    Aead.encrypt(raw[Aead.nonce_length .. Aead.nonce_length + plaintext.len], &tag, plaintext, name, nonce, active.cookie_key);
    @memcpy(raw[Aead.nonce_length + plaintext.len .. raw_len], &tag);
    const encoded_len = base64url.Encoder.calcSize(raw_len);
    if (encoded_len > destination.len) return error.CookieTooLarge;
    return base64url.Encoder.encode(destination[0..encoded_len], raw[0..raw_len]);
}

fn open(active: *Active, name: []const u8, encoded: []const u8, destination: []u8) ![]const u8 {
    var raw: [max_cookie_value_bytes]u8 = undefined;
    const raw_len = try decodeBase64Url(&raw, encoded);
    if (raw_len < Aead.nonce_length + Aead.tag_length) return error.InvalidCookie;
    const ciphertext_len = raw_len - Aead.nonce_length - Aead.tag_length;
    if (ciphertext_len > destination.len) return error.InvalidCookie;
    const nonce = raw[0..Aead.nonce_length].*;
    const tag = raw[raw_len - Aead.tag_length ..][0..Aead.tag_length].*;
    try Aead.decrypt(destination[0..ciphertext_len], raw[Aead.nonce_length .. raw_len - Aead.tag_length], tag, name, nonce, active.cookie_key);
    return destination[0..ciphertext_len];
}

fn decodeBase64Url(destination: []u8, encoded: []const u8) !usize {
    const length = try base64url.Decoder.calcSizeForSlice(encoded);
    if (length > destination.len) return error.DecodedValueTooLarge;
    try base64url.Decoder.decode(destination[0..length], encoded);
    return length;
}

fn findCookie(header: []const u8, name: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, header, ';');
    while (parts.next()) |part| {
        const item = std.mem.trim(u8, part, " \t");
        const equals = std.mem.indexOfScalar(u8, item, '=') orelse continue;
        if (std.mem.eql(u8, item[0..equals], name)) return item[equals + 1 ..];
    }
    return null;
}

fn targetPath(target: []const u8) []const u8 {
    const question = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    return target[0..question];
}

fn validReturnTarget(target: []const u8) bool {
    if (target.len == 0 or target.len > max_original_target_bytes or target[0] != '/') return false;
    if (target.len > 1 and target[1] == '/') return false;
    for (target) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

fn queryPart(target: []const u8) ?[]const u8 {
    const question = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    return target[question + 1 ..];
}

fn queryValue(query: []const u8, name: []const u8, destination: []u8) !?[]const u8 {
    var fields = std.mem.splitScalar(u8, query, '&');
    while (fields.next()) |field| {
        const equals = std.mem.indexOfScalar(u8, field, '=') orelse continue;
        if (!std.mem.eql(u8, field[0..equals], name)) continue;
        const encoded = field[equals + 1 ..];
        if (encoded.len > destination.len) return error.QueryValueTooLarge;
        @memcpy(destination[0..encoded.len], encoded);
        for (destination[0..encoded.len]) |*byte| {
            if (byte.* == '+') byte.* = ' ';
        }
        return std.Uri.percentDecodeInPlace(destination[0..encoded.len]);
    }
    return null;
}

fn writeUrlEncoded(writer: *std.Io.Writer, value: []const u8) !void {
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~') {
            try writer.writeByte(byte);
        } else try writer.print("%{X:0>2}", .{byte});
    }
}

fn callbackCookiePath(active: *const Active) []const u8 {
    return active.callback_cookie_path.slice();
}

fn nowSeconds(active: *const Active) i64 {
    return std.Io.Timestamp.now(active.io, .real).toSeconds();
}

fn prepareError(output: []u8, status: []const u8, message: []const u8, active: *const Active) PreparedResponse {
    var writer: std.Io.Writer = .fixed(output);
    writer.print("HTTP/1.1 {s}\r\nContent-Type: text/plain; charset=utf-8\r\nSet-Cookie: {s}=; Path={s}{s}; HttpOnly; SameSite=Lax; Max-Age=0\r\nContent-Length: {d}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n{s}\n", .{
        status,
        flow_cookie_name,
        active.callback_cookie_path.slice(),
        if (active.secure_cookies) "; Secure" else "",
        message.len + 1,
        message,
    }) catch return .{ .head_len = 0, .total_len = 0 };
    const marker = std.mem.indexOf(u8, writer.buffered(), "\r\n\r\n").? + 4;
    return .{ .head_len = marker, .total_len = writer.end };
}

test "sealed cookies authenticate their contents" {
    var active: Active = undefined;
    active.io = std.testing.io;
    active.cookie_key = @splat(7);
    const message = "state and verifier";
    var encoded: [max_cookie_value_bytes]u8 = undefined;
    const cookie = try seal(&active, flow_cookie_name, message, &encoded);
    var opened_buffer: [128]u8 = undefined;
    const opened = try open(&active, flow_cookie_name, cookie, &opened_buffer);
    try std.testing.expectEqualStrings(message, opened);
    encoded[0] = if (encoded[0] == 'A') 'B' else 'A';
    try std.testing.expectError(error.AuthenticationFailed, open(&active, flow_cookie_name, cookie, &opened_buffer));
}

test "cookie and query parsing is bounded" {
    try std.testing.expectEqualStrings("two", findCookie("one=1; session=two; three=3", "session").?);
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("a value", (try queryValue("code=a%20value&state=x", "code", &buffer)).?);
    try std.testing.expect(validReturnTarget("/traces?service=api"));
    try std.testing.expect(!validReturnTarget("//outside.example"));
    try std.testing.expect(isPartialTarget("/partials/traces?after=1"));
    try std.testing.expect(!isPartialTarget("/traces"));
}

test "partial requests isolate reauthentication" {
    var active: Active = undefined;
    active.io = std.testing.io;
    active.secure_cookies = false;
    active.cookie_key = @splat(3);
    try active.authorization_endpoint.set("https://identity.example/authorize");
    try active.client_id.set("signalpond");
    try active.callback_url.set("https://signalpond.example/auth/oidc/callback");
    try active.callback_cookie_path.set(callback_path);
    try active.cookie_path.set("/");
    state = .{ .oidc = active };
    defer state = .none;
    request_offline_access = true;
    defer request_offline_access = true;

    var output: [4096]u8 = undefined;
    const partial = try authenticate("/partials/traces?after=1", null, &output);
    const partial_response = switch (partial) {
        .respond => |response| response,
        .allow => return error.TestExpectedEqual,
    };
    try std.testing.expect(std.mem.startsWith(u8, output[0..partial_response.total_len], "HTTP/1.1 401 Unauthorized\r\n"));

    const challenge = try authenticate(reauthenticate_path, null, &output);
    const challenge_response = switch (challenge) {
        .respond => |response| response,
        .allow => return error.TestExpectedEqual,
    };
    try std.testing.expect(std.mem.startsWith(u8, output[0..challenge_response.total_len], "HTTP/1.1 302 Found\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, output[0..challenge_response.total_len], "scope=openid%20offline_access") != null);

    var session_plain: [25]u8 = @splat(0);
    session_plain[0] = 1;
    var encoded: [max_cookie_value_bytes]u8 = undefined;
    var header_buffer: [max_cookie_value_bytes + 32]u8 = undefined;

    std.mem.writeInt(u64, session_plain[1..9], @bitCast(nowSeconds(&state.oidc) - 1), .big);
    const expired_cookie = try seal(&state.oidc, session_cookie_name, &session_plain, &encoded);
    const expired_header = try std.fmt.bufPrint(&header_buffer, "{s}={s}", .{ session_cookie_name, expired_cookie });
    const expired = try authenticate("/partials/traces?after=1", expired_header, &output);
    const expired_response = switch (expired) {
        .respond => |response| response,
        .allow => return error.TestExpectedEqual,
    };
    try std.testing.expect(std.mem.indexOf(u8, output[0..expired_response.total_len], "Set-Cookie: signalpond_session=;") != null);
    try std.testing.expect(std.mem.indexOf(u8, output[0..expired_response.total_len], "Set-Cookie: signalpond_oidc_refresh=;") != null);

    std.mem.writeInt(u64, session_plain[1..9], @bitCast(nowSeconds(&state.oidc) + 60), .big);
    const cookie = try seal(&state.oidc, session_cookie_name, &session_plain, &encoded);
    const header = try std.fmt.bufPrint(&header_buffer, "{s}={s}", .{ session_cookie_name, cookie });
    const completed = try authenticate(reauthenticate_path, header, &output);
    const completed_response = switch (completed) {
        .respond => |response| response,
        .allow => return error.TestExpectedEqual,
    };
    try std.testing.expect(std.mem.startsWith(u8, output[0..completed_response.total_len], "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, output[0..completed_response.total_len], "signalpond:oidc-reauthenticated") != null);
}

test "refresh token rejection recognizes invalid_grant only" {
    var scratch: [4096]u8 = undefined;
    var active: Active = undefined;
    active.scratch = &scratch;
    try std.testing.expect(refreshTokenWasRejected(&active, "{\"error\":\"invalid_grant\"}"));
    try std.testing.expect(!refreshTokenWasRejected(&active, "{\"error\":\"invalid_client\"}"));
    try std.testing.expect(!refreshTokenWasRejected(&active, "not json"));
}

test "ES256 ID tokens validate issuer audience expiry and nonce" {
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const key_pair = try Ecdsa.KeyPair.generateDeterministic(@splat(9));
    var scratch: [128 * 1024]u8 = undefined;
    var active: Active = undefined;
    active.io = std.testing.io;
    active.scratch = &scratch;
    try active.authority.set("https://identity.example");
    try active.client_id.set("signalpond");
    active.key_count = 1;
    active.keys[0].kid_len = 4;
    @memcpy(active.keys[0].kid[0..4], "test");
    active.keys[0].material = .{ .es256 = key_pair.public_key.toUncompressedSec1() };

    const header = "{\"alg\":\"ES256\",\"kid\":\"test\"}";
    const nonce = "expected-nonce";
    var payload_buffer: [512]u8 = undefined;
    const expiry = nowSeconds(&active) + 300;
    const payload = try std.fmt.bufPrint(&payload_buffer, "{{\"iss\":\"https://identity.example\",\"aud\":\"signalpond\",\"sub\":\"user\",\"iat\":{d},\"exp\":{d},\"nonce\":\"{s}\"}}", .{ nowSeconds(&active), expiry, nonce });

    var encoded_header: [base64url.Encoder.calcSize(header.len)]u8 = undefined;
    _ = base64url.Encoder.encode(&encoded_header, header);
    var encoded_payload: [base64url.Encoder.calcSize(payload_buffer.len)]u8 = undefined;
    const encoded_payload_len = base64url.Encoder.calcSize(payload.len);
    _ = base64url.Encoder.encode(encoded_payload[0..encoded_payload_len], payload);
    var signed_buffer: [2048]u8 = undefined;
    const signed = try std.fmt.bufPrint(&signed_buffer, "{s}.{s}", .{ &encoded_header, encoded_payload[0..encoded_payload_len] });
    const signature = try key_pair.sign(signed, null);
    const signature_bytes = signature.toBytes();
    var encoded_signature: [base64url.Encoder.calcSize(signature_bytes.len)]u8 = undefined;
    _ = base64url.Encoder.encode(&encoded_signature, &signature_bytes);
    var token_buffer: [3072]u8 = undefined;
    const token = try std.fmt.bufPrint(&token_buffer, "{s}.{s}", .{ signed, &encoded_signature });

    try validateIdToken(&active, token, nonce);
    const signature_start = signed.len + 1;
    token_buffer[signature_start] = if (token_buffer[signature_start] == 'A') 'B' else 'A';
    try std.testing.expectError(error.InvalidIdTokenSignature, validateIdToken(&active, token, nonce));
}
