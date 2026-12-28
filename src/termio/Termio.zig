//! Primary terminal IO ("termio") state. This maintains the terminal state,
//! pty, subprocess, etc. This is flexible enough to be used in environments
//! that don't have a pty and simply provides the input/output using raw
//! bytes.
pub const Termio = @This();

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;
const termio = @import("../termio.zig");
const StreamHandler = @import("stream_handler.zig").StreamHandler;
const terminalpkg = @import("../terminal/main.zig");
const global = @import("../global.zig");
const xev = global.xev;
const renderer = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const internal_os = @import("../os/main.zig");
const windows = internal_os.windows;
const configpkg = @import("../config.zig");
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_file = @import("../lib/compat/file.zig");

const log = std.log.scoped(.io_exec);

/// Mutex state argument for queueMessage.
pub const MutexState = enum { locked, unlocked };

/// Allocator
alloc: Allocator,

/// This is the implementation responsible for io.
backend: termio.Backend,

/// The derived configuration for this termio implementation.
config: DerivedConfig,

/// The terminal emulator internal state. This is the abstract "terminal"
/// that manages input, grid updating, etc. and is renderer-agnostic. It
/// just stores internal state about a grid.
terminal: terminalpkg.Terminal,

/// The shared render state
renderer_state: *renderer.State,

/// A handle to wake up the renderer. This hints to the renderer that
/// a repaint should happen.
renderer_wakeup: xev.Async,

/// The mailbox for notifying the renderer of things.
renderer_mailbox: *renderer.Thread.Mailbox,

/// The mailbox for communicating with the surface.
surface_mailbox: apprt.surface.Mailbox,

/// The cached size info
size: renderer.Size,

/// The mailbox implementation to use.
mailbox: termio.Mailbox,

/// The stream parser. This parses the stream of escape codes and so on
/// from the child process and calls callbacks in the stream handler.
terminal_stream: StreamHandler.Stream,

/// Last time the cursor was reset. This is used to prevent message
/// flooding with cursor resets.
last_cursor_reset: ?std.Io.Timestamp = null,

/// State we have for thread enter. This may be null if we don't need
/// to keep track of any state or if its already been freed.
thread_enter_state: ?*ThreadEnterState = null,

/// The state we need to keep around only until we enter the IO
/// thread. Then we can throw it all away.
const ThreadEnterState = struct {
    arena: ArenaAllocator,

    /// Initial input to send to the subprocess after starting. This
    /// memory is freed once the subprocess start is attempted, even
    /// if it fails, because Exec only starts once.
    input: configpkg.io.RepeatableReadableIO,

    pub fn create(
        alloc: Allocator,
        config: *const configpkg.Config,
    ) !?*ThreadEnterState {
        // If we have no input then we have no thread enter state
        if (config.input.list.items.len == 0) return null;

        // Create our arena allocator
        var arena = ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        // Allocate our ThreadEnterState
        const ptr = try arena_alloc.create(ThreadEnterState);

        // Copy the input from the config
        const input = try config.input.cloneParsed(arena_alloc);

        // Return the initialized state
        ptr.* = .{
            .arena = arena,
            .input = input,
        };
        return ptr;
    }

    pub fn destroy(self: *ThreadEnterState) void {
        self.arena.deinit();
    }

    /// Prepare the inputs for use. Allocations happen on the arena.
    pub fn prepareInput(
        self: *ThreadEnterState,
    ) (Allocator.Error || error{InputNotFound})![]const Input {
        const alloc = self.arena.allocator();

        var inputs: std.ArrayList(Input) = try .initCapacity(
            alloc,
            self.input.list.items.len,
        );
        errdefer for (inputs.items) |item| item.deinit();

        for (self.input.list.items) |item| {
            inputs.appendAssumeCapacity(switch (item) {
                .raw => |v| .{ .string = v },
                .path => |path| file: {
                    const f = std.Io.Dir.cwd().openFile(
                        global.io(),
                        path,
                        .{},
                    ) catch |err| {
                        log.warn("failed to open input file={s} err={}", .{
                            path,
                            err,
                        });
                        return error.InputNotFound;
                    };

                    break :file .{ .file = f };
                },
            });
        }

        return inputs.items;
    }

    const Input = union(enum) {
        string: []const u8,
        file: std.Io.File,

        fn deinit(self: Input) void {
            switch (self) {
                .string => {},
                .file => |f| f.close(global.io()),
            }
        }

        /// Read the contents. If this allocates, the memory is not freed.
        fn read(self: Input, arena: Allocator) ![]const u8 {
            return switch (self) {
                .string => |v| v,
                .file => |f| try compat_file.readToEndAlloc(
                    f,
                    arena,
                    10 * 1024 * 1024, // 10 MiB max
                ),
            };
        }
    };
};

/// Read everything that is sent to a command after it is started, for a
/// command that is started elsewhere.
pub fn readInitialInput(
    alloc: Allocator,
    config: *const configpkg.Config,
) ![]const u8 {
    const state = try ThreadEnterState.create(alloc, config) orelse
        return try alloc.dupe(u8, "");
    defer state.destroy();

    const inputs = try state.prepareInput();
    defer for (inputs) |input| input.deinit();

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(alloc);
    for (inputs) |input| {
        try result.appendSlice(alloc, try input.read(state.arena.allocator()));
    }
    return try result.toOwnedSlice(alloc);
}

/// The configuration for this IO that is derived from the main
/// configuration. This must be exported so that we don't need to
/// pass around Config pointers which makes memory management a pain.
/// Convert the vt-xt-checksum-extension config, whose values are named for
/// what they turn on, to the XTCHECKSUM bits, which turn things off.
fn xtChecksumFlags(
    ext: configpkg.Config.XtChecksumExtension,
) terminalpkg.xt_checksum.Flags {
    return .{
        .positive = !ext.negate,
        .no_attributes = !ext.attributes,
        .no_trim = !ext.trim,
        .undrawn = ext.undrawn,
        .full = ext.full,
    };
}

