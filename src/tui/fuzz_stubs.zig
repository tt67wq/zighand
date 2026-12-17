//! Local stand-in for fx's build-time fuzz modules (fuzz_seed / fuzz_corpus).
//! The vendored display_width and vt_engine fuzz tests keep their inline seed
//! corpora; the external corpus arrays are empty here. zig test runs the seeds.
const std = @import("std");

pub fn slices(comptime inputs: anytype) [inputs.len][]const u8 {
    var out: [inputs.len][]const u8 = undefined;
    inline for (inputs, 0..) |s, i| out[i] = s;
    return out;
}

pub const display_width = &[_][]const u8{};
pub const terminal_grid = &[_][]const u8{};
