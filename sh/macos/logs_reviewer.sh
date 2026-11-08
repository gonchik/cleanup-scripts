#!/usr/bin/env bash
#
# logs_reviewer.sh - find logs & crash reports, pick which groups to clean.
#
# Usage: ./logs_reviewer.sh [options]
#   -n, --dry-run          list what would be cleaned, change nothing
#   -y, --yes              clean everything found without asking
#   -t, --trash            move deleted logs to the Trash instead of deleting
#   -d, --older-than DAYS  only files not modified for more than DAYS days
#   -s, --system-only      only ~/Library/Logs, /Library/Logs and /var/log
#       --summary          print "total_kb<TAB>items<TAB>selected_kb" and exit (used by the launcher)
#   -h, --help
#
# Files are grouped by app / folder. Logs of running processes are truncated (keeps their
# open file descriptors valid); everything else (rotated archives, crash reports) is removed.

set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

SYSTEM_ONLY=0
MIN_AGE_DAYS=0
while [ $# -gt 0 ]; do
    cl_common_opt "$1" && { shift; continue; }
    case "$1" in
        -s|--system-only) SYSTEM_ONLY=1 ;;
        -d|--older-than) cl_need_number "$1" "${2:-}"; MIN_AGE_DAYS=$2; shift ;;
        *) cl_bad_opt "$1" ;;
    esac
    shift
done
cl_init

TMP_DIRS="$CL_TMP/dirs"
TMP_RAW="$CL_TMP/raw"
TMP_GROUPED="$CL_TMP/grouped"

# Guess which process owns a log file (from its folder or file name)
get_process_name() {
    local file_path="$1" base_name parent_dir clean_name
    base_name=$(basename "$file_path")
    parent_dir=$(basename "$(dirname "$file_path")")
    case "$parent_dir" in
        Logs|log|logs|_logs|DiagnosticReports|Retired|var) ;;
        *) echo "$parent_dir"; return ;;
    esac
    clean_name="${base_name%.*}"
    clean_name=$(echo "$clean_name" | sed -E 's/[-_][0-9]{4}-[0-9]{2}-[0-9]{2}.*//')
    if [[ "$clean_name" == *.* ]]; then echo "${clean_name##*.}"; else echo "$clean_name"; fi
}

# Process names are matched against one ps snapshot (pgrep per file is very slow)
is_process_running() {
    local proc
    proc=$(echo "$1" | tr '[:upper:]' '[:lower:]')
    [ "${#proc}" -lt 3 ] && return 1
    # Generic names would match almost any command line
    case "$proc" in
        log|logs|main|app|server|output|error|debug|system|install|daemon|shutdown*) return 1 ;;
    esac
    cl_running_init
    grep -qF -- "$proc" "$CL_PS"
}

# Empty a file in place; use sudo for root-owned files. macOS has no `truncate` utility.
zero_file() {
    { : > "$1"; } 2>/dev/null || sudo -n sh -c ': > "$1"' _ "$1" 2>/dev/null
}

# Action for one group: FILE_LIST has "bytes<TAB>path" lines.
clean_log_group() {
    local list=$1 bytes path rc=0
    while IFS=$'\t' read -r bytes path <&5; do
        [ -e "$path" ] || continue
        chflags nouchg,noschg "$path" 2>/dev/null || true
        if is_process_running "$(get_process_name "$path")"; then
            if zero_file "$path"; then cl_log truncated "$((bytes / 1024))" "$path"; else rc=1; fi
        else
            cl_delete "$path" || rc=1
        fi
    done 5< "$list"
    return "$rc"
}

# 1. Log directories
# IMPORTANT: never add ~/.cargo, DerivedData or other source/package folders here:
# the *.txt / *.gz patterns would delete LICENSE.txt, CMakeLists.txt etc. and break builds.
cl_section "Logs & crash reports"
echo "  [1/3] Indexing log directories..."
{
    echo "$HOME/Library/Logs"
    echo "/Library/Logs"
    echo "/private/var/log"   # /var/log is a symlink to this
    if [ "$SYSTEM_ONLY" -eq 0 ]; then
        echo "$HOME/.npm/_logs"
        echo "$HOME/.pm2/logs"
        echo "$HOME/.gradle/daemon"
        echo "$HOME/Library/Developer/Xcode/iOS Device Logs"
        # Only folders named Logs / DiagnosticReports inside app containers
        find "$HOME/Library/Containers" "$HOME/Library/Group Containers" "$HOME/Library/Application Support" \
             -maxdepth 4 -type d \( -iname "Logs" -o -iname "DiagnosticReports" \) 2>/dev/null
    fi
} | sort -u > "$TMP_DIRS"

# 2. Batch-scan files with stat
echo "  [2/3] Scanning and measuring files..."
AGE_ARGS=()
[ "$MIN_AGE_DAYS" -gt 0 ] && AGE_ARGS=(-mtime "+$MIN_AGE_DAYS")
: > "$TMP_RAW"
while IFS= read -r log_dir; do
    [ -d "$log_dir" ] || continue
    find "$log_dir" -type f \
        \( -name "*.log" -o -name "*.crash" -o -name "*.ips" -o -name "*.diag" -o -name "*.asl" \
           -o -name "*.gz" -o -name "*.bz2" -o -name "*.old" -o -name "*.out" -o -name "*.txt" \) \
        -size +0c ${AGE_ARGS[@]+"${AGE_ARGS[@]}"} \
        -exec stat -f $'%z\t%N' {} + 2>/dev/null >> "$TMP_RAW" || true
done < "$TMP_DIRS"

# 3. Group: files in a sub-folder of a log root belong to that sub-folder (one app),
#    files directly in a root form one group for that root.
#    Nested roots are found twice: the longest matching root wins, duplicates are dropped.
echo "  [3/3] Grouping by app..."
sort -t $'\t' -u -k2,2 "$TMP_RAW" | awk -F'\t' '
    NR == FNR { roots[++n] = $0; next }
    {
        p = $2; best = ""
        for (i = 1; i <= n; i++)
            if (index(p, roots[i] "/") == 1 && length(roots[i]) > length(best)) best = roots[i]
        if (best == "") next
        rel = substr(p, length(best) + 2)
        slash = index(rel, "/")
        key = slash ? best "/" substr(rel, 1, slash - 1) : best
        print key "\t" $1 "\t" p
    }' "$TMP_DIRS" - | sort -t $'\t' -k1,1 > "$TMP_GROUPED"

g=0 key='' prev='' gbytes=0 gcount=0 list=''
flush_group() {
    [ -n "$prev" ] || return 0
    local label
    label="$(cl_tilde "$prev")  ($gcount file$([ "$gcount" -eq 1 ] || echo s))"
    case "$prev" in */DiagnosticReports*) label="$label  crash reports" ;; esac
    # groups outside $HOME are root-owned system logs: sudo is authenticated if they are picked
    local root=1
    [[ "$prev" == "$HOME"/* ]] && root=0
    cl_add_action 1 "$label" $(((gbytes + 1023) / 1024)) clean_log_group "$list" "$root"
}
while IFS=$'\t' read -r key bytes path; do
    if [ "$key" != "$prev" ]; then
        flush_group
        g=$((g + 1)) prev=$key gbytes=0 gcount=0 list="$CL_TMP/group.$g"
        : > "$list"
    fi
    printf '%s\t%s\n' "$bytes" "$path" >> "$list"
    gbytes=$((gbytes + bytes)) gcount=$((gcount + 1))
done < "$TMP_GROUPED"
flush_group

cl_finish "Logs & crash reports"
