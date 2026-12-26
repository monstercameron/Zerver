// src/zerver/core/security.zig
/// Shared security policies and validators for outbound HTTP and SQL effects.
///
/// Extracted from `zupervisor/slot_effect.zig` so runtime executors and plugins
/// share a single, hardened policy surface without duplicating a slot engine.
const std = @import("std");

/// HTTP security policy for outbound SSRF protection.
pub const HttpSecurityPolicy = struct {
    /// Optional host allowlist (exact hostnames or `*.example.com` wildcard suffixes).
    /// When empty, all non-forbidden schemes are allowed.
    allowed_hosts: []const []const u8 = &.{},
    /// Schemes rejected case-insensitively (e.g. `"file"`, `"ftp"`).
    forbidden_schemes: []const []const u8 = &.{ "file", "ftp" },
    /// Maximum allowed response body size in bytes.
    max_response_size: usize = 10 * 1024 * 1024,
    /// Default outbound request timeout in milliseconds.
    default_timeout_ms: u32 = 30_000,
    /// Whether HTTP redirects may be followed automatically.
    follow_redirects: bool = false,
};

/// SQL security policy for outbound query validation.
pub const SqlSecurityPolicy = struct {
    /// Keywords or phrases rejected case-insensitively on word boundaries.
    forbidden_keywords: []const []const u8 = &.{ "DROP", "TRUNCATE", "DELETE FROM", "ALTER" },
    /// Emit a warning when a query contains a `WHERE` clause with zero bound parameters.
    require_parameterized: bool = true,
};

/// Validate an outbound HTTP URL against `policy`.
///
/// Checks the URL scheme case-insensitively against `policy.forbidden_schemes`
/// and, when `policy.allowed_hosts` is non-empty, extracts the RFC 3986 host
/// component (stripping userinfo and port) and checks it against the allowlist.
pub fn validateHttpUrl(url: []const u8, policy: HttpSecurityPolicy) !void {
    const colon_idx = std.mem.indexOfScalar(u8, url, ':') orelse {
        std.log.warn("Invalid URL (missing scheme): {s}", .{url});
        return error.InvalidUrl;
    };
    const scheme = url[0..colon_idx];

    for (policy.forbidden_schemes) |forbidden| {
        if (std.ascii.eqlIgnoreCase(scheme, forbidden)) {
            std.log.warn("Forbidden URL scheme: {s}", .{scheme});
            return error.ForbiddenScheme;
        }
    }

    if (policy.allowed_hosts.len > 0) {
        const host = extractHost(url, colon_idx) orelse {
            std.log.warn("Invalid URL (missing host): {s}", .{url});
            return error.InvalidUrl;
        };

        var allowed = false;
        for (policy.allowed_hosts) |pattern| {
            if (matchHostPattern(host, pattern)) {
                allowed = true;
                break;
            }
        }
        if (!allowed) {
            std.log.warn("Host not in allowlist: {s}", .{host});
            return error.HostNotAllowed;
        }
    }
}

fn extractHost(url: []const u8, colon_idx: usize) ?[]const u8 {
    if (colon_idx + 3 > url.len) return null;
    if (!std.mem.eql(u8, url[colon_idx .. colon_idx + 3], "://")) return null;

    const authority_start = colon_idx + 3;
    var authority_end = url.len;
    for (url[authority_start..], authority_start..) |ch, idx| {
        if (ch == '/' or ch == '?' or ch == '#') {
            authority_end = idx;
            break;
        }
    }
    if (authority_end <= authority_start) return null;

    const authority = url[authority_start..authority_end];
    // Strip optional userinfo (`user:pass@host`) so `allowed.com@evil.com` cannot bypass checks.
    const hostport = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at_idx|
        authority[at_idx + 1 ..]
    else
        authority;
    if (hostport.len == 0) return null;

    // Bracketed IPv6 literal `[::1]:8080`.
    if (hostport[0] == '[') {
        const close_idx = std.mem.indexOfScalar(u8, hostport, ']') orelse return null;
        return hostport[0 .. close_idx + 1];
    }

    // Strip optional `:port`.
    if (std.mem.indexOfScalar(u8, hostport, ':')) |port_colon| {
        const host = hostport[0..port_colon];
        return if (host.len == 0) null else host;
    }
    return hostport;
}

