//! Session-id validation extracted from fx src/core/session/session_layout.zig
//! (validateSessionId only). vt_contracts uses it for checkpoint ids.
const std = @import("std");

pub fn validateSessionId(session_id: []const u8) !void {
    if (session_id.len == 0 or session_id.len > 255 or
        std.mem.eql(u8, session_id, ".") or std.mem.eql(u8, session_id, "..") or
        std.ascii.eqlIgnoreCase(session_id, "sessions-v2"))
    {
        return error.InvalidSessionId;
    }
    for (session_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') {
            return error.InvalidSessionId;
        }
    }
}
