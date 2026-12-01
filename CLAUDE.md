# For coding agents

## Adding a background task to the Processes app for the user

Do not edit `~/Library/Application Support/Processes/tasks.json` by hand. Use the app's command line, which validates,
locks the file and makes the running app reload:

```sh
/Applications/Processes.app/Contents/MacOS/ProcessesMenu --tasks-help   # full instructions and JSON format
/Applications/Processes.app/Contents/MacOS/ProcessesMenu --list-tasks
echo '<task json>' | /Applications/Processes.app/Contents/MacOS/ProcessesMenu --add-task -
```

Show the user the argv and folder printed by `--add-task`, then confirm `nextRun` with `--list-tasks`.
No sudo, no secrets in arguments or environment.

## Working on this repository

Build: `./scripts/build-app.sh`. Checks: `./scripts/test.sh` (offscreen, no windows, harmless child processes only).
Set `PROCESSES_SUPPORT_DIR=/absolute/path` when running a development build so it never touches the real task list.
`./scripts/test.sh` compiles without the package's Swift 6 strict concurrency checks: also run
`swift build --build-system native -c release` before committing (it catches data-race errors the tests miss).

### Performance invariants (a status-button redraw loop once kept a core at 100%)

- Never assign the status item's image, title or tooltip unless the drawn state changed (`renderButton`): AppKit
  re-announces `effectiveAppearance`, and its observer would redraw again.
- With the popover closed, only the badge capture runs (every 15 s, with tolerance): no row rebuilds, table reloads,
  log reads, system samples or `pmset` polling (sleep is re-checked every 60 s only while sleep protection is on).
- One process scan and one system sample in flight; forced refreshes coalesce into one rerun.
- Every repeating timer has a tolerance; `layout`/`draw` only place and paint, never change state that relayouts.
- Check idle CPU of a release build (`PROCESSES_SUPPORT_DIR` set) after UI or timer changes: it should stay ~0%.

### Known open review items (2026-12-01)

- Task config writes, state saves and task launch preparation run on the main actor; a stalled network folder or
  a CLI holding the config lock can briefly freeze the menu (UI-2, UI-R2-6, TASK-R2-10). Fix = serial background
  executor for store transactions and launch preparation, keeping the claim/PID durability gates.
- Minor: DST fall-back `nextRun` points at the repeated hour; log retention orders by wall-clock names; a lost
  distributed notification leaves the app on stale config until the next change; PID-reuse races between the
  birth check and `kill`; quotes in executable names can leak positional arguments into short labels; a task added
  by the CLI while the app is closed does not catch up slots before the app's first load.
