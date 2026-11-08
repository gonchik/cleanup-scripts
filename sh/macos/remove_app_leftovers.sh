#!/usr/bin/env bash
#
# remove_app_leftovers.sh - delete everything a macOS app left behind (or uninstall it).
#
# Usage: ./remove_app_leftovers.sh [options] <AppName|BundleID> [...]
#   -n, --dry-run     list what would be removed, change nothing
#   -y, --yes         remove everything found without asking
#   -t, --trash       move to the Trash instead of deleting
#   -f, --fuzzy       plain substring matching instead of whole words
#   -u, --uninstall   also remove the app bundle itself (quits the app first)
#   -h, --help
#
#   Example: ./remove_app_leftovers.sh Arc company.thebrowser.Browser
#            ./remove_app_leftovers.sh -u "Visual Studio Code" com.microsoft.VSCode
#
# Matches whole words of a name: "Arc" finds "Arc" and "com.foo.Arc", but NOT
# "Search" / "Archive". Apple components (com.apple.*) are never touched.

set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

FUZZY=0
UNINSTALL=0
TARGETS=()
while [ $# -gt 0 ]; do
    cl_common_opt "$1" && { shift; continue; }
    case "$1" in
        -f|--fuzzy) FUZZY=1 ;;
        -u|--uninstall) UNINSTALL=1 ;;
        -*) cl_bad_opt "$1" ;;
        *) TARGETS[${#TARGETS[@]}]=$1 ;;
    esac
    shift
done

[ ${#TARGETS[@]} -gt 0 ] || { cl_usage; exit 1; }
for t in "${TARGETS[@]}"; do
    if [ "${#t}" -lt 3 ]; then
        echo "${RED}Name '${t}' is too short (min 3 characters).${NC}" >&2; exit 1
    fi
    if [[ "$(echo "$t" | tr '[:upper:]' '[:lower:]')" == com.apple.* ]]; then
        echo "${RED}Apple system components (${t}) are never removed.${NC}" >&2; exit 1
    fi
done
cl_init

cl_section "Leftovers of: ${TARGETS[*]}"

# Installed bundles of the targets
APPS=()
for t in "${TARGETS[@]}"; do
    if [[ "$t" == *.* ]]; then
        while IFS= read -r a; do
            [ -n "$a" ] && APPS[${#APPS[@]}]=$a
        done < <(mdfind "kMDItemCFBundleIdentifier == '$t'" 2>/dev/null | grep -E "^(/Applications|$HOME/Applications)/.*\.app$")
    else
        for d in /Applications "$HOME/Applications"; do
            [ -d "$d/$t.app" ] && APPS[${#APPS[@]}]="$d/$t.app"
        done
    fi
done

if [ ${#APPS[@]} -gt 0 ]; then
    for a in "${APPS[@]}"; do
        if [ "$UNINSTALL" -eq 1 ]; then
            cl_add 1 "$(cl_tilde "$a")  (the application)" "$a"
        else
            echo "${YELLOW}⚠ Still installed: $(cl_tilde "$a"). Deleting its data resets the app (use -u to uninstall).${NC}"
        fi
    done
elif [ "$UNINSTALL" -eq 1 ]; then
    echo "${YELLOW}No installed bundle found for: ${TARGETS[*]} (removing leftovers only).${NC}"
fi

# Quit the app before its files go away
quit_apps() {
    local a
    for a in ${APPS[@]+"${APPS[@]}"}; do
        osascript -e "quit app \"$a\"" >/dev/null 2>&1 || true
    done
    sleep 1
    for a in ${APPS[@]+"${APPS[@]}"}; do
        pkill -f "$a/Contents/" 2>/dev/null || true
    done
}
[ ${#APPS[@]} -gt 0 ] && [ "$UNINSTALL" -eq 1 ] && CL_PRE_CLEAN=quit_apps

# Where to look (user and system level)
SEARCH_DIRS=(
    "$HOME/Library/Application Support"
    "$HOME/Library/Application Scripts"
    "$HOME/Library/Caches"
    "$HOME/Library/Preferences"
    "$HOME/Library/Saved Application State"
    "$HOME/Library/Containers"
    "$HOME/Library/Group Containers"
    "$HOME/Library/WebKit"
    "$HOME/Library/HTTPStorages"
    "$HOME/Library/Cookies"
    "$HOME/Library/Logs"
    "$HOME/Library/LaunchAgents"
    "/Library/Application Support"
    "/Library/Caches"
    "/Library/Preferences"
    "/Library/Logs"
    "/Library/LaunchAgents"
    "/Library/LaunchDaemons"
    "/Library/PrivilegedHelperTools"
)

TARGETS_JOINED=$(IFS='|'; echo "${TARGETS[*]}")

# Match entries up to depth 2 (also catches "Vendor/App"). Children of an already matched
# folder are not listed again; com.apple.* and group.com.apple.* are always skipped.
for dir in "${SEARCH_DIRS[@]}"; do
    [ -d "$dir" ] || continue
    find "$dir" -mindepth 1 -maxdepth 2 2>/dev/null | awk \
        -v base="$dir/" -v targets="$TARGETS_JOINED" -v fuzzy="$FUZZY" '
        function norm(s) { s = tolower(s); gsub(/[._\/ -]+/, " ", s); return " " s " " }
        BEGIN { n = split(targets, T, "|"); for (i = 1; i <= n; i++) { raw[i] = tolower(T[i]); nt[i] = norm(T[i]) } }
        {
            parent = $0; sub(/\/[^\/]*$/, "", parent)
            if (parent in kept) next
            rel = substr($0, length(base) + 1); l = tolower(rel)
            if (l ~ /(^|\/)(group\.)?com\.apple\./) next
            s = norm(rel)
            for (i = 1; i <= n; i++)
                if (index(s, nt[i]) || (fuzzy == 1 && index(l, raw[i]))) { kept[$0] = 1; print; next }
        }'
done > "$CL_TMP/matches"

while IFS= read -r item; do
    cl_add 1 "" "$item"
done < "$CL_TMP/matches"

# Installer receipts (metadata only; `pkgutil --forget` frees no space but keeps the package DB clean)
forget_receipts() {
    local pkg rc=0
    for pkg in $(cat "$CL_TMP/receipts"); do sudo -n pkgutil --forget "$pkg" >/dev/null || rc=1; done
    return "$rc"
}
if [ "$UNINSTALL" -eq 1 ]; then
    for t in "${TARGETS[@]}"; do
        [[ "$t" == *.* ]] && pkgutil --pkgs 2>/dev/null | grep -iF -- "$t"
    done | sort -u > "$CL_TMP/receipts"
    if [ -s "$CL_TMP/receipts" ]; then
        cl_add_action 1 "Installer receipts: $(tr '\n' ' ' < "$CL_TMP/receipts")" 0 forget_receipts '' 1
    fi
fi

if [ ${#CL_LABEL[@]} -eq 0 ] && [ "$SUMMARY" -eq 0 ]; then
    echo "${GREEN}No leftover files found.${NC}"
    [ "$FUZZY" -eq 0 ] && echo "Hint: try --fuzzy or pass the bundle ID (osascript -e 'id of app \"Name\"')."
    exit 0
fi

cl_finish "Leftovers of: ${TARGETS[*]}"
