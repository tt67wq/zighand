# M6 session 装配+信任边界接口契约（src/context.zig，单写者：主线）

会话首条消息携带的环境与指令上下文，以及目录信任边界。参照 FreeHand
`src/freehand/session.py` @ f0e2395（trust 957-971、project_files 974-985、
user_file 1000-1003、environment 988-997、context_block 1060-1083、create
593-599 的 project_instructions 决策）。Zig 0.17.1，只用 std。
**本契约的 pub 签名是硬约束，不得更改。**

## 信任模型

人侧信任决定记录在 `<home>/config.json` 的 `projects` 键：
`{"projects":{"<project_key>":"trusted"|"untrusted"}}`。project_key 是目录所在
git 仓库根（`git rev-parse --show-toplevel`），无仓库则是目录自身（绝对路径）。
未记录 = None（未决定）。**未决定与 untrusted 一样排除项目指令**（FreeHand
`trust(...) is True` 语义：只有明确 trusted 才加载）。值被手改成其它字符串
视为未决定（不报错，重新询问）。

```zig
/// 信任状态。unknown = 未决定（等同不可信对待）。
pub const Trust = enum { trusted, untrusted, unknown };

/// git 仓库根（rev-parse --show-toplevel），无仓库/失败返回 null。
/// 子进程跑 git，超时 5s；输出 trim。返回串归 alloc。
pub fn gitRoot(io: Io, alloc: Allocator, cwd: []const u8) ?[]const u8;

/// project_key = gitRoot(cwd) orelse cwd（绝对路径）。返回串归 alloc。
pub fn projectKey(io: Io, alloc: Allocator, cwd: []const u8) ![]const u8;

/// 读 <home>/config.json projects[projectKey(cwd)]。文件缺失/JSON 坏/
/// projects 非对象/值非法 → unknown。绝不因配置问题失败。
pub fn trust(io: Io, alloc: Allocator, home: []const u8, cwd: []const u8) Trust;

/// 写 projects[projectKey(cwd)] = trusted|untrusted，保留 config.json 其它键。
/// 文件不存在则创建 {"projects":{...}}。
pub fn setTrust(io: Io, alloc: Allocator, home: []const u8, cwd: []const u8, trusted: bool) !void;
```

## 指令文件收集

```zig
/// 从 git root（无仓库则 cwd）向下到 cwd 的每层目录，取第一个存在的
/// AGENTS.md 或 CLAUDE.md（AGENTS.md 优先），外层在前。返回路径列表归 alloc。
pub fn projectFiles(io: Io, alloc: Allocator, cwd: []const u8) ![][]const u8;
pub fn freePaths(alloc: Allocator, paths: [][]const u8) void;

/// 人自己的全局指令：<home>/AGENTS.md，存在则返回路径，否则 null。
pub fn userFile(io: Io, alloc: Allocator, home: []const u8) ?[]const u8;
```

## 上下文块组装

```zig
/// 会话开始时随首条 user 消息发送一次的环境+指令块（FreeHand context_block）。
/// 结构:
///   <context>
///   <environment>\ncwd/os/shell/date[/git repository]\n</environment>
///   [<user_instructions path="...">...</user_instructions>]   (home/AGENTS.md 存在时)
///   [<project_instructions path="...">...</project_instructions>...]  (仅 trusted)
///   </context>\n\n
/// 规则:
/// - environment 行:cwd: <cwd> / os: <system> / shell: <name> (commands run in
///   bash -lc) / date: <YYYY-MM-DD> / git repository: <root>(有仓库时)。
/// - 每个指令文件读全文,超 max_chars(默认 40000)截断并附
///   "\n…[truncated; full file: <path>]";内容 strip 后包裹。
/// - project=false(未 trusted)时完全跳过 projectFiles,只留 environment+user。
/// - 什么都没有时仍返回 <context><environment>...</environment></context>\n\n
///   (environment 始终在)。skills/MCP 部分 ZigHand 暂无,跳过。
/// 返回串归 alloc。
pub fn contextBlock(io: Io, alloc: Allocator, home: []const u8, cwd: []const u8, project: bool, max_chars: usize) ![]const u8;
```

## agent 接线（主线负责，不在本模块）

- `Agent.start` 计算 `project_instructions = trust(home, cfg.workdir) == .trusted`,
  写入 session config.json(与 model/api_base 并列)。
- `seedTask` 把 `contextBlock(...)` 前置到 task 文本:`context ++ task`,作为首条
  user 消息 content。resume(items 非空)不重复注入。
- CLI 新增 `--trust` / `--no-trust`:启动前调 setTrust 记录决定,然后正常跑。
  无 flag 时沿用已记录决定;未记录则项目指令不加载(安全默认)。

## 语义要点

1. **安全默认**:未决定 = 不加载项目 AGENTS.md/skills。只有人明确 --trust 过
   的目录(或其 git 仓库)才加载。home/AGENTS.md 是人自己的,始终加载。
2. **仓库级信任**:信任记录在 git root,同仓库的子目录/worktree 共享决定。
3. **配置容错**:projects 键缺失/坏 JSON/非法值都不报错,降级 unknown。
4. **截断保护**:单文件超 40000 字符截断+指针,不撑爆上下文。
5. **跳过**:skills 目录扫描、MCP note、front_matter(ZigHand 无 skills/MCP)。

## 验收

- `zig test src/context_contract_test.zig` 单独绿(红测试先提交)。覆盖:
  trust 读写/容错、projectKey 仓库根、projectFiles 多层收集与优先级、
  contextBlock trusted/untrusted/unknown 三态、截断、user_file 始终进。
- 真二进制 e2e:tests/e2e_context.zig,可信目录 AGENTS.md 进首消息、不可信
  目录排除、--trust 后加载;现有 e2e 不回归。
- 真实模型冒烟:带 AGENTS.md 的 workdir 跑任务验证指令生效。
