#!/bin/zsh
# Capture the popover for the README.
#
# Requires two macOS permissions for the terminal or host app running this
# script: Screen Recording (to capture the display) and Accessibility (to click
# the status item). The popover belongs to a MenuBarExtra, which has no AppleScript
# dictionary, so the only way to open it without a human click is the
# accessibility hierarchy of the status bar.
set -euo pipefail

output="${1:-docs/images/halftank-popover-full.png}"
sleep_before_click="${2:-1}"

mkdir -p "$(dirname "$output")"

if ! pgrep -f "HalfTank.app/Contents/MacOS/HalfTank" >/dev/null; then
  echo "Launch HalfTank first (open -a HalfTank)." >&2
  exit 1
fi

osascript <<'APPLESCRIPT'
tell application "System Events"
  tell process "HalfTank"
    if (count of menu bars) is 0 then error "HalfTank has no status bar yet"
    repeat with bar in menu bars
      repeat with item in menu bar items of bar
        try
          click item
          return "clicked"
        end try
      end repeat
    end repeat
  end tell
end tell
APPLESCRIPT

sleep "$sleep_before_click"
screencapture -x "$output"
echo "captured $output"
