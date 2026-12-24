#!/bin/zsh
# Times the app's own code on made-up history. See Bench/README.md.
#   ./bench.sh                              everything
#   ./bench.sh model editor-draw            only those sections
#   ./bench.sh --sizes=300 --json=before.json
#   APP=../older/checkout ./bench.sh ...    the same timings for another version of the app
#   BENCH_THREADS=2 ./bench.sh ...          compiles with only so many threads
set -e
cd "$(dirname "$0")"
APP=$(cd "${APP:-.}" && pwd)
OUT=$APP/.build/bench
mkdir -p $OUT
FLAGS=(-O -swift-version 5 -target $(uname -m)-apple-macos14)
newer() { [[ ! -e $1 ]] || [[ -n $(find ${@:2} -newer $1 -print -quit) ]] }
# The app is a library of its own, optimized like a release, so a change to the timings doesn't compile it again.
if newer $OUT/libClipBubbleApp.dylib $APP/Sources; then
  swiftc $FLAGS -wmo -num-threads ${BENCH_THREADS:-$(sysctl -n hw.ncpu)} -enable-testing -parse-as-library -emit-library -emit-module \
    -module-name ClipBubbleApp $(ls $APP/Sources/*.swift | grep -v main.swift) \
    -emit-module-path $OUT/ClipBubbleApp.swiftmodule -o $OUT/libClipBubbleApp.dylib -Xlinker -install_name -Xlinker @rpath/libClipBubbleApp.dylib
fi
if newer $OUT/bench $OUT/libClipBubbleApp.dylib Bench/main.swift; then
  swiftc $FLAGS -I $OUT -L $OUT -lClipBubbleApp -Xlinker -rpath -Xlinker $OUT \
    Tests/TestDefaults.swift Tests/TestScreen.swift Bench/main.swift -o $OUT/bench
fi
$OUT/bench "$@"
