#!/usr/bin/env bash
#
# find_duplicates.sh - find duplicate files and remove the extra copies.
#
# Usage: ./find_duplicates.sh [options] [DIR...]     (default: ~/Downloads ~/Desktop ~/Documents)
#   -n, --dry-run      list duplicates, change nothing
#   -y, --yes          remove all extra copies without asking
#   -t, --trash        move to the Trash instead of deleting
#   -m, --min-mb MB    ignore files smaller than MB megabytes (default 1)
#       --summary      print "total_kb<TAB>items<TAB>selected_kb" and exit (used by the launcher)
#   -h, --help
#
# Files are compared by size, then by MD5, and byte-by-byte again right before deletion.
# One copy of every file is always kept (never offered for deletion): the one without
# "copy"/"(1)" in its name, then the shortest name, then the oldest.
# Skipped: app/library bundles, .git folders, hard links of the same file, and iCloud files
# that are not downloaded (reading them would download them).

set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

MIN_MB=1
DIRS=()
while [ $# -gt 0 ]; do
    cl_common_opt "$1" && { shift; continue; }
    case "$1" in
        -m|--min-mb) cl_need_number "$1" "${2:-}"; MIN_MB=$2; shift ;;
        -*) cl_bad_opt "$1" ;;
        *) [ -d "$1" ] || { echo "Not a folder: $1" >&2; exit 1; }
           DIRS[${#DIRS[@]}]=$(cd "$1" && pwd) ;;
    esac
    shift
done
cl_init
[ ${#DIRS[@]} -gt 0 ] || DIRS=("$HOME/Downloads" "$HOME/Desktop" "$HOME/Documents")

cl_section "Duplicate files"
echo "  [1/3] Listing files >= $MIN_MB MB in: $(for d in "${DIRS[@]}"; do printf '%s ' "$(cl_tilde "$d")"; done)"

# size, dev:inode, flags, mtime, path. Bundles and VCS folders are not descended into.
find "${DIRS[@]}" \( -name .git -o -name node_modules -o -name '*.app' -o -name '*.photoslibrary' \
        -o -name '*.musiclibrary' -o -name '*.bundle' -o -name '*.framework' -o -name '*.sparsebundle' \) -prune \
     -o -type f -size +$((MIN_MB * 2048 - 1)) -exec stat -f $'%z\t%d:%i\t%f\t%m\t%N' {} + 2>/dev/null \
  | awk -F'\t' '
        int($3 / 1073741824) % 2 == 1 { next }   # SF_DATALESS: iCloud placeholder
        seen[$2]++ { next }                       # hard link to a file already listed
        { print }' > "$CL_TMP/files"

# Only sizes that occur more than once can be duplicates
awk -F'\t' 'NR == FNR { n[$1]++; next } n[$1] > 1' "$CL_TMP/files" "$CL_TMP/files" > "$CL_TMP/same_size"
echo "  [2/3] Hashing $(wc -l < "$CL_TMP/same_size" | tr -d ' ') files with a same-size twin..."

# md5 -r prints "hash path"; join back to size / mtime by path
cut -f5 "$CL_TMP/same_size" | tr '\n' '\0' | xargs -0 -n 20 -P 4 md5 -r 2>/dev/null > "$CL_TMP/hashes"

echo "  [3/3] Grouping..."
# Output: group-id <TAB> rank <TAB> size <TAB> path ; rank 0 = the copy that is kept
awk -F'\t' '
    NR == FNR { size[$5] = $1; mtime[$5] = $4; next }
    {
        h = substr($0, 1, 32); p = substr($0, 34)
        if (!(p in size)) next
        key = size[p] SUBSEP h
        b = p; sub(/.*\//, "", b)
        copy = (tolower(b) ~ /(copy|копия)|\([0-9]+\)\.[^.]*$|\([0-9]+\)$| [0-9]+\.[^.]*$/) ? 1 : 0
        # sortable score: copy marker, name length, mtime
        score = sprintf("%d %06d %012d", copy, length(b), mtime[p])
        cnt[key]++; member[key, cnt[key]] = p; sc[key, cnt[key]] = score
    }
    END {
        g = 0
        for (key in cnt) {
            if (cnt[key] < 2) continue
            g++; best = 1
            for (i = 2; i <= cnt[key]; i++) if (sc[key, i] < sc[key, best]) best = i
            split(key, kk, SUBSEP)
            print g "\t0\t" kk[1] "\t" member[key, best]
            for (i = 1; i <= cnt[key]; i++) if (i != best) print g "\t1\t" kk[1] "\t" member[key, i]
        }
    }' "$CL_TMP/same_size" "$CL_TMP/hashes" | sort -t$'\t' -k1,1n -k2,2n > "$CL_TMP/groups"

# Action: delete DUP only if KEEPER still exists and is byte-identical
delete_duplicate() {
    local dup=${1%%$'\t'*} keeper=${1#*$'\t'}
    [ -f "$keeper" ] && cmp -s "$dup" "$keeper" || { cl_warn "$(cl_tilde "$dup") changed or its original is gone: kept"; return 1; }
    cl_delete "$dup"
}

keeper=''
while IFS=$'\t' read -r g rank size p; do
    if [ "$rank" -eq 0 ]; then keeper=$p; continue; fi
    cl_add_action 1 "$(cl_tilde "$p")  = copy of $(cl_tilde "$keeper")" $(((size + 1023) / 1024)) \
        delete_duplicate "$p"$'\t'"$keeper"
done < "$CL_TMP/groups"

cl_finish "Duplicate files (the original of each file is kept)"
