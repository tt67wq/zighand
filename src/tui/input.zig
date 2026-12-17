//! M3 minimal line editor. Contract: docs/m3-input-interface.md.
//! Implemented by the m3-input worker; this stub only fixes the pub surface.
const std = @import("std");
const term = @import("term.zig");

pub const Editor = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8),
    cursor: usize,
    history: std.ArrayList([]const u8),
    hist_pos: ?usize,
    saved_draft: ?[]const u8,
    interrupted: bool,

    pub fn init(alloc: std.mem.Allocator) Editor {
        _ = alloc;
        @panic("Editor.init not implemented (m3-input)");
    }

    pub fn deinit(self: *Editor) void {
        _ = self;
    }

    pub fn feed(self: *Editor, key: term.Key) !bool {
        _ = self;
        _ = key;
        @panic("Editor.feed not implemented (m3-input)");
    }

    pub fn takeText(self: *Editor) ![]const u8 {
        _ = self;
        @panic("Editor.takeText not implemented (m3-input)");
    }

    pub fn insertPaste(self: *Editor, bytes: []const u8) !void {
        _ = self;
        _ = bytes;
        @panic("Editor.insertPaste not implemented (m3-input)");
    }

    pub fn text(self: *const Editor) []const u8 {
        _ = self;
        @panic("Editor.text not implemented (m3-input)");
    }

    pub fn isEmpty(self: *const Editor) bool {
        _ = self;
        @panic("Editor.isEmpty not implemented (m3-input)");
    }
};
