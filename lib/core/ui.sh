#!/bin/bash
# lib/core/ui.sh -- colours, messages, menus and the interactive prompts.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# success_msg takes an optional message. Callers in the other modules pass one, which
# this file alone cannot see; disable the "call has no arguments" pair here.
# shellcheck disable=SC2119,SC2120
status_msg() { echo -ne "\r${CLEAR_LINE}${BLUE}==>${NC} $1... "; }

error_msg() { echo -e "\n${RED}Error:${NC} $1"; }

# Prints "Done." with no argument, or the given message when there is one.
# Sixteen call sites already pass a message (patch counts, rollback outcome,
# migration results) and were having it silently discarded because this function
# ignored its argument — so "Rolled back to X — nothing changed" reached the user
# as a bare "Done.".
success_msg() {
    if [ -n "$1" ]; then
        echo -e "${GREEN}$1${NC}"
    else
        echo -e "${GREEN}Done.${NC}"
    fi
}

warn_msg() { echo -e "\r${CLEAR_LINE}${YELLOW}Warning:${NC} $1"; }

# Press-Enter prompt: used after every action and every informational screen.
#
# The keypress is read from the CONTROLLING TERMINAL, never from stdin. The
# documented launch is `curl -sSL .../install.sh | bash`, where stdin IS the
# script itself: a plain `read` there either returns instantly without waiting
# (so the prompt flashes past and you never see it) or swallows a line of the
# script. Reading /dev/tty is correct under `bash install.sh` and `curl | bash`
# alike.
#
# There is deliberately no timer — the message stays until Enter is pressed.
# With no terminal at all (cron, non-interactive ssh) there is nobody to press
# it, so the read fails immediately and the wait is skipped rather than blocking
# forever.
wait_to_continue() {
    echo -ne "\n${BLUE}>>${NC} Press Enter to continue..."
    # Open the terminal as fd 3, and probe it inside a group so the failure is
    # silent. Bash applies redirections left to right, so
    # `exec 3</dev/tty 2>/dev/null` reports the failed open to the ORIGINAL
    # stderr before 2>/dev/null takes effect — printing
    # "/dev/tty: Device not configured" once per screen on a headless run.
    # The group is not a subshell, so fd 3 stays open for the read below.
    if { exec 3</dev/tty; } 2>/dev/null; then
        read -r junk <&3 || true
        exec 3<&-
    fi
    echo ""
}

# --- COMPATIBILITY HELPERS ---
# The toolkit states which upstream versions it was tested against; it does not
# enforce them. A user on a different version is asked to report back, which is
# how the tested list (and COMPATIBILITY.md) gets updated.

# confirm_action <question> -- Yes/No confirmation, defaulting to Yes ([Y/n]).
#
# This used to read a SINGLE character (`read -n1`) after a 0.1s "buffer flush"
# read that silently swallowed type-ahead. On a phone that combination misfires:
# a "y" typed a moment early was eaten by the flush, and anything that was not
# literally y/Y — a stray CR from the soft keyboard, a repeated Enter — fell
# through to the catch-all and CANCELLED. The result was the worst possible
# behaviour: typing `y` sent the user back to the menu while pressing Enter
# alone went ahead (8x, 2026-11-18). It now reads a whole line, accepts an
# explicit yes or no, and re-asks on anything else rather than guessing.
#
# Input is read from the controlling terminal when there is one: the documented
# launch is `curl -sSL .../install.sh | bash`, where stdin is the script itself.
# has_tty -- is there a controlling terminal to draw on and read from?
# Absent under cron, a background Termux RUN_COMMAND, or any piped invocation.
has_tty() {
    if { exec 3</dev/tty; } 2>/dev/null; then
        exec 3<&-
        return 0
    fi
    return 1
}

confirm_action() {
    local prompt="$1" answer tty_ok=0
    if has_tty; then
        exec 3</dev/tty
        tty_ok=1
    fi

    while true; do
        echo -ne "\n${BLUE}>>${NC} ${prompt}? [Y/n]: "
        if [ "$tty_ok" -eq 1 ]; then
            # EOF on the tty is not an answer — the terminal went away.
            if ! read -r answer <&3; then
                exec 3<&-
                echo -e "\n${YELLOW}No answer received — treating as No.${NC}"
                return 1
            fi
        else
            # No terminal at all: a failed read means nobody can answer. This
            # used to fall through as `answer=""`, which matched the YES branch
            # and auto-confirmed destructive prompts (WIPE ALL) headlessly.
            if ! read -r answer; then
                echo -e "\n${YELLOW}No terminal and no answer on stdin — treating as No.${NC}"
                return 1
            fi
        fi
        # Soft keyboards can deliver CR instead of LF; strip either.
        answer="${answer%$'\r'}"

        # Spelled out rather than ${answer,,}: that expansion is bash 4+, and this
        # script is also run under bash 3.2 (macOS) for testing.
        case "$answer" in
            ""|y|Y|yes|YES|Yes)
                [ "$tty_ok" -eq 1 ] && exec 3<&-
                echo -e "${GREEN}Proceeding...${NC}"
                return 0
                ;;
            n|N|no|NO|No)
                [ "$tty_ok" -eq 1 ] && exec 3<&-
                echo -e "${RED}Cancelled.${NC}"
                sleep 0.5
                return 1
                ;;
            *)
                echo -e "${YELLOW}Please answer ${GREEN}y${NC} or ${YELLOW}n${NC} — or press Enter to accept the default.${NC}"
                ;;
        esac
    done
}