pub const DerivedConfig = struct {
    arena: ArenaAllocator,

    palette: terminalpkg.color.Palette,
    image_storage_limit: usize,
    cursor_style: terminalpkg.CursorStyle,
    cursor_blink: ?bool,
    cursor_color: ?configpkg.Config.TerminalColor,
    foreground: configpkg.Config.Color,
    background: configpkg.Config.Color,
    osc_color_report_format: configpkg.Config.OSCColorReportFormat,
    clipboard_write: configpkg.ClipboardAccess,
    clipboard_write_limit: usize,
    enquiry_response: []const u8,
    xt_checksum_report: bool,
    xt_checksum_extension: terminalpkg.xt_checksum.Flags,
    conditional_state: configpkg.ConditionalState,

    pub fn init(
        alloc_gpa: Allocator,
        config: *const configpkg.Config,
    ) !DerivedConfig {
        var arena = ArenaAllocator.init(alloc_gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const palette: terminalpkg.color.Palette = palette: {
            if (config.@"palette-generate") generate: {
                if (config.palette.mask.findFirstSet() == null) {
                    // If the user didn't set any values manually, then
                    // we're using the default palette and we don't need
                    // to apply the generation code to it.
                    break :generate;
                }

                break :palette terminalpkg.color.generate256Color(config.palette.value, config.palette.mask, config.background.toTerminalRGB(), config.foreground.toTerminalRGB(), config.@"palette-harmonious");
            }

            break :palette config.palette.value;
        };

        return .{
            .palette = palette,
            .image_storage_limit = config.@"image-storage-limit",
            .cursor_style = config.@"cursor-style",
            .cursor_blink = config.@"cursor-style-blink",
            .cursor_color = config.@"cursor-color",
            .foreground = config.foreground,
            .background = config.background,
            .osc_color_report_format = config.@"osc-color-report-format",
            .clipboard_write = config.@"clipboard-write",
            .clipboard_write_limit = config.@"clipboard-write-limit-bytes".value,
            .enquiry_response = try alloc.dupe(u8, config.@"enquiry-response"),
            .xt_checksum_report = config.@"vt-xt-checksum-report",
            .xt_checksum_extension = xtChecksumFlags(config.@"vt-xt-checksum-extension"),
            .conditional_state = config._conditional_state,

            // This has to be last so that we copy AFTER the arena allocations
            // above happen (Zig assigns in order).
            .arena = arena,
        };
    }

    pub fn deinit(self: *DerivedConfig) void {
        self.arena.deinit();
    }
};

/// Initialize the termio state.
///
/// This will also start the child process if the termio is configured
/// to run a child process.
pub fn init(self: *Termio, alloc: Allocator, opts: termio.Options) !void {
    // The default terminal modes based on our config.
    const default_modes: terminalpkg.ModePacked = modes: {
        var modes: terminalpkg.ModePacked = .{};

        // Setup our initial grapheme cluster support if enabled. We use a
        // switch to ensure we get a compiler error if more cases are added.
        switch (opts.full_config.@"grapheme-width-method") {
            .unicode => modes.grapheme_cluster = true,
            .legacy => {},
        }

        // Set default cursor blink settings
        modes.cursor_blinking = opts.config.cursor_blink orelse true;

        break :modes modes;
    };

    // Create our terminal
    var term = try terminalpkg.Terminal.init(global.io(), alloc, opts: {
        const grid_size = opts.size.grid();
        break :opts .{
            .cols = grid_size.columns,
            .rows = grid_size.rows,
            .max_scrollback_bytes = opts.full_config.@"scrollback-limit-bytes".optional(),
            .max_scrollback_lines = opts.full_config.@"scrollback-limit-lines".optional(),
            .default_modes = default_modes,
            .default_cursor_style = opts.config.cursor_style,
            .default_cursor_blink = opts.config.cursor_blink,
            .default_xt_checksum = opts.config.xt_checksum_extension,
            .colors = .{
                .background = .init(opts.config.background.toTerminalRGB()),
                .foreground = .init(opts.config.foreground.toTerminalRGB()),
                .cursor = cursor: {
                    const color = opts.config.cursor_color orelse break :cursor .unset;
                    const rgb = color.toTerminalRGB() orelse break :cursor .unset;
                    break :cursor .init(rgb);
                },
                .palette = .default,
            },
            .kitty_image_storage_limit = opts.config.image_storage_limit,
            .kitty_image_loading_limits = imageLoadingLimits(&opts.backend),
        };
    });
    errdefer term.deinit(alloc);

    // The default palette may be an allocator-owned copy, so it is set
    // once the terminal owns its memory and can release it on deinit.
    try term.colors.palette.changeDefault(alloc, opts.config.palette);

    // Setup our terminal size in pixels for certain requests.
    term.width_px = term.cols * opts.size.cell.width;
    term.height_px = term.rows * opts.size.cell.height;

    // Setup our backend.
    var backend = opts.backend;
    backend.initTerminal(&term);

    // Create our stream handler. This points to memory in self so it
    // isn't safe to use until self.* is set.
    const handler: StreamHandler = .{
        .alloc = alloc,
        .termio_mailbox = &self.mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .size = &self.size,
        .terminal = &self.terminal,
        .osc_color_report_format = opts.config.osc_color_report_format,
        .clipboard_write = opts.config.clipboard_write,
        .clipboard_write_limit = opts.config.clipboard_write_limit,
        .enquiry_response = opts.config.enquiry_response,
        .xt_checksum_report = opts.config.xt_checksum_report,
        .replies = switch (backend) {
            .exec => true,
            .external => false,
        },
    };

    const thread_enter_state: ?*ThreadEnterState = switch (backend) {
        .exec => try .create(alloc, opts.full_config),

        // The input is typed once, after the command starts. An external
        // command is started elsewhere and may have been running for a
        // while by the time that a surface attaches to it.
        .external => null,
    };

    self.* = .{
        .alloc = alloc,
        .terminal = term,
        .config = opts.config,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .size = opts.size,
        .backend = backend,
        .mailbox = opts.mailbox,
        .terminal_stream = .init(.{
            .allocator = alloc,
            .handler = handler,
        }),
        .thread_enter_state = thread_enter_state,
    };
}

pub fn deinit(self: *Termio) void {
    self.backend.deinit();
    self.terminal.deinit(self.alloc);
    self.config.deinit();
    self.mailbox.deinit(self.alloc);

    // Clear any StreamHandler state
    self.terminal_stream.deinit();

    // Clear any initial state if we have it
    if (self.thread_enter_state) |v| v.destroy();
}

pub fn threadEnter(
    self: *Termio,
    thread: *termio.Thread,
    data: *ThreadData,
) !void {
    // Always free our thread enter state when we're done.
    defer if (self.thread_enter_state) |v| {
        v.destroy();
        self.thread_enter_state = null;
    };

    // If we have thread enter state then we're going to validate
    // and set that all up now so that we can error before we actually
    // start the command and pty.
    const inputs: ?[]const ThreadEnterState.Input = if (self.thread_enter_state) |v|
        try v.prepareInput()
    else
        null;
    defer if (inputs) |items| {
        for (items) |input| input.deinit();
    };

    data.* = .{
        .alloc = self.alloc,
        .loop = &thread.loop,
        .renderer_state = self.renderer_state,
        .surface_mailbox = self.surface_mailbox,
        .mailbox = &self.mailbox,
        .backend = undefined, // Backend must replace this on threadEnter
    };

    // Setup our backend
    try self.backend.threadEnter(self.alloc, self, data);
    errdefer self.backend.threadExit(data);

    // If we have inputs, then queue them all up.
    for (inputs orelse &.{}) |input| {
        const contents = input.read(
            self.thread_enter_state.?.arena.allocator(),
        ) catch |err| {
            log.warn("failed to read input err={}", .{err});
            return error.InputFailed;
        };
        self.queueWrite(data, contents, false) catch |err| {
            log.warn("failed to queue input err={}", .{err});
            return error.InputFailed;
        };
    }
}

pub fn threadExit(self: *Termio, data: *ThreadData) void {
    self.backend.threadExit(data);
}

/// Send a message to the mailbox. Depending on the mailbox type in use
/// this may process now or it may just enqueue and process later.
///
/// This will also notify the mailbox thread to process the message. If
/// you're sending a lot of messages, it may be more efficient to use
/// the mailbox directly and then call notify separately.
pub fn queueMessage(
    self: *Termio,
    msg: termio.Message,
    mutex: MutexState,
) void {
    self.mailbox.send(msg, switch (mutex) {
        .locked => self.renderer_state.mutex,
        .unlocked => null,
    });
    self.mailbox.notify();
}

/// Queue a write directly to the pty.
///
/// If you're using termio.Thread, this must ONLY be called from the
/// mailbox thread. If you're not on the thread, use queueMessage with
/// mailbox messages instead.
///
/// If you're not using termio.Thread, this is not threadsafe.
pub inline fn queueWrite(
    self: *Termio,
    td: *ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    try self.backend.queueWrite(self.alloc, td, data, linefeed);
}

/// Update the configuration.
pub fn changeConfig(self: *Termio, td: *ThreadData, config: *DerivedConfig) !void {
    // The remainder of this function is modifying terminal state or
    // the read thread data, all of which requires holding the renderer
    // state lock.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // Deinit our old config. We do this in the lock because the
    // stream handler may be referencing the old config (i.e. enquiry resp)
    self.config.deinit();
    self.config = config.*;

    self.applyConfigLocked();
    td.backend.changeConfig(&self.config);

    // The config could have changed any of our colors so update mode 2031.
    // This is written directly rather than queued as a color_scheme_report
    // message because we're on the io thread, the only reader of our
    // mailbox: if the mailbox were full, queueing would wait forever.
    self.colorSchemeReportLocked(td, false) catch |err| {
        log.warn("error sending color scheme report err={}", .{err});
    };
}

/// Apply our current configuration to the terminal.
fn applyConfigLocked(self: *Termio) void {
    const config = &self.config;

    // Update our stream handler. The stream handler uses the same
    // renderer mutex so this is safe to do despite being executed
    // from another thread.
    self.terminal_stream.handler.changeConfig(config);

    // Update the configuration that we know about.
    //
    // Specific things we don't update:
    //   - command, working-directory: we never restart the underlying
    //   process so we don't care or need to know about these.

    // Update the default palette. A config change must not fail here, so
    // if we can't allocate the copy of the configured palette we fall back
    // to the built-in default, which never allocates.
    self.terminal.colors.palette.changeDefault(
        self.alloc,
        config.palette,
    ) catch |err| {
        log.warn("error changing default palette, using built-in default err={}", .{err});
        self.terminal.colors.palette.resetDefault(self.alloc);
    };
    self.terminal.flags.dirty.palette = true;

    // Update all our other colors
    self.terminal.colors.background.default = config.background.toTerminalRGB();
    self.terminal.colors.foreground.default = config.foreground.toTerminalRGB();
    self.terminal.colors.cursor.default = cursor: {
        const color = config.cursor_color orelse break :cursor null;
        break :cursor color.toTerminalRGB() orelse break :cursor null;
    };

    // Set the image limits
    self.terminal.setKittyGraphicsSizeLimit(self.alloc, config.image_storage_limit);
    self.terminal.setKittyGraphicsLoadingLimits(imageLoadingLimits(&self.backend));
}

/// Where the terminal may load images from.
///
/// The owner of an external pty processes the same output, and loading an
/// image can delete the file or the shared memory. So only the owner does it,
/// and we only take images whose data is part of the output.
fn imageLoadingLimits(
    backend: *const termio.Backend,
) terminalpkg.kitty.graphics.LoadingImage.Limits {
    return switch (backend.*) {
        .exec => .allWithTempDir(global.tmpDirPath()),
        .external => .direct,
    };
}

/// The longest unfinished sequence that a snapshot may contain.
const snapshot_continuation_max_bytes = 1024 * 1024;

/// Replace the terminal with the one in a snapshot, and continue in the
/// middle of the sequence that was being received when it was taken. This
/// either succeeds or changes nothing.
///
/// Whatever the program decides comes from the snapshot, but not the size,
/// the configuration, or the state of the surface. Those are ours. Only a
/// surface that has no size yet keeps the one of the snapshot.
pub fn restoreSnapshot(self: *Termio, data: []const u8) !void {
    const image_storage_limit = limit: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        break :limit self.config.image_storage_limit;
    };

    // This is slow, so it's important that we don't hold the lock.
    var reader: std.Io.Reader = .fixed(data);
    var decoded = try terminalpkg.snapshot.decodeExact(
        self.alloc,
        global.io(),
        &reader,
        .{
            .max_continuation_bytes = snapshot_continuation_max_bytes,
            .kitty_image_storage_limit = image_storage_limit,
        },
    );
    defer decoded.deinit(self.alloc);

    const title = try self.alloc.dupe(u8, decoded.terminal.?.getTitle() orelse "");
    defer self.alloc.free(title);
    const pwd = try self.alloc.dupe(u8, decoded.terminal.?.getPwd() orelse "");
    defer self.alloc.free(pwd);

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // The limits are part of the configuration. Set them before anything
    // below can drop scrollback that only exceeds the ones of the snapshot.
    {
        const limits = &self.terminal.screens.get(.primary).?.pages.limits;
        decoded.terminal.?.setScrollbackMaxBytes(limits.bytes.explicit);
        decoded.terminal.?.setScrollbackMaxLines(limits.lines.explicit);
    }

    // The alternate screen loses what doesn't fit, so this can't go through
    // a size that is outdated or only a placeholder.
    const surface_size: ?renderer.Size = switch (self.backend) {
        .exec => self.size,
        .external => |*external| external.size,
    };
    const size: renderer.Size = if (surface_size) |v| size: {
        const grid_size = v.grid();
        try decoded.terminal.?.resize(self.alloc, .{
            .cols = grid_size.columns,
            .rows = grid_size.rows,
            .cell_size_px = .{
                .width = v.cell.width,
                .height = v.cell.height,
            },
        });
        break :size v;
    } else size: {
        // The terminal stays as it is, including its size in pixels, since
        // our cells can still change. We only need a matching grid for a
        // program that returns to the size of the surface.
        const cell = self.size.cell;
        break :size .{
            .screen = .{
                .width = decoded.terminal.?.cols * cell.width,
                .height = decoded.terminal.?.rows * cell.height,
            },
            .cell = cell,
            .padding = .{},
        };
    };

    // If the program is in the middle of synchronized output, we don't want
    // to wait for a timeout to show anything.
    decoded.terminal.?.modes.set(.synchronized_output, false);

    // Nothing below may fail.
    self.size = size;
    const had_title = self.terminal.getTitle() != null;
    const had_pwd = self.terminal.getPwd() != null;
    {
        var restored = decoded.toOwned();
        restored.screens.supersede(&self.terminal.screens);
        restored.modes.default = self.terminal.modes.default;
        restored.flags.focused = self.terminal.flags.focused;
        restored.flags.visible = self.terminal.flags.visible;
        restored.flags.password_input = self.terminal.flags.password_input;
        self.terminal.deinit(self.alloc);
        self.terminal = restored;
    }
    self.terminal.flags.dirty.clear = true;

    // The configuration replaces the default for whether the cursor blinks,
    // but not what the program changed with DEC mode 12. The cursor still
    // counts as the default one then, so applying it would undo that.
    const blinking = self.terminal.modes.get(.cursor_blinking);
    const blinking_changed = blinking != (self.terminal.cursor.default_blink orelse true);
    self.applyConfigLocked();
    if (blinking_changed) self.terminal.modes.set(.cursor_blinking, blinking);

    const handler = &self.terminal_stream.handler;
    self.terminal_stream.reset();
    handler.abandonSequences();
    handler.terminalReplaced(title, had_title, pwd, had_pwd);

    // Even if there's nothing to continue, this schedules a render and wakes
    // up the thread that handles the messages from above.
    self.processOutputLocked(switch (decoded.continuation) {
        .ground => "",
        .bytes => |bytes| bytes,
    });
}

