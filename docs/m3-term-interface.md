# M3 term 接口契约（src/tui/term.zig，单写者：m3-term）

终端原始层：raw mode、SIGWINCH、alt-screen、按键字节流解析。参照 fx
`src/ui/shell_runtime.zig` 的 TerminalState（只借语义，不搬产品引用）。
Zig 0.17.1，只用 std。**本契约的 pub 签名是硬约束，实现者不得更改。**

```zig
const std = @import("std");
const layout = @import("layout.zig");

pub const Key = union(enum) {
    char: u21,          // 可打印字符（UTF-8 解码后）
    enter,
    backspace,
    delete,
    tab,
    escape,
    up, down, left, right,
    home, end,
    ctrl_a, ctrl_e, ctrl_c, ctrl_d, ctrl_k, ctrl_u, ctrl_w, ctrl_l,
    alt_b, alt_f, alt_backspace,
    unknown,
};

pub const ParseResult = struct {
    key: Key,
    consumed: usize,    // 本次消费的字节数；0 = 数据不足（调用方等更多字节）
};

/// 纯函数：从字节流头部解析一个按键。不完整序列返回 consumed=0；
/// 无法识别的 ESC 序列消费整段并返回 .unknown（不得吞掉后续正常输入）。
pub fn parseKey(bytes: []const u8) ParseResult;

pub const Term = struct {
    stdin_fd: std.posix.fd_t,
    original_termios: std.posix.termios,
    raw_enabled: bool,
    winch_flag: *std.atomic.Value(bool),   // SIGWINCH handler 只翻这个旗标
    old_winch_action: ?std.posix.Sigaction,
    signal_installed: bool,

    /// isatty(stdin)+isatty(stdout) 检查；TERM=dumb 拒绝。
    /// 错误：error.NotATerminal / error.DumbTerminal
    pub fn ensureInteractive() !void;

    /// 捕获原 termios → 进 raw mode（照抄 fx enableRawMode 的旗标清单，
    /// ISIG=false 使 Ctrl+C 作为字节到达）→ 安装 SIGWINCH handler。
    pub fn init(winch_flag: *std.atomic.Value(bool)) !Term;

    /// 恢复 termios、卸载 SIGWINCH、离开 alt screen（若已进入）。幂等。
    pub fn deinit(self: *Term) void;

    /// 进入 alt screen + 隐藏光标；写 sequences.zig 的对应常量。
    pub fn enterAltScreen(self: *Term) !void;
    pub fn leaveAltScreen(self: *Term) void;

    /// ioctl TIOCGWINSZ；footer_rows 为底部固定区行数。
    /// 复用 sequences.layoutFromSize / queryLayout 的几何语义。
    pub fn queryLayout(self: *const Term, footer_rows: u16) !layout.Layout;
};
```

## 语义要点

1. `parseKey` 必须处理：UTF-8 多字节字符；`\r` 和 `\n` 都算 enter；`\x7f`=backspace、`\x08`=ctrl+backspace 按 backspace；CSI 箭头 `\x1b[A/B/C/D`、`\x1bOA/B/C/D`；`\x1b[H/F` 与 `\x1b[1~/4~` home/end；`\x1b[3~`=delete；Ctrl 字母 `\x01..\x1a` 映射到对应 ctrl_*（未列出的映射 .unknown 但 consumed=1）；`\x1bb`/`\x1bf`=alt_b/f；`\x1b\x7f`=alt_backspace； lone `\x1b`（后面无字节）consumed=0，`\x1b` 后跟非序列字节则 escape consumed=1。
2. SIGWINCH handler 必须是 async-signal-safe：只 `winch_flag.store(true, .release)`。主循环轮询旗标后自行 queryLayout。
3. `deinit` 在任何路径（含 panic/错误退出）都要能安全调用：先 leaveAltScreen 再恢复 termios。
4. 测试不依赖真 TTY：parseKey 全纯函数覆盖；Term 的 raw/ioctl 路径由主线真 PTY 验收驱动。

## 验收

`zig test src/tui/term_contract_test.zig` 单独绿（红测试已随基线提交）。
不得改动其他模块；全量套件由主线合并后验证。
