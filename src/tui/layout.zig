//! Terminal geometry shared by the TUI layers. Extracted from fx
//! src/core/shared/types.zig (Layout only); the rest of that file is product state.

pub const Layout = struct {
    rows: u16,
    cols: u16,
    content_bottom: u16,
    divider_top_row: u16,
    input_row: u16,
    divider_bottom_row: u16,
    hint_row: u16,
};
