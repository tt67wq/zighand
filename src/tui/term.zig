//! M3 terminal raw layer. Contract: docs/m3-term-interface.md.
//! Semantics borrowed from fx src/ui/shell_runtime.zig TerminalState
//! (raw-mode flag list, SIGWINCH install/uninstall, isatty checks).
const std = @import("std");
const builtin = @import("builtin");
const layout = @import("layout.zig");
const sequences = @import("sequences.zig");

pub const Key = union(enum) {
    char: u21,
    enter,
    backspace,
    delete,
    tab,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    ctrl_a,
    ctrl_e,
    ctrl_c,
    ctrl_d,
    ctrl_k,
    ctrl_u,
    ctrl_w,
    ctrl_l,
    alt_b,
    alt_f,
    alt_backspace,
    unknown,
};

pub const ParseResult = struct {
    key: Key,
    consumed: usize,
};

fn result(key: Key, consumed: usize) ParseResult {
    return .{ .key = key, .consumed = consumed };
}

/// Pure function: parse one key press from the head of a byte stream.
/// Incomplete sequences return consumed=0 (caller waits for more bytes);
/// unrecognized ESC sequences consume the whole sequence and return
/// .unknown without eating subsequent normal input.
pub fn parseKey(bytes: []const u8) ParseResult {
    if (bytes.len == 0) return result(.unknown, 0);
    const b = bytes[0];
    if (b == 0x1b) return parseEscape(bytes);
    switch (b) {
        '\r', '\n' => return result(.enter, 1),
        '\t' => return result(.tab, 1),
        0x7f, 0x08 => return result(.backspace, 1),
        else => {},
    }
    if (b < 0x20) return result(ctrlKey(b), 1);
    if (b < 0x80) return result(.{ .char = b }, 1);
    // UTF-8 lead byte: decode once the full codepoint has arrived.
    const len = std.unicode.utf8ByteSequenceLength(b) catch return result(.unknown, 1);
    if (bytes.len < len) return result(.unknown, 0);
    const cp = std.unicode.utf8Decode(bytes[0..len]) catch return result(.unknown, 1);
    return result(.{ .char = cp }, len);
}

/// Ctrl letters \x01..\x1a; unlisted ones are .unknown with consumed=1.
/// Tab (\x09), enter (\x0a/\x0d) and ctrl+backspace (\x08) are handled
/// by parseKey before this table.
fn ctrlKey(b: u8) Key {
    return switch (b) {
        0x01 => .ctrl_a,
        0x03 => .ctrl_c,
        0x04 => .ctrl_d,
        0x05 => .ctrl_e,
        0x0b => .ctrl_k,
        0x0c => .ctrl_l,
        0x15 => .ctrl_u,
        0x17 => .ctrl_w,
        else => .unknown,
    };
}

fn parseEscape(bytes: []const u8) ParseResult {
    if (bytes.len == 1) return result(.escape, 0); // lone ESC: wait for more
    switch (bytes[1]) {
        '[' => return parseCsi(bytes),
        'O' => {
            if (bytes.len < 3) return result(.unknown, 0);
            return result(switch (bytes[2]) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                else => .unknown,
            }, 3);
        },
        'b' => return result(.alt_b, 2),
        'f' => return result(.alt_f, 2),
        0x7f => return result(.alt_backspace, 2),
        else => return result(.escape, 1),
    }
}

/// CSI: ESC [ params... intermediates... final(0x40..0x7e). An unfinished
/// sequence asks for more bytes; an unrecognized one consumes exactly its
/// own span so following input parses normally.
fn parseCsi(bytes: []const u8) ParseResult {
    var i: usize = 2;
    while (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x3f) : (i += 1) {}
    while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x2f) : (i += 1) {}
    if (i >= bytes.len) return result(.unknown, 0);
    const final = bytes[i];
    if (final < 0x40 or final > 0x7e) return result(.unknown, i + 1);
    const params = bytes[2..i];
    const key: Key = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        '~' => blk: {
            if (params.len != 1) break :blk .unknown;
            break :blk switch (params[0]) {
                '1' => .home,
                '3' => .delete,
                '4' => .end,
                else => .unknown,
            };
        },
        else => .unknown,
    };
    return result(key, i + 1);
}

// Alt-screen entry is not vendored in sequences.zig (only the leave side
// is); the enter constant lives here until the mainline vendors it.
const alternate_screen_enter_sequence = "\x1b[?1049h\x1b[?25l";

var winch_target: ?*std.atomic.Value(bool) = null;

