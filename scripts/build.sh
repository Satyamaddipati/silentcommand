#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
bin="$(swift build -c release --show-bin-path)/SilentCommand"
app="$PWD/dist/Silent Command.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin" "$app/Contents/MacOS/SilentCommand"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/whistle.py "$app/Contents/Resources/whistle.py"
codesign --force --sign "${SILENT_COMMAND_SIGNING_IDENTITY:--}" "$app"
printf '%s\n' "$app"