/// Queue a resize to a new size of the surface. The IO thread delays it in
/// case that there's another one, but a snapshot that is restored until then
/// already uses this size. The renderer state lock must not be held.
pub fn queueResize(self: *Termio, size: renderer.Size) void {
    switch (self.backend) {
        .exec => {},
        .external => |*external| {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());
            external.size = size;
        },
    }
    self.queueMessage(.{ .resize = size }, .unlocked);
}

/// Resize the terminal. See `queueResize`.
pub fn resize(
    self: *Termio,
    td: *ThreadData,
    requested: renderer.Size,
) !void {
    // Enter the critical area that we want to keep small
    const size = size: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // A snapshot may already have been restored to a later size than the
        // requested one, and would lose contents if we went back. The owner
        // of the pty must not learn about any other size either.
        const size = switch (self.backend) {
            .exec => requested,
            .external => |*external| external.size orelse return,
        };
        const grid_size = size.grid();

        // Whoever processes output or restores a snapshot reads this.
        self.size = size;

        // Resizing the pty can immediately wake the shell with SIGWINCH.
        // Hold the same lock used by processOutput before notifying it, so
        // its redraw cannot be parsed against the old terminal dimensions.
        try self.backend.resize(size);

        // Update the size of our terminal state
        try self.terminal.resize(
            self.alloc,
            .{
                .cols = grid_size.columns,
                .rows = grid_size.rows,
                .cell_size_px = .{
                    .width = self.size.cell.width,
                    .height = self.size.cell.height,
                },
            },
        );

        // If we have size reporting enabled we need to send a report. This
        // is up to the side that replies, since the report has to match the
        // size of the pty.
        if (self.terminal_stream.handler.replies and
            self.terminal.modes.get(.in_band_size_reports))
        {
            try self.sizeReportLocked(td, .mode_2048);
        }

        break :size size;
    };

    // Mail the renderer so that it can update the GPU and re-render
    _ = self.renderer_mailbox.push(global.io(), .{ .resize = size }, .{ .forever = {} });
    self.renderer_wakeup.notify() catch {};
}

/// Make a size report.
pub fn sizeReport(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    try self.sizeReportLocked(td, style);
}

fn sizeReportLocked(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    const grid_size = self.size.grid();
    const report_size: terminalpkg.size_report.Size = .{
        .rows = grid_size.rows,
        .columns = grid_size.columns,
        .cell_width = self.size.cell.width,
        .cell_height = self.size.cell.height,
    };

    // 1024 bytes should be enough for size report since report
    // in columns and pixels.
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.size_report.encode(
        &writer,
        style,
        report_size,
    );

    try self.queueWrite(td, writer.buffered(), false);
}

/// Reset the synchronized output mode. This is usually called by timer
/// expiration from the termio thread.
pub fn resetSynchronizedOutput(self: *Termio) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.modes.set(.synchronized_output, false);
    self.renderer_wakeup.notify() catch {};
}

/// Clear the screen.
pub fn clearScreen(self: *Termio, td: *ThreadData, history: bool) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        const result = self.terminal.clearScreen(history);
        if (result == .ignored) return;

        // The backend may keep a copy of the terminal.
        self.backend.clearScreen();

        if (result != .prompt) return;
    }

    // If we reached here it means we're at a prompt, so we send a FF (0x0C)
    // to the shell so that it can repaint the screen.
    try self.queueWrite(td, &[_]u8{0x0C}, false);
}

