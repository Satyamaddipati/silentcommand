#!/bin/bash
# Runs the Swift Testing suite. Works with Xcode or with only the Command Line Tools installed,
# whose Testing framework is not on the default search path.
set -euo pipefail
cd "$(dirname "$0")/.."

args=()
frameworks=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
interop=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
if [[ "$(xcode-select -p)" == /Library/Developer/CommandLineTools* && -d "$frameworks/Testing.framework" ]]; then
    args=(-Xswiftc -F -Xswiftc "$frameworks" -Xlinker -F -Xlinker "$frameworks"
          -Xlinker -rpath -Xlinker "$frameworks" -Xlinker -rpath -Xlinker "$interop")
fi
swift test -c release "${args[@]}" "$@"
