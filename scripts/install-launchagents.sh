#!/usr/bin/env bash
# Keep the two bridges from the README running as per-user LaunchAgents.
#
#   scripts/install-launchagents.sh [binary]
#
#   dev.gracefullight.apple-intelligence-bridge          port 11435, no flags (OpenCode2)
#   dev.gracefullight.apple-intelligence-bridge.compact  port 11436, --compact-system
#                                                        --max-context-chars 8000 (Qwen Code, Aside)
#
# The binary (default: .build/release of this checkout) is copied to
# ~/.local/bin, so cleaning or rebuilding the checkout does not break the
# running services. Re-run after a rebuild to update and restart both.
set -euo pipefail

SRC="${1:-$(cd "$(dirname "$0")/.." && pwd)/.build/release/apple-intelligence-bridge}"
BIN="$HOME/.local/bin/apple-intelligence-bridge"
AGENTS="$HOME/Library/LaunchAgents"
LOGS="$HOME/Library/Logs"
DOMAIN="gui/$(id -u)"
BASE="dev.gracefullight.apple-intelligence-bridge"

[ -x "$SRC" ] || { echo "error: no binary at $SRC (run: swift build -c release)" >&2; exit 1; }
mkdir -p "$(dirname "$BIN")" "$AGENTS" "$LOGS"
# Copy, then rename: a running bridge keeps its old file until it is restarted.
cp "$SRC" "$BIN.new"
mv -f "$BIN.new" "$BIN"

# install_agent <label> <port> [bridge flags...]
install_agent() {
    local label="$1" port="$2"
    shift 2
    local plist="$AGENTS/$label.plist" log="$LOGS/$label.log" args="" arg
    for arg in "$BIN" --port "$port" "$@"; do
        args+="    <string>$arg</string>"$'\n'
    done
    cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
$args  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$log</string>
  <key>StandardErrorPath</key><string>$log</string>
</dict>
</plist>
EOF
    # Replace a loaded job: bootout returns before the job is gone, so wait for it.
    if launchctl bootout "$DOMAIN/$label" 2>/dev/null; then
        for _ in $(seq 50); do
            launchctl print "$DOMAIN/$label" >/dev/null 2>&1 || break
            sleep 0.2
        done
    fi
    launchctl bootstrap "$DOMAIN" "$plist"
    echo "$label: port $port, log $log"
}

install_agent "$BASE" 11435
install_agent "$BASE.compact" 11436 --compact-system --max-context-chars 8000
