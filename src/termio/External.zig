//! External is the backend for a pty that belongs to another process. It
//! starts nothing. The embedder passes the output of the pty to
//! `Termio.processOutput`, and gets encoded input and size changes back
//! through callbacks.
//!
//! The owner of the pty reads the same output and has to answer the queries
//! in it even while no surface is attached. A reply from this side would be
//! a second one, which the program would read as input, so the stream
//! handler doesn't send any. See `StreamHandler.replies`.
const External = @This();

const std = @import("std");
const renderer = @import("../renderer.zig");
const termio = @import("../termio.zig");
const ProcessInfo = @import("../pty.zig").ProcessInfo;

/// How this backend reaches the owner of the pty. The callbacks are called
/// on the IO thread, possibly with the renderer state lock held, so they
/// must return promptly and must not call back into the surface.
pub const Config = struct {
    userdata: ?*anyopaque,

    /// Write to the pty. The data is only valid during the call.
    write: *const fn (
        userdata: ?*anyopaque,
        ptr: [*]const u8,
        len: usize,
    ) callconv(.c) void,

    /// Resize the pty.
    resize: *const fn (
        userdata: ?*anyopaque,
        columns: u16,
        rows: u16,
        width_px: u32,
        height_px: u32,
    ) callconv(.c) void,

    /// The user cleared the screen and the scrollback, so the owner of the
    /// pty must call `Terminal.clearScreen` on its copy of the terminal.
    clear: *const fn (userdata: ?*anyopaque) callconv(.c) void,

    /// The C representation. A callback can only be missing here, so that
    /// forgetting one is an error rather than a call to a null pointer.
    ///
    /// C: ghostty_surface_external_s
    pub const C = extern struct {
        userdata: ?*anyopaque = null,
        write_cb: ?@FieldType(Config, "write") = null,
        resize_cb: ?@FieldType(Config, "resize") = null,
        clear_cb: ?@FieldType(Config, "clear") = null,

        pub fn config(self: C) error{MissingCallback}!Config {
            return .{
                .userdata = self.userdata,
                .write = self.write_cb orelse return error.MissingCallback,
                .resize = self.resize_cb orelse return error.MissingCallback,
                .clear = self.clear_cb orelse return error.MissingCallback,
            };
        }
    };
};

config: Config,

pub fn init(config: Config) External {
    return .{ .config = config };
}

pub fn threadEnter(self: *External, td: *termio.Termio.ThreadData) void {
    _ = self;
    td.backend = .{ .external = {} };
}

pub fn resize(
    self: *External,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
) void {
    self.config.resize(
        self.config.userdata,
        grid_size.columns,
        grid_size.rows,
        screen_size.width,
        screen_size.height,
    );
}

pub fn clearScreen(self: *External) void {
    self.config.clear(self.config.userdata);
}

pub fn queueWrite(self: *External, data: []const u8, linefeed: bool) void {
    // Fast
    if (!linefeed) return self.write(data);

    // Slow, have to replace \r with \r\n
    var rest = data;
    while (std.mem.findScalar(u8, rest, '\r')) |i| {
        self.write(rest[0..i]);
        self.write("\r\n");
        rest = rest[i + 1 ..];
    }
    self.write(rest);
}

fn write(self: *External, data: []const u8) void {
    if (data.len == 0) return;
    self.config.write(self.config.userdata, data.ptr, data.len);
}

pub fn getProcessInfo(
    self: *External,
    comptime info: ProcessInfo,
) ?ProcessInfo.Type(info) {
    // The process and its pty are only known to their owner.
    _ = self;
    return null;
}

const TestWriter = struct {
    written: std.ArrayList(u8) = .empty,

    fn external(self: *TestWriter) External {
        return .init(.{
            .userdata = self,
            .write = TestWriter.write,
            .resize = undefined,
            .clear = undefined,
        });
    }

    fn write(ud: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
        const self: *TestWriter = @ptrCast(@alignCast(ud.?));
        self.written.appendSlice(std.testing.allocator, ptr[0..len]) catch @panic("OOM");
    }
};

test "queueWrite replaces CR with CRLF in linefeed mode" {
    const testing = std.testing;

    var writer: TestWriter = .{};
    defer writer.written.deinit(testing.allocator);
    var external = writer.external();

    external.queueWrite("a\rb", false);
    try testing.expectEqualStrings("a\rb", writer.written.items);

    writer.written.clearRetainingCapacity();
    external.queueWrite("\ra\r\rb\r", true);
    try testing.expectEqualStrings("\r\na\r\n\r\nb\r\n", writer.written.items);
}

test "C config requires all callbacks" {
    const testing = std.testing;

    const Callbacks = struct {
        fn write(_: ?*anyopaque, _: [*]const u8, _: usize) callconv(.c) void {}
        fn resize(_: ?*anyopaque, _: u16, _: u16, _: u32, _: u32) callconv(.c) void {}
        fn clear(_: ?*anyopaque) callconv(.c) void {}
    };

    var c: Config.C = .{ .write_cb = Callbacks.write };
    try testing.expectError(error.MissingCallback, c.config());
    c.resize_cb = Callbacks.resize;
    try testing.expectError(error.MissingCallback, c.config());
    c.clear_cb = Callbacks.clear;
    _ = try c.config();
}
