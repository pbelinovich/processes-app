#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
CORE=(Sources/ProcessesMenu/Model.swift Sources/ProcessesMenu/ProcessService.swift Sources/ProcessesMenu/Attribution.swift Sources/ProcessesMenu/SleepControl.swift
      Sources/ProcessesMenu/TaskModel.swift Sources/ProcessesMenu/TaskStore.swift Sources/ProcessesMenu/TaskRunner.swift Sources/ProcessesMenu/TaskScheduler.swift
      Sources/ProcessesMenu/TaskEngine.swift Sources/ProcessesMenu/TaskConfigSync.swift Sources/ProcessesMenu/TaskLaunchPipeline.swift
      Sources/ProcessesMenu/TaskCompletion.swift Sources/ProcessesMenu/TaskLogPreview.swift Sources/ProcessesMenu/TaskCLI.swift
      Sources/ProcessesMenu/TaskCLIHistory.swift Sources/ProcessesMenu/TaskNotifications.swift)
UI=(${(f)"$(ls Sources/ProcessesMenu/*.swift | grep -v -e '/Model.swift$' -e '/ProcessService.swift$' -e '/Attribution.swift$' -e '/SleepControl.swift$' -e '/Task[A-Za-z]*\.swift$')"})
# Data-layer checks: every Tests/*Checks.swift except UI ones (UI checks are named *UIChecks.swift or RefreshChecks.swift).
for check in Tests/*Checks.swift(N); do
  case "$check" in *UIChecks.swift|*RefreshChecks.swift) continue;; esac
  name=${check:t:r}
  swiftc $CORE "$check" -o "$TEST_DIR/$name"
  "$TEST_DIR/$name"
done
for check in Tests/RefreshChecks.swift(N) Tests/*UIChecks.swift(N); do
  name=${check:t:r}
  swiftc -D PROCESS_UI_CHECKS $CORE $UI "$check" -o "$TEST_DIR/$name"
  "$TEST_DIR/$name"
done
