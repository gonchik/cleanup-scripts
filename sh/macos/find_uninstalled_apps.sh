#!/usr/bin/env bash
#
# find_uninstalled_apps.sh - find leftovers of uninstalled apps and pick which to delete.
#
# Usage: ./find_uninstalled_apps.sh [options]
#   -n, --dry-run    report only, change nothing
#   -y, --yes        delete the default selection without asking
#   -t, --trash      move to the Trash instead of deleting
#       --summary    print "total_kb<TAB>items<TAB>selected_kb" and exit (used by the launcher)
#   -h, --help
#
# Looks in Application Support, Containers, Preferences, Saved Application State and
# launch agents/daemons. App detection is heuristic, so data folders and preferences are
# NOT selected by default: review them. Selected by default: window state of removed apps
# and launch agents/daemons whose program is gone (launchd keeps trying to start them).
# To remove everything of one specific app use remove_app_leftovers.sh.

set -uo pipefail
shopt -s nullglob
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

while [ $# -gt 0 ]; do
    cl_common_opt "$1" || cl_bad_opt "$1"
    shift
done
cl_init
CL_DU_TIMEOUT=3   # cloud-backed containers can make du hang

TMP_APPS="$CL_TMP/apps"

cl_section "Leftovers of uninstalled apps"

# 1. Index installed .app bundles and their bundle IDs
echo "  [1/5] Indexing installed applications..."
find /Applications "$HOME/Applications" /System/Applications /System/Library/CoreServices \
     -maxdepth 3 -name "*.app" 2>/dev/null | while IFS= read -r app_path; do
    basename "$app_path" .app
    bundle_id=$(plutil -extract CFBundleIdentifier raw "$app_path/Contents/Info.plist" 2>/dev/null || true)
    [ -n "$bundle_id" ] && [[ "$bundle_id" != *"Command line utility"* ]] && echo "$bundle_id"
done | tr '[:upper:]' '[:lower:]' | sort -u > "$TMP_APPS"

is_system_or_apple() {
    case "$(echo "$1" | tr '[:upper:]' '[:lower:]')" in
        com.apple.*|group.com.apple.*|addressbook|callhistory*|mobilesync|clouddocs|knowledge|safari|siri|suggestions|metadata|crashreporter|logs|caches|accountnotification|fileprovider|routined|symptoms|icloud*|dvdplayer|dock|ihtmleditor|\
        differentialprivacy|networkserviceproxy|animoji|icdd|askpermissiond|categories|"avatar cache index"|familysettings|homeenergyd|contextstoreagent)
            return 0 ;;
    esac
    return 1
}

is_app_installed() {
    local target="$1" lower_target cleaned word w_lower
    lower_target=$(echo "$target" | tr '[:upper:]' '[:lower:]')

    # 1. Direct match
    grep -q -F -- "$lower_target" "$TMP_APPS" && return 0
    # 1b. An installed CLI tool (brew, pip, npm -g ...) with this name
    command -v "$lower_target" >/dev/null 2>&1 && return 0
    # 2. Strip vendor suffixes (BraveSoftware -> Brave, TelegramDesktop -> Telegram)
    cleaned=$(echo "$target" | sed -E 's/(Software|Desktop|App|Inc|Corp|Group|Launcher|Client)$//i' | tr '[:upper:]' '[:lower:]')
    if [ "${#cleaned}" -ge 3 ] && grep -q -F -- "$cleaned" "$TMP_APPS"; then return 0; fi
    # 3. Split CamelCase and compound words
    for word in $(echo "$target" | sed -E 's/([a-z])([A-Z])/\1 \2/g' | tr '._-' ' '); do
        w_lower=$(echo "$word" | tr '[:upper:]' '[:lower:]')
        if [ "${#w_lower}" -ge 4 ] && grep -q -F -- "$w_lower" "$TMP_APPS"; then return 0; fi
    done
    return 1
}

progress() { [ -t 1 ] && printf '\r\033[K    %s' "$1"; }

# 2. Application Support and Containers (user data: opt-in)
echo "  [2/5] Scanning Application Support and Containers..."
for search_dir in "$HOME/Library/Application Support" "$HOME/Library/Containers"; do
    for path in "$search_dir"/*; do
        name=$(basename "$path")
        is_system_or_apple "$name" && continue
        is_app_installed "$name" && continue
        progress "$name"
        cl_add 0 "" "$path"
    done
done
progress ''

# 3. Saved window state of apps that are gone (harmless to remove)
echo "  [3/5] Scanning Saved Application State..."
for path in "$HOME/Library/Saved Application State"/*.savedState; do
    bundle_id=$(basename "$path" .savedState)
    is_system_or_apple "$bundle_id" && continue
    is_app_installed "$bundle_id" && continue
    cl_add 1 "" "$path"
done

# 4. Preferences (opt-in)
echo "  [4/5] Scanning preferences..."
for plist in "$HOME/Library/Preferences"/*.plist; do
    filename=$(basename "$plist" .plist)
    is_system_or_apple "$filename" && continue
    is_app_installed "$filename" && continue
    cl_add 0 "" "$plist"
done

# 5. Orphaned launch agents/daemons: the program is gone, but launchd keeps trying to start it
echo "  [5/5] Launch agents/daemons whose program is missing..."
for plist in "$HOME"/Library/LaunchAgents/*.plist /Library/LaunchAgents/*.plist /Library/LaunchDaemons/*.plist; do
    [ -f "$plist" ] || continue
    label=$(basename "$plist" .plist)
    is_system_or_apple "$label" && continue
    prog=$(plutil -extract Program raw "$plist" 2>/dev/null || plutil -extract ProgramArguments.0 raw "$plist" 2>/dev/null || true)
    [ -n "$prog" ] || continue
    prog="${prog/#\~/$HOME}"
    # relative names (e.g. "bash", "node") are looked up in PATH
    if [[ "$prog" != /* ]]; then command -v "$prog" >/dev/null 2>&1 && continue; fi
    [ -e "$prog" ] && continue
    cl_add 1 "$(cl_tilde "$plist")  (missing: $(cl_tilde "$prog"))" "$plist"
done

cl_finish "Leftovers of uninstalled apps"
[ "$SUMMARY" -eq 0 ] && echo "${DIM}Everything of one app: ./remove_app_leftovers.sh <Name|BundleID>${NC}"
exit 0
