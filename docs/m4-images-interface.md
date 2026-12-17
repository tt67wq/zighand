# M4 images 接口契约（src/imagefiles.zig，单写者：主线）

本地图片一次性冻结为内容寻址快照，仅在请求时展开。参照 FreeHand
`src/freehand/runtime/imagefiles.py` @ f0e2395（177 行，语义照抄；适配
zighand 的 chat-completions item 形状）。Zig 0.17.1，只用 std。
**本契约的 pub 签名是硬约束，不得更改。**

```zig
const std = @import("std");
const Io = std.Io;
const Value = std.json.Value;

pub const PREFIX = "zighand-image:";
pub const DIRECTORY = "image-blobs";
pub const MAX_BYTES: usize = 20_000_000;

/// 从首字节嗅探支持的 MIME（PNG/JPEG/GIF/WEBP），否则 ""。
/// 扩展名不作证据：坏文件必须是模型可见的工具错误，而不是每轮都失败的 part。
pub fn imageMime(data: []const u8) []const u8;

/// 读本地图片：file: URL 只接受空/localhost netloc + 绝对路径，百分号解码；
/// NUL 拒绝；~ 展开；解析后必须位于 workdir、临时目录或 <home>/images
/// （非符号链接）之下；regular file、<=limit、magic 通过。失败返回错误串
/// （归 alloc），成功返回数据（归 alloc）。
pub fn localData(io: Io, alloc: std.mem.Allocator, raw: []const u8, workdir: []const u8, home: ?[]const u8, limit: usize) ![]const u8;

/// 冻结：sha256 内容寻址存入 <home>/image-blobs/<digest>（0700 目录，
/// 临时文件+rename 原子发布；目录/目标为符号链接拒绝）。返回 PREFIX+digest。
pub fn store(io: Io, alloc: std.mem.Allocator, home: []const u8, data: []const u8) ![]const u8;

/// capture：遍历 items 中 role=user 且 content 为数组的消息，把图片 part 的
/// 本地引用冻结为 PREFIX+digest（http(s)/data 等远程 scheme 不动）。
/// 读失败 → 降级为 {"type":"text","text":"[harness] image not sent: <reason>"}。
/// 绝不解释自由文本/assistant/tool 参数里的路径。返回新 items（归 alloc，
/// 深拷贝）；无变化时也返回独立副本。
pub fn capture(io: Io, alloc: std.mem.Allocator, items: Value, workdir: []const u8, home: []const u8, limit: usize) !Value;

/// outgoing：把 PREFIX+digest 引用展开为 data:<mime>;base64,...（校验 digest
/// 格式、目录/文件非符号链接、magic、sha256 一致；失败降级 text part）。
/// 同一 digest 一次请求内只编码一次。返回新 items（归 alloc，深拷贝）。
pub fn outgoing(io: Io, alloc: std.mem.Allocator, items: Value, home: []const u8) !Value;
```

## chat 形状约定

- 图片 part：`{"type":"image_url","image_url":{"url":"<ref>","detail":...}}`
  （url 也接受裸字符串）；`{"type":"input_image","image_url":...}` 同待。
- detail 仅 auto/low/high 保留。
- 只处理 role=user 且 content 为数组的消息；tool_result 嵌套 content 数组递归。

## agent 集成（主线负责，不在本模块）

1. seedTask/adoptEdits 后、save 前：`capture` 冻结本地引用（transcript 存
   PREFIX+digest，不存 base64）。
2. requestBody 组装前：`outgoing` 展开为 data URL（仅请求体，不落盘）。
3. image_max_bytes 配置可选，默认 MAX_BYTES。

## 验收

`zig test src/imagefiles_contract_test.zig` 单独绿（红测试先提交）。
全量套件由主线验证；e2e 真二进制图片任务由主线 tests/e2e_images.zig 驱动。
