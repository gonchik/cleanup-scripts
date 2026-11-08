#!/usr/bin/env bash
#
# macos_cleaner.sh - interactive launcher for the macOS cleanup scripts in this folder.
#
# Usage: ./macos_cleaner.sh          menu: scan, pick categories and items, clean
#        ./macos_cleaner.sh --scan   read-only overview of reclaimable space, then exit
#   -h, --help
#
# Every category is a standalone script (run any of them with --help); the launcher only
# starts them. Modes (key m in the menu):
#   Clean    pick items in a checklist, confirm, delete
#   Trash    same, but items are moved to the Trash (restorable)
#   Preview  list what would be cleaned, change nothing
# Ctrl-C inside a category returns to the menu.

set -uo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib/common.sh"

SCAN_ONLY=0
case "${1:-}" in
    '') ;;
    --scan) SCAN_ONLY=1 ;;
    -h|--help) cl_usage; exit 0 ;;
    *) cl_bad_opt "$1" ;;
esac
cl_init

# Categories: title | script | capabilities (s = --summary, t = --trash, c = own checklist)
CATS=(
    "Logs & crash reports|logs_reviewer.sh|stc"
    "Application caches|clean_caches.sh|stc"
    "Browser caches|clean_browser_caches.sh|stc"
    "Leftovers of removed apps|find_uninstalled_apps.sh|stc"
    "Old files & installers|clean_old_files.sh|stc"
    "Duplicate files|find_duplicates.sh|stc"
    "System junk: Trash, temp, snapshots|clean_system_junk.sh|stc"
    "Developer junk: Xcode, brew, IDEs|zsh_macos_cleanup.sh|s"
)
NCATS=${#CATS[@]}
SCAN_FOUND=() SCAN_SEL=()
for ((i = 0; i < NCATS; i++)); do SCAN_FOUND[i]='' SCAN_SEL[i]=''; done
MODE=clean

cat_field() { # INDEX FIELD(1-3)
    local t s c
    IFS='|' read -r t s c <<< "${CATS[$1]}"
    case "$2" in 1) echo "$t" ;; 2) echo "$s" ;; 3) echo "$c" ;; esac
}

mode_text() {
    case "$MODE" in
        clean)   echo "${BOLD}${RED}CLEAN${NC}   pick items, confirm, delete permanently" ;;
        trash)   echo "${BOLD}${YELLOW}TRASH${NC}   pick items, confirm, move to the Trash (restorable)" ;;
        preview) echo "${BOLD}${GREEN}PREVIEW${NC} list only, nothing is changed" ;;
    esac
}

next_mode() {
    case "$MODE" in clean) MODE=trash ;; trash) MODE=preview ;; preview) MODE=clean ;; esac
}

disk_line() {
    df -k "$CL_DATA_VOL" 2>/dev/null | awk 'NR == 2 { print $2, $4 }' | {
        read -r total avail
        echo "Disk: $(cl_human "${avail:-0}") free of $(cl_human "${total:-0}")"
    }
}

clear_screen() { [ -t 1 ] && printf '\033[H\033[2J'; }

# --- scan ---------------------------------------------------------------------

