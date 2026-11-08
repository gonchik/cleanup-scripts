#!/usr/bin/env bash
#
# clean_caches.sh - pick and clean application caches (apps rebuild them on demand).
#
# Usage: ./clean_caches.sh [options]
#   -n, --dry-run        list caches, change nothing
#   -y, --yes            clean the default selection without asking
#   -t, --trash          move to the Trash instead of deleting
#   -d, --unused DAYS    only caches with nothing written for DAYS days (apps you stopped using)
#   -m, --min-mb MB      hide caches smaller than MB megabytes (default 1)
#       --summary        print "total_kb<TAB>items<TAB>selected_kb" and exit (used by the launcher)
#   -h, --help
#
# Scans ~/Library/Caches, caches of sandboxed apps (~/Library/Containers/*/Data/Library/Caches)
# and /Library/Caches. Skipped: Apple system caches and browsers (see clean_browser_caches.sh).
# Caches of running apps are listed but not selected by default.

set -uo pipefail
shopt -s nullglob
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

UNUSED_DAYS=0
MIN_MB=1
while [ $# -gt 0 ]; do
    cl_common_opt "$1" && { shift; continue; }
    case "$1" in
        -d|--unused) cl_need_number "$1" "${2:-}"; UNUSED_DAYS=$2; shift ;;
        -m|--min-mb) cl_need_number "$1" "${2:-}"; MIN_MB=$2; shift ;;
        *) cl_bad_opt "$1" ;;
    esac
    shift
done
cl_init
CL_MIN_KB=$((MIN_MB * 1024))

# Lower-case names handled elsewhere or not safe to drop while macOS runs.
skip_name() {
    case "$1" in
        com.apple.*|group.com.apple.*|cloudkit|familycircle|familycircled|geoservices|passkit|gamekit|\
        siritts|storekit|com.crashlytics*|metadata|"") return 0 ;;
        # browsers: clean_browser_caches.sh
        google|bravesoftware|firefox|mozilla|"microsoft edge"|vivaldi|yandex|arc|\
        chromium|opera|com.operasoftware.*|company.thebrowser.*|org.mozilla.*|com.google.chrome*|\
        com.microsoft.edgemac*|com.brave.browser*|com.vivaldi.*|ru.yandex.desktop.yandex-browser*) return 0 ;;
    esac
    return 1
}

# Add one cache folder: whole folder for ~/Library/Caches/<app>, contents for container caches.
add_cache() { # OWNER(name or bundle id) LABEL PATH...
    local owner=$1 label=$2 sel=1
    shift 2
    if [ "$UNUSED_DAYS" -gt 0 ]; then
        local p
        for p in "$@"; do cl_is_stale "$p" "$UNUSED_DAYS" || return 0; done
    fi
    if cl_is_running "$owner"; then
        sel=0; label="${label:-$(cl_tilde "$1")}  (app running)"
    fi
    cl_add "$sel" "$label" "$@"
}

cl_section "Application caches"
[ "$UNUSED_DAYS" -gt 0 ] && cl_info "Only caches unused for more than $UNUSED_DAYS days."

echo "  Scanning ~/Library/Caches..."
for p in "$HOME"/Library/Caches/*; do
    name=$(basename "$p")
    skip_name "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" && continue
    add_cache "$name" "" "$p"
done

echo "  Scanning sandboxed app caches..."
for c in "$HOME"/Library/Containers/*; do
    name=$(basename "$c")
    skip_name "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" && continue
    dir="$c/Data/Library/Caches"
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    entries=("$dir"/* "$dir"/.[!.]*)
    [ ${#entries[@]} -gt 0 ] || continue
    add_cache "$name" "$(cl_tilde "$dir")/*" "${entries[@]}"
done

echo "  Scanning /Library/Caches (system-wide, not selected by default)..."
for p in /Library/Caches/*; do
    name=$(basename "$p")
    skip_name "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" && continue
    [ -d "$p" ] || continue
    # shared by all users and often by daemons: always opt-in
    cl_add 0 "" "$p"
done

cl_finish "Application caches"