/// Reset the terminal for the user, as opposed to for the program. Returns
/// whether linefeed mode is enabled now, since the IO thread has a copy.
pub fn reset(self: *Termio) bool {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.fullReset();

    // The backend may keep a copy of the terminal.
    self.backend.reset();

    self.terminal_stream.handler.terminalReset();
    return self.terminal.modes.get(.linefeed);
}

/// Scroll the viewport
pub fn scrollViewport(
    self: *Termio,
    scroll: terminalpkg.Terminal.ScrollViewport,
) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.scrollViewport(scroll);
}

/// Jump the viewport to the prompt.
pub fn jumpToPrompt(self: *Termio, delta: isize) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        self.terminal.screens.active.scroll(.{ .delta_prompt = delta });
    }

    try self.renderer_wakeup.notify();
}

/// Called when focus is gained or lost (when focus events are enabled)
pub fn focusGained(self: *Termio, td: *ThreadData, focused: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    const focus_event = self.renderer_state.terminal.modes.get(.focus_event);
    self.renderer_state.mutex.unlock(global.io());

    // If we have focus events enabled, we send the focus event.
    if (focus_event) {
        var buf: [terminalpkg.focus.max_encode_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        terminalpkg.focus.encode(&writer, if (focused) .gained else .lost) catch |err| {
            log.err("error encoding focus event err={}", .{err});
            return;
        };
        try self.queueWrite(td, writer.buffered(), false);
    }

    // We always notify our backend of focus changes.
    try self.backend.focusGained(td, focused);
}

/// Process output from the pty. This is the manual API that users can
/// call with pty data but it is also called by the read thread when using
/// an exec subprocess.
pub fn processOutput(self: *Termio, buf: []const u8) void {
    // We are modifying terminal state from here on out and we need
    // the lock to grab our read data.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.processOutputLocked(buf);
}

/// Process output from readdata but the lock is already held.
fn processOutputLocked(self: *Termio, buf: []const u8) void {
    // Schedule a render. We can call this first because we have the lock.
    self.terminal_stream.handler.queueRender() catch unreachable;

    // Whenever a character is typed, we ensure the cursor is in the
    // non-blink state so it is rendered if visible. If we're under
    // HEAVY read load, we don't want to send a ton of these so we
    // use a timer under the covers
    const now = std.Io.Timestamp.now(global.io(), .awake);
    cursor_reset: {
        if (self.last_cursor_reset) |last| {
            if (last.durationTo(now).toMilliseconds() <= 500) {
                break :cursor_reset;
            }
        }

        self.last_cursor_reset = now;
        _ = self.renderer_mailbox.push(global.io(), .{
            .reset_cursor_blink = {},
        }, .{ .instant = {} });
    }

    // If we have an inspector, we enter SLOW MODE because we need to
    // process a byte at a time alternating between the inspector handler
    // and the termio handler. This is very slow compared to our optimizations
    // below but at least users only pay for it if they're using the inspector.
    if (self.renderer_state.inspector) |insp| {
        for (buf, 0..) |byte, i| {
            insp.recordPtyRead(
                self.alloc,
                &self.terminal,
                buf[i .. i + 1],
            ) catch |err| {
                log.err("error recording pty read in inspector err={}", .{err});
            };

            self.terminal_stream.next(byte);
        }
    } else {
        self.terminal_stream.nextSlice(buf);
    }

    // If our stream handling caused messages to be sent to the mailbox
    // thread, then we need to wake it up so that it processes them.
    if (self.terminal_stream.handler.termio_messaged) {
        self.terminal_stream.handler.termio_messaged = false;
        self.mailbox.notify();
    }
}

/// Sends a DSR response for the current color scheme to the pty.
/// Record a Kitty clipboard protocol session grant so future requests
/// carrying the password skip the permission prompt.
pub fn kittyClipboardGrant(
    self: *Termio,
    pw: []const u8,
    dir: terminalpkg.kitty.clipboard.Grants.Direction,
) error{OutOfMemory}!void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.terminal_stream.handler.kittyClipboardGrant(pw, dir);
}

pub fn colorSchemeReport(self: *Termio, td: *ThreadData, force: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.colorSchemeReportLocked(td, force);
}

pub fn colorSchemeReportLocked(self: *Termio, td: *ThreadData, force: bool) !void {
    if (!force and !self.renderer_state.terminal.modes.get(.report_color_scheme)) {
        return;
    }
    const scheme: terminalpkg.device_status.ColorScheme = switch (self.config.conditional_state.theme) {
        .light => .light,
        .dark => .dark,
    };

    var buf: [terminalpkg.device_status.max_color_scheme_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeColorSchemeReport(&writer, scheme);
    try self.queueWrite(td, writer.buffered(), false);
}

/// Sends a visibility report to the pty. Unforced reports are only sent while
/// DEC mode 2033 is enabled.
pub fn visibilityReport(
    self: *Termio,
    td: *ThreadData,
    visible: bool,
    force: bool,
) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    if (!force and !self.renderer_state.terminal.modes.get(.report_visibility)) {
        return;
    }

    var buf: [terminalpkg.device_status.max_visibility_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeVisibilityReport(
        &writer,
        if (visible) .potentially_visible else .not_visible,
    );
    try self.queueWrite(td, writer.buffered(), false);
}

/// ThreadData is the data created and stored in the termio thread
/// when the thread is started and destroyed when the thread is
/// stopped.
///
/// All of the fields in this struct should only be read/written by
/// the termio thread. As such, a lock is not necessary.
pub const ThreadData = struct {
    /// Allocator used for the event data
    alloc: Allocator,

    /// The event loop associated with this thread. This is owned by
    /// the Thread but we have a pointer so we can queue new work to it.
    loop: *xev.Loop,

    /// The shared render state
    renderer_state: *renderer.State,

    /// Mailboxes for different threads
    surface_mailbox: apprt.surface.Mailbox,

    /// Data associated with the backend implementation (i.e. pty/exec state)
    backend: termio.backend.ThreadData,
    mailbox: *termio.Mailbox,

    pub fn deinit(self: *ThreadData) void {
        self.backend.deinit(self.alloc);
        self.* = undefined;
    }
};

/// Get information about the process(es) attached to the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Termio, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.backend.getProcessInfo(info);
}