scan_all() {
    local i script caps pids=() running total found sel sum_found=0 sum_sel=0 spin='|/-\' k=0
    echo "${BOLD}Scanning (read-only)...${NC}"
    for ((i = 0; i < NCATS; i++)); do
        caps=$(cat_field "$i" 3)
        case "$caps" in *s*) ;; *) continue ;; esac
        script=$(cat_field "$i" 2)
        bash "$DIR/$script" --summary > "$CL_TMP/scan.$i" 2>/dev/null </dev/null &
        pids[${#pids[@]}]=$!
    done
    total=${#pids[@]}
    while :; do
        running=$(jobs -rp | wc -l | tr -d ' ')
        [ "$running" -eq 0 ] && break
        [ -t 1 ] && printf '\r  %s %d of %d categories done ' "${spin:k++%4:1}" $((total - running)) "$total"
        sleep 0.3
    done
    wait 2>/dev/null
    [ -t 1 ] && printf '\r\033[K'
    printf '\n  %-40s %12s %14s\n' "Category" "Found" "Default pick"
    for ((i = 0; i < NCATS; i++)); do
        [ -s "$CL_TMP/scan.$i" ] || continue
        IFS=$'\t' read -r found _ sel < "$CL_TMP/scan.$i"
        [[ "$found" =~ ^[0-9]+$ ]] || continue
        [[ "$sel" =~ ^[0-9]+$ ]] || sel=0
        SCAN_FOUND[i]=$found SCAN_SEL[i]=$sel
        sum_found=$((sum_found + found)) sum_sel=$((sum_sel + sel))
        printf '  %-40s %12s %14s\n' "$(cat_field "$i" 1)" "$(cl_human "$found")" "$(cl_human "$sel")"
    done
    printf '  %s%-40s %12s %14s%s\n' "$BOLD" "Total" "$(cl_human "$sum_found")" "$(cl_human "$sum_sel")" "$NC"
    echo
    echo "${DIM}Found = everything listed; Default pick = what is pre-selected as safe.${NC}"
    echo "${DIM}Categories may overlap a little (e.g. developer junk also covers some caches).${NC}"
}

# --- running scripts ----------------------------------------------------------

run_script() { # SCRIPT ARGS...
    local script=$1 rc
    shift
    printf '%s$ ./%s' "$DIM" "$script"; [ $# -gt 0 ] && printf ' %q' "$@"; printf '%s\n' "$NC"
    trap ':' INT                       # Ctrl-C stops the script, not the launcher
    bash "$DIR/$script" "$@"
    rc=$?
    trap 'exit 130' INT
    return "$rc"
}

mode_args() { # CAPS -> sets ARGS for the current mode
    ARGS=()
    case "$MODE" in
        preview) ARGS=(-n) ;;
        trash)   case "$1" in *t*) ARGS=(-t) ;; esac ;;
    esac
}

run_category() { # INDEX
    local i=$1 title script caps r
    title=$(cat_field "$i" 1) script=$(cat_field "$i" 2) caps=$(cat_field "$i" 3)
    clear_screen
    echo "${BOLD}$title${NC}   mode: $(mode_text)"
    mode_args "$caps"
    case "$caps" in
        *c*) run_script "$script" ${ARGS[@]+"${ARGS[@]}"} ;;
        *)
            # No per-item checklist: always preview first, then ask
            run_script "$script" -n
            [ "$MODE" = preview ] && return 0
            [ "$MODE" = trash ] && echo "${YELLOW}This category has no Trash mode: a run deletes permanently.${NC}"
            echo
            read -r -p "Run it now? [y] yes  [d] deep (also Xcode archives, Gradle/npm/pip caches)  [N] no: " r </dev/tty
            case "$r" in
                [Yy]*) run_script "$script" ;;
                [Dd]*) run_script "$script" --deep ;;
                *) echo "Skipped." ;;
            esac ;;
    esac
}

