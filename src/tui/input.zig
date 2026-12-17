//! M3 minimal line editor. Contract: docs/m3-input-interface.md.
//! Pure in-memory structure: no I/O, no Term/TTY dependency.
const std = @import("std");
const term = @import("term.zig");
const text_utils = @import("text_utils.zig");

const history_limit = 100;

pub const Editor = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8),
    cursor: usize,
    history: std.ArrayList([]const u8),
    hist_pos: ?usize,
    saved_draft: ?[]const u8,
    interrupted: bool,

    pub fn init(alloc: std.mem.Allocator) Editor {
        return .{
            .alloc = alloc,
            .buf = .empty,
            .cursor = 0,
            .history = .empty,
            .hist_pos = null,
            .saved_draft = null,
            .interrupted = false,
        };
    }

    pub fn deinit(self: *Editor) void {
        self.buf.deinit(self.alloc);
        for (self.history.items) |entry| self.alloc.free(entry);
        self.history.deinit(self.alloc);
        if (self.saved_draft) |draft| self.alloc.free(draft);
        self.* = undefined;
    }

    /// Feed one key. Returns true when enter was pressed on non-empty text,
    /// meaning the caller should takeText(). ctrl_c returns false but sets
    /// self.interrupted; callers poll that flag.
    pub fn feed(self: *Editor, key: term.Key) !bool {
        switch (key) {
            .char => |cp| {
                var tmp: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &tmp) catch blk: {
                    // Lone surrogates cannot be encoded; sanitize like paste.
                    break :blk try std.unicode.utf8Encode(0xFFFD, &tmp);
                };
                try self.insertBytes(tmp[0..n]);
            },
            .enter => return !self.isEmpty(),
            .backspace => {
                self.leaveBrowsing();
                if (self.cursor > 0) {
                    const start = prevCodepointStart(self.buf.items, self.cursor);
                    try self.deleteRange(start, self.cursor - start);
                }
            },
            .delete => self.deleteForward(),
            .left => {
                if (self.cursor > 0) {
                    self.cursor = prevCodepointStart(self.buf.items, self.cursor);
                }
            },
            .right => {
                if (self.cursor < self.buf.items.len) {
                    self.cursor = nextCodepointEnd(self.buf.items, self.cursor);
                }
            },
            .home, .ctrl_a => self.cursor = self.lineStart(),
            .end, .ctrl_e => self.cursor = self.lineEnd(),
            .up => try self.historyUp(),
            .down => try self.historyDown(),
            .ctrl_k => {
                self.leaveBrowsing();
                const end = self.lineEnd();
                try self.deleteRange(self.cursor, end - self.cursor);
            },
            .ctrl_u => {
                self.leaveBrowsing();
                const start = self.lineStart();
                try self.deleteRange(start, self.cursor - start);
            },
            .ctrl_w, .alt_backspace => {
                self.leaveBrowsing();
                const start = self.prevWordStart();
                try self.deleteRange(start, self.cursor - start);
            },
            .alt_b => self.cursor = self.prevWordStart(),
            .alt_f => self.cursor = self.nextWordEnd(),
            .ctrl_c => {
                self.clearAll();
                self.interrupted = true;
            },
            .ctrl_d => {
                if (self.isEmpty()) {
                    self.clearAll();
                    self.interrupted = true;
                } else {
                    self.deleteForward();
                }
            },
            .ctrl_l, .tab, .escape, .unknown => {},
        }
        std.debug.assert(self.cursor <= self.buf.items.len);
        return false;
    }

    /// Take the current text (ownership moves to the caller), clear buf and
    /// append to history (consecutive duplicates are skipped). Empty text
    /// returns "" without a history entry. Resets history browsing state.
    pub fn takeText(self: *Editor) ![]const u8 {
        const taken = try self.buf.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(taken);
        self.cursor = 0;
        self.resetBrowsing();
        if (taken.len == 0) return taken;
        const newest_dup = self.history.items.len > 0 and
            std.mem.eql(u8, self.history.items[self.history.items.len - 1], taken);
        if (!newest_dup) {
            const copy = try self.alloc.dupe(u8, taken);
            errdefer self.alloc.free(copy);
            try self.history.append(self.alloc, copy);
            if (self.history.items.len > history_limit) {
                self.alloc.free(self.history.orderedRemove(0));
            }
        }
        return taken;
    }

    /// Paste bracketed content at the cursor in one shot. \r\n normalizes to
    /// \n, a lone \r is dropped, invalid UTF-8 becomes U+FFFD.
    pub fn insertPaste(self: *Editor, bytes: []const u8) !void {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.alloc);
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (b == '\r') {
                if (i + 1 < bytes.len and bytes[i + 1] == '\n') {
                    try clean.append(self.alloc, '\n');
                    i += 2;
                } else {
                    i += 1;
                }
                continue;
            }
            const seq_len: usize = std.unicode.utf8ByteSequenceLength(b) catch {
                try clean.appendSlice(self.alloc, "\u{FFFD}");
                i += 1;
                continue;
            };
            if (i + seq_len <= bytes.len and
                std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len]))
            {
                try clean.appendSlice(self.alloc, bytes[i .. i + seq_len]);
                i += seq_len;
            } else {
                try clean.appendSlice(self.alloc, "\u{FFFD}");
                i += 1;
            }
        }
        try self.insertBytes(clean.items);
    }

    pub fn text(self: *const Editor) []const u8 {
        return self.buf.items;
    }

    pub fn isEmpty(self: *const Editor) bool {
        return self.buf.items.len == 0;
    }

    // -- internals ----------------------------------------------------------

    /// Insert valid UTF-8 at the cursor. Editing during history browsing
    /// keeps the displayed text and leaves browsing mode.
    fn insertBytes(self: *Editor, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        self.leaveBrowsing();
        try self.buf.insertSlice(self.alloc, self.cursor, bytes);
        self.cursor += bytes.len;
    }

    fn deleteRange(self: *Editor, start: usize, len: usize) !void {
        if (len == 0) return;
        try self.buf.replaceRange(self.alloc, start, len, "");
        self.cursor = start;
    }

    fn deleteForward(self: *Editor) void {
        self.leaveBrowsing();
        if (self.cursor >= self.buf.items.len) return;
        const end = nextCodepointEnd(self.buf.items, self.cursor);
        self.buf.replaceRangeAssumeCapacity(self.cursor, end - self.cursor, "");
    }

    fn clearAll(self: *Editor) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
        self.resetBrowsing();
    }

    /// Editing exits browsing but keeps the current text; the draft is freed.
    fn leaveBrowsing(self: *Editor) void {
        if (self.hist_pos == null) return;
        self.hist_pos = null;
        if (self.saved_draft) |draft| {
            self.alloc.free(draft);
            self.saved_draft = null;
        }
    }

    fn resetBrowsing(self: *Editor) void {
        self.leaveBrowsing();
    }

    fn setBuf(self: *Editor, bytes: []const u8) !void {
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.alloc, bytes);
        self.cursor = self.buf.items.len;
    }

    fn historyUp(self: *Editor) !void {
        if (self.history.items.len == 0) return;
        if (self.hist_pos) |pos| {
            if (pos == 0) return; // already at the oldest entry
            self.hist_pos = pos - 1;
        } else {
            const draft = try self.alloc.dupe(u8, self.buf.items);
            errdefer self.alloc.free(draft);
            self.saved_draft = draft;
            self.hist_pos = self.history.items.len - 1;
        }
        try self.setBuf(self.history.items[self.hist_pos.?]);
    }

    fn historyDown(self: *Editor) !void {
        const pos = self.hist_pos orelse return;
        if (pos + 1 < self.history.items.len) {
            self.hist_pos = pos + 1;
            try self.setBuf(self.history.items[pos + 1]);
        } else {
            const draft = self.saved_draft.?;
            self.hist_pos = null;
            self.saved_draft = null;
            defer self.alloc.free(draft);
            try self.setBuf(draft);
        }
    }

    /// Start of the current line: just after the previous \n, or 0.
    fn lineStart(self: *const Editor) usize {
        var i = self.cursor;
        while (i > 0 and self.buf.items[i - 1] != '\n') : (i -= 1) {}
        return i;
    }

    /// End of the current line: at the next \n, or end of text.
    fn lineEnd(self: *const Editor) usize {
        var i = self.cursor;
        while (i < self.buf.items.len and self.buf.items[i] != '\n') : (i += 1) {}
        return i;
    }

    /// Word start for ctrl_w/alt_b: skip whitespace left of the cursor,
    /// then skip the word. Whitespace is ASCII space/tab/\n/\r.
    fn prevWordStart(self: *const Editor) usize {
        var i = self.cursor;
        while (i > 0 and isWordSpace(self.buf.items[i - 1])) : (i -= 1) {}
        while (i > 0 and !isWordSpace(self.buf.items[i - 1])) {
            i = prevCodepointStart(self.buf.items, i);
        }
        return i;
    }

    /// Word end for alt_f: skip whitespace right of the cursor, then the word.
    fn nextWordEnd(self: *const Editor) usize {
        var i = self.cursor;
        const items = self.buf.items;
        while (i < items.len and isWordSpace(items[i])) : (i += 1) {}
        while (i < items.len and !isWordSpace(items[i])) {
            i = nextCodepointEnd(items, i);
        }
        return i;
    }
};

fn isWordSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

/// Byte index where the codepoint ending at `index` starts.
fn prevCodepointStart(text_bytes: []const u8, index: usize) usize {
    std.debug.assert(index > 0 and index <= text_bytes.len);
    return text_utils.utf8BackwardBoundary(text_bytes, index - 1);
}

/// Byte index just past the codepoint starting at `index`.
fn nextCodepointEnd(text_bytes: []const u8, index: usize) usize {
    std.debug.assert(index < text_bytes.len);
    const len = std.unicode.utf8ByteSequenceLength(text_bytes[index]) catch 1;
    return @min(index + len, text_bytes.len);
}