/// A Termio with an external backend and without any threads. The messages
/// that would go to the threads stay in the mailboxes until they are taken.
const TestExternal = struct {
    const testing = std.testing;
    const App = @import("../App.zig");

    app: apprt.App,
    app_mailbox: *App.Mailbox.Queue,
    renderer_mailbox: *renderer.Thread.Mailbox,
    renderer_wakeup: xev.Async,
    renderer_mutex: std.Io.Mutex,
    renderer_state: renderer.State,
    config: configpkg.Config,
    io: Termio,
    thread_data: ThreadData,

    /// Everything that was written to the pty.
    written: std.ArrayList(u8),

    /// The last size that the pty was resized to.
    resized: ?struct { renderer.GridSize, renderer.CellSize },

    /// The number of times that the user cleared the screen.
    cleared: usize,

    /// The number of times that the user reset the terminal.
    resets: usize,

    fn create(config_fn: ?*const fn (*configpkg.Config) anyerror!void) !*TestExternal {
        const alloc = testing.allocator;
        const self = try alloc.create(TestExternal);
        errdefer alloc.destroy(self);
        self.app = .{};
        self.written = .empty;
        self.resized = null;
        self.cleared = 0;
        self.resets = 0;

        self.config = try .default(alloc);
        errdefer self.config.deinit();
        if (config_fn) |func| try func(&self.config);

        self.app_mailbox = try .create(alloc);
        errdefer self.app_mailbox.destroy(alloc);
        self.renderer_mailbox = try .create(alloc);
        errdefer self.renderer_mailbox.destroy(alloc);
        self.renderer_wakeup = try .init();
        errdefer self.renderer_wakeup.deinit();
        self.renderer_mutex = .init;
        self.renderer_state = .{
            .mutex = &self.renderer_mutex,
            .terminal = &self.io.terminal,
        };

        var mailbox: termio.Mailbox = try .initSPSC(alloc);
        errdefer mailbox.deinit(alloc);
        var derived: DerivedConfig = try .init(alloc, &self.config);
        errdefer derived.deinit();
        try self.io.init(alloc, .{
            .size = testSize(20, 5),
            .full_config = &self.config,
            .config = derived,
            .backend = .{ .external = .init(alloc, .{
                .userdata = self,
                .write = write,
                .resize = resizePty,
                .clear = clear,
                .reset = resetTerminal,
            }) },
            .mailbox = mailbox,
            .renderer_state = &self.renderer_state,
            .renderer_wakeup = self.renderer_wakeup,
            .renderer_mailbox = self.renderer_mailbox,
            .surface_mailbox = .{
                .surface = undefined,
                .app = .{ .rt_app = &self.app, .mailbox = self.app_mailbox },
            },
        });
        self.thread_data = .{
            .alloc = alloc,
            .loop = undefined,
            .renderer_state = &self.renderer_state,
            .surface_mailbox = self.io.surface_mailbox,
            .mailbox = &self.io.mailbox,
            .backend = .{ .external = {} },
        };
        self.io.queueResize(testSize(20, 5));
        return self;
    }

    fn destroy(self: *TestExternal) void {
        const alloc = testing.allocator;
        self.io.deinit();
        self.renderer_wakeup.deinit();
        self.renderer_mailbox.destroy(alloc);
        self.app_mailbox.destroy(alloc);
        self.config.deinit();
        self.written.deinit(alloc);
        alloc.destroy(self);
    }

    fn testSize(columns: u32, rows: u32) renderer.Size {
        return .{
            .screen = .{ .width = columns * 10, .height = rows * 20 },
            .cell = .{ .width = 10, .height = 20 },
            .padding = .{},
        };
    }

    fn write(ud: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
        const self: *TestExternal = @ptrCast(@alignCast(ud.?));
        self.written.appendSlice(testing.allocator, ptr[0..len]) catch @panic("OOM");
    }

    fn resizePty(
        ud: ?*anyopaque,
        columns: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
    ) callconv(.c) void {
        const self: *TestExternal = @ptrCast(@alignCast(ud.?));
        self.resized = .{
            .{ .columns = columns, .rows = rows },
            .{ .width = cell_width_px, .height = cell_height_px },
        };
    }

    fn clear(ud: ?*anyopaque) callconv(.c) void {
        const self: *TestExternal = @ptrCast(@alignCast(ud.?));
        self.cleared += 1;
    }

    fn resetTerminal(ud: ?*anyopaque) callconv(.c) void {
        const self: *TestExternal = @ptrCast(@alignCast(ud.?));
        self.resets += 1;
    }

    /// Mark where the writes were flushed.
    fn flush(ud: ?*anyopaque) callconv(.c) void {
        const self: *TestExternal = @ptrCast(@alignCast(ud.?));
        self.written.appendSlice(testing.allocator, "<flush>") catch @panic("OOM");
    }

    /// Handle the messages that can write to the pty as the IO thread does
    /// and expect them to write exactly the given bytes.
    fn expectWritten(self: *TestExternal, expected: []const u8) !void {
        const td = &self.thread_data;
        while (self.io.mailbox.spsc.queue.pop(global.io())) |msg| {
            defer msg.deinit();
            switch (msg) {
                .color_scheme_report => |v| try self.io.colorSchemeReport(td, v.force),
                .visibility_report => |v| try self.io.visibilityReport(td, v.visible, v.force),
                .size_report => |v| try self.io.sizeReport(td, v),
                .focused => |v| try self.io.focusGained(td, v),
                .write_small => |v| try self.io.queueWrite(td, v.data[0..v.len], false),
                .write_stable => |v| try self.io.queueWrite(td, v, false),
                .write_alloc => |v| try self.io.queueWrite(td, v.data, false),
                .flush => |v| v.callback(v.userdata),
                else => {},
            }
        }

        try testing.expectEqualStrings(expected, self.written.items);
        self.written.clearRetainingCapacity();
    }

    /// Take the oldest message to the surface.
    fn surfaceMessage(self: *TestExternal) ?apprt.surface.Message {
        const msg = self.app_mailbox.pop(global.io()) orelse return null;
        return msg.surface_message.message;
    }

    fn expectScreen(self: *TestExternal, expected: []const u8) !void {
        const actual = try self.io.terminal.plainString(testing.allocator);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(expected, actual);
    }
};

test "external: output is not replied to" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    // DA1, DA2, DSR, CPR, DECRQM, XTVERSION, XTWINOPS including the title,
    // color scheme and visibility queries, DECRQSS, XTGETTCAP, Kitty
    // keyboard, OSC 4, 10, and 21, and Kitty graphics.
    t.io.processOutput("a" ++
        "\x1B[c" ++ "\x1B[>c" ++ "\x1B[5n" ++ "\x1B[6n" ++ "\x1B[?6n" ++
        "\x1B[?2026$p" ++ "\x1B[>q" ++ "\x1B[14t" ++ "\x1B[18t" ++ "\x1B[21t" ++
        "\x1B[?996n" ++ "\x1B[?998n" ++ "\x1BP$qm\x1B\\" ++ "\x1BP+q544E\x1B\\" ++
        "\x1B[?u" ++ "\x1B]4;1;?\x1B\\" ++ "\x1B]10;?\x1B\\" ++
        "\x1B]21;foreground=?\x1B\\" ++ "\x1B_Gi=1,a=q,s=1,v=1,f=24;AAAA\x1B\\" ++
        "b");
    try t.expectScreen("ab");
    try t.expectWritten("");
    try std.testing.expect(t.surfaceMessage() == null);

    // Enabling these modes sends a report immediately. The other side sends
    // the ones that it knows the answer to.
    t.io.processOutput("\x1B[?2048h" ++ "\x1B[?2033h");
    try t.expectWritten("");
    t.io.processOutput("\x1B[?1004h");
    try t.expectWritten("\x1B[I");
}

test "external: clipboard requests are replied to" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    t.io.processOutput("\x1B]52;c;?\x1B\\");
    try std.testing.expectEqual(apprt.Clipboard.standard, t.surfaceMessage().?.clipboard_read);

    // An invalid write is answered before it reaches the surface.
    t.io.processOutput("\x1B]5522;type=write:id=a\x1B\\" ++
        "\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;!\x1B\\");
    try t.expectWritten("\x1B]5522;type=write:status=EINVAL:id=a\x1B\\");
}

test "external: changes of the surface are reported" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();
    const td = &t.thread_data;

    try t.io.focusGained(td, false);
    try t.io.visibilityReport(td, false, false);
    try t.io.colorSchemeReport(td, false);
    try t.expectWritten("");

    t.io.processOutput("\x1B[?1004h" ++ "\x1B[?2033h" ++ "\x1B[?2031h");
    try t.expectWritten("\x1B[I");
    try t.io.focusGained(td, false);
    try t.io.visibilityReport(td, false, false);
    try t.io.colorSchemeReport(td, false);
    try t.expectWritten("\x1B[O" ++ "\x1B[?999;2n" ++ "\x1B[?997;2n");
}

test "external: resize" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    // The owner of the pty sends the in-band report.
    t.io.processOutput("\x1B[?2048h");
    var size = TestExternal.testSize(30, 6);
    t.io.queueResize(size);
    try t.io.resize(&t.thread_data, size);
    try std.testing.expectEqual(.{ size.grid(), size.cell }, t.resized.?);
    try std.testing.expectEqual(30, t.io.terminal.cols);
    try std.testing.expectEqual(6, t.io.terminal.rows);
    try t.expectWritten("");

    // The cells can change without the grid, and aren't what results from
    // dividing the screen since that doesn't have to be a multiple of them.
    size.cell = .{ .width = 9, .height = 18 };
    size.screen = .{ .width = 30 * 9 + 8, .height = 6 * 18 + 17 };
    t.io.queueResize(size);
    try t.io.resize(&t.thread_data, size);
    try std.testing.expectEqual(renderer.GridSize{ .columns = 30, .rows = 6 }, t.resized.?[0]);
    try std.testing.expectEqual(size.cell, t.resized.?[1]);
}

