# M7 default connection — interface contract

Semantics source: FreeHand `session.py` @ f0e2395 `new_config` (537-576):
the person's `<home>/config.json` flat settings supply the active connection;
CLI overrides win; provider defaults fill the rest. ZigHand has no provider
registry, so the minimal equivalent is four flat keys.

## Config shape

`<home>/config.json` may carry, at the top level beside `hooks`/`compaction`/
`projects`:

```json
{
  "model": "dewu/qwen4-max",
  "api_base": "http://127.0.0.1:3425/v1",
  "protocol": "chat",
  "api_key_env": "ZH_KEY"
}
```

All four are optional strings. No key is ever written by zighand itself
(human-managed, like hooks/compaction).

## Module: src/connection.zig

```zig
pub const Defaults = struct {
    model: ?[]const u8 = null,
    api_base: ?[]const u8 = null,
    protocol: ?http.Protocol = null,
    api_key_env: ?[]const u8 = null,
};
pub fn load(io: Io, alloc: Allocator, home: []const u8) Defaults
pub fn deinit(d: *Defaults, alloc: Allocator) void
```

- Strings belong to `alloc` (duped); `deinit` frees every non-null field.
- Loader shape per the settled convention (procedure
  zighand-home-config-json-settings): missing file, unreadable file, broken
  JSON, non-object root → all-null Defaults, never an error.
- Per-field fallback: a key that is absent, not a string, or an empty string
  yields null for that field only; other valid fields still load.
- `protocol` accepts exactly `chat`, `anthropic`, `responses`
  (std.meta.stringToEnum over http.Protocol); any other string → null.
- Unknown keys ignored. Configuration problems never fail a run.

## CLI resolution (main.zig)

Priority per field: **CLI flag > config.json > built-in default**.

- `--model` / `--api-base`: flag, else config, else usage text +
  error.InvalidArguments (same as today when neither is present).
- `--protocol`: flag, else config, else `.chat`.
- `--api-key-env`: flag, else config, else `OPENAI_API_KEY`. The built-in
  default must NOT mask a config value: main tracks whether the flag was
  actually given.
- Resolution happens after `--undo` early-return (undo needs no model) and
  before Agent.start; the resolved values go into agent.Config unchanged.
- `--help` documents that model/api-base fall back to config.json.

## Acceptance

1. Contract tests (src/connection_contract_test.zig): full config loads all
   four; missing file → nulls; broken JSON → nulls; non-object root → nulls;
   partial config loads present fields; non-string/empty fields fall back
   individually; illegal protocol → null while siblings load; unknown keys
   ignored; deinit frees (testing.allocator leak check).
2. Real-binary e2e (tests/e2e_connection.zig): no --model/--api-base flags,
   config supplies both → task runs against the scripted server; flags
   override a conflicting config (server on a different port proves it);
   neither flags nor config → non-zero exit with usage on stderr.
3. Existing e2e suites and `zig build test` stay green.
