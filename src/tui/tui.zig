//! M3 TUI main loop: transcript view + input line over the agent loop.
//! The agent runs on a worker thread; this thread owns the terminal, polls
//! stdin in slices, and repaints on new items / resize / keystrokes.
//! Ctrl+C during a run flips ag.cancel_requested (the M2 interrupt path);
//! Ctrl+C or Ctrl+D at an empty prompt exits.
const std = @import("std");
const Io = std.Io;
const zighand = @import("zighand");
const agent_mod = zighand.agent;
const term = @import("term.zig");
const input = @import("input.zig");
const view = @import("view.zig");
const sequences = @import("sequences.zig");

const Allocator = std.mem.Allocator;

const footer_rows: u16 = 4; // divider + input + divider + hint

const RunState = struct {
    mutex: Io.Mutex = .init,
    running: bool = false,
    finished: bool = false,
    outcome: ?agent_mod.Outcome = null,
    err: ?anyerror = null,
};

fn agentThread(ag: *agent_mod.Agent, st: *RunState, submit_text: ?[]const u8) void {
    // A TUI submission appends the person's message and runs one turn
    // (FreeHand submit); the CLI-seeded first task goes through run() directly.
    const outcome = (if (submit_text) |text| ag.submit(text) else ag.run()) catch |e| {
        st.mutex.lockUncancelable(ag.io);
        st.err = e;
        st.running = false;
        st.finished = true;
        st.mutex.unlock(ag.io);
        return;
    };
    st.mutex.lockUncancelable(ag.io);
    st.outcome = outcome;
    st.running = false;
    st.finished = true;
    st.mutex.unlock(ag.io);
}

