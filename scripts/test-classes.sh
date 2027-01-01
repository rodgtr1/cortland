#!/bin/bash
# Runs the built tests, each class in a process of its own, several at a time.
# Usage: scripts/test-classes.sh <processes> [command to run xctest under...]
# Build them first: swift build --build-tests
set -euo pipefail
cd "$(dirname "$0")/.."
jobs=$1
shift
bundle=$(ls -d "$(swift build --show-bin-path)"/*.xctest)
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT

swift test list --skip-build > "$logs/tests"
total=$(grep -c / "$logs/tests")
# The classes with the most tests first, so a long one isn't left for the end.
sed 's#/.*##' "$logs/tests" | sort | uniq -c | sort -rn | awk '{print $2}' > "$logs/classes"

run_class() {
  local class=$1
  shift
  "$@" -XCTest "$class" "$BUNDLE" > "$LOGS/$class.log" 2>&1 || echo "$class" >> "$LOGS/failed"
}
export -f run_class
export LOGS=$logs BUNDLE=$bundle
xctest=$(xcrun -f xctest)
xargs -P "$jobs" -n 1 bash -c 'class=${!#}; run_class "$class" "${@:1:$#-1}"' _ "$@" "$xctest" < "$logs/classes"

ran=$(cat "$logs"/*.log | grep -cE "^Test Case .* (passed|failed|skipped) \(" || true)
if [ -s "$logs/failed" ]; then
  while read -r class; do
    echo "::group::$class"
    cat "$logs/$class.log"
    echo "::endgroup::"
  done < "$logs/failed"
  echo "Failed:"
  grep -hE "error: |Fatal error" "$logs"/*.log || true
  sed 's/^/  /' "$logs/failed"
fi
echo "Ran $ran of $total tests in $(wc -l < "$logs/classes" | tr -d ' ') classes."
[ ! -s "$logs/failed" ] && [ "$ran" -eq "$total" ]
