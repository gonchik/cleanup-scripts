# shellcheck shell=bash
# common.sh - shared helpers for the sh/macos cleanup modules. Sourced, never executed.
# Bash 3.2 compatible (the macOS default): no associative arrays, mapfile or ${x,,}.
#
# Module flow:
#   1. parse options with cl_common_opt, then call cl_init
#   2. register cleanable items with cl_add (paths) / cl_add_action (custom function)
#   3. call cl_finish "Title": preview (-n), summary (--summary), or interactive checklist,
#      confirmation and cleanup of the picked items
#
# Common options: -n/--dry-run, -y/--yes, -t/--trash, --summary, -h/--help.
# Every deletion is appended to $CL_HISTORY.

[ -n "${CL_LIB_LOADED:-}" ] && return 0
CL_LIB_LOADED=1

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    RED=$'\033[0;31m' GREEN=$'\033[0;32m' YELLOW=$'\033[1;33m' BLUE=$'\033[0;34m'
    CYAN=$'\033[0;36m' DIM=$'\033[2m' BOLD=$'\033[1m' NC=$'\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' DIM='' BOLD='' NC=''
fi

DRY_RUN=0 ASSUME_YES=0 USE_TRASH=0 SUMMARY=0
CL_MIN_KB=0          # items smaller than this are not listed
CL_DU_TIMEOUT=15     # seconds; du can hang on cloud / network folders
CL_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/macos-cleaner"
CL_HISTORY="$CL_STATE_DIR/history.log"
CL_DATA_VOL=/System/Volumes/Data; [ -d "$CL_DATA_VOL" ] || CL_DATA_VOL=/
CL_PRE_CLEAN=''      # optional function run once before the first item is cleaned
CL_TMP=''
CL_IN_UI=0

# Item arrays (index-aligned)
CL_LABEL=() CL_KB=() CL_HUM=() CL_SEL=() CL_PATHS=() CL_ACTION=() CL_ARG=() CL_ROOT=()
cl_reset_items() { CL_LABEL=() CL_KB=() CL_HUM=() CL_SEL=() CL_PATHS=() CL_ACTION=() CL_ARG=() CL_ROOT=(); }

CL_NOW=$(date '+%Y-%m-%d %H:%M:%S')

# Print the comment block at the top of the calling script (its --help text).
cl_usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }

# cl_common_opt ARG : handle an option shared by all modules; returns 1 if ARG is not one.
cl_common_opt() {
    case "$1" in
        -n|--dry-run) DRY_RUN=1 ;;
        -y|--yes)     ASSUME_YES=1 ;;
        -t|--trash)   USE_TRASH=1 ;;
        --summary)    SUMMARY=1; DRY_RUN=1 ;;
        -h|--help)    cl_usage; exit 0 ;;
        *) return 1 ;;
    esac
}

cl_bad_opt() { echo "Unknown option: $1 (see --help)" >&2; exit 1; }

cl_need_number() {
    [[ "${2:-}" =~ ^[0-9]+$ ]] || { echo "$1 needs a number" >&2; exit 1; }
}

cl_restore_tty() {
    if [ "$CL_IN_UI" -eq 1 ]; then printf '\033[?25h\033[?1049l'; CL_IN_UI=0; fi
}

cl_exit_cleanup() {
    cl_restore_tty
    [ -n "$CL_TMP" ] && rm -rf "$CL_TMP"
}

# Call after option parsing. In --summary mode stdout is silenced; the result goes to fd 3.
cl_init() {
    [ "$(uname)" = "Darwin" ] || { echo "This script is for macOS only." >&2; exit 1; }
    local tmp_root=${TMPDIR:-/tmp}
    CL_TMP=$(mktemp -d "${tmp_root%/}/macos-cleaner.XXXXXX") || exit 1
    : > "$CL_TMP/added"
    trap cl_exit_cleanup EXIT
    trap 'exit 130' INT TERM
    if [ "$SUMMARY" -eq 1 ]; then
        exec 3>&1 1>/dev/null
    elif [ "$DRY_RUN" -eq 1 ]; then
        echo "${YELLOW}*** Preview: nothing will be changed ***${NC}"
    fi
}