pub fn run(io: Io, alloc: Allocator, ag: *agent_mod.Agent) !void {
    var winch = std.atomic.Value(bool).init(false);
    var t = try term.Term.init(&winch);
    defer t.deinit();
    try t.enterAltScreen();

    var ed = input.Editor.init(alloc);
    defer ed.deinit();

    var stdout_buf: [8192]u8 = undefined;
    var stdout_w: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_w.interface;

    var st = RunState{};
    var worker: ?Io.Future(void) = null;
    var rendered_items: usize = std.math.maxInt(usize); // force the first paint
    var status_line: []const u8 = "";
    defer if (status_line.len > 0) alloc.free(status_line);

    // If the session was seeded with a task (CLI argv), start it immediately.
    if (ag.items.items.len > 0) {
        st.running = true;
        worker = io.async(agentThread, .{ ag, &st, null });
    }

    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(alloc);
    var in_paste = false;
    var paste_buf: std.ArrayList(u8) = .empty;
    defer paste_buf.deinit(alloc);

    var layout = t.queryLayout(footer_rows) catch try sequences.layoutFromSize(24, 80, footer_rows);

    var quit = false;
    while (!quit) {
        // ---- harvest worker completion -------------------------------------
        st.mutex.lockUncancelable(io);
        const finished = st.finished;
        const running_now = st.running;
        const maybe_outcome = st.outcome;
        const maybe_err = st.err;
        st.finished = false;
        st.outcome = null;
        st.err = null;
        st.mutex.unlock(io);
        if (finished) {
            if (worker) |*w| {
                w.await(io);
                worker = null;
            }
            if (maybe_err) |e| {
                setStatus(&status_line, alloc, "error: {s}", .{@errorName(e)});
            } else if (maybe_outcome) |o| {
                setStatus(&status_line, alloc, "[{s}] turn {d} | in {d} out {d} | ${d:.4}", .{ @tagName(o.status), ag.turn, ag.input_tokens, ag.output_tokens, ag.cost_usd });
                alloc.free(o.summary);
            }
        }

        // ---- resize ---------------------------------------------------------
        if (winch.swap(false, .acq_rel)) {
            layout = t.queryLayout(footer_rows) catch layout;
            rendered_items = 0; // force full repaint
        }

        // ---- repaint when the transcript grew or a run just finished --------
        const n_items = ag.items.items.len;
        if (n_items != rendered_items or running_now or finished) {
            try repaint(out, alloc, ag, &ed, layout, status_line, running_now);
            rendered_items = n_items;
        }

        // ---- poll stdin (50ms slices so worker progress repaints) -----------
        var fds = [_]std.posix.pollfd{.{ .fd = t.stdin_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 50) catch 0;
        if (ready == 0) continue;

        var rbuf: [4096]u8 = undefined;
        const n = std.posix.read(t.stdin_fd, &rbuf) catch 0;
        if (n == 0) continue;
        try pending.appendSlice(alloc, rbuf[0..n]);

        // ---- consume keys ----------------------------------------------------
        var pos: usize = 0;
        var need_repaint = false;
        while (pos < pending.items.len) {
            const rest = pending.items[pos..];
            if (in_paste) {
                if (std.mem.indexOf(u8, rest, "\x1b[201~")) |end| {
                    try paste_buf.appendSlice(alloc, rest[0..end]);
                    try ed.insertPaste(paste_buf.items);
                    paste_buf.clearRetainingCapacity();
                    in_paste = false;
                    pos += end + 6;
                    need_repaint = true;
                } else {
                    try paste_buf.appendSlice(alloc, rest);
                    pos = pending.items.len;
                }
                continue;
            }
            if (std.mem.startsWith(u8, rest, "\x1b[200~")) {
                in_paste = true;
                pos += 6;
                continue;
            }
            const r = term.parseKey(rest);
            if (r.consumed == 0) break; // incomplete sequence: wait for more bytes
            pos += r.consumed;

            const submit = try ed.feed(r.key);
            need_repaint = true;
            if (ed.interrupted) {
                ed.interrupted = false;
                if (st.running) {
                    ag.cancel_requested.store(true, .release);
                    setStatus(&status_line, alloc, "interrupting...", .{});
                } else {
                    quit = true;
                }
            }
            if (submit and !st.running) {
                const text = try ed.takeText();
                setStatus(&status_line, alloc, "", .{}); // fresh run: clear stale status
                st.running = true;
                worker = io.async(agentThread, .{ ag, &st, text });
            }
        }
        if (pos > 0) {
            const leftover = pending.items.len - pos;
            std.mem.copyForwards(u8, pending.items[0..leftover], pending.items[pos..]);
            pending.shrinkRetainingCapacity(leftover);
        }
        if (need_repaint and !quit) {
            try repaint(out, alloc, ag, &ed, layout, status_line, st.running);
            rendered_items = ag.items.items.len;
        }
    }

    if (worker) |*w| {
        ag.cancel_requested.store(true, .release);
        w.await(io);
        if (st.outcome) |o| alloc.free(o.summary);
    }
}

fn setStatus(line: *[]const u8, alloc: Allocator, comptime fmt: []const u8, args: anytype) void {
    const next = std.fmt.allocPrint(alloc, fmt, args) catch return;
    if (line.len > 0) alloc.free(line.*);
    line.* = next;
}

fn repaint(
    out: *Io.Writer,
    alloc: Allocator,
    ag: *agent_mod.Agent,
    ed: *const input.Editor,
    layout: @import("layout.zig").Layout,
    status_line: []const u8,
    running: bool,
) !void {
    const lines = try view.renderTranscript(alloc, ag.items.items, layout.cols);
    defer view.freeLines(alloc, lines);

    // Scroll: keep the tail that fits above the footer.
    const content_rows = layout.content_bottom;
    const start = if (lines.len > content_rows) lines.len - content_rows else 0;

    try out.writeAll("\x1b[H\x1b[2J"); // home + clear (simple full repaint)
    for (lines[start..], 1..) |l, row| {
        if (row > content_rows) break;
        var buf: [32]u8 = undefined;
        const move = try sequences.moveCursorSequence(&buf, @intCast(row), 1);
        try out.writeAll(move);
        try out.writeAll(l.text);
    }

    // Footer: divider, input line, divider, hint/status.
    var buf: [64]u8 = undefined;

    const move1 = try sequences.moveCursorSequence(&buf, layout.divider_top_row, 1);
    try out.writeAll(move1);
    try out.writeAll("\x1b[2m");
    for (0..layout.cols) |_| try out.writeAll("─");
    try out.writeAll("\x1b[0m");

    const move2 = try sequences.moveCursorSequence(&buf, layout.input_row, 1);
    try out.writeAll(move2);
    try out.writeAll("\x1b[36m\u{203A} \x1b[0m");
    // Input text: single logical line preview (newlines shown as spaces).
    const text = ed.text();
    var col: usize = 2;
    var i: usize = 0;
    while (i < text.len and col < layout.cols) {
        if (text[i] == '\n') {
            try out.writeAll(" ");
            col += 1;
            i += 1;
            continue;
        }
        const unit = @import("display_width.zig").displayUnitAt(text, i);
        if (col + unit.cell_width > layout.cols) break;
        try out.writeAll(text[i .. i + unit.byte_len]);
        col += unit.cell_width;
        i += unit.byte_len;
    }

    const move3 = try sequences.moveCursorSequence(&buf, layout.divider_bottom_row, 1);
    try out.writeAll(move3);
    try out.writeAll("\x1b[2m");
    for (0..layout.cols) |_| try out.writeAll("─");
    try out.writeAll("\x1b[0m");

    const move4 = try sequences.moveCursorSequence(&buf, layout.hint_row, 1);
    try out.writeAll(move4);
    try out.writeAll("\x1b[2m");
    if (status_line.len > 0) {
        // A status message (interrupting..., error, last outcome) takes priority
        // over the generic running hint so feedback is visible immediately.
        try out.writeAll(status_line);
    } else if (running) {
        try out.writeAll("running... Ctrl+C interrupts");
    } else {
        try out.writeAll("enter sends | Ctrl+C/Ctrl+D quits");
    }
    try out.writeAll("\x1b[0m");

    // Park the cursor on the input line after the prompt (approximate).
    const park = try sequences.moveCursorSequence(&buf, layout.input_row, @intCast(@min(col + 1, layout.cols)));
    try out.writeAll(park);
    try out.flush();
}
