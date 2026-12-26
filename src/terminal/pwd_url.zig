//! The URLs that programs report their working directory with, see OSC 7.

const std = @import("std");
const builtin = @import("builtin");
const hostname = @import("../os/hostname.zig");
const os_uri = @import("../os/uri.zig");

const log = std.log.scoped(.pwd_url);

/// Parse the URL of a directory that is on this host. The result refers to
/// the memory of the URL. Returns null if the URL isn't valid, or if it's for
/// another host.
pub fn parseLocal(url: []const u8) ?std.Uri {
    if (comptime builtin.target.os.tag == .windows) {
        log.warn("pwd urls are unimplemented on windows", .{});
        return null;
    }

    // Attempt to parse this file-style URI using options appropriate
    // for this OSC 7 context (e.g. kitty-shell-cwd expects the full,
    // unencoded path).
    const uri: std.Uri = os_uri.parse(url, .{
        .mac_address = comptime builtin.target.os.tag != .macos,
        .raw_path = std.mem.startsWith(u8, url, "kitty-shell-cwd://"),
    }) catch |e| {
        log.warn("invalid url in OSC 7: {}", .{e});
        return null;
    };

    if (!std.mem.eql(u8, "file", uri.scheme) and
        !std.mem.eql(u8, "kitty-shell-cwd", uri.scheme))
    {
        log.warn("OSC 7 scheme must be file or kitty-shell-cwd, got: {s}", .{uri.scheme});
        return null;
    }

    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = rawHost(uri, &host_buffer) catch |err| switch (err) {
        error.UriMissingHost => {
            log.warn("OSC 7 uri must contain a hostname: {}", .{err});
            return null;
        },
        error.NameTooLong => {
            log.warn("failed to get full hostname for OSC 7 validation: {}", .{err});
            return null;
        },
    };

    // OSC 7 is a little sketchy because anyone can send any value from
    // any host (such an SSH session). The best practice terminals follow
    // is to valid the hostname to be local.
    const host_valid = hostname.isLocal(host) catch |err| switch (err) {
        error.PermissionDenied,
        error.Unexpected,
        => {
            log.warn("failed to get hostname for OSC 7 validation: {}", .{err});
            return null;
        },
    };
    if (!host_valid) {
        log.warn("OSC 7 host ({s}) must be local", .{host});
        return null;
    }

    return uri;
}

/// Returns the raw (percent-decoded) host of an OSC 7 URI.
///
/// This deliberately does not check that the host is a valid RFC 1123
/// hostname. The host only has to match the local hostname (see
/// `hostname.isLocal`), and local hostnames are often not
/// valid RFC 1123 hostnames: macOS allows names like "Foo's MacBook Pro",
/// some systems use underscores, and some report a MAC address.
fn rawHost(
    uri: std.Uri,
    buffer: *[std.Io.net.HostName.max_len]u8,
) error{ UriMissingHost, NameTooLong }![]const u8 {
    const component = uri.host orelse return error.UriMissingHost;
    return component.toRaw(buffer) catch |err| switch (err) {
        error.NoSpaceLeft => error.NameTooLong,
    };
}

test "rawHost accepts hostnames that are not RFC 1123" {
    const testing = std.testing;

    const Case = struct {
        url: []const u8,
        host: []const u8,
        mac_address: bool = false,
    };
    const cases = [_]Case{
        .{ .url = "kitty-shell-cwd://Foo MacBook Pro/tmp", .host = "Foo MacBook Pro" },
        .{ .url = "file://Foo's MacBook Pro/tmp", .host = "Foo's MacBook Pro" },
        .{ .url = "file://my_host/tmp", .host = "my_host" },
        .{ .url = "file://h%C3%B6st/tmp", .host = "höst" },
        .{ .url = "file://example.com/tmp", .host = "example.com" },
        .{
            .url = "file://12:34:56:78:90:aa/tmp",
            .host = "12:34:56:78:90:aa",
            .mac_address = true,
        },
    };

    for (cases) |case| {
        const uri = try os_uri.parse(case.url, .{
            .mac_address = case.mac_address,
            .raw_path = std.mem.startsWith(u8, case.url, "kitty-shell-cwd://"),
        });
        var buf: [std.Io.net.HostName.max_len]u8 = undefined;
        try testing.expectEqualStrings(case.host, try rawHost(uri, &buf));
    }
}

test "rawHost requires a host" {
    const testing = std.testing;

    const uri = try os_uri.parse("file:///tmp", .{});
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    try testing.expectError(error.UriMissingHost, rawHost(uri, &buf));
}

test "parseLocal" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;

    for ([_][]const u8{
        "file://localhost/a%20b",
        "kitty-shell-cwd://localhost/a%20b",
    }) |url| {
        const uri = parseLocal(url).?;
        const path = switch (uri.path) {
            .raw, .percent_encoded => |v| v,
        };
        try testing.expectEqualStrings("/a%20b", path);
    }

    for ([_][]const u8{
        "",
        "/tmp",
        "file:///tmp",
        "file://not-the-local-hostname/tmp",
        "https://localhost/tmp",
    }) |url| try testing.expect(parseLocal(url) == null);
}