test "external: resize changes the size while it holds the lock" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();
    t.io.queueResize(TestExternal.testSize(30, 6));

    const mutex = t.renderer_state.mutex;
    mutex.lockUncancelable(global.io());
    const thread = thread: {
        errdefer mutex.unlock(global.io());
        break :thread try std.Thread.spawn(.{}, struct {
            fn main(test_: *TestExternal) void {
                test_.io.resize(&test_.thread_data, TestExternal.testSize(30, 6)) catch
                    @panic("resize failed");
            }
        }.main, .{t});
    };

    // Everything that happens before taking the lock has now happened.
    while (mutex.state.load(.acquire) != .contended) std.atomic.spinLoopHint();
    const size = t.io.size;
    mutex.unlock(global.io());
    thread.join();

    try std.testing.expectEqual(TestExternal.testSize(20, 5), size);
    try std.testing.expectEqual(TestExternal.testSize(30, 6), t.io.size);
}

test "external: clear screen" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();
    const td = &t.thread_data;

    t.io.processOutput("1\r\n2");
    try t.io.clearScreen(td, true);
    try t.expectScreen("2");
    try std.testing.expectEqual(1, t.cleared);
    try t.expectWritten("");

    // At a prompt, the shell is asked to repaint it.
    t.io.processOutput("\r\n\x1B]133;A\x1B\\$ \x1B]133;B\x1B\\");
    try t.io.clearScreen(td, true);
    try t.expectScreen("");
    try std.testing.expectEqual(2, t.cleared);
    try t.expectWritten("\x0C");

    // The alternate screen isn't cleared, so there's nothing to tell.
    t.io.processOutput("\x1B[?1049ha");
    try t.io.clearScreen(td, true);
    try t.expectScreen("a");
    try std.testing.expectEqual(2, t.cleared);
}

test "external: reset" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    t.io.processOutput("1\x1B[?1049h\x1B[?2004h2");
    try std.testing.expect(!t.io.reset());
    try t.expectScreen("");
    try std.testing.expect(!t.io.terminal.modes.get(.bracketed_paste));
    try std.testing.expectEqual(1, t.resets);
    try t.expectWritten("");
    try std.testing.expect(t.surfaceMessage() == null);

    // This also ends what isn't part of the terminal.
    t.io.processOutput("\x1B[20h" ++ "\x1B]22;pointer\x1B\\" ++ "\x1B]5522;type=write\x1B\\");
    try std.testing.expectEqual(.pointer, t.surfaceMessage().?.set_mouse_shape);
    try t.io.kittyClipboardGrant("pw", .read);
    const handler = &t.io.terminal_stream.handler;
    try std.testing.expect(handler.kitty_clipboard_write != null);
    try std.testing.expect(!t.io.reset());
    try std.testing.expectEqual(.text, t.io.terminal.mouse_shape);
    try std.testing.expectEqual(.text, t.surfaceMessage().?.set_mouse_shape);
    try std.testing.expect(t.surfaceMessage() == null);
    try std.testing.expect(handler.kitty_clipboard_write == null);
    try std.testing.expectEqual(0, handler.kitty_clipboard_grants.entries.items.len);
    try std.testing.expectEqual(2, t.resets);

    // The program did this one, so the owner of the pty sees it too.
    t.io.processOutput("\x1Bc");
    try std.testing.expectEqual(2, t.resets);
}

test "external: reset doesn't wait for the app" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    t.io.processOutput("a" ++ "\x1B]22;pointer\x1B\\");
    while (t.io.surface_mailbox.push(
        .{ .set_mouse_shape = .pointer },
        .{ .instant = {} },
    ) > 0) {}

    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, struct {
        fn main(io: *Termio, done_: *std.atomic.Value(bool)) void {
            _ = io.reset();
            done_.store(true, .release);
        }
    }.main, .{ &t.io, &done });

    // If it waits, make space so that this fails instead of never ending.
    const waited = while (!done.load(.acquire)) {
        t.app_mailbox.mutex.lockUncancelable(global.io());
        defer t.app_mailbox.mutex.unlock(global.io());
        if (t.app_mailbox.not_full_waiters > 0) break true;
    } else false;
    if (waited) _ = t.surfaceMessage();
    thread.join();
    try std.testing.expect(!waited);

    // The surface wasn't told about another shape, so there must not be one.
    try t.expectScreen("");
    try std.testing.expectEqual(.pointer, t.io.terminal.mouse_shape);
    while (t.surfaceMessage()) |msg| {
        try std.testing.expectEqual(.pointer, msg.set_mouse_shape);
    }

    // With space, the next reset changes both.
    _ = t.io.reset();
    try std.testing.expectEqual(.text, t.io.terminal.mouse_shape);
    try std.testing.expectEqual(.text, t.surfaceMessage().?.set_mouse_shape);
}

test "external: flush comes after the writes before it" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    const long: []const u8 = "a write that is too long to be stored in the message itself";
    t.io.queueMessage(.{ .write_stable = "a" }, .unlocked);
    t.io.queueMessage(try .writeReq(std.testing.allocator, long), .unlocked);
    t.io.queueMessage(.{ .flush = .{ .callback = TestExternal.flush, .userdata = t } }, .unlocked);
    t.io.queueMessage(.{ .write_stable = "b" }, .unlocked);
    try t.expectWritten("a" ++ long ++ "<flush>" ++ "b");
    try t.expectWritten("");
}

test "external: flush after the command exited" {
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    try std.testing.expect(t.io.backend.external.processExit(&.{}, true));
    t.io.queueMessage(.{ .write_stable = "a" }, .unlocked);
    t.io.queueMessage(.{ .flush = .{ .callback = TestExternal.flush, .userdata = t } }, .unlocked);
    try t.expectWritten("<flush>");
}

test "external: images are only loaded from the output" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    // This has the name and the directory that a temporary file must have.
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const path = try alloc.print(
        "/tmp/ghostty-test-{s}-tty-graphics-protocol-image.data",
        .{tmp_dir.sub_path},
    );
    defer alloc.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "abc" });
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const output = try alloc.print(
        "\x1B_Ga=t,i=1,f=24,s=1,v=1,t=f;{0b64}\x1B\\" ++
            "\x1B_Ga=t,i=2,f=24,s=1,v=1,t=t;{0b64}\x1B\\" ++
            "\x1B_Ga=t,i=3,f=24,s=1,v=1,t=d;{1b64}\x1B\\",
        .{ path, "abc" },
    );
    defer alloc.free(output);

    const snapshot = try testSnapshot(.{ .cols = 20, .rows = 5 }, "", .ground);
    defer alloc.free(snapshot);

    for (0..4) |i| {
        switch (i) {
            0 => {},
            1 => _ = t.io.reset(),
            2 => {
                var config: DerivedConfig = try .init(alloc, &t.config);
                try t.io.changeConfig(&t.thread_data, &config);
            },
            3 => try t.io.restoreSnapshot(snapshot),
            else => unreachable,
        }

        for ([_][]const u8{ "", "\x1B[?1049h" }) |screen| {
            t.io.processOutput(screen);
            t.io.processOutput(output);
            const images = &t.io.terminal.screens.active.kitty_images;
            try testing.expect(images.imageById(1) == null);
            try testing.expect(images.imageById(2) == null);
            try testing.expect(images.imageById(3) != null);
            try std.Io.Dir.cwd().access(io, path, .{});
        }
        t.io.processOutput("\x1B[?1049l");
    }
}

test "external: configured input is not sent" {
    const t: *TestExternal = try .create(&struct {
        fn func(config: *configpkg.Config) !void {
            try config.input.parseCLI(config.arenaAlloc(), "raw:hello");
        }
    }.func);
    defer t.destroy();

    try std.testing.expectEqual(1, t.config.input.list.items.len);
    try std.testing.expect(t.io.thread_enter_state == null);
}

/// Encode a snapshot of a terminal that received the given output, in the
/// same way as the owner of an external pty.
fn testSnapshot(
    opts: terminalpkg.Terminal.Options,
    output: []const u8,
    continuation: terminalpkg.snapshot.Continuation,
) ![]const u8 {
    const alloc = std.testing.allocator;
    var t: terminalpkg.Terminal = try .init(std.testing.io, alloc, opts);
    defer t.deinit(alloc);
    t.width_px = @as(u32, t.cols) * 7;
    t.height_px = @as(u32, t.rows) * 15;
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice(output);

    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    try terminalpkg.snapshot.encode(alloc, &writer.writer, &t, .{ .continuation = continuation });
    return try writer.toOwnedSlice();
}

