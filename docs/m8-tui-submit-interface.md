# M8 TUI submit — interface contract

Bug (user-reported, real TUI run): after the first task completes, every
later message gets a hello-style reply. Root cause: tui.zig submits through
`ag.seedTask`, which returns immediately when items is non-empty — the new
text is silently dropped and the worker re-runs the old transcript.

Semantics source: FreeHand `runtime/agent.py` @ f0e2395 `submit` (1769-1797):
interactive submission appends the person's message as a NEW user item,
journals it, resets the cancel flag, then runs one turn. `seedTask` stays
the headless/resume seeder (first message only, context block prepended).

## Agent.submit

```zig
/// Interactive: append the person's message and run one turn.
pub fn submit(self: *Agent, text: []const u8) !Outcome
```

1. Append `{"role":"user","content":text}` to items — ALWAYS, even when
   items is non-empty. No context block (that belongs to the first message
   only, via seedTask).
2. Reset `cancel_requested` to false (FreeHand clear_cancel=True): a previous
   Ctrl+C must not kill the new turn.
3. Reset `overflow_compacted` to false: the one forced overflow compaction
   allowance is per run.
4. Journal `"user"` with the text; captureImages + save(true) before running.
5. Then the same body as run(): checkpoint when no snap_commit yet, runLoop,
   finish the checkpoint. Turn numbers stay session-wide (self.turn is not
   reset); max_turns remains the session budget.

## TUI wiring (src/tui/tui.zig)

The submit path calls `ag.submit(text)` on the worker thread instead of
`ag.seedTask(text)` + `ag.run()`. The CLI-seeded first task keeps going
through run() as today.

## Acceptance

1. Contract tests (in-process agent against a scripted server, e2e_mock
   style): after a completed first run, submit("second question") produces a
   second request whose body contains "second question" as the LAST user
   message; the reply lands in the transcript; a cancel flag left set from a
   previous interrupt does not stop the new turn.
2. Real-PTY e2e (tests/e2e_tui.zig extension): type task A, wait for reply A;
   type task B, wait for reply B; assert request 2 carries text B and the
   rendered transcript shows reply B (not a re-run of A).
3. Existing e2e suites and `zig build test` stay green.
