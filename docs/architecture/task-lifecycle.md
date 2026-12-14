# Task lifecycle

NuphyBar tracks tasks, not sessions. A task is one user request: it starts with an explicit request signal and ends with the agent's own end signal, or when its exact owning process exits. Nothing ends a task because time has passed. The 15-second completion light is presentation only.

## Layers

1. **Agent adapters** turn each agent's raw signals into a normalized `TaskEvent`: `begin`, `activity(working | toolRunning | outputting | waiting)`, `implicitActivity` for agents without a request signal, `end(completed | interrupted | failed)`, `sessionEnded`. Provider quirks live only in `HookEventMapper` and `CommandLineRequest`.
2. **Task lifecycle** (`TaskBoard`) is a pure reducer with at most one active task per session.
3. **Task engine** (`TaskStore` inside the `TaskEngine` actor) is the single writer. It reads new journal lines, applies them, saves `tasks-v3.json`, compacts the journal, and ends tasks whose owner exited. It also accepts events produced inside the app, so an agent without hooks can be supported by an adapter that polls it.
4. **Presentation**: `waiting` > failure light > completion light > tool running > outputting > working > idle.
5. **Keyboard delivery** is unchanged.

## Rules

- Only `begin` (or the first working status of an agent without a request signal) starts a task. Tool, stop or session events without a started task are ignored, so opening an agent, an empty session, Codex scheduled automations and Codex desktop suggestion turns do not light the keyboard.
- End signals are authoritative. Each event carries the time the agent emitted it (the hook process start time), so a late delivery from an ended task is rejected by the session's last-ending time or the ended task id.
- A new request in a session that still has an active task ends the old one as superseded, without a light.
- Every user-visible ending (completed, interrupted, failed) shows its light for 15 seconds, even while other tasks keep working. A new request ends all such lights immediately. Progress inside already running tasks does not.
- An ending learned more than 15 seconds after it happened is not replayed.
- A task inside another kind of agent's task (for example Claude Code started from a Codex tool call) counts as work but does not light on its own ending.
- Bookkeeping for closed sessions is kept for 7 days and ended task ids are capped at 32 per session. Active tasks are never pruned.

## Data flow

1. A hook process records its owning agent process (pid and start time), whether another kind of agent runs above it, and its own start time.
2. `HookEventMapper` produces a `TaskEvent`; `TaskJournal.append` writes one JSON line to `events-v3.ndjson` under a short `flock`; the hook posts the existing Darwin notification and exits.
3. The app's engine reads the new lines, reduces them, saves the snapshot and compacts the journal after 256 KiB. Replaying the journal is idempotent.
4. Every 5 seconds the engine also checks owners of active tasks; only a confirmed exit ends a task.
5. Fallback for lost end signals: for each active Claude or Codex task whose transcript or rollout changed since the last look, the engine reads at most 4 MiB from the end of that file, off the main thread and outside any lock. It accepts only an explicit ending newer than the task's start: the latest main-session Claude conversation record being an `end_turn`/`stop_sequence` answer, an interruption marker or an API error; or Codex `task_complete`/`turn_aborted` for the active turn. Bookkeeping records are ignored rather than treated as work, and no ending keeps the task active.

`state-v2.json` is no longer read or written.
