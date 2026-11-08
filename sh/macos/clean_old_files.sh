#!/usr/bin/env bash
#
# clean_old_files.sh - find forgotten files: used installers, old downloads, iOS backups...
#
# Usage: ./clean_old_files.sh [options]
#   -n, --dry-run        list what was found, change nothing
#   -y, --yes            clean the default selection without asking
#   -t, --trash          move to the Trash instead of deleting
#   -d, --days DAYS      "old" = not modified / opened for DAYS days (default 90)
#   -l, --large-mb MB    also list old files bigger than MB in your home folder (default 1024, 0 = off)
#       --summary        print "total_kb<TAB>items<TAB>selected_kb" and exit (used by the launcher)
#   -h, --help
#
# Selected by default (re-downloadable): installers (.dmg/.pkg/.xip/.iso) older than 7 days
# that are not mounted, unfinished downloads, "Install macOS" apps, iOS firmware (.ipsw),
# Mail attachment copies. Opt-in (your data): old items in ~/Downloads, iOS device backups,
# large old files.

set -uo pipefail
shopt -s nullglob
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

DAYS=90
LARGE_MB=1024
INSTALLER_DAYS=7
while [ $# -gt 0 ]; do
    cl_common_opt "$1" && { shift; continue; }
    case "$1" in
        -d|--days) cl_need_number "$1" "${2:-}"; DAYS=$2; shift ;;
        -l|--large-mb) cl_need_number "$1" "${2:-}"; LARGE_MB=$2; shift ;;
        *) cl_bad_opt "$1" ;;
    esac
    shift
done
cl_init

# Filter a path list (file IN, one per line): keep paths Spotlight has not seen opened during
# the last DAYS days. One mdls call for the whole list.
not_recently_used() {
    local in=$1 cutoff
    [ -s "$in" ] || return 0
    cutoff=$(date -u -v-"${DAYS}"d '+%Y-%m-%d %H:%M:%S')
    tr '\n' '\0' < "$in" | xargs -0 mdls -raw -name kMDItemLastUsedDate 2>/dev/null | tr '\0' '\n' > "$CL_TMP/used"
    # mdls prints one value per path; if counts differ, don't guess which belongs to which
    if [ "$(wc -l < "$CL_TMP/used")" -ne "$(wc -l < "$in")" ]; then cat "$in"; return 0; fi
    paste -d '\t' "$CL_TMP/used" "$in" | awk -F'\t' -v c="$cutoff" '$1 == "(null)" || substr($1, 1, 19) < c { print $2 }'
}

# True if a parent folder of PATH is already an item (avoids counting a file twice).
inside_listed() {
    local d=$1
    while d=$(dirname "$d"); [ "$d" != "$HOME" ] && [ "$d" != / ]; do
        grep -qxF -- "$d" "$CL_TMP/added" && return 0
    done
    return 1
}

cl_section "Old files & installers"

# 1. Installers and unfinished downloads in Downloads / Desktop
echo "  Looking for installers in ~/Downloads and ~/Desktop..."
hdiutil info 2>/dev/null | sed -n 's/^image-path *: //p' > "$CL_TMP/mounted"
while IFS= read -r -d '' p; do
    age=$(cl_age_days "$p")
    if grep -qxF -- "$p" "$CL_TMP/mounted"; then
        cl_add 0 "$(cl_tilde "$p")  (installer, mounted now)" "$p"
    elif [ "$age" -ge "$INSTALLER_DAYS" ]; then
        cl_add 1 "$(cl_tilde "$p")  (installer, $age days old)" "$p"
    else
        cl_add 0 "$(cl_tilde "$p")  (installer, $age days old)" "$p"
    fi
done < <(find "$HOME/Downloads" "$HOME/Desktop" -maxdepth 2 \
            \( -iname '*.dmg' -o -iname '*.pkg' -o -iname '*.mpkg' -o -iname '*.xip' -o -iname '*.iso' \) \
            -print0 -prune 2>/dev/null)

