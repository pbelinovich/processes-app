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
