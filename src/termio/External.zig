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
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const renderer = @import("../renderer.zig");
const termio = @import("../termio.zig");
const ProcessInfo = @import("../pty.zig").ProcessInfo;

const log = std.log.scoped(.io_external);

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
        cell_width_px: u32,
        cell_height_px: u32,
    ) callconv(.c) void,

    /// The user cleared the screen and the scrollback, so the owner of the
    /// pty must call `Terminal.clearScreen` on its copy of the terminal.
    clear: *const fn (userdata: ?*anyopaque) callconv(.c) void,

    /// The user reset the terminal, so the owner of the pty must call
    /// `ghostty_terminal_reset` on its copy.
    reset: *const fn (userdata: ?*anyopaque) callconv(.c) void,

    /// The C representation. A callback can only be missing here, so that
    /// forgetting one is an error rather than a call to a null pointer.
    ///
    /// C: ghostty_surface_external_s
    pub const C = extern struct {
        userdata: ?*anyopaque = null,
        write_cb: ?@FieldType(Config, "write") = null,
        resize_cb: ?@FieldType(Config, "resize") = null,
        clear_cb: ?@FieldType(Config, "clear") = null,
        reset_cb: ?@FieldType(Config, "reset") = null,

        pub fn config(self: C) error{MissingCallback}!Config {
            return .{
                .userdata = self.userdata,
                .write = self.write_cb orelse return error.MissingCallback,
                .resize = self.resize_cb orelse return error.MissingCallback,
                .clear = self.clear_cb orelse return error.MissingCallback,
                .reset = self.reset_cb orelse return error.MissingCallback,
            };
        }
    };
};

config: Config,

/// The latest size of the surface, or null until the embedder set one. This
/// can be ahead of the size of the terminal since resize messages are
/// delayed. Only `Termio` uses this, while it holds the renderer state lock.
size: ?renderer.Size = null,

/// Owns the memory of the fields below.
arena: ArenaAllocator,

/// Whether the command exited. The fields below may only be read once this
/// is true, and don't change from then on.
exited: std.atomic.Value(bool) = .init(false),

/// The arguments that the command was started with.
args: []const [:0]const u8 = &.{},

/// Whether the surface stays open now that the command exited. This comes
/// from the owner of the pty since our configuration isn't necessarily the
/// one that the command was started with.
wait_after_command: bool = false,

pub fn init(alloc: Allocator, config: Config) External {
    return .{ .config = config, .arena = .init(alloc) };
}

pub fn deinit(self: *External) void {
    self.arena.deinit();
}

/// Record that the command exited. Input is dropped from now on. Returns
/// false if this was already known.
///
/// This and `Termio.processOutput` must not be called at the same time.
pub fn processExit(
    self: *External,
    args: []const ?[*:0]const u8,
    wait_after_command: bool,
) bool {
    if (self.exited.load(.monotonic)) return false;

    // The arguments are only used in an error message, and it's worse if
    // the surface doesn't notice the exit.
    self.args = dupeArgs(self.arena.allocator(), args) catch |err| args: {
        log.warn("error copying args of exited command err={}", .{err});
        break :args &.{};
    };
    self.wait_after_command = wait_after_command;
    self.exited.store(true, .release);
    return true;
}

fn dupeArgs(
    alloc: Allocator,
    args: []const ?[*:0]const u8,
) Allocator.Error![]const [:0]const u8 {
    const result = try alloc.alloc([:0]const u8, args.len);
    for (args, result) |arg, *dst| {
        dst.* = try alloc.dupeSentinel(u8, std.mem.span(arg.?), 0);
    }
    return result;
}

pub fn threadEnter(self: *External, td: *termio.Termio.ThreadData) void {
    _ = self;
    td.backend = .{ .external = {} };
}

pub fn resize(self: *External, size: renderer.Size) void {
    const grid_size = size.grid();
    self.config.resize(
        self.config.userdata,
        grid_size.columns,
        grid_size.rows,
        size.cell.width,
        size.cell.height,
    );
}

pub fn clearScreen(self: *External) void {
    self.config.clear(self.config.userdata);
}

pub fn reset(self: *External) void {
    self.config.reset(self.config.userdata);
}

pub fn queueWrite(self: *External, data: []const u8, linefeed: bool) void {
    // If the command exited then we don't send any more writes.
    if (self.exited.load(.acquire)) return;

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
        return .init(std.testing.allocator, .{
            .userdata = self,
            .write = TestWriter.write,
            .resize = undefined,
            .clear = undefined,
            .reset = undefined,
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
    defer external.deinit();

    external.queueWrite("a\rb", false);
    try testing.expectEqualStrings("a\rb", writer.written.items);

    writer.written.clearRetainingCapacity();
    external.queueWrite("\ra\r\rb\r", true);
    try testing.expectEqualStrings("\r\na\r\n\r\nb\r\n", writer.written.items);
}

test "processExit drops writes and keeps the first exit" {
    const testing = std.testing;

    var writer: TestWriter = .{};
    defer writer.written.deinit(testing.allocator);
    var external = writer.external();
    defer external.deinit();

    external.queueWrite("a", false);
    try testing.expect(external.processExit(&.{ "sh", "-c" }, true));
    external.queueWrite("b", false);
    try testing.expectEqualStrings("a", writer.written.items);

    try testing.expect(!external.processExit(&.{"other"}, false));
    try testing.expectEqual(2, external.args.len);
    try testing.expectEqualStrings("sh", external.args[0]);
    try testing.expectEqualStrings("-c", external.args[1]);
    try testing.expect(external.wait_after_command);
}

test "C config requires all callbacks" {
    const testing = std.testing;

    const Callbacks = struct {
        fn write(_: ?*anyopaque, _: [*]const u8, _: usize) callconv(.c) void {}
        fn resize(_: ?*anyopaque, _: u16, _: u16, _: u32, _: u32) callconv(.c) void {}
        fn clear(_: ?*anyopaque) callconv(.c) void {}
        fn reset(_: ?*anyopaque) callconv(.c) void {}
    };

    var c: Config.C = .{ .write_cb = Callbacks.write };
    try testing.expectError(error.MissingCallback, c.config());
    c.resize_cb = Callbacks.resize;
    try testing.expectError(error.MissingCallback, c.config());
    c.clear_cb = Callbacks.clear;
    try testing.expectError(error.MissingCallback, c.config());
    c.reset_cb = Callbacks.reset;
    _ = try c.config();
}
