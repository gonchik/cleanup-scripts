#!/usr/bin/env bash
#
# clean_system_junk.sh - Trash, stale temp files, core dumps, QuickLook cache, broken prefs,
# Time Machine local snapshots.
#
# Usage: ./clean_system_junk.sh [options]
#   -n, --dry-run    list what was found, change nothing
#   -y, --yes        clean the default selection without asking
#   -t, --trash      move to the Trash instead of deleting (the "Empty Trash" item is hidden)
#       --summary    print "total_kb<TAB>items<TAB>selected_kb" and exit (used by the launcher)
#   -h, --help
#
# Opt-in: Time Machine local snapshots (macOS also frees them by itself when space runs low).

set -uo pipefail
shopt -s nullglob
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

TEMP_DAYS=3
while [ $# -gt 0 ]; do
    cl_common_opt "$1" || cl_bad_opt "$1"
    shift
done
cl_init

cl_section "System junk"

# 1. Trash (this volume and external volumes)
if [ "$USE_TRASH" -eq 0 ]; then
    if ls "$HOME/.Trash" >/dev/null 2>&1; then
        cl_add 1 "Empty the Trash" "$HOME"/.Trash/* "$HOME"/.Trash/.[!.]* \
            /Volumes/*/.Trashes/"$(id -u)"/* /Volumes/*/.Trashes/"$(id -u)"/.[!.]*
    else
        cl_warn "Can't read ~/.Trash: give your terminal Full Disk Access (System Settings → Privacy & Security)."
    fi
fi

# 2. Temp files nobody touched for TEMP_DAYS days
echo "  Looking for stale temporary files..."
stale=()
user_tmp=${TMPDIR:-}
{
    [ -n "$user_tmp" ] && [ -d "$user_tmp" ] && cl_stale_entries "$user_tmp" "$TEMP_DAYS"
    cl_stale_entries /private/tmp "$TEMP_DAYS" -user "$(id -u)"
} > "$CL_TMP/stale"
while IFS= read -r p; do
    stale[${#stale[@]}]=$p
done < "$CL_TMP/stale"
[ ${#stale[@]} -gt 0 ] && cl_add 1 "Temporary files unused for $TEMP_DAYS+ days (${#stale[@]} items)" "${stale[@]}"

# 3. Core dumps (can be several GB each)
cl_add 1 "Core dumps in /cores" /cores/core.*

# 4. QuickLook thumbnail cache (rebuilt automatically)
QL_DIR="$(getconf DARWIN_USER_CACHE_DIR 2>/dev/null)com.apple.QuickLook.thumbnailcache"
reset_quicklook() { qlmanage -r cache >/dev/null 2>&1; }
if [ -d "$QL_DIR" ]; then
    cl_add_action 1 "QuickLook thumbnail cache (qlmanage -r cache)" "$(cl_du_kb "$QL_DIR")" reset_quicklook
fi

# 5. Preference files that no longer parse (the app recreates them)
echo "  Checking preference files..."
for plist in "$HOME"/Library/Preferences/*.plist "$HOME"/Library/Preferences/ByHost/*.plist; do
    case "$(basename "$plist")" in com.apple.*|.GlobalPreferences*) continue ;; esac
    [ -r "$plist" ] || continue
    plutil -lint -s "$plist" >/dev/null 2>&1 || cl_add 1 "$(cl_tilde "$plist")  (corrupt)" "$plist"
done

# 6. Time Machine local snapshots (purgeable, size unknown)
SNAPS=$(tmutil listlocalsnapshotdates / 2>/dev/null | grep -E '^[0-9]{4}-' || true)
delete_snapshots() {
    local d rc=0
    for d in $SNAPS; do sudo -n tmutil deletelocalsnapshots "$d" >/dev/null || rc=1; done
    return "$rc"
}
if [ -n "$SNAPS" ]; then
    cl_add_action 0 "Time Machine local snapshots ($(echo "$SNAPS" | wc -l | tr -d ' '), purgeable space)" 0 delete_snapshots '' 1
fi

cl_finish "System junk"