cl_section() { printf '\n%s== %s ==%s\n' "$BLUE$BOLD" "$1" "$NC"; }
cl_info()    { printf '  %s\n' "$*"; }
cl_warn()    { printf '  %s! %s%s\n' "$YELLOW" "$*" "$NC" >&2; }

# Pure-bash size formatting (no fork per call when used with printf -v elsewhere).
cl_human() {
    local kb=${1:-0}
    if [ "$kb" -ge 1048576 ]; then
        printf '%d.%02d GB' $((kb / 1048576)) $(((kb % 1048576) * 100 / 1048576))
    elif [ "$kb" -ge 1024 ]; then
        printf '%d.%d MB' $((kb / 1024)) $(((kb % 1024) * 10 / 1024))
    else
        printf '%d KB' "$kb"
    fi
}

# ~/... for paths in $HOME
cl_tilde() {
    case "$1" in
        "$HOME"|"$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
        *) printf '%s' "$1" ;;
    esac
}

cl_free_kb() { df -k "$CL_DATA_VOL" 2>/dev/null | awk 'NR == 2 { print $4 }'; }

# Days since PATH was last modified.
cl_age_days() {
    local m
    m=$(stat -f %m "$1" 2>/dev/null) || { echo 0; return; }
    echo $(( ($(date +%s) - m) / 86400 ))
}

# True when nothing inside PATH was modified during the last DAYS days.
cl_is_stale() {
    [ -z "$(find "$1" -mtime "-$2" -print -quit 2>/dev/null)" ]
}

# cl_stale_entries DIR DAYS [find tests...] : top-level entries of DIR (matching the tests)
# with nothing inside modified during the last DAYS days. Each entry is walked only until
# its first recent file (active trees can be huge), 8 walks in parallel.
cl_stale_entries() {
    local dir=${1%/} days=$2
    shift 2
    find "$dir" -mindepth 1 -maxdepth 1 "$@" 2>/dev/null | sort > "$CL_TMP/stale.all"
    [ -s "$CL_TMP/stale.all" ] || return 0
    tr '\n' '\0' < "$CL_TMP/stale.all" \
        | xargs -0 -n 50 -P 8 sh -c 'for p; do find "$p" -mtime "-'"$days"'" -print -quit 2>/dev/null; done' _ \
        | awk -v d="$dir" '{
        s = substr($0, length(d) + 2); i = index(s, "/"); if (i) s = substr(s, 1, i - 1); print d "/" s
    }' | sort -u > "$CL_TMP/stale.recent"
    comm -23 "$CL_TMP/stale.all" "$CL_TMP/stale.recent"
}

# Sum of `du -sk` over the arguments, killed after CL_DU_TIMEOUT seconds.
cl_du_kb() {
    if command -v perl >/dev/null 2>&1; then
        perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' "$CL_DU_TIMEOUT" du -sk "$@" 2>/dev/null
    else
        du -sk "$@" 2>/dev/null
    fi | awk '{ s += $1 } END { print s + 0 }'
}

cl_confirm() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    local r
    { : </dev/tty; } 2>/dev/null || return 1   # no terminal: never assume yes
    read -r -p "$1 [y/N] " r </dev/tty || return 1
    [[ "$r" =~ ^[Yy] ]]
}

cl_pause() {
    local r
    { : </dev/tty; } 2>/dev/null || return 0
    read -r -p "${DIM}Press Enter to continue...${NC}" r </dev/tty || true
}

# --- running apps -------------------------------------------------------------

# One snapshot of executables and app bundle IDs (lower case); per-item pgrep is slow.
cl_running_init() {
    [ -n "${CL_PS:-}" ] && return 0
    CL_PS="$CL_TMP/running"
    {
        ps -axo comm= 2>/dev/null
        lsappinfo list 2>/dev/null | sed -n 's/.*bundleID="\([^"]*\)".*/\1/p'
    } | tr '[:upper:]' '[:lower:]' > "$CL_PS"
}

# cl_is_running NAME|BUNDLE_ID : best-effort guess whether an app owning NAME is running.
cl_is_running() {
    cl_running_init
    local s
    s=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    [ "${#s}" -ge 3 ] || return 1
    case "$s" in
        *.*.*) grep -qxF -- "$s" "$CL_PS" ;;
        *)     grep -qF -- "/$s" "$CL_PS" ;;
    esac
}

