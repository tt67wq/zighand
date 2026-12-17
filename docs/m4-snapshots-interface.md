# M4 snapshots 接口契约（src/snapshots.zig，单写者：主线）

每轮工作目录快照，供 --undo。参照 FreeHand `src/freehand/snapshots.py`
@ f0e2395（610 行，语义照抄核心；headless 简化见下）。Zig 0.17.1，只用 std，
git 走子进程。**本契约的 pub 签名是硬约束，不得更改。**

```zig
const std = @import("std");
const Io = std.Io;

pub const TIMEOUT_S: u32 = 30;
pub const MAX_FILE_BYTES: usize = 1024 * 1024;
pub const ALWAYS_LEFT_OUT = [_][]const u8{
    "node_modules/", ".venv/", "venv/", "__pycache__/", "*.pyc",
    ".mypy_cache/", ".pytest_cache/", ".ruff_cache/", ".tox/", ".DS_Store",
};

/// 文件夹共享私有仓库：<home>/snapshots/<basename>-<sha256(realpath)[:16]>。
pub fn storeFor(alloc: std.mem.Allocator, home: []const u8, workdir: []const u8) ![]const u8;

pub const Entry = struct {
    commit: []const u8,
    label: []const u8,
    time: f64,
    owner: []const u8,
    end: ?[]const u8 = null,
    end_time: ?f64 = null,
};

pub const Change = struct {
    /// A 新增后删除 / D 删除后恢复 / M 修改还原（相对现状）。
    status: u8,
    path: []const u8,
};

pub const UndoResult = struct {
    entry: Entry,
    changes: []Change,
};

pub const Snapshots = struct {
    git_dir: []const u8,
    index_path: []const u8,
    workdir: []const u8,
    session_id: []const u8,
    disabled: ?[]const u8 = null,

    pub fn init(io: Io, alloc: std.mem.Allocator, home: []const u8, session_dir: []const u8, session_id: []const u8, workdir: []const u8) !Snapshots;
    pub fn deinit(self: *Snapshots, alloc: std.mem.Allocator) void;

    /// snapshots.json 读取（缺失/坏 JSON → 空表）。归 alloc。
    pub fn entries(self: *Snapshots) ![]Entry;

    /// 轮前快照：add -A + commit --allow-empty；返回 commit。
    /// 失败不抛错：置 disabled 并返回 null（git 缺失/两次超时永久关）。
    pub fn checkpoint(self: *Snapshots, label: []const u8) !?[]const u8;

    /// 记录轮末 commit，undo 只认领本轮改动。
    pub fn finish(self: *Snapshots, commit: []const u8) !void;

    /// 撤销最后一轮：无 end 边界拒绝（error.NoTurnEnd）；同文件夹他session
    /// 时间窗重叠拒绝（error.OverlapAmbiguous）；merge-file 冲突拒绝
    /// （error.Conflict，什么都不改，checkpoints 保留）。成功弹出该 entry。
    /// 无 checkpoints 返回 null。结果归 alloc。
    pub fn undo(self: *Snapshots) !?UndoResult;
};
```

## 语义要点（照抄 snapshots.py）

- 私有仓库 work tree 即 workdir；`--git-dir/--work-tree` 显式传参，绝不写项目
  自己的 .git/index/分支。git 调用统一 `-c core.fsmonitor=false
  -c core.quotePath=false -c user.name=zighand -c user.email=zighand@localhost
  -c commit.gpgsign=false`，env 剔除 GIT_* 前缀变量。
- 首次 init：info/exclude 写 ALWAYS_LEFT_OUT；`workdir` 文件记 realpath；
  项目是 git 仓库时 objects/info/alternates 借用其对象库（只读）。
- 未跟踪大文件（>MAX_FILE_BYTES）追加进 info/exclude（literal 转义），
  一旦排除本会话不再纳入；无 commit 的嵌套仓库 unborn 跳过 add。
- 跨进程互斥：git_dir/zighand.lock flock EX；持锁后清 stale index.lock。
- plan/undo：先 commit "before safe restore" 得 now；owned = diff(commit,end)
  的路径集；对每个路径从最新 entry 往回逐个取回本轮改动：现状==after 直接
  换 before；否则 git merge-file -p current turn-end turn-start 三方合并保
  他人改动（kept）；合并失败 → conflict，整体拒绝。二进制/NUL/符号链接/
  gitlink 不可合并 → conflict。恢复前检查路径都在 workdir 内且不穿过链接、
  目标父目录无嵌套 .git（error.UnsafeRestore，什么都不改）。
- 恢复动作：result 为 null 删文件并清空目录；bytes 写回；否则 checkout
  source -- path。status 相对现状：now 无 → D，result 无 → A，否则 M。
- workdir 为 $HOME 或 / 时永久禁用（disabled 提示，checkpoint 返回 null）。

## headless 简化（有意，非遗漏）

- 不做异步 checkpoint（单进程顺序执行，轮前同步做）。
- 不做 force/restore_to/preview/diff UI；undo 只做最后一轮。
- ignores_case 探测省略（macOS 默认 ignorecase=true 由 git 自探）。

## agent/CLI 集成（主线负责，不在本模块）

1. run() 首轮模型调用前 checkpoint(task label)；run 结束（done/interrupted/
   error）时 finish(commit)。journal 记 snapshot_checkpoint/snapshot_finish。
2. `--undo` CLI：不需要 model/api-base；打开 session，undo 最后一轮，打印
   变更清单；无 checkpoint/被拒绝时非零退出并给出原因。

## 验收

`zig test src/snapshots_contract_test.zig` 单独绿（红测试先提交）；
真二进制 e2e：一轮 bash 改文件 → --undo 回到轮前；他人改动保留；冲突拒绝。