clean_several() {
    local i order=()
    cl_reset_items
    for ((i = 0; i < NCATS; i++)); do
        cl_push 1 "$(cat_field "$i" 1)" "${SCAN_FOUND[i]:-0}" '' '' ''
        [ -n "${SCAN_FOUND[i]}" ] || CL_HUM[i]='not scanned'
    done
    cl_checklist "Clean several categories, one after another (mode: $MODE)" || return 0
    for ((i = 0; i < NCATS; i++)); do [ "${CL_SEL[i]}" -eq 1 ] && order[${#order[@]}]=$i; done
    for i in ${order[@]+"${order[@]}"}; do
        run_category "$i"
        cl_pause
    done
}

# --- tools --------------------------------------------------------------------

uninstall_app() {
    local p bid name labels=() names=() bids=() n
    echo "Reading installed applications..."
    while IFS= read -r p; do
        bid=$(plutil -extract CFBundleIdentifier raw "$p/Contents/Info.plist" 2>/dev/null) || continue
        case "$bid" in com.apple.*) continue ;; esac
        printf '%s\t%s\t%s\n' "$(basename "$p" .app)" "$bid" "$p"
    done < <(find /Applications "$HOME/Applications" -maxdepth 2 -name '*.app' -prune 2>/dev/null) \
        | sort -f > "$CL_TMP/apps"
    while IFS=$'\t' read -r name bid p; do
        labels[${#labels[@]}]="$name  ($bid)"
        names[${#names[@]}]=$name
        bids[${#bids[@]}]=$bid
    done < "$CL_TMP/apps"
    n=${#labels[@]}
    [ "$n" -gt 0 ] || { echo "No third-party applications found."; return 0; }
    CL_MENU_CUR=0
    cl_menu "${BOLD}Uninstall which application?${NC} (app + all its data; you confirm every item)" "${labels[@]}" || return 0
    name=${names[CL_CHOICE]} bid=${bids[CL_CHOICE]}
    clear_screen
    mode_args t
    ARGS[${#ARGS[@]}]=-u
    # whole-word name matching is safe from 3 characters on
    if [ "${#name}" -ge 3 ]; then
        run_script remove_app_leftovers.sh "${ARGS[@]}" "$name" "$bid"
    else
        run_script remove_app_leftovers.sh "${ARGS[@]}" "$bid"
    fi
}

leftovers_by_name() {
    local target
    clear_screen
    echo "Removes every file of one app (already deleted or not). Examples: Skype, com.skype.skype"
    read -r -p "App name or bundle ID: " target </dev/tty || return 0
    [ -n "$target" ] || return 0
    mode_args t
    run_script remove_app_leftovers.sh ${ARGS[@]+"${ARGS[@]}"} "$target"
}

simple_tool() { # SCRIPT [ARGS for non-preview...] : scripts with their own confirmation
    local script=$1
    shift
    clear_screen
    if [ "$MODE" = preview ]; then run_script "$script" -n; else run_script "$script" "$@"; fi
}

show_history() {
    clear_screen
    echo "${BOLD}Cleanup history${NC}  ($CL_HISTORY)"
    if [ ! -s "$CL_HISTORY" ]; then echo "Nothing cleaned yet."; return 0; fi
    tail -n 60 "$CL_HISTORY" | awk -F'\t' '{ printf "%s  %-24s %-9s %s\n", $1, $2, $3, $5 }'
    echo
    echo "Totals: $(awk -F'\t' '{ n[$3]++ } END { for (a in n) printf "%s %d  ", a, n[a] }' "$CL_HISTORY")"
}

# --- main ---------------------------------------------------------------------

if [ "$SCAN_ONLY" -eq 1 ]; then
    scan_all
    exit 0
fi

ITEMS=() ACTS=()
add_item() { ITEMS[${#ITEMS[@]}]=$1; ACTS[${#ACTS[@]}]=$2; }

build_menu() {
    local i label
    ITEMS=() ACTS=()
    add_item "#Overview" ''
    add_item "Scan everything (read-only)" scan
    add_item "Clean several categories..." several
    add_item "Switch mode (now: $MODE)" mode
    add_item "#Categories" ''
    for ((i = 0; i < NCATS; i++)); do
        label=$(cat_field "$i" 1)
        if [ -n "${SCAN_FOUND[i]}" ]; then
            printf -v label '%-38s %10s found' "$label" "$(cl_human "${SCAN_FOUND[i]}")"
        fi
        add_item "$label" "cat:$i"
    done
    add_item "#Applications" ''
    add_item "Uninstall an application..." uninstall
    add_item "Remove leftovers of an app by name..." leftovers
    add_item "Remove GlobalProtect VPN completely" gp
    add_item "Remove Yandex Browser" yandex
    add_item "#Maintenance" ''
    add_item "Homebrew audit (outdated, orphans, doctor; Clean mode offers fixes)" brew
    add_item "Reset login password history (slow-login fix)" pwhist
    add_item "View cleanup history" history
    add_item "Quit" quit
}

CL_MENU_CUR=1
while :; do
    build_menu
    header="${BOLD}macOS Cleaner${NC}   $(disk_line)"$'\n'"Mode: $(mode_text)   ${DIM}(m: switch)${NC}"
    saved_cur=$CL_MENU_CUR
    cl_menu "$header" "${ITEMS[@]}"
    rc=$?
    case "$rc" in
        1) break ;;
        2) case "$CL_KEY" in
               m|M) next_mode ;;
               s|S) clear_screen; scan_all; cl_pause ;;
               h|H) show_history; cl_pause ;;
           esac
           continue ;;
    esac
    act=${ACTS[CL_CHOICE]}
    case "$act" in
        quit) break ;;
        mode) next_mode; continue ;;
        scan) clear_screen; scan_all ;;
        several) clean_several; continue ;;
        cat:*) run_category "${act#cat:}" ;;
        uninstall) uninstall_app; CL_MENU_CUR=$saved_cur ;;
        leftovers) leftovers_by_name ;;
        gp) simple_tool global_protect_remover.sh ;;
        yandex) simple_tool yandex_browser_remover.sh ;;
        brew) clear_screen; if [ "$MODE" = preview ]; then run_script brew_audit.sh; else run_script brew_audit.sh --fix; fi ;;
        pwhist) simple_tool zsh_macos_cleanup_account_data.sh ;;
        history) show_history ;;
    esac
    cl_pause
done
echo "Bye."