# --- 2.5. TUI HELPERS ---
# Use whiptail for menus; fallback to plain text if unavailable.

# Detect terminal size for whiptail sizing
get_term_size() {
    local rows cols
    if [ -t 0 ]; then
        read -r rows cols < <(stty size 2>/dev/null || echo "24 80")
    else
        rows=24; cols=80
    fi
    # Cap whiptail dimensions with padding
    local whi_rows=$(( rows > 10 ? rows - 4 : rows ))
    local whi_cols=$(( cols > 20 ? cols - 4 : cols ))
    # Minimum safe sizes for whiptail
    [ "$whi_rows" -lt 15 ] && whi_rows=15
    [ "$whi_cols" -lt 50 ] && whi_cols=50
    echo "$whi_rows $whi_cols"
}

# Compute the whiptail geometry on first use, not at script load.
#
# This used to run unconditionally, so every `--api status` the app's supervisor
# sends paid for a get_term_size subshell and two awk processes it never reads.
# The values are fixed once per process, which is what the old startup assignment
# did too, so a resize behaves exactly as before.
_whi_ensure_size() {
    [ -n "${WHI_ROWS:-}" ] && return 0
    read -r WHI_ROWS WHI_COLS <<EOF
$(get_term_size)
EOF
}

# show_menu <title> <items...
# items are passed as tag desc pairs, without dynamic status prefixing.
show_whi_menu() {
    local title="$1"; shift
    # Exit code 2 is deliberately distinct from "user cancelled" (1). The main
    # loop used to treat both as a clean exit, so a headless run printed the
    # banner, could open no menu, and reported success having done nothing.
    if ! has_tty; then
        return 2
    fi
    local -a items=() tags=() descs=()
    while [ $# -gt 0 ]; do
        items+=("$1" "$2")
        tags+=("$1")
        if [ "$1" = "" ]; then
            descs+=(" ")  # Use blank space for separator
        else
            descs+=("$2")
        fi
        shift 2
    done

    if command -v gum >/dev/null 2>&1; then
        clear >&2
        gum style --border double --margin "1" --padding "1" --border-foreground 212 "Droid AI Toolkit v$VERSION" >&2
        local choice_desc
        choice_desc=$(gum choose --header "$title" --cursor="> " "${descs[@]}") || return 1
        for i in "${!descs[@]}"; do
            if [ "${descs[$i]}" = "$choice_desc" ]; then
                echo "${tags[$i]}"
                return 0
            fi
        done
        return 1
    else
        _whi_ensure_size
        whiptail --title "Droid AI Toolkit v$VERSION" --nocancel --ok-button "Enter" --menu "$title" "$WHI_ROWS" "$WHI_COLS" $(( ${#items[@]} / 2 )) \
            "${items[@]}" 3>&1 1>&2 2>&3
    fi
}

# yesno <text>
# Standard confirmation dialog: Yes → proceed, No → cancel
# Returns 0 if user confirms (Yes), 1 if user cancels (No)
whiptail_confirm() {
    local text="$1"
    if ! has_tty; then
        return 1
    fi
    if command -v gum >/dev/null 2>&1; then
        gum confirm "$text"
        return $?
    else
        _whi_ensure_size
        if ! whiptail --title "Confirm" --yes-button "Yes" --no-button "No" --yesno "$text" 8 "$WHI_COLS" 3>&1 1>&2 2>&3; then
            return 1
        fi
        return 0
    fi
}

# confirm_destructive <text> -- confirmation for an action that removes data.
# Headless this refuses unless --yes was passed: pre-approving a wipe must be an
# explicit flag, never the absence of a person at the keyboard.
confirm_destructive() {
    local text="$1"
    if [ "${ASSUME_YES:-0}" -eq 1 ]; then
        echo -e "${YELLOW}--yes given: proceeding without confirmation.${NC}"
        return 0
    fi
    if ! has_tty; then
        error_msg "Refusing a destructive action with no terminal. Re-run with --yes to pre-approve it."
        return 1
    fi
    whiptail_confirm "$text"
}

# msgbox <text>
whiptail_msg() {
    local text="$1"
    # Second arg: fixed box height, or "auto" to size to the message and clamp
    # to the terminal. "auto" exists for multi-line tables (the compatibility
    # screen); the default stays 8 so existing callers are unchanged.
    local height="${2:-8}"
    if [ "$height" = "auto" ]; then
        height=$(( $(printf '%s\n' "$text" | wc -l) + 4 ))
        [ "$height" -lt 8 ] && height=8
    fi
    _whi_ensure_size
    [ "${WHI_ROWS:-0}" -gt 0 ] && [ "$height" -gt "$WHI_ROWS" ] && height="$WHI_ROWS"
    if command -v gum >/dev/null 2>&1; then
        echo ""
        gum style --border normal --border-foreground 212 --padding "1 2" "$text"
        echo -n "Press Enter to continue..."
        read -r
    else
        whiptail --title "Notice" --msgbox "$text" "$height" "$WHI_COLS" 3>&1 1>&2 2>&3
    fi
}

# Execute a command with a loading spinner & localized logs
execute() {
    local cmd="$1"
    local msg="$2"
    local frames='|/-\'
    local tmp_log; tmp_log=$(mktemp)
    
    # Start spinner in background
    (
        while true; do
            for (( i=0; i<${#frames}; i++ )); do
                printf "\r${CLEAR_LINE}${BLUE}==>${NC} %s [%s] " "$msg" "${frames:$i:1}"
                sleep 0.15
            done
        done
    ) &
    local spinner_pid=$!
    
    # Ensure spinner dies if user hits Ctrl+C — print context before aborting
    trap 'echo -e "\n${YELLOW}Interrupted by user.${NC}"; kill $spinner_pid 2>/dev/null; rm -f "$tmp_log"; exit 1' INT TERM
    
    # Run the command in a subshell so a `cd` inside it cannot leak into later
    # steps (the koffi patch's `cd` used to relocate every following command,
    # which is how a stray directory appeared inside the installed package).
    local exit_code=0
    ( eval "$cmd" ) > "$tmp_log" 2>&1 || exit_code=$?
    
    # Stop spinner & cleanup trap
    kill $spinner_pid 2>/dev/null || true
    wait $spinner_pid 2>/dev/null || true
    trap - INT TERM
    
    # Append to main log
    cat "$tmp_log" >> "$LOG_FILE"
    
    if [ $exit_code -eq 0 ]; then
        echo -e "${GREEN}Done.${NC}"
        return 0
    else
        printf "\r${CLEAR_LINE}${BLUE}==>${NC} %s ${RED}Failed!${NC}\n" "$msg"
        echo -e "\n${RED}Error details for this step:${NC}"
        # Tail THIS step's output. Tailing the whole log showed the previous
        # step's error instead, so a later failure looked like a repeat of the
        # earlier one (two "Failed!" blocks, identical stack traces).
        tail -n 15 "$tmp_log"
        echo -e "\n${YELLOW}Full log available at: $LOG_FILE${NC}"
        return $exit_code
    fi
}


# Stops app processes, kills PM2, and cleans lock files.
# Usage: prepare_for_install <app_name> [extra_pkill_patterns...]
prepare_for_install() {
    local app="$1"
    shift
    # Plain-English heads-up before acting: `pm2 kill` shuts down the ENTIRE PM2
    # daemon, so every managed service stops — not only the app being installed —
    # and pkill -9 gives no chance to flush state. Users should know that before it
    # happens, and know their data survives it.
    echo -e "${YELLOW}Stopping background services first:${NC}"
    echo -e "  - every PM2-managed service stops, not just $app (the PM2 daemon is shut down)"
    echo -e "  - the stop is immediate, so anything mid-run is interrupted"
    echo -e "  - your settings and data are kept — restart services later from SERVICES -> PM2"
    status_msg "Stopping existing tasks & freeing memory"
    pkill -9 -f "$app" 2>/dev/null || true
    for pat in "$@"; do
        pkill -9 -f "$pat" 2>/dev/null || true
    done
    command -v pm2 >/dev/null 2>&1 && pm2 kill >> "$LOG_FILE" 2>&1 || true
    success_msg
}

# Standard install preamble: clear log file, print log path.
begin_install() {
    # Discard the previous run's log so this run's log is unambiguous.
    rm -f "$LOG_FILE"
    echo -e "${YELLOW}Verbose logs: $LOG_FILE${NC} ${BLUE}(fresh log — the previous one was cleared)${NC}
"
}

# --- 3. TERMUX CHECK ---
