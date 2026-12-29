#!/bin/bash
# Run the tests and print line coverage per source file.
#
#   scripts/test.sh                 all tests
#   scripts/test.sh --filter Flow   a subset
#
# The System suite attaches small disk images (hdiutil) and starts short
# processes that hold them: it needs a Mac, not a container.

set -euo pipefail
cd "$(dirname "$0")/.."

swift test --enable-code-coverage "$@"

PROFILE=$(swift test --show-codecov-path | sed 's/\.json$/.profdata/')
PROFILE="$(dirname "$PROFILE")/default.profdata"
BIN="$(swift build --show-bin-path)/UnmountBarPackageTests.xctest/Contents/MacOS/UnmountBarPackageTests"
if [ -f "$PROFILE" ] && [ -f "$BIN" ]; then
  echo "==> coverage"
  xcrun llvm-cov report "$BIN" -instr-profile "$PROFILE" -ignore-filename-regex='(\.build|Tests)/'
fi
