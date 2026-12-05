# For coding agents

## Adding a background task to the Processes app for the user

Do not edit `~/Library/Application Support/Processes/tasks.json` by hand. Use the app's command line, which validates,
locks the file and makes the running app reload:

Fastest way, one command, no JSON (everything after `--` is the argv; `--in` defaults to the current directory):

```sh
P=/Applications/Processes.app/Contents/MacOS/ProcessesMenu
$P --add-task --name "Daily report" --daily 12:00 --in ~/projects/reports --dry-run -- /opt/homebrew/bin/gh workflow run report.yml
$P --add-task --name "Daily report" --daily 12:00 --in ~/projects/reports -- /opt/homebrew/bin/gh workflow run report.yml
# schedules: --every 15m|2h [--on-the-clock], --daily HH:MM, --weekly mon,wed,fri --at HH:MM
# options: --network --retry 3/5 --timeout 30 --keep-awake --ac-only --env K=V --keychain NAME=service/account --shell "…" --run
$P --tasks-help    # everything, including the JSON form (--add-task <file.json|->) and --update-task
```

Use `--dry-run` first and show the user the argv, folder and `nextRun` it prints; then run the same command without
`--dry-run` (its output repeats them for the saved task). `--run` also runs the task once right after saving.
No sudo, no secrets in arguments or environment — use `--keychain NAME=service/account` (`keychainEnvironment` in JSON;
the user creates the item with `security add-generic-password -s <service> -a <account> -w`). To see how a task went,
use the read-only `--history <id> [--limit N] [--json]` (runs newest first, with log paths) and
`--log <id> [--run <run id or index>] [--tail N]` (default: latest run, last 50 lines).

## Working on this repository

Build: `./scripts/build-app.sh`. Checks: `./scripts/test.sh` (Swift Testing in `Tests/ProcessesMenuTests`, run serially
with `swift test`: offscreen, no windows, harmless child processes only). Extra arguments go to `swift test`, so one suite
or test runs with `./scripts/test.sh --filter TaskRetryChecks` or `--filter 'SleepControlChecks/readAuthorizeCancelAndVerify'`.
The script adds the Command Line Tools' Testing framework path that `swift test --build-system native` does not find itself.
Fixtures and test hooks (`#if PROCESS_UI_CHECKS`) are compiled into debug builds only; release builds never contain them.
Set `PROCESSES_SUPPORT_DIR=/absolute/path` when running a development build so it never touches the real task list.
Also run `swift build --build-system native -c release` before committing (the release build of the app).

### Performance invariants (a status-button redraw loop once kept a core at 100%)

- Never assign the status item's image, title or tooltip unless the drawn state changed (`renderButton`): AppKit
  re-announces `effectiveAppearance`, and its observer would redraw again.
- With the popover closed, only the badge capture runs (every 15 s, with tolerance): no row rebuilds, table reloads,
  log reads, system samples or `pmset` polling (sleep is re-checked every 60 s only while sleep protection is on).
- One process scan and one system sample in flight; forced refreshes coalesce into one rerun.
- Every repeating timer has a tolerance; `layout`/`draw` only place and paint, never change state that relayouts.
- Check idle CPU of a release build (`PROCESSES_SUPPORT_DIR` set) after UI or timer changes: it should stay ~0%.

### Open review items

See `RUNBOOK.md`: open findings from the 2026-12-01 review loop and where to continue.