test "external: restore snapshot" {
    const testing = std.testing;
    const t: *TestExternal = try .create(&struct {
        fn func(config: *configpkg.Config) !void {
            config.foreground = .{ .r = 1, .g = 2, .b = 3 };
            config.@"cursor-style" = .bar;
        }
    }.func);
    defer t.destroy();

    // Leave the replaced terminal with a scrollback, on the alternate
    // screen, and in the middle of a sequence.
    for (0..10) |_| t.io.processOutput("old\r\n");
    t.io.processOutput("\x1B[?1049h" ++ "\x1BP+q54");
    const old_generation = t.io.terminal.screens.generation(.primary);
    t.io.terminal.flags.focused = false;
    t.io.terminal.flags.visible = false;
    t.io.terminal.flags.password_input = true;

    const snapshot = try testSnapshot(
        .{ .cols = 8, .rows = 3 },
        "\x1B[?1004h" ++ "\x1B[?2026h" ++ "\x1B[20h" ++ "new long line",
        .{ .bytes = "\x1B[3" },
    );
    defer testing.allocator.free(snapshot);
    try t.io.restoreSnapshot(snapshot);

    // The contents are reflowed to our size and the sequence goes on.
    t.io.processOutput("1m!");
    try testing.expectEqual(20, t.io.terminal.cols);
    try testing.expectEqual(5, t.io.terminal.rows);
    try t.expectScreen("new long line!");
    try testing.expect(t.io.terminal.modes.get(.linefeed));
    try testing.expect(!t.io.terminal.modes.get(.synchronized_output));

    // References into the replaced screens are stale.
    try testing.expect(t.io.terminal.screens.generation(.primary) != old_generation);

    // Our configuration and state are kept.
    const expected_fg: terminalpkg.color.RGB = .{ .r = 1, .g = 2, .b = 3 };
    try testing.expectEqual(expected_fg, t.io.terminal.colors.foreground.get().?);
    try testing.expectEqual(.bar, t.io.terminal.screens.active.cursor.cursor_style);
    try testing.expect(t.io.terminal.modes.default.grapheme_cluster);
    try testing.expect(!t.io.terminal.flags.focused);
    try testing.expect(!t.io.terminal.flags.visible);
    try testing.expect(t.io.terminal.flags.password_input);
}

test "external: restore snapshot before the surface has a size" {
    const testing = std.testing;
    const t: *TestExternal = try .create(null);
    defer t.destroy();
    t.io.backend.external.size = null;

    // Nobody learns about a size that isn't the one of the surface.
    try t.io.resize(&t.thread_data, TestExternal.testSize(10, 3));
    try testing.expect(t.resized == null);
    try testing.expectEqual(20, t.io.terminal.cols);

    const snapshot = try testSnapshot(
        .{ .cols = 30, .rows = 8 },
        "\x1B[?1049h" ++ "\x1B[?2026h" ++ "\x1B[8;26Hright",
        .ground,
    );
    defer testing.allocator.free(snapshot);
    try t.io.restoreSnapshot(snapshot);
    const expected = "\n\n\n\n\n\n\n" ++ "                         right";
    try testing.expectEqual(30, t.io.terminal.cols);
    try testing.expectEqual(8, t.io.terminal.rows);
    try testing.expectEqual(30 * 7, t.io.terminal.width_px);
    try testing.expectEqual(8 * 15, t.io.terminal.height_px);
    try t.expectScreen(expected);
    try testing.expect(!t.io.terminal.modes.get(.synchronized_output));

    // This returns to our size, which must be the one of the snapshot too.
    t.io.processOutput("\x1B[?40h");
    try t.expectScreen(expected);

    // The pty learns about the first real size, even if nothing changes.
    try testing.expect(t.resized == null);
    const size = TestExternal.testSize(30, 8);
    t.io.queueResize(size);
    try t.io.resize(&t.thread_data, size);
    try testing.expectEqual(.{ size.grid(), size.cell }, t.resized.?);
    try t.expectScreen(expected);
}

test "external: restore snapshot while a resize is delayed" {
    const testing = std.testing;
    const t: *TestExternal = try .create(null);
    defer t.destroy();
    const size = TestExternal.testSize(30, 8);
    t.io.queueResize(size);

    const snapshot = try testSnapshot(
        .{ .cols = 30, .rows = 8 },
        "\x1B[?1049h" ++ "\x1B[8;26Hright",
        .ground,
    );
    defer testing.allocator.free(snapshot);
    try t.io.restoreSnapshot(snapshot);
    const expected = "\n\n\n\n\n\n\n" ++ "                         right";
    try t.expectScreen(expected);

    // The message can be one from before the latest size.
    try t.io.resize(&t.thread_data, TestExternal.testSize(20, 5));
    try testing.expectEqual(.{ size.grid(), size.cell }, t.resized.?);
    try t.expectScreen(expected);
}

test "external: restore snapshot keeps how a prompt is redrawn" {
    const testing = std.testing;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "\x1B]133;A;redraw=0\x1B\\", "a\nb" },
        .{ "\x1B]133;A;redraw=1\x1B\\", "" },
        .{ "\x1B]133;A;redraw=last\x1B\\", "a" },
    }) |case| {
        const output = try std.mem.concat(
            testing.allocator,
            u8,
            &.{ case[0], "a\r\nb\x1B]133;B\x1B\\" },
        );
        defer testing.allocator.free(output);
        const snapshot = try testSnapshot(.{ .cols = 20, .rows = 5 }, output, .ground);
        defer testing.allocator.free(snapshot);

        const t: *TestExternal = try .create(null);
        defer t.destroy();
        try t.io.restoreSnapshot(snapshot);
        try t.expectScreen("a\nb");
        const size = TestExternal.testSize(30, 5);
        t.io.queueResize(size);
        try t.io.resize(&t.thread_data, size);
        try t.expectScreen(case[1]);
    }
}

test "external: restore snapshot keeps the scrollback limits" {
    const testing = std.testing;
    const line = @as([40]u8, @splat('a')) ++ "\r\n";
    const lines: [2000][line.len]u8 = @splat(line.*);
    const output = std.mem.asBytes(&lines);

    // The snapshot is within its own limits, but wouldn't be anymore after
    // reflowing it to our size.
    {
        const t: *TestExternal = try .create(&struct {
            fn func(config: *configpkg.Config) !void {
                config.@"scrollback-limit-bytes" = .{ .value = 10_000_000 };
                config.@"scrollback-limit-lines" = .{ .value = 5000 };
            }
        }.func);
        defer t.destroy();
        const snapshot = try testSnapshot(.{
            .cols = 40,
            .rows = 5,
            .max_scrollback_bytes = null,
            .max_scrollback_lines = 2000,
        }, output, .ground);
        defer testing.allocator.free(snapshot);
        try t.io.restoreSnapshot(snapshot);

        const pages = &t.io.terminal.screens.get(.primary).?.pages;
        try testing.expectEqual(10_000_000, pages.limits.bytes.explicit);
        try testing.expectEqual(5000, pages.limits.lines.explicit);
        try testing.expectEqual(4001, pages.total_rows);
    }

    // No scrollback here, even if there's some in the snapshot.
    const t: *TestExternal = try .create(&struct {
        fn func(config: *configpkg.Config) !void {
            config.@"scrollback-limit-bytes" = .{ .value = 0 };
        }
    }.func);
    defer t.destroy();
    const snapshot = try testSnapshot(.{ .cols = 40, .rows = 5 }, output, .ground);
    defer testing.allocator.free(snapshot);
    try t.io.restoreSnapshot(snapshot);
    t.io.processOutput(output);
    try testing.expectEqual(5, t.io.terminal.screens.get(.primary).?.pages.total_rows);
}

test "external: restore snapshot keeps the cursor blinking of the program" {
    const testing = std.testing;
    inline for ([_]?bool{ null, true, false }) |configured| {
        const t: *TestExternal = try .create(&struct {
            fn func(config: *configpkg.Config) !void {
                config.@"cursor-style-blink" = configured;
            }
        }.func);
        defer t.destroy();

        // The default of the owner can be from an older configuration.
        const default = configured orelse true;
        for ([_]struct { ?bool, []const u8, bool }{
            .{ null, "", default },
            .{ true, "", default },
            .{ false, "", default },
            .{ null, "\x1B[?12l", false },
            .{ true, "\x1B[?12l", false },
            .{ false, "\x1B[?12h", true },
            .{ true, "\x1B[6 q" ++ "\x1B[?12s" ++ "\x1B[0 q" ++ "\x1B[?12r", false },
            .{ false, "\x1B[5 q" ++ "\x1B[?12s" ++ "\x1B[0 q" ++ "\x1B[?12r", true },
            .{ true, "\x1B[5 q", true },
            .{ true, "\x1B[6 q", false },
            .{ false, "\x1B[5 q", true },
            .{ false, "\x1B[6 q", false },
        }) |case| {
            const owner_default, const output, const expected = case;
            const snapshot = try testSnapshot(
                .{ .cols = 20, .rows = 5, .default_cursor_blink = owner_default },
                output,
                .ground,
            );
            defer testing.allocator.free(snapshot);
            try t.io.restoreSnapshot(snapshot);
            try testing.expectEqual(expected, t.io.terminal.modes.get(.cursor_blinking));

            // The program can still return to the default, which is ours.
            t.io.processOutput("\x1B[0 q");
            try testing.expectEqual(default, t.io.terminal.modes.get(.cursor_blinking));
        }
    }
}

