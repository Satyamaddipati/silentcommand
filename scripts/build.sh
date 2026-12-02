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
identity="${SILENT_COMMAND_SIGNING_IDENTITY:--}"
if [[ "$identity" == "-" ]]; then
    # Ad-hoc signatures change on every build, which makes macOS forget Motion, Microphone and
    # Accessibility grants. Pinning the requirement to the bundle ID lets those grants persist.
    codesign --force --sign - --identifier com.silentcommand.app \
        -r='designated => identifier "com.silentcommand.app"' "$app"
else
    codesign --force --sign "$identity" "$app"
fi
printf '%s\n' "$app"
