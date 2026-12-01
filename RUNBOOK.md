# Runbook — open review items

State after the 2026-12-01 review loop (three Codex review rounds, fixes merged in `main` 400a808).
The last fix round was reviewed by the lead only: **start the next session with one more Codex review round**
on the current `main` (same three areas: UI/run loop, background tasks, system layer) before new work.

Finding ids match the review reports. Local copies (not in git): `.lead/2026-12-01-review-loop/reports/`
(`rev-tasks-0N.md`, `rev-ui-0N-findings.md`, `rev-sys-0N-findings.md`); lead journal and state in the same folder.
Line numbers in the reports are from review time and may have moved.

## 1. Main-actor store and launch work — major, architectural (needs a decision)

- **UI-2**: the Tasks switch and editor save call `TaskScheduler.setEnabled`/`update` on the main actor, which wait on
  the blocking `flock` in `TaskStore.modify`. A CLI process holding the lock freezes the menu for that time
  (~0.4 s reproduced with a 400 ms lock hold).
- **UI-R2-6**: a due slot persists its claim and calls `launcher.launch` on the main actor; launch resolves argv,
  opens the log, probes the working folder and spawns. A stalled network folder stalls the whole menu.
- **TASK-R2-10**: every claim, PID and result does a whole-state encode + `fsync` + rename on the main actor
  (25/50 simultaneous runs: 0.36/1.39 s end to end).
- **Fix direction**: one serial background executor for store transactions and launch preparation; the main actor
  applies committed results. Keep the durability gates: claim and PID saved before the child is resumed
  (TASK-01), the scheduler lock per support folder (TASK-12). Bounded lock wait for interactive edits.

## 2. Background tasks — smaller items

- **TASK-16** (major): CLI edits rely on one distributed notification with no acknowledgement; a dropped
  notification leaves the app on stale config. Fix: watch the config file for atomic replacement (ignore
  unchanged content and own writes — avoid a reload loop), and make the CLI say "saved" until applied.
- **TASK-R2-3** (major): a task added through the CLI while the app is closed gets its anchor set at first scheduler
  load, so slots between the add and that load are lost; `--list-tasks` shows no `nextRun` until then. Fix: start
  runtime from the persisted effective date.
- **TASK-21** (minor): on DST fall-back, `nextRun` for daily/weekly returns the second occurrence of the repeated hour
  while `decide` returns none, so the UI/CLI advertise a run that will not happen. Canonicalize to the first occurrence.
- **TASK-27** (minor): log retention sorts wall-clock file names; in the repeated DST hour it prunes the wrong file.
  Order by absolute start time.

## 3. System layer — minor

- **SYS-06**: process metadata comes from separate calls joined by PID; a stale parent edge after PID reuse in the
  same second can put a wrong process into a stop tree. Validate edges with both birth timestamps.
- **SYS-14**: birth check and `kill` are separate calls (PID-reuse window). Pin owned children; use identity-bound
  signalling where available.
- **SYS-07**: quotes/backslashes in an executable name make the short label include positional arguments.
  Keep argv as structured tokens for labels.
- **SYS-R2-5**: Stop recomputes ancestor depth inside the sort comparator (quadratic on deep trees).
- **SYS-R2-6**: a collapsed command preview lays out the full command text on the main thread on each refresh.

## 4. Not measured

- Idle CPU with the popover **open** (needs clicks): only the offscreen tests cover it. Closed popover, release build:
  ~0.2 s CPU per 2 minutes, RSS ~85 MB stable.

## Leftovers on disk

Worker clones `~/domains/processes-app-review`, `-fix-core`, `-fix-ui`, `-fix-sys` are idle and can be deleted
(the reports were copied into `.lead/` above).