test "external: restore snapshot reports the state of the surface" {
    const testing = std.testing;
    const t: *TestExternal = try .create(null);
    defer t.destroy();
    t.io.terminal.flags.focused = false;
    t.io.terminal.flags.visible = false;

    {
        const snapshot = try testSnapshot(.{ .cols = 20, .rows = 5 }, "", .ground);
        defer testing.allocator.free(snapshot);
        try t.io.restoreSnapshot(snapshot);
        try t.expectWritten("");
    }

    const snapshot = try testSnapshot(
        .{ .cols = 20, .rows = 5 },
        "\x1B[?1004h" ++ "\x1B[?2033h" ++ "\x1B[?2031h" ++ "\x1B[?2048h",
        .ground,
    );
    defer testing.allocator.free(snapshot);
    try t.io.restoreSnapshot(snapshot);
    try t.expectWritten("\x1B[O" ++ "\x1B[?999;2n" ++ "\x1B[?997;2n");
}

test "external: restore snapshot notifies the surface" {
    const testing = std.testing;
    const t: *TestExternal = try .create(null);
    defer t.destroy();

    // The pwd is a URL in the snapshot but a path here.
    {
        const snapshot = try testSnapshot(
            .{ .cols = 20, .rows = 5 },
            "\x1B]2;title\x1B\\" ++ "\x1B]7;file://localhost/a%20b\x1B\\" ++ "\x1B[?1000h",
            .ground,
        );
        defer testing.allocator.free(snapshot);
        try t.io.restoreSnapshot(snapshot);
        try testing.expectEqualStrings("title", std.mem.sliceTo(&t.surfaceMessage().?.set_title, 0));
        const pwd = t.surfaceMessage().?.pwd_change;
        defer pwd.deinit();
        try testing.expectEqualStrings("/a b", pwd.slice());
        try testing.expectEqual(.default, t.surfaceMessage().?.set_mouse_shape);
        try testing.expect(t.surfaceMessage() == null);
        try testing.expectEqualStrings("/a b", t.io.terminal.getPwd().?);
    }

    // A title and pwd that are gone are cleared, but only once.
    const snapshot = try testSnapshot(.{ .cols = 20, .rows = 5 }, "", .ground);
    defer testing.allocator.free(snapshot);
    try t.io.restoreSnapshot(snapshot);
    try testing.expectEqualStrings("", std.mem.sliceTo(&t.surfaceMessage().?.set_title, 0));
    try testing.expectEqualStrings("", std.mem.sliceTo(&t.surfaceMessage().?.set_title, 0));
    try testing.expectEqualStrings("", t.surfaceMessage().?.pwd_change.slice());
    try testing.expectEqual(.text, t.surfaceMessage().?.set_mouse_shape);
    try testing.expect(t.surfaceMessage() == null);
    try t.io.restoreSnapshot(snapshot);
    try testing.expectEqual(.text, t.surfaceMessage().?.set_mouse_shape);
    try testing.expect(t.surfaceMessage() == null);
}

test "external: restore snapshot with a pwd that isn't accepted" {
    const testing = std.testing;
    for ([_][]const u8{
        "file://not-this-host.example/a",
        "file:///a",
        "/a",
    }) |url| {
        const t: *TestExternal = try .create(null);
        defer t.destroy();
        t.io.processOutput("\x1B]7;file://localhost/old\x1B\\");
        try testing.expectEqualStrings("/old", t.surfaceMessage().?.pwd_change.slice());
        try testing.expectEqualStrings("/old", std.mem.sliceTo(&t.surfaceMessage().?.set_title, 0));
        try testing.expect(t.surfaceMessage() == null);

        const output = try testing.allocator.print("\x1B]7;{s}\x1B\\", .{url});
        defer testing.allocator.free(output);
        const snapshot = try testSnapshot(.{ .cols = 20, .rows = 5 }, output, .ground);
        defer testing.allocator.free(snapshot);
        try t.io.restoreSnapshot(snapshot);

        // The title was the pwd, so it's gone as well.
        try testing.expect(t.io.terminal.getPwd() == null);
        try testing.expectEqualStrings("", std.mem.sliceTo(&t.surfaceMessage().?.set_title, 0));
        try testing.expectEqualStrings("", std.mem.sliceTo(&t.surfaceMessage().?.set_title, 0));
        try testing.expectEqualStrings("", t.surfaceMessage().?.pwd_change.slice());
        try testing.expectEqual(.text, t.surfaceMessage().?.set_mouse_shape);
        try testing.expect(t.surfaceMessage() == null);
    }
}

test "external: failing to restore a snapshot changes nothing" {
    const testing = std.testing;
    const t: *TestExternal = try .create(null);
    defer t.destroy();
    t.io.processOutput("old\x1B[3");

    const long = try testing.allocator.alloc(u8, snapshot_continuation_max_bytes + 1);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    @memcpy(long[0..2], "\x1B]");
    const too_long = try testSnapshot(.{ .cols = 20, .rows = 5 }, "new", .{ .bytes = long });
    defer testing.allocator.free(too_long);
    const snapshot = try testSnapshot(.{ .cols = 20, .rows = 5 }, "new", .ground);
    defer testing.allocator.free(snapshot);

    for ([_][]const u8{
        "",
        "nonsense",
        too_long,
        snapshot[0 .. snapshot.len - 1],
    }) |data| {
        if (t.io.restoreSnapshot(data)) |_| return error.TestUnexpectedResult else |_| {}
        try testing.expect(t.surfaceMessage() == null);
    }
    t.io.processOutput("1m!");
    try t.expectScreen("old!");
}

test "external: restore snapshot in the middle of any sequence" {
    const testing = std.testing;
    const snapshot = try testSnapshot(.{ .cols = 20, .rows = 5 }, "new", .ground);
    defer testing.allocator.free(snapshot);

    // Each of these leaves something behind in the parser or handler.
    for ([_][]const u8{
        "\x1B",
        "\x1B[1;2",
        "\x1B]2;title",
        "\x1BP+q54",
        "\x1BP1000p%begin 1 1 1\n",
        "\x1B_Gi=1,f=24,s=1,v=1;AAAA",
        "\x1B]5522;type=write:id=a\x1B\\",
        "\xE3\x81",
    }) |unfinished| {
        const t: *TestExternal = try .create(null);
        defer t.destroy();
        t.io.processOutput(unfinished);
        try t.io.restoreSnapshot(snapshot);

        // tmux control mode can be entered again.
        t.io.processOutput("!\x1BP1000p\x1B\\!");
        try t.expectScreen("new!!");
        try testing.expect(t.io.terminal_stream.handler.kitty_clipboard_write == null);
        while (t.surfaceMessage()) |_| {}
    }
}

test "readInitialInput reads strings and files in order" {
    const testing = std.testing;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "input", .data = "b\x00" });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp_dir.dir.realPathFile(testing.io, "input", &path_buf)];

    var config: configpkg.Config = try .default(testing.allocator);
    defer config.deinit();
    const config_alloc = config.arenaAlloc();
    {
        const input = try readInitialInput(testing.allocator, &config);
        defer testing.allocator.free(input);
        try testing.expectEqualStrings("", input);
    }

    try config.input.parseCLI(config_alloc, "raw:a\\n");
    try config.input.parseCLI(config_alloc, try config_alloc.print("path:{s}", .{path}));
    try config.input.parseCLI(config_alloc, "raw:c");
    {
        const input = try readInitialInput(testing.allocator, &config);
        defer testing.allocator.free(input);
        try testing.expectEqualStrings("a\nb\x00c", input);
    }

    try config.input.parseCLI(config_alloc, "path:/nonexistent/input");
    try testing.expectError(error.InputNotFound, readInitialInput(testing.allocator, &config));
}
