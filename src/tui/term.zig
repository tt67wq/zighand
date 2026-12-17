//! M3 terminal raw layer. Contract: docs/m3-term-interface.md.
//! Implemented by the m3-term worker; this stub only fixes the pub surface
//! so the red contract tests compile-fail until the real implementation lands.
const std = @import("std");
const layout = @import("layout.zig");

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

pub fn parseKey(bytes: []const u8) ParseResult {
    _ = bytes;
    @panic("term.parseKey not implemented (m3-term)");
}

pub const Term = struct {
    stdin_fd: std.posix.fd_t,
    original_termios: std.posix.termios,
    raw_enabled: bool,
    winch_flag: *std.atomic.Value(bool),
    old_winch_action: ?std.posix.Sigaction,
    signal_installed: bool,

    pub fn ensureInteractive() !void {
        @panic("Term.ensureInteractive not implemented (m3-term)");
    }

    pub fn init(winch_flag: *std.atomic.Value(bool)) !Term {
        _ = winch_flag;
        @panic("Term.init not implemented (m3-term)");
    }

    pub fn deinit(self: *Term) void {
        _ = self;
    }

    pub fn enterAltScreen(self: *Term) !void {
        _ = self;
        @panic("Term.enterAltScreen not implemented (m3-term)");
    }

    pub fn leaveAltScreen(self: *Term) void {
        _ = self;
    }

    pub fn queryLayout(self: *const Term, footer_rows: u16) !layout.Layout {
        _ = self;
        _ = footer_rows;
        @panic("Term.queryLayout not implemented (m3-term)");
    }
};
