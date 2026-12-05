# Runbook — review follow-up

The three December 2 review rounds and their corrective passes are complete on integration branch `review-fixes-2`. The review reports, worker reports and verification logs are in the local session folder `.lead/2026-12-02-runbook-continue/`.

## Scheduler and storage

- UI-2, UI-R2-6, TASK-R2-10. TaskEngine serializes store transactions off the main actor. Up to four launch preparations can run concurrently. A separate reader handles log previews. The UI applies revision-ordered snapshots. Regression checks cover responsiveness under lock contention, a stalled launcher, and batched claim and PID writes before children resume.
- TASK-16, TASK-R2-3. The app watches for config replacement. New tasks carry their effective date across an offline CLI add and scheduler startup.
- TASK-21, TASK-27. Scheduling checks cover the first occurrence of repeated local times. Retention orders logs by absolute start time.
- TASK-R4-1/2/5/6. Ready children can start while another launch probe waits. A child resumes only after PID persistence and a config-locked definition check. Run timing uses the release timestamp. Changes to the network requirement supersede pending waits.
- TASK-R4-4, UI-R4-1/2/4. CLI Run requests identify the task generation and queue behind pending edits. The editor freezes the submitted form until Save finishes. Reopening Tasks or refreshing retries unavailable log previews.

- TASK-R5-1/3. A contended release lock yields the transaction queue so a pending Stop can cancel the suspended child. Network waits can start even when all launch preparation slots are occupied.
- UI-R4-6/7. A corrected absolute executable gets an immediate argv preview. Run now retains the displayed executable and checks the clicked task generation and execution inputs before launch.

- UI-R5-1/2/3/4. Recovery uses the timeout recorded before launch. Legacy state falls back to the task definition. Run approval checks the encoded execution inputs, Refresh revalidates log actions while preserving completed output, and CLI rejection feedback is scoped to its task.

## Process capture and stopping

- SYS-06, SYS-R4-3. Process capture verifies listener ownership and parent edges across PID reuse and backward wall-clock changes.
- SYS-07, SYS-R2-5, SYS-R2-6. Labels use structured arguments. Stop ordering caches validated ancestor depths. Collapsed command previews bound their text layout.
- SYS-R3-3, SYS-R4-1. Ambiguous detached Codex workers remain visible and count toward the badge. Bulk stop excludes uncertain workers when a same-user daemon could own them.
- SYS-14. An identity-bound signal is preferred when available. The numeric fallback retains an interval between verifying the birth identity and signalling the PID.
- SYS-R3-2, TASK-R3-7, SYS-R4-2. Stopping an adopted run requires individual process identity evidence and kernel-verified signals. Incomplete cleanup reports possible survivor PIDs. A reparented descendant without a readable marker or retained lineage may survive.

- SYS-R5-1/2/3. A traced child’s reported parent cannot establish ownership on its own. Bulk stopping detached Codex workers requires evidence beyond a miss in the default archive when a same-user daemon exists. After an adopted stop, history reports the limits of the observed cleanup.
- TASK-R5-2. Managed run logs distinguish preparation from execution and measure elapsed execution from resume.

## Operating limits

- If all four preparation workers block on filesystem operations, further launches wait for a slot. A blocked log read delays later previews. State persistence still depends on the support volume.
- If the app exits after resume but before persisting the release timestamp, recovery starts the verified survivor’s timeout clock at observation. Older state without a recorded timeout uses the current definition.
- An adopted run can leave descendants outside the observable tree or group. Its stop history reports Interrupted and the observed cleanup scope. Ordinary process Stop retains the numeric signal fallback described above.

## December 5 round (branch `tasks-improvements`)

- TASK-R6. A launching app retries the scheduler lock for 1.5 s, so a CLI probe cannot make it quit. Secret-name checks match whole trailing words and allow `_FILE`/`_DIR`/`_PATH`; `--token=…`-style arguments are refused. Overlap skips coalesce into `Skipped ×N`. Loaded tasks use the save validation and invalid ones are listed but never run. Timeouts count wall-clock time from resume for live and adopted runs. `STATUS:` prefers stdout. Read-only CLI commands write nothing. `TaskScheduler.swift` is split into TaskEngine, TaskConfigSync, TaskLaunchPipeline, TaskCompletion and TaskLogPreview with an explicit launch phase.
- UI-R6, UI-R7-9. Task rows truncate on one line with the next run first; status symbols; durations as "1 min 05 s"; columnar history; literal `~` warning with "Expand ~"; "Save and Run"; overlay scrollers on the main list.
- TASK-R7. Failure and recovery notifications (right-click menu setting); CLI `--history` and `--log`; per-task `keepAwake`, `onlyOnACPower`, `keychainEnvironment`; clock-aligned intervals; retry on failure (also after a failed manual run).
- TEST-R8. The checks run under Swift Testing (`./scripts/test.sh --filter …`).
- TASK-R8-4. Only the final failure of a retry chain is notified ("after N retries"); "back to normal" follows only an announced failure. Keychain edits drop a pending retry, a claimed retry survives schedule edits, a Stop that races a failing exit earns no retry, and a lower retry count recomputes the pending total. Details show Environment and Keychain rows; the row status follows the last attempt. `--list-tasks` adds power, network and Keychain settings and `lastAttempt`; `--history` labels claims by phase and triggers as the app does.

Not verified on real hardware: notification display and click-through, the Keychain access prompt for an ad hoc-signed build (likely asked again after each rebuild), real IOKit sleep assertions and battery detection. Known limit: daily and weekly times inside Lord Howe's 30-minute DST gap skip that day.

## Verification

Run `./scripts/test.sh` (Swift Testing; `--filter <Suite or test>` runs one) and `swift build --build-system native -c release`. Both compile in the Swift 6 language mode of the package; the release build also checks the release configuration, which leaves out the debug-only fixtures. The test output can be piped or redirected to a file: the file size limit check sends the test process's own output through a pipe while the limit is set. When launching a development build for measurements, point `PROCESSES_SUPPORT_DIR` at an empty temporary directory.

On `74208d9` the offscreen suite printed 79 PASS results. macOS omitted the environment of `/bin/sleep` for one conditional probe; the fixture executable covered marker parsing. The release build passed. With the popover closed, the release process used 0.17 seconds of CPU over 120 seconds (0.14% of one core). A CLI run of `/usr/bin/true` in a temporary store completed with exit code 0 and a populated next run.

With the installed app's All Processes popover open, `./scripts/measure-open-cpu.py` measured 2.15 seconds of CPU over 120.0 seconds (1.79% of one core). No further CPU optimization is planned based on these results. Recheck idle CPU after changes to the UI or timers.

On `66737b6` the Swift Testing suite passed 170 tests in 19 suites (about 39 s) on repeated runs, the release build passed, and the closed-popover release process used 0.12 seconds of CPU over 120 seconds (0.10% of one core).
