# M3 view 接口契约（src/tui/view.zig，主线自写）

transcript 视图：把 transcript.json items 渲染成 ANSI 文本行。FreeHand 的 UI
本来就只是 transcript 的视图，不搬 fx transcript runtime。
纯函数 + 一个无 I/O 的 Renderer 结构；屏幕写入由 TUI 主循环负责。

```zig
pub const Line = struct {
    text: []const u8,      // 含 ANSI 样式，不含 \n；owned by alloc
    kind: enum { user, assistant, tool_call, tool_result, note, status, divider },
};

/// 把一个 item（std.json.Value object）渲染成若干行。
/// 长文本按 cols 显示宽度折行（display_width.visibleWidth）；
/// tool_result 超过 max_tool_lines 行时中间截断并标注省略行数。
pub fn renderItem(alloc: Allocator, item: std.json.Value, cols: u16, max_tool_lines: usize) ![]Line;
pub fn freeLines(alloc: Allocator, lines: []Line) void;

/// 全量重绘：items → 行序列。调用方负责滚动窗口（取尾部 N 行）。
pub fn renderTranscript(alloc: Allocator, items: []const std.json.Value, cols: u16) ![]Line;
```

## 语义要点

1. user 行前缀 `› `（青色）；assistant 无前缀（默认色）；tool_call 显示
   `⚙ bash: <command 首行,截 80 列>`（黄色）；tool_result 缩进两格、暗色，
   超 20 行中间截断；note/status 灰色斜体。
2. 折行按显示宽度（CJK 宽字符占 2 列），用 display_width；不得切断 UTF-8。
3. 控制字符（除 \n）渲染前净化（text_utils.terminalSafe 或等价），防终端注入。
4. 空 content 的 assistant item（纯 tool_calls）只渲染 tool_call 行。

## 验收

`zig test src/tui/view_contract_test.zig` 绿；真 PTY 里同一任务跑通由主线验收。