# --- safety -------------------------------------------------------------------

# Refuse paths no cleaner should ever touch, whatever a module computed.
cl_guard() {
    local p=${1%/} rel depth
    case "$p" in
        /*) ;;
        *) cl_warn "refusing relative path: $1"; return 1 ;;
    esac
    case "$p" in
        */../*|*/..|*/./*|*/.) cl_warn "refusing path with . or ..: $1"; return 1 ;;
        /System|/System/*|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|/etc|/etc/*|/private/etc|/private/etc/*|/Library/Apple|/Library/Apple/*)
            cl_warn "refusing system path: $1"; return 1 ;;
    esac
    # Top-level folders of $HOME and ~/Library are never removed as a whole.
    case "$p" in
        "$HOME"/Library/*)
            rel=${p#"$HOME"/Library/}
            case "$rel" in */*) ;; *) cl_warn "refusing top-level Library folder: $1"; return 1 ;; esac ;;
        "$HOME"/*)
            rel=${p#"$HOME"/}
            case "$rel" in */*) ;; *) cl_warn "refusing top-level home folder: $1"; return 1 ;; esac ;;
    esac
    depth=${p//[^\/]/}
    if [ "${#depth}" -lt 3 ]; then
        case "$p" in
            /Applications/*.app|/cores/*) ;;
            *) cl_warn "refusing shallow path: $1"; return 1 ;;
        esac
    fi
    return 0
}

# --- items --------------------------------------------------------------------

cl_push() { # SEL LABEL KB PATHS ACTION ARG [NEEDS_ROOT]
    [ "$3" -lt "$CL_MIN_KB" ] && return 0
    local i=${#CL_LABEL[@]}
    CL_SEL[i]=$1 CL_LABEL[i]=$2 CL_KB[i]=$3 CL_PATHS[i]=$4 CL_ACTION[i]=$5 CL_ARG[i]=$6 CL_ROOT[i]=${7:-0}
    CL_HUM[i]=$(cl_human "$3")
}

# cl_add SEL LABEL PATH... : one item covering every existing PATH (sizes summed).
#   SEL 1 = selected by default, 0 = the user has to opt in.  Empty LABEL = the path.
#   Paths already registered by an earlier item are skipped.
cl_add() {
    local sel=$1 label=$2 p list='' count=0
    shift 2
    for p in "$@"; do
        [ -e "$p" ] || [ -L "$p" ] || continue
        cl_guard "$p" || continue
        list+="$p"$'\n'
        count=$((count + 1))
    done
    [ "$count" -gt 0 ] || return 0
    if [ -s "$CL_TMP/added" ]; then
        list=$(printf '%s' "$list" | grep -vxF -f "$CL_TMP/added")
        [ -n "$list" ] || return 0
    else
        list=${list%$'\n'}
    fi
    printf '%s\n' "$list" >> "$CL_TMP/added"
    local existing=() first
    count=0
    while IFS= read -r p; do existing[count]=$p; count=$((count + 1)); done <<< "$list"
    first=${existing[0]}
    [ -n "$label" ] || label=$(cl_tilde "$first")
    local kb
    kb=$(cl_du_kb "${existing[@]}")
    [ "$kb" -gt 0 ] || return 0      # empty / unreadable: nothing to gain
    cl_push "$sel" "$label" "$kb" "$list" '' ''
}

# cl_add_action SEL LABEL KB FUNC [ARG] [NEEDS_ROOT] : item cleaned by calling `FUNC ARG`
# (non-zero = failed). NEEDS_ROOT=1: sudo is authenticated once before cleaning, if picked.
cl_add_action() { cl_push "$1" "$2" "$3" '' "$4" "${5:-}" "${6:-0}"; }

cl_sort_by_size() {
    local n=${#CL_LABEL[@]} i j=0 order
    [ "$n" -gt 1 ] || return 0
    order=$(for ((i = 0; i < n; i++)); do printf '%s\t%s\n' "${CL_KB[i]}" "$i"; done | sort -t$'\t' -k1,1nr -k2,2n | cut -f2)
    local L=() K=() H=() S=() P=() A=() R=() O=()
    for i in $order; do
        L[j]=${CL_LABEL[i]} K[j]=${CL_KB[i]} H[j]=${CL_HUM[i]} S[j]=${CL_SEL[i]}
        P[j]=${CL_PATHS[i]} A[j]=${CL_ACTION[i]} R[j]=${CL_ARG[i]} O[j]=${CL_ROOT[i]}
        j=$((j + 1))
    done
    CL_LABEL=("${L[@]}") CL_KB=("${K[@]}") CL_HUM=("${H[@]}") CL_SEL=("${S[@]}")
    CL_PATHS=("${P[@]}") CL_ACTION=("${A[@]}") CL_ARG=("${R[@]}") CL_ROOT=("${O[@]}")
}

cl_selected_totals() { # sets CL_SEL_N, CL_SEL_KB
    local i n=${#CL_LABEL[@]}
    CL_SEL_N=0 CL_SEL_KB=0
    for ((i = 0; i < n; i++)); do
        [ "${CL_SEL[i]}" -eq 1 ] || continue
        CL_SEL_N=$((CL_SEL_N + 1)); CL_SEL_KB=$((CL_SEL_KB + CL_KB[i]))
    done
}

cl_print_items() {
    local i n=${#CL_LABEL[@]} mark
    for ((i = 0; i < n; i++)); do
        if [ "${CL_SEL[i]}" -eq 1 ]; then mark="[${GREEN}x${NC}]"; else mark='[ ]'; fi
        printf '  %s %3d. %10s  %s\n' "$mark" $((i + 1)) "${CL_HUM[i]}" "${CL_LABEL[i]}"
    done
}

# --- interactive UI -------------------------------------------------------------

cl_has_tty() { [ -t 0 ] && [ -t 1 ] && [ -r /dev/tty ]; }

# Read one key from the terminal into CL_K: up, down, pgup, pgdn, home, end, enter, esc,
# or the character itself.
cl_read_key() {
    local k rest=''
    IFS= read -rsn1 k </dev/tty || { CL_K=esc; return; }
    if [ "$k" = $'\033' ]; then
        IFS= read -rsn2 -t 1 rest </dev/tty || true
        case "$rest" in
            '[A'|'OA') CL_K=up ;;
            '[B'|'OB') CL_K=down ;;
            '[H'|'OH') CL_K=home ;;
            '[F'|'OF') CL_K=end ;;
            '[5') IFS= read -rsn1 -t 1 k </dev/tty; CL_K=pgup ;;
            '[6') IFS= read -rsn1 -t 1 k </dev/tty; CL_K=pgdn ;;
            *) CL_K=esc ;;
        esac
    elif [ -z "$k" ]; then
        CL_K=enter
    else
        CL_K=$k
    fi
}

# Cut a label to WIDTH columns, keeping its end (file names are at the end of paths).
cl_fit() {
    local s=$1 w=$2
    if [ "${#s}" -gt "$w" ] && [ "$w" -gt 4 ]; then s="…${s:$((${#s} - w + 1))}"; fi
    printf '%s' "$s"
}

# Multi-select over the registered items (toggles CL_SEL). Returns 1 when cancelled.
cl_checklist() {
    local title=$1 n=${#CL_LABEL[@]} cur=0 top=0 rows cols i out line mark ptr lw
    [ "$n" -gt 0 ] || return 1
    if ! cl_has_tty; then cl_pick_numbers; return; fi
    CL_IN_UI=1
    printf '\033[?1049h\033[?25l'
    while :; do
        rows=$(($(tput lines 2>/dev/null || echo 24) - 7)); [ "$rows" -lt 3 ] && rows=3
        cols=$(tput cols 2>/dev/null || echo 80); lw=$((cols - 22))
        [ "$cur" -lt "$top" ] && top=$cur
        [ "$cur" -ge $((top + rows)) ] && top=$((cur - rows + 1))
        cl_selected_totals
        out=$'\033[H\033[2J'"$BOLD$title$NC"$'\n'
        out+="${DIM}↑/↓ move · space toggle · a all · n none · i invert · enter continue · q cancel${NC}"$'\n\n'
        for ((i = top; i < top + rows && i < n; i++)); do
            if [ "${CL_SEL[i]}" -eq 1 ]; then mark="[${GREEN}x${NC}]"; else mark='[ ]'; fi
            if [ "$i" -eq "$cur" ]; then ptr="${CYAN}❯${NC}"; else ptr=' '; fi
            printf -v line '%s %s %10s  %s' "$ptr" "$mark" "${CL_HUM[i]}" "$(cl_fit "${CL_LABEL[i]}" "$lw")"
            if [ "$i" -eq "$cur" ]; then out+="$BOLD$line$NC"$'\n'; else out+="$line"$'\n'; fi
        done
        printf -v line '\n%sSelected: %d of %d · %s%s' "$GREEN" "$CL_SEL_N" "$n" "$(cl_human "$CL_SEL_KB")" "$NC"
        out+="$line"
        [ "$n" -gt "$rows" ] && out+="$DIM   (items $((top + 1))-$((top + rows > n ? n : top + rows)) of $n)$NC"
        printf '%s' "$out"
        cl_read_key
        case "$CL_K" in
            up|k)   [ "$cur" -gt 0 ] && cur=$((cur - 1)) ;;
            down|j) [ "$cur" -lt $((n - 1)) ] && cur=$((cur + 1)) ;;
            pgup)   cur=$((cur - rows)); [ "$cur" -lt 0 ] && cur=0 ;;
            pgdn)   cur=$((cur + rows)); [ "$cur" -ge "$n" ] && cur=$((n - 1)) ;;
            home|g) cur=0 ;;
            end|G)  cur=$((n - 1)) ;;
            ' '|x)  CL_SEL[cur]=$((1 - CL_SEL[cur])); [ "$cur" -lt $((n - 1)) ] && cur=$((cur + 1)) ;;
            a) for ((i = 0; i < n; i++)); do CL_SEL[i]=1; done ;;
            n) for ((i = 0; i < n; i++)); do CL_SEL[i]=0; done ;;
            i) for ((i = 0; i < n; i++)); do CL_SEL[i]=$((1 - CL_SEL[i])); done ;;
            enter) cl_restore_tty; return 0 ;;
            q|Q|esc) cl_restore_tty; return 1 ;;
        esac
    done
}

# Fallback picker without a terminal UI: numbers / ranges toggle items.
cl_pick_numbers() {
    local line tok a b i n=${#CL_LABEL[@]}
    while :; do
        cl_print_items
        cl_selected_totals
        echo "Selected: $CL_SEL_N of $n ($(cl_human "$CL_SEL_KB"))"
        read -r -p "Toggle numbers/ranges (e.g. 1 4 7-9), a=all, n=none, Enter=continue, q=cancel: " line || return 1
        case "$line" in
            '') return 0 ;;
            q|Q) return 1 ;;
        esac
        for tok in $line; do
            case "$tok" in
                a) for ((i = 0; i < n; i++)); do CL_SEL[i]=1; done ;;
                n) for ((i = 0; i < n; i++)); do CL_SEL[i]=0; done ;;
                *-*) a=${tok%-*} b=${tok#*-}
                     if [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ ]]; then
                         for ((i = a; i <= b && i <= n; i++)); do [ "$i" -ge 1 ] && CL_SEL[i - 1]=$((1 - CL_SEL[i - 1])); done
                     fi ;;
                *) if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "$n" ]; then
                       CL_SEL[tok - 1]=$((1 - CL_SEL[tok - 1]))
                   fi ;;
            esac
        done
    done
}

# cl_menu HEADER ITEM... : single choice. Items starting with '#' are section titles.
# Returns 0 with CL_CHOICE = item index (Enter or digit 1-9), 1 on q/Esc,
# 2 with CL_KEY = the key for any other letter (caller shortcuts).
# '/' searches. CL_MENU_CUR keeps the cursor between calls.
cl_menu() {
    local header=$1; shift
    local items=("$@") n=$# cur=${CL_MENU_CUR:-0} top=0 rows cols i k out line num sel_idx=() ptr hl
    local nsel=0 q='' j step
    for ((i = 0; i < n; i++)); do
        case "${items[i]}" in '#'*) ;; *) sel_idx[nsel]=$i; nsel=$((nsel + 1)) ;; esac
    done
    [ "$nsel" -gt 0 ] || return 1
    [ "$cur" -ge "$n" ] && cur=0
    case "${items[cur]}" in '#'*) cur=${sel_idx[0]} ;; esac

    if ! cl_has_tty; then
        printf '%s\n' "$header"
        num=0
        for ((i = 0; i < n; i++)); do
            case "${items[i]}" in
                '#'*) printf '\n%s\n' "${items[i]#\#}" ;;
                *) num=$((num + 1)); printf '  %2d) %s\n' "$num" "${items[i]}" ;;
            esac
        done
        read -r -p "Choice (number, q to quit): " line || return 1
        case "$line" in q|Q|'') return 1 ;; esac
        [[ "$line" =~ ^[0-9]+$ ]] && [ "$line" -ge 1 ] && [ "$line" -le "$nsel" ] || { CL_KEY=$line; return 2; }
        CL_CHOICE=${sel_idx[line - 1]}; CL_MENU_CUR=$CL_CHOICE
        return 0
    fi

    CL_IN_UI=1
    printf '\033[?1049h\033[?25l'
    while :; do
        local hlines
        hlines=$(printf '%s\n' "$header" | wc -l | tr -d ' ')
        rows=$(($(tput lines 2>/dev/null || echo 24) - hlines - 4)); [ "$rows" -lt 3 ] && rows=3
        cols=$(tput cols 2>/dev/null || echo 80)
        [ "$cur" -lt "$top" ] && top=$cur
        [ "$cur" -ge $((top + rows)) ] && top=$((cur - rows + 1))
        # keep the section title above the first item visible
        [ "$top" -eq 1 ] && top=0
        out=$'\033[H\033[2J'"$header"$'\n'
        num=0
        for ((i = 0; i < n; i++)); do
            case "${items[i]}" in '#'*) ;; *) num=$((num + 1)) ;; esac
            [ "$i" -lt "$top" ] || [ "$i" -ge $((top + rows)) ] && continue
            case "${items[i]}" in
                '#'*) out+=$'\n'"$BLUE$BOLD${items[i]#\#}$NC"$'\n'; continue ;;
            esac
            if [ "$num" -le 9 ]; then hl="$num)"; else hl='  '; fi
            if [ "$i" -eq "$cur" ]; then ptr="${CYAN}❯${NC}"; else ptr=' '; fi
            printf -v line '%s %s %s' "$ptr" "$hl" "$(cl_fit "${items[i]}" $((cols - 6)))"
            if [ "$i" -eq "$cur" ]; then out+="$BOLD$line$NC"$'\n'; else out+="$line"$'\n'; fi
        done
        out+=$'\n'"${DIM}↑/↓ move · enter select · 1-9 jump · / search · q back${NC}"
        printf '%s' "$out"
        cl_read_key
        step=0
        case "$CL_K" in
            up|k) step=-1 ;;
            down|j) step=1 ;;
            home|g) cur=${sel_idx[0]} ;;
            end|G) cur=${sel_idx[nsel - 1]} ;;
            pgup) for ((j = 0; j < rows; j++)); do [ "$cur" -gt "${sel_idx[0]}" ] && cur=$((cur - 1)); done ;;
            pgdn) for ((j = 0; j < rows; j++)); do [ "$cur" -lt "${sel_idx[nsel - 1]}" ] && cur=$((cur + 1)); done ;;
            enter) CL_CHOICE=$cur; CL_MENU_CUR=$cur; cl_restore_tty; return 0 ;;
            q|Q|esc) CL_MENU_CUR=$cur; cl_restore_tty; return 1 ;;
            [1-9]) if [ "$CL_K" -le "$nsel" ]; then
                       CL_CHOICE=${sel_idx[CL_K - 1]}; CL_MENU_CUR=$CL_CHOICE; cl_restore_tty; return 0
                   fi ;;
            /) printf '\033[?25h\n/'; IFS= read -r q </dev/tty; printf '\033[?25l'
               q=$(printf '%s' "$q" | tr '[:upper:]' '[:lower:]')
               if [ -n "$q" ]; then
                   for ((j = 1; j <= n; j++)); do
                       i=$(((cur + j) % n))
                       case "${items[i]}" in '#'*) continue ;; esac
                       case "$(printf '%s' "${items[i]}" | tr '[:upper:]' '[:lower:]')" in
                           *"$q"*) cur=$i; break ;;
                       esac
                   done
               fi ;;
            *) if [ "${#CL_K}" -eq 1 ]; then CL_KEY=$CL_K; CL_MENU_CUR=$cur; cl_restore_tty; return 2; fi ;;
        esac
        # move to the next selectable item, skipping section titles
        while [ "$step" -ne 0 ]; do
            i=$((cur + step))
            [ "$i" -lt 0 ] || [ "$i" -ge "$n" ] && break
            cur=$i
            case "${items[cur]}" in '#'*) ;; *) break ;; esac
        done
        case "${items[cur]}" in '#'*) cur=${sel_idx[0]} ;; esac
    done
}

# --- cleaning -------------------------------------------------------------------

cl_log() { # ACTION KB WHAT
    mkdir -p "$CL_STATE_DIR" 2>/dev/null || return 0
    printf '%s\t%s\t%s\t%s\t%s\n' "$CL_NOW" "$(basename "$0" .sh)" "$1" "$2" "$3" >> "$CL_HISTORY"
}

cl_move_to_trash() {
    local p=$1 base dest
    base=$(basename "$p")
    dest="$HOME/.Trash/$base"
    if [ -e "$dest" ] || [ -L "$dest" ]; then dest="$HOME/.Trash/$base $$-$RANDOM"; fi
    mv "$p" "$dest" 2>/dev/null || sudo -n mv "$p" "$dest" 2>/dev/null
}

# cl_delete PATH : delete (or move to the Trash with -t). Unloads launchd jobs first.
# sudo is only used non-interactively: cl_sudo_if_needed authenticates up front.
cl_delete() {
    local p=$1
    [ -e "$p" ] || [ -L "$p" ] || return 0
    cl_guard "$p" || return 1
    case "$p" in
        "$HOME"/Library/LaunchAgents/*.plist|/Library/LaunchAgents/*.plist)
            launchctl bootout "gui/$(id -u)" "$p" 2>/dev/null ;;
        /Library/LaunchDaemons/*.plist)
            sudo -n launchctl bootout system "$p" 2>/dev/null ;;
    esac
    if [ "$USE_TRASH" -eq 1 ] && [[ "$p" != "$HOME/.Trash/"* ]]; then
        cl_move_to_trash "$p"
    else
        rm -rf "$p" 2>/dev/null || sudo -n rm -rf "$p" 2>/dev/null
    fi
    if [ -e "$p" ] || [ -L "$p" ]; then
        cl_log failed - "$p"; return 1
    fi
    if [ "$USE_TRASH" -eq 1 ]; then cl_log trashed - "$p"; else cl_log deleted - "$p"; fi
    return 0
}

# Ask for the sudo password once, if a picked item needs root: flagged actions, or paths
# the user can't write.
cl_sudo_if_needed() {
    local i p need=0 n=${#CL_LABEL[@]}
    for ((i = 0; i < n && need == 0; i++)); do
        [ "${CL_SEL[i]}" -eq 1 ] || continue
        if [ "${CL_ROOT[i]}" -eq 1 ]; then need=1; break; fi
        [ -n "${CL_PATHS[i]}" ] || continue
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            if [ ! -w "$(dirname "$p")" ] || { [ -e "$p" ] && [ ! -w "$p" ]; }; then need=1; break; fi
        done <<< "${CL_PATHS[i]}"
    done
    [ "$need" -eq 1 ] || return 0
    echo "Some picked items belong to root: sudo asks for your password once."
    sudo -v || cl_warn "sudo not available: root-owned items will fail."
}

cl_clean_selected() {
    local i n=${#CL_LABEL[@]} p ok before after done_kb=0 failed=0 verb
    CL_NOW=$(date '+%Y-%m-%d %H:%M:%S')
    before=$(cl_free_kb)
    cl_sudo_if_needed
    [ -n "$CL_PRE_CLEAN" ] && "$CL_PRE_CLEAN"
    if [ "$USE_TRASH" -eq 1 ]; then verb='Moved to Trash'; else verb='Cleaned'; fi
    for ((i = 0; i < n; i++)); do
        [ "${CL_SEL[i]}" -eq 1 ] || continue
        ok=1
        if [ -n "${CL_ACTION[i]}" ]; then
            "${CL_ACTION[i]}" "${CL_ARG[i]}" || ok=0
            cl_log "$([ "$ok" -eq 1 ] && echo action || echo failed)" "${CL_KB[i]}" "${CL_LABEL[i]}"
        else
            while IFS= read -r p <&5; do
                [ -n "$p" ] && { cl_delete "$p" || ok=0; }
            done 5<<< "${CL_PATHS[i]}"
        fi
        if [ "$ok" -eq 1 ]; then
            printf '  %s✓%s %10s  %s\n' "$GREEN" "$NC" "${CL_HUM[i]}" "${CL_LABEL[i]}"
            done_kb=$((done_kb + CL_KB[i]))
        else
            printf '  %s✗%s %10s  %s %s(partly: in use, permissions or SIP)%s\n' "$RED" "$NC" "${CL_HUM[i]}" "${CL_LABEL[i]}" "$DIM" "$NC"
            failed=$((failed + 1))
        fi
    done
    after=$(cl_free_kb)
    echo
    echo "${GREEN}${verb}: about $(cl_human "$done_kb").${NC} Free space: $(cl_human "$before") → $(cl_human "$after")."
    [ "$USE_TRASH" -eq 1 ] && echo "Items are in the Trash: restore them from there, or empty it to reclaim the space."
    [ "$failed" -gt 0 ] && echo "${YELLOW}${failed} item(s) were not fully cleaned. Full Disk Access for the terminal helps (System Settings → Privacy & Security).${NC}"
    echo "${DIM}History: $CL_HISTORY${NC}"
}

# cl_finish TITLE : show / pick / clean the registered items according to the mode.
# --summary prints "TOTAL_KB<TAB>ITEMS<TAB>SELECTED_KB" to fd 3.
cl_finish() {
    local title=${1:-Items} n=${#CL_LABEL[@]} i total=0
    for ((i = 0; i < n; i++)); do total=$((total + CL_KB[i])); done
    cl_selected_totals
    if [ "$SUMMARY" -eq 1 ]; then
        printf '%s\t%s\t%s\n' "$total" "$n" "$CL_SEL_KB" >&3
        return 0
    fi
    echo
    if [ "$n" -eq 0 ]; then echo "${GREEN}Nothing to clean.${NC}"; return 0; fi
    cl_sort_by_size
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "${BOLD}$title${NC}"
        cl_print_items
        echo
        echo "Found $(cl_human "$total") in $n item(s); [x] = selected by default ($(cl_human "$CL_SEL_KB"))."
        echo "${YELLOW}Preview only: nothing was changed.${NC}"
        return 0
    fi
    if [ "$ASSUME_YES" -eq 0 ]; then
        cl_checklist "$title · found $(cl_human "$total")" || { echo "${YELLOW}Cancelled, nothing was changed.${NC}"; return 0; }
    fi
    cl_selected_totals
    if [ "$CL_SEL_N" -eq 0 ]; then echo "Nothing selected."; return 0; fi
    echo "${BOLD}$title${NC}: $CL_SEL_N item(s), $(cl_human "$CL_SEL_KB")"
    for ((i = 0; i < n; i++)); do
        [ "${CL_SEL[i]}" -eq 1 ] && printf '  %10s  %s\n' "${CL_HUM[i]}" "${CL_LABEL[i]}"
    done
    if [ "$USE_TRASH" -eq 1 ]; then
        cl_confirm "Move these $CL_SEL_N item(s) to the Trash?" || { echo "Cancelled."; return 0; }
    else
        cl_confirm "Permanently delete these $CL_SEL_N item(s)?" || { echo "Cancelled."; return 0; }
    fi
    cl_clean_selected
}
