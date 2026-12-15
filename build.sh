#!/usr/bin/env bash
# Build MeetBar.app and install it into ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
APP=build/MeetBar.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/MeetBar "$APP/Contents/MacOS/MeetBar"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - --identifier com.wbbradley.meetbar "$APP"
if [[ "${1:-}" == "--install" ]]; then
  # Quit the running copy and wait for it to exit, so `open` launches the new build
  # instead of finding the old process still alive.
  if pkill -x MeetBar 2>/dev/null; then
    for _ in $(seq 50); do
      pgrep -x MeetBar >/dev/null || break
      /bin/sleep 0.1
    done
    pkill -9 -x MeetBar 2>/dev/null || true
  fi
  mkdir -p ~/Applications
  rm -rf ~/Applications/MeetBar.app
  cp -R "$APP" ~/Applications/
  open ~/Applications/MeetBar.app
  echo "Installed to ~/Applications/MeetBar.app"
else
  echo "Built $APP (run ./build.sh --install to install and launch)"
fi
