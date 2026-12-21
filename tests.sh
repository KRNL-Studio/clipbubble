#!/bin/zsh
# Runs the Swift tests, the Linux suite, and the Windows sync suite when dotnet is installed.
# Parts that don't depend on each other run at the same time: all but two of this computer's cores, or TEST_JOBS.
# They wait on timers far more than they compute, so even a small machine runs two.
set -e
cd "$(dirname "$0")"
mkdir -p .build
LOGS=$(mktemp -d)
trap 'rm -rf "$LOGS"' EXIT
JOBS=${TEST_JOBS:-$(( $(sysctl -n hw.ncpu) - 2 ))}
(( JOBS > 1 || ${TEST_JOBS:-0} )) || JOBS=2

swiftc -Onone -wmo -num-threads $(sysctl -n hw.ncpu) -swift-version 5 $(ls Sources/*.swift | grep -v main.swift) \
  Tests/*.swift Tests/fixtures/polish/PolishRenderFixtures.swift -o .build/tests

# Each part is one process with its own data. Whatever isn't named here runs together in the first one, so a new group
# can't be left out. "window" needs the old database that "store" upgrades, so those two stay together.
PARTS=("capture" "paste-through" "bubble" "link" "direct" "bubble-use" "bubble-picks" "editor redact" "badge folder" "polish looks onboarding screencapture" "bubble-shots")
REST=(${(f)"$(.build/tests --groups)"})
for group in ${=PARTS}; do REST=(${REST:#$group}); done
PARTS=("$REST" $PARTS)

work=()
for part in $PARTS; do work+=("Mac: $part" ".build/tests $part"); done
[[ -d Linux/tests ]] && work+=("Linux" "cd Linux && python3 -m unittest discover -s tests -t . -q")
command -v dotnet >/dev/null && work+=("Windows sync" "cd Windows/SyncTests && dotnet build -c Release -nologo -v q && dotnet bin/Release/net10.0/ClipBubble.SyncTests.dll")

typeset -A running
failed=()
# Waits until any part is done, shows what it said, and remembers whether it passed.
finish() {
  local name log
  while true; do
    for name in ${(k)running}; do
      log=$running[$name]
      [[ -e $log.code ]] || continue
      print -r -- "== $name"
      cat $log
      [[ $(<$log.code) == 0 ]] || failed+=("$name")
      unset "running[$name]"
      return
    done
    sleep 0.1
  done
}
for name command in $work; do
  (( ${#running} < JOBS )) || finish
  log=$LOGS/${name//[^a-zA-Z0-9]/-}
  ( code=0; zsh -c "$command" > $log 2>&1 || code=$?; echo $code > $log.tmp; mv $log.tmp $log.code ) &
  running[$name]=$log
done
while (( ${#running} )); do finish; done

if (( ${#failed} )); then
  print -r -- "Failed: ${(j:; :)failed}" >&2
  exit 1
fi
echo "All tests passed."
