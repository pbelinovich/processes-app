#!/bin/zsh
# Runs the Swift Testing suite offscreen. Extra arguments go to `swift test`, e.g. `./scripts/test.sh --filter TaskRetryChecks`.
set -euo pipefail
cd "${0:A:h:h}"
FLAGS=()
# Command Line Tools ship Swift Testing outside the default search paths of the native build system.
FRAMEWORKS="$(xcode-select -p)/Library/Developer/Frameworks"
if [[ -d "$FRAMEWORKS/Testing.framework" ]]; then
  FLAGS=(-Xswiftc -F -Xswiftc "$FRAMEWORKS" -Xlinker -rpath -Xlinker "$FRAMEWORKS")
fi
# Serial: some checks change process-wide state (file size limit, cursor, main-actor timing).
swift test --build-system native --disable-xctest --no-parallel $FLAGS "$@"
