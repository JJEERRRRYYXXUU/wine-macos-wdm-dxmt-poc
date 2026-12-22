#!/bin/bash
# Sanitized launcher template for running a Wine 11.23 + DXMT clone inside
# a fail-closed macOS Seatbelt sandbox.
#
# Customize via environment variables or replace the defaults below:
#   CLONE_DIR     - root directory holding stage/, prefix/, restrict.sb
#   GAME_DIR      - working directory of the Windows executable
#   GAME_WIN_EXE  - Windows path passed to Wine
set -u

CLONE_DIR="${CLONE_DIR:-$(cd "$(dirname "$0")" && pwd -P)}"
GAME_DIR="${GAME_DIR:-$CLONE_DIR/prefix/drive_c/ZenlessZoneZero Game}"
GAME_WIN_EXE="${GAME_WIN_EXE:-C:\\ZenlessZoneZero Game\\ZenlessZoneZero.exe}"
LOG="$CLONE_DIR/last-launch.log"

# Replace the log on every launch instead of appending indefinitely.
: > "$LOG"
exec >> "$LOG" 2>&1
echo "=== $(date '+%Y-%m-%d %H:%M:%S %Z') launch ==="

# Duplicate-launch guard: match only an instance whose cwd equals GAME_DIR so
# separate APFS clones can be managed independently.
while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    cwd="$(/usr/sbin/lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)"
    if [ "$cwd" = "$GAME_DIR" ]; then
        echo "Process already running for $GAME_DIR (pid $pid); exiting."
        exit 0
    fi
done < <(/usr/bin/pgrep -f 'ZenlessZoneZero\.exe' 2>/dev/null)

cd "$GAME_DIR" || exit 1

# Note: WINEMSYNC=1 is passed for compatibility with builds that support it,
# but is a no-op on stock Wine 11.23 macOS builds (ntsync is Linux-only).
/usr/bin/env -i \
    HOME="$CLONE_DIR/home" \
    USER="${USER:-wine}" \
    PATH="$CLONE_DIR/stage/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    WINEPREFIX="$CLONE_DIR/prefix" \
    TMPDIR="$CLONE_DIR/tmp/" \
    XDG_CACHE_HOME="$CLONE_DIR/cache" \
    XDG_CONFIG_HOME="$CLONE_DIR/config" \
    XDG_DATA_HOME="$CLONE_DIR/data" \
    LANG="${LANG:-en_US.UTF-8}" \
    WINESERVER="$CLONE_DIR/stage/bin/wineserver" \
    WINEDEBUG="${WINEDEBUG:--all}" \
    WINEDLLOVERRIDES="${WINEDLLOVERRIDES:-d3d11,dxgi=n;winemetal=b}" \
    MTL_HUD_ENABLED="${MTL_HUD_ENABLED:-0}" \
    WINEMSYNC=1 \
    /usr/bin/sandbox-exec -f "$CLONE_DIR/restrict.sb" \
    "$CLONE_DIR/stage/bin/wine" "$GAME_WIN_EXE" &
WINE_PID=$!
echo "launched wine pid $WINE_PID"
printf '%s\n' "$WINE_PID" > "$CLONE_DIR/game.pid"

# Wait on the game process directly. Resident services such as winedevice.exe
# remain alive after exit, so do not use `wineserver -w`.
wait "$WINE_PID"
RC=$?
echo "wine exited rc=$RC"

# Allow DXMT time to flush its shader cache before terminating wineserver.
sleep 3
WINEPREFIX="$CLONE_DIR/prefix" "$CLONE_DIR/stage/bin/wineserver" -k
WSRC=$?
echo "wineserver -k rc=$WSRC"
exit "$RC"