/// Match an extracted hostname against a host pattern (exact match or `*.domain` wildcard).
fn matchHostPattern(host: []const u8, pattern: []const u8) bool {
    if (std.mem.startsWith(u8, pattern, "*.")) {
        const suffix = pattern[1..]; // includes leading '.'
        return host.len > suffix.len and std.ascii.endsWithIgnoreCase(host, suffix);
    }
    return std.ascii.eqlIgnoreCase(host, pattern);
}

/// Validate a SQL query string against `policy`.
pub fn validateSqlQuery(query: []const u8, param_count: usize, policy: SqlSecurityPolicy) !void {
    for (policy.forbidden_keywords) |keyword| {
        if (containsKeywordIgnoreCase(query, keyword)) {
            std.log.warn("Forbidden SQL keyword: {s}", .{keyword});
            return error.ForbiddenSqlKeyword;
        }
    }

    if (policy.require_parameterized and param_count == 0 and containsKeywordIgnoreCase(query, "WHERE")) {
        std.log.warn("Query has WHERE clause but no parameters", .{});
    }
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn containsKeywordIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) {
            const left_ok = i == 0 or !isWordChar(haystack[i - 1]);
            const right_idx = i + needle.len;
            const right_ok = right_idx == haystack.len or !isWordChar(haystack[right_idx]);
            if (left_ok and right_ok) return true;
        }
    }
    return false;
}

test "HttpSecurityPolicy blocks forbidden schemes case-insensitively" {
    const policy = HttpSecurityPolicy{};
    try std.testing.expectError(error.ForbiddenScheme, validateHttpUrl("file:///etc/passwd", policy));
    try std.testing.expectError(error.ForbiddenScheme, validateHttpUrl("FILE:///etc/passwd", policy));
    try std.testing.expectError(error.ForbiddenScheme, validateHttpUrl("ftp://example.com/a", policy));
    try validateHttpUrl("https://api.example.com/data?ref=file://x", policy);
}

test "HttpSecurityPolicy enforces host allowlist and prevents userinfo bypass" {
    const allowed = [_][]const u8{ "api.example.com", "*.trusted.dev" };
    const policy = HttpSecurityPolicy{ .allowed_hosts = &allowed };

    try validateHttpUrl("https://api.example.com:8443/v1/items", policy);
    try validateHttpUrl("https://sub.trusted.dev/hook", policy);

    try std.testing.expectError(error.HostNotAllowed, validateHttpUrl("https://evil.com/?next=api.example.com", policy));
    try std.testing.expectError(error.HostNotAllowed, validateHttpUrl("https://api.example.com@evil.com/path", policy));
    try std.testing.expectError(error.HostNotAllowed, validateHttpUrl("https://eviltrusted.dev/path", policy));
    try std.testing.expectError(error.HostNotAllowed, validateHttpUrl("https://trusted.dev/path", policy));
}

test "SqlSecurityPolicy catches forbidden keywords case-insensitively on word boundaries" {
    const policy = SqlSecurityPolicy{};
    try std.testing.expectError(error.ForbiddenSqlKeyword, validateSqlQuery("DROP TABLE users", 0, policy));
    try std.testing.expectError(error.ForbiddenSqlKeyword, validateSqlQuery("drop table users", 0, policy));
    try std.testing.expectError(error.ForbiddenSqlKeyword, validateSqlQuery("delete from sessions WHERE id = ?", 1, policy));
    try validateSqlQuery("SELECT dropped_at FROM users WHERE id = ?", 1, policy);
}