/// Async-signal-safe: only flips the atomic flag; the main loop polls it
/// and calls queryLayout itself.
fn winchHandler(_: std.posix.SIG) callconv(.c) void {
    if (winch_target) |flag| flag.store(true, .release);
}

fn vminIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 6,
        else => 16,
    };
}

fn vtimeIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 5,
        else => 17,
    };
}

/// Blocking write of a short control sequence to stdout; retries EINTR
/// and partial writes.
fn writeStdoutAll(bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = std.c.write(std.posix.STDOUT_FILENO, bytes.ptr + off, bytes.len - off);
        if (rc < 0) {
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
        if (rc == 0) return error.WriteFailed;
        off += @intCast(rc);
    }
}

fn writeStdoutAllIgnoreErrors(bytes: []const u8) void {
    writeStdoutAll(bytes) catch {};
}

pub const Term = struct {
    stdin_fd: std.posix.fd_t,
    original_termios: std.posix.termios,
    raw_enabled: bool,
    winch_flag: *std.atomic.Value(bool),
    old_winch_action: ?std.posix.Sigaction,
    signal_installed: bool,
    alt_screen_active: bool = false,

    /// isatty(stdin)+isatty(stdout); TERM=dumb is rejected because the TUI
    /// draws with cursor movement that dumb terminals lack.
    pub fn ensureInteractive() !void {
        if (std.c.isatty(std.posix.STDIN_FILENO) == 0 or std.c.isatty(std.posix.STDOUT_FILENO) == 0) {
            return error.NotATerminal;
        }
        if (std.c.getenv("TERM")) |term| {
            if (std.mem.eql(u8, std.mem.span(term), "dumb")) return error.DumbTerminal;
        }
    }

    /// Capture original termios -> raw mode (fx enableRawMode flag list,
    /// ISIG=false so Ctrl+C arrives as a byte) -> install SIGWINCH handler.
    pub fn init(winch_flag: *std.atomic.Value(bool)) !Term {
        try ensureInteractive();
        const fd = std.posix.STDIN_FILENO;
        const original = try std.posix.tcgetattr(fd);

        var self: Term = .{
            .stdin_fd = fd,
            .original_termios = original,
            .raw_enabled = false,
            .winch_flag = winch_flag,
            .old_winch_action = null,
            .signal_installed = false,
        };
        errdefer self.deinit();

        var raw = original;
        raw.iflag.BRKINT = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INLCR = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;
        raw.cflag.CSIZE = .CS8;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        const vmin_idx = vminIndex();
        const vtime_idx = vtimeIndex();
        if (vmin_idx < raw.cc.len and vtime_idx < raw.cc.len) {
            raw.cc[vmin_idx] = 1;
            raw.cc[vtime_idx] = 0;
        }
        try std.posix.tcsetattr(fd, .NOW, raw);
        self.raw_enabled = true;

        winch_target = winch_flag;
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = winchHandler },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        };
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.WINCH, &act, &old);
        self.old_winch_action = old;
        self.signal_installed = true;

        return self;
    }

    /// Leave alt screen first, then restore termios, then uninstall
    /// SIGWINCH. Idempotent; safe on error paths.
    pub fn deinit(self: *Term) void {
        self.leaveAltScreen();
        if (self.raw_enabled) {
            // .NOW, not .FLUSH: TCSAFLUSH waits for pending tty output to
            // drain, which blocks forever when nobody reads the master side
            // (e.g. a PTY test harness that stopped draining before exit).
            std.posix.tcsetattr(self.stdin_fd, .NOW, self.original_termios) catch {};
            self.raw_enabled = false;
        }
        if (self.signal_installed) {
            if (self.old_winch_action) |old| {
                std.posix.sigaction(std.posix.SIG.WINCH, &old, null);
            }
            self.signal_installed = false;
            self.old_winch_action = null;
            winch_target = null;
        }
    }

    /// Enter alt screen + hide cursor, written to stdout.
    pub fn enterAltScreen(self: *Term) !void {
        if (self.alt_screen_active) return;
        try writeStdoutAll(alternate_screen_enter_sequence);
        self.alt_screen_active = true;
    }

    pub fn leaveAltScreen(self: *Term) void {
        if (!self.alt_screen_active) return;
        writeStdoutAllIgnoreErrors(sequences.alternate_screen_leave_sequence ++ "\x1b[?25h");
        self.alt_screen_active = false;
    }

    /// ioctl TIOCGWINSZ via sequences.queryLayout; footer_rows is the
    /// fixed bottom region height.
    pub fn queryLayout(self: *const Term, footer_rows: u16) !layout.Layout {
        return sequences.queryLayout(self.stdin_fd, footer_rows);
    }
};
