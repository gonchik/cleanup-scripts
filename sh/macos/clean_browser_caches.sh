#!/usr/bin/env bash
#
# clean_browser_caches.sh - clean browser caches without touching your data.
#
# Usage: ./clean_browser_caches.sh [options]
#   -n, --dry-run    list what would be cleaned, change nothing
#   -y, --yes        clean the default selection without asking
#   -t, --trash      move to the Trash instead of deleting
#       --summary    print "total_kb<TAB>items<TAB>selected_kb" and exit (used by the launcher)
#   -h, --help
#
# Safari, Chrome (+Canary), Chromium, Edge, Brave, Vivaldi, Opera, Yandex, Arc, Firefox.
# Only caches are removed: history, cookies, passwords, sessions and extensions are kept,
# so you stay logged in. Opt-in extras: offline site data (Service Worker caches) and
# Chrome's on-device AI model (re-downloaded when needed).
# Browsers that are running are listed but not selected: quit them first.

set -uo pipefail
shopt -s nullglob
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

while [ $# -gt 0 ]; do
    cl_common_opt "$1" || cl_bad_opt "$1"
    shift
done
cl_init

C="$HOME/Library/Caches"
S="$HOME/Library/Application Support"

running() { pgrep -qf "/$1.app/Contents/MacOS/" 2>/dev/null; }

# Chromium-family: NAME | APP bundle name | dir in ~/Library/Caches | user-data dir in Application Support
CHROMIUM='Google Chrome|Google Chrome|Google/Chrome|Google/Chrome
Chrome Canary|Google Chrome Canary|Google/Chrome Canary|Google/Chrome Canary
Chromium|Chromium|Chromium|Chromium
Microsoft Edge|Microsoft Edge|Microsoft Edge|Microsoft Edge
Brave|Brave Browser|BraveSoftware/Brave-Browser|BraveSoftware/Brave-Browser
Vivaldi|Vivaldi|Vivaldi|Vivaldi
Opera|Opera|com.operasoftware.Opera|com.operasoftware.Opera
Yandex Browser|Yandex|Yandex/YandexBrowser|Yandex/YandexBrowser
Arc|Arc|Arc|Arc/User Data'

cl_section "Browser caches"

while IFS='|' read -r name app cache_dir data_dir; do
    [ -d "$C/$cache_dir" ] || [ -d "$S/$data_dir" ] || continue
    sel=1 note=''
    if running "$app"; then sel=0 note='  (running: quit it first)'; fi
    d="$S/$data_dir"
    # per-profile caches: Default, Profile N, Guest Profile, System Profile
    cl_add "$sel" "$name: cache$note" \
        "$C/$cache_dir" \
        "$d"/*/Cache "$d"/*/"Code Cache" "$d"/*/GPUCache "$d"/*/DawnCache \
        "$d"/*/DawnGraphiteCache "$d"/*/DawnWebGPUCache "$d"/*/GPUPersistentCache \
        "$d"/GrShaderCache "$d"/ShaderCache "$d"/GraphiteDawnCache "$d"/DawnGraphiteCache \
        "$d"/DawnWebGPUCache "$d"/GPUPersistentCache "$d"/component_crx_cache "$d"/extensions_crx_cache
    cl_add "$sel" "$name: crash dumps and metrics$note" \
        "$d"/Crashpad/completed "$d"/Crashpad/pending "$d"/BrowserMetrics "$d"/BrowserMetrics-spare.pma
    cl_add 0 "$name: offline site data (Service Worker caches)$note" \
        "$d"/*/"Service Worker"/CacheStorage "$d"/*/"Service Worker"/ScriptCache
    cl_add 0 "$name: on-device AI model (re-downloaded on demand)$note" \
        "$d"/OptGuideOnDeviceModel "$d"/OptGuideOnDeviceClassifierModel
done <<< "$CHROMIUM"

# Arc also keeps a cache under its bundle id
if [ -d "$C/company.thebrowser.Browser" ]; then
    sel=1; running Arc && sel=0
    cl_add "$sel" "Arc: app cache" "$C/company.thebrowser.Browser"
fi

# Firefox: everything under ~/Library/Caches/Firefox is disposable (cache2, startupCache)
if [ -d "$C/Firefox" ] || [ -d "$S/Firefox" ]; then
    sel=1 note=''
    if running Firefox; then sel=0 note='  (running: quit it first)'; fi
    cl_add "$sel" "Firefox: cache$note" "$C"/Firefox/Profiles/* "$S"/Firefox/Profiles/*/shader-cache
    cl_add "$sel" "Firefox: crash reports$note" "$S/Firefox/Crash Reports/submitted" "$S/Firefox/Crash Reports/pending"
fi

# Safari: the container cache needs Full Disk Access for the terminal
sel=1 note=''
if running Safari; then sel=0 note='  (running: quit it first)'; fi
cl_add "$sel" "Safari: cache$note" \
    "$C/com.apple.Safari" \
    "$HOME"/Library/Containers/com.apple.Safari/Data/Library/Caches/*

cl_finish "Browser caches"