while IFS= read -r -d '' p; do
    cl_add 1 "$(cl_tilde "$p")  (unfinished download)" "$p"
done < <(find "$HOME/Downloads" -maxdepth 2 -mtime +1 \
            \( -iname '*.crdownload' -o -iname '*.part' -o -iname '*.partial' -o -iname '*.download' -o -iname '*.opdownload' \) \
            -print0 -prune 2>/dev/null)

# 2. Old items in Downloads: neither modified nor opened for DAYS days.
#    Big ones are listed one by one, small ones as a single item.
echo "  Looking for items in ~/Downloads untouched for $DAYS days..."
cl_stale_entries "$HOME/Downloads" "$DAYS" ! -name '.*' > "$CL_TMP/old"
not_recently_used "$CL_TMP/old" > "$CL_TMP/old.unused"
small=()
while IFS=$'\t' read -r kb p; do
    if [ "$kb" -ge 10240 ]; then
        cl_add 0 "$(cl_tilde "$p")  (untouched for $(cl_age_days "$p") days)" "$p"
    else
        small[${#small[@]}]=$p
    fi
done < <(tr '\n' '\0' < "$CL_TMP/old.unused" | xargs -0 du -sk 2>/dev/null)
[ ${#small[@]} -gt 0 ] && cl_add 0 "~/Downloads: ${#small[@]} small items (< 10 MB) untouched for $DAYS+ days" "${small[@]}"

# 3. macOS installers and iOS firmware
echo "  Looking for macOS installers, iOS firmware and Mail attachments..."
for p in /Applications/Install\ macOS*.app /Applications/Install\ OS\ X*.app; do
    cl_add 1 "$p  (macOS installer, re-downloadable)" "$p"
done
for p in "$HOME"/Library/iTunes/*Software\ Updates/*.ipsw "$HOME"/Library/Developer/Xcode/*.ipsw; do
    cl_add 1 "$(cl_tilde "$p")  (iOS firmware, re-downloadable)" "$p"
done

# 4. Mail keeps a copy of every attachment you opened
cl_add 1 "Mail: copies of opened attachments" \
    "$HOME/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"/* \
    "$HOME/Library/Mail Downloads"/*

# 5. iOS / iPadOS device backups (needs Full Disk Access)
echo "  Looking for iPhone / iPad backups..."
for p in "$HOME/Library/Application Support/MobileSync/Backup"/*; do
    [ -d "$p" ] || continue
    dev=$(plutil -extract "Device Name" raw "$p/Info.plist" 2>/dev/null || echo "unknown device")
    when=$(plutil -extract "Last Backup Date" raw "$p/Info.plist" 2>/dev/null || echo "?")
    cl_add 0 "Device backup: $dev, ${when%%T*}" "$p"
done

# 6. Large old files anywhere in $HOME (Spotlight index, so it's fast)
if [ "$LARGE_MB" -gt 0 ]; then
    echo "  Looking for files > $LARGE_MB MB untouched for $DAYS days..."
    mdfind -onlyin "$HOME" "kMDItemFSSize > $((LARGE_MB * 1024 * 1024))" 2>/dev/null \
        | grep -vE "^$HOME/(Library|\.Trash)/|\.(app|photoslibrary|musiclibrary|tvlibrary|bundle|framework|sparsebundle|xcarchive|utm|vmwarevm|pvm)/" \
        > "$CL_TMP/large"
    while IFS= read -r p; do
        [ -f "$p" ] && [ "$(cl_age_days "$p")" -ge "$DAYS" ] && echo "$p"
    done < "$CL_TMP/large" > "$CL_TMP/large.old"
    while IFS= read -r p; do
        inside_listed "$p" && continue
        cl_add 0 "$(cl_tilde "$p")  (large, $(cl_age_days "$p") days old)" "$p"
    done < <(not_recently_used "$CL_TMP/large.old")
fi

cl_finish "Old files & installers"
