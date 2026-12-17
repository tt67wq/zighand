# M3 input 接口契约（src/tui/input.zig，单写者：m3-input）

极简行编辑器：FreeHand 哲学只要多行粘贴+历史，不要 fx input/ 的重特性。
Zig 0.17.1，只用 std。**本契约的 pub 签名是硬约束，实现者不得更改。**

```zig
const std = @import("std");
const term = @import("term.zig");   // 只用 term.Key，不碰 Term

pub const Editor = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8),      // UTF-8 文本，可含 \n（多行）
    cursor: usize,               // 字节偏移，永远落在 UTF-8 边界
    history: std.ArrayList([]const u8),  //  owned copies，旧→新
    hist_pos: ?usize,            // null=不在历史浏览中
    saved_draft: ?[]const u8,    // 进入历史浏览时保存的当前草稿

    pub fn init(alloc: std.mem.Allocator) Editor;
    pub fn deinit(self: *Editor) void;

    /// 喂一个按键。返回 true 表示 enter 且文本非空 → 调用方应 takeText()。
    /// ctrl_c 返回 false 但置 self.interrupted=true（调用方查旗标）。
    pub fn feed(self: *Editor, key: term.Key) !bool;

    /// 取出当前文本（所有权移交调用方），清空 buf，追加进 history
    /// （连续重复不追加），重置历史浏览状态。空文本返回 "" 且不记历史。
    pub fn takeText(self: *Editor) ![]const u8;

    /// 粘贴：bracketed paste 内容一次性插入光标处；\r\n 归一为 \n。
    pub fn insertPaste(self: *Editor, bytes: []const u8) !void;

    pub fn text(self: *const Editor) []const u8;
    pub fn isEmpty(self: *const Editor) bool;

    interrupted: bool,
};
```

## 按键语义（feed）

| Key | 行为 |
| --- | --- |
| char | 光标处插入 UTF-8 |
| enter | 文本非空→返回 true；空→false 无副作用 |
| backspace | 删光标前一个完整 UTF-8 码点（不是字节） |
| delete | 删光标后一个码点 |
| left/right | 按码点移动（utf8BackwardBoundary/ForwardBoundary 可用 text_utils） |
| home/end | 行首/行尾（多行时指当前行，\n 分隔） |
| up/down | 历史浏览：首次 up 保存草稿到 saved_draft，hist_pos 从最新往旧走；down 回到草稿；浏览中编辑即退出浏览态（保留文本） |
| ctrl_a/ctrl_e | 行首/行尾 |
| ctrl_k | 删到行尾；ctrl_u 删到行首 |
| ctrl_w / alt_backspace | 删光标前一个词（空白分隔） |
| alt_b/alt_f | 按词左/右移 |
| ctrl_c | interrupted=true，清空 buf，返回 false |
| ctrl_d | buf 空时置 interrupted=true（EOF 语义同 ctrl_c）；非空时当 delete |
| ctrl_l | 无操作（重绘由主循环负责），返回 false |
| tab/escape/unknown | 忽略 |

## 语义要点

1. 所有移动/删除必须保持 cursor 在 UTF-8 边界；对非法 UTF-8 输入（insertPaste）用替换字符 U+FFFD 净化。
2. history 上限 100 条，超出丢最旧；takeText 的返回值由调用方 free。
3. 纯内存结构，不做任何 I/O、不依赖 Term/TTY；全部行为可用单测覆盖。

## 验收

`zig test src/tui/input_contract_test.zig` 单独绿（红测试已随基线提交）。
不得改动其他模块；全量套件由主线合并后验证。
