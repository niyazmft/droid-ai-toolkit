#!/bin/bash

# ==============================================================================
# DROID AI TOOLKIT (Termux)
# Version: 1.18.0
# Purpose: Install and manage AI tools (OpenClaw, Gemini CLI, n8n, Ollama,
#          Hermes, Paperclip) on Android via Termux with kernel patches and path fixes.
# ==============================================================================

# Do NOT enable set -e. This is an interactive installer with deliberate
# fallbacks (e.g. Hermes upstream installer failure → manual pip fallback).
# set -e would kill the shell mid-install and return user to the prompt
# without any error message, making debugging impossible on-device.
# set -o pipefail is also avoided for the same reason.

# --- 1. COLORS & GLOBALS ---
VERSION="1.18.0"
ARCH_TYPE=$(uname -m)

# Kept before the argument parser consumes $@ with shift. The API path re-execs
# itself (see the LD_PRELOAD note below), and without this the re-exec started the
# script with no arguments at all — which silently fell through to the TUI.
ORIGINAL_ARGS=("$@")

# Non-interactive n8n migration path. Used by the installer itself and for
# on-device verification: `bash install.sh --n8n-migrate`.
N8N_CLI_MIGRATE=0

# --- NON-INTERACTIVE SURFACE ---
# The APK drives this script through Termux's RUN_COMMAND intent, which has no
# TTY. `--api` selects the machine interface: NDJSON events on stdout, questions
# emitted as events and answered through a file (see docs/CONTRACT.md).
#
# `--yes` is the ONLY way to pre-approve a destructive action headlessly. A
# confirmation prompt with no terminal answers NO (see confirm_action).
API_MODE=0
API_CMD=""
API_ACTION=""
API_ANSWERS=""
API_RUN_ID=""
API_FRESH=0
# --fast: skip probes that start a Node/Python interpreter (tool --version). Used by
# the APK's supervisor, which polls status on a timer and cannot afford 19 s of CPU.
API_FAST=0
ASSUME_YES=0
# --force: the user has seen the "may not fit" warning and wants to try anyway. It
# overrides the capacity gates (memory, disk) and nothing else: a spec whose arch or
# predicate is unsatisfied is refused regardless, because no amount of intent makes
# armv8l run an aarch64-only tool.
API_FORCE=0
# Parameters for an action (--arg key=value), passed to steps as JSON.
API_PARAMS='{}'
while [ $# -gt 0 ]; do
    case "$1" in
        --n8n-migrate|--n8n-lan-https) N8N_CLI_MIGRATE=1 ;;
        --api)          API_MODE=1 ;;
        --yes|-y)       ASSUME_YES=1 ;;
        --fresh)        API_FRESH=1 ;;
        --fast)         API_FAST=1 ;;
        --force)        API_FORCE=1 ;;
        --answers)      shift; API_ANSWERS="${1:-}" ;;
        --arg)
            # key=value, repeatable. Kept as JSON so a step can read it without the
            # caller having to know the shell quoting rules of the engine.
            shift
            _kv="${1:-}"
            if [ -n "$_kv" ]; then
                API_PARAMS=$(printf '%s' "$API_PARAMS" | jq -c --arg kv "$_kv" '
                    ($kv | index("=")) as $i
                    | if $i == null then . else . + {($kv[0:$i]): ($kv[($i+1):])} end')
            fi
            ;;

        --run-id)       shift; API_RUN_ID="${1:-}" ;;
        list|status|health|run) API_CMD="$1" ;;
        -*)             : ;;  # unknown flag: ignore, as before
        *)              [ -z "$API_ACTION" ] && API_ACTION="$1" ;;
    esac
    shift
done
GREEN=$(printf '\033[0;32m')
BLUE=$(printf '\033[0;34m')
YELLOW=$(printf '\033[1;33m')
RED=$(printf '\033[0;31m')
MAGENTA=$(printf '\033[0;35m')
NC=$(printf '\033[0m')
CLEAR_LINE=$(printf '\033[K')

# Termux dynamically exports $PREFIX. Fallback just in case.
PREFIX=${PREFIX:-"/data/data/com.termux/files/usr"}

LOG_FILE="$HOME/droid_ai_toolkit.log"
TOOLKIT_CONFIG="$HOME/.openclaw/.toolkit_config"
OPENCLAW_ROOT="$PREFIX/lib/node_modules/openclaw"
SERVICE_DIR="$PREFIX/var/service/openclaw"
N8N_SERVICE_DIR="$PREFIX/var/service/n8n"
PAPERCLIP_SERVICE_DIR="$PREFIX/var/service/paperclip"
TERMUX_BIN="$PREFIX/bin"

# --- SELF-BOOTSTRAP (the piped install) ---
# README's launch is `curl .../install.sh | bash`. A pipe has no checkout beside it, so
# there is no lib/ or actions/ to source: the TUI would be this file's legacy copy while
# the app runs the engine, and the two would keep drifting. Fetch the toolkit once into
# ~/droid-ai-toolkit and re-exec the checkout copy, so both frontends run the same code.
#
# DROIDAI_NO_BOOTSTRAP=1 stays in this file (development / offline). The URL overrides
# exist for the engine tests.
TOOLKIT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    TOOLKIT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || TOOLKIT_DIR=""
fi

if [ -z "${TOOLKIT_DIR:-}" ] || [ ! -d "$TOOLKIT_DIR/lib" ]; then
    if [ "${DROIDAI_NO_BOOTSTRAP:-0}" != "1" ] && [ "${DROIDAI_BOOTSTRAPPED:-0}" != "1" ]; then
        _droidai_dest="${DROIDAI_DEST:-$HOME/droid-ai-toolkit}"
        _droidai_tmp="$HOME/.droid-ai-toolkit-fetch.$$"
        _droidai_log=$(mktemp 2>/dev/null || echo "$HOME/.droid-ai-toolkit-fetch.log")
        _droidai_repo="${DROIDAI_BOOTSTRAP_REPO:-https://github.com/niyazmft/droid-ai-toolkit.git}"
        _droidai_tgz="${DROIDAI_BOOTSTRAP_TGZ:-https://github.com/niyazmft/droid-ai-toolkit/archive/refs/heads/main.tar.gz}"
        rm -rf "$_droidai_tmp"
        _droidai_ok=0
        printf '==> Fetching the toolkit into %s\n' "$_droidai_dest"
        if command -v git >/dev/null 2>&1 \
            && git clone --depth 1 "$_droidai_repo" "$_droidai_tmp" >/dev/null 2>"$_droidai_log"; then
            _droidai_ok=1
        elif command -v curl >/dev/null 2>&1 && command -v tar >/dev/null 2>&1 \
            && mkdir -p "$_droidai_tmp" \
            && curl -fsSL "$_droidai_tgz" 2>>"$_droidai_log" \
                | tar -xz -C "$_droidai_tmp" --strip-components=1 2>>"$_droidai_log"; then
            _droidai_ok=1
        fi
        if [ "$_droidai_ok" -eq 1 ] && [ -f "$_droidai_tmp/install.sh" ]; then
            # Replace only a complete checkout, the same way the app provisions it.
            rm -rf "$_droidai_dest"
            mv "$_droidai_tmp" "$_droidai_dest" 2>/dev/null || _droidai_ok=0
        else
            _droidai_ok=0
        fi
        rm -f "$_droidai_log"
        if [ "$_droidai_ok" -eq 1 ]; then
            export DROIDAI_BOOTSTRAPPED=1
            cd "$_droidai_dest" 2>/dev/null || true
            exec bash ./install.sh "${ORIGINAL_ARGS[@]}"
        fi
        # Refresh failed. Running an existing checkout is better than refusing, but say
        # that it may be stale: the Hermes brick came from a months-old copy on disk.
        if [ -f "$_droidai_dest/install.sh" ]; then
            printf 'Warning: could not refresh the toolkit; running the existing checkout at %s (it may be stale).\n' \
                "$_droidai_dest" >&2
            export DROIDAI_BOOTSTRAPPED=1
            exec bash "$_droidai_dest/install.sh" "${ORIGINAL_ARGS[@]}"
        fi
        printf 'Error: could not download the toolkit and no checkout exists at %s.\n' \
            "$_droidai_dest" >&2
        printf 'Check the connection, or install git/curl/tar with: pkg install git curl tar\n' >&2
        exit 1
    fi
fi

# --- COMPATIBILITY: TESTED-VERSION MANIFEST (single source of truth) ---
# Upstream versions this toolkit has been verified against on a real device.
# "unknown" means it has never been verified and renders as "-" in the docs.
#
# Nothing here is enforced at install time. It is a statement of what has been
# tested, plus a pointer for users to report back either way. Update a value the
# day you confirm that version on a device.
#
# scripts/gen_compat.py renders COMPATIBILITY.md from this block, and
# `pnpm run lint:compat` fails if the doc drifts from it. Edit it HERE only.
COMPAT_UPDATED="2026-10-05"
REPORT_URL="https://github.com/niyazmft/droid-ai-toolkit/issues/new?template=compatibility_report.yml"
# Verified *environments*, not device models. A model name tells a stranger
# nothing and reads as "only these phones are supported"; the class (arch,
# Android version, RAM band) is what someone can map onto their own device.
# Model names belong in user reports — the report block prints them, which is
# diagnostic data, not a claim about what has been tested.
#
# Architecture is per-environment, so there is deliberately no single
# TESTED_ARCH: the two test devices differ (one 32-bit ARM, one 64-bit).
# Fields within an entry are comma-separated; entries are separated by `|`.
#
# Keep the highest verified version per tool. `scripts/gen_compat.py --adopt
# <ssh-host>` will not downgrade a recorded value (the y6 pi must not overwrite
# the newer 8x pi).
TESTED_ENVS="armv8l (32-bit), Android 9 (API 28), 1.8 GB RAM | aarch64 (64-bit), Android 10 (API 29), 3.6 GB RAM"
TESTED_OPENCLAW="2026.9.3"
TESTED_HERMES="0.20.0"
TESTED_GEMINI="0.43.0"
TESTED_PI="0.80.3"
TESTED_OLLAMA="0.31.1"
TESTED_N8N="unknown"
TESTED_PAPERCLIP="unknown"
TESTED_NANOBOT="unknown"

# Force correct npm path and bypass platform checks for LanceDB (Android support)
export npm_execpath="$TERMUX_BIN/npm"
export npm_config_force=true
export PNPM_HOME="$HOME/.local/share/pnpm"
case ":$PATH:" in
  *":$PNPM_HOME:"*) ;;
  *) export PATH="$PNPM_HOME:$PATH" ;;
esac

# Cache expensive PATH lookups for the session
_HAS_PNPM=$(command -v pnpm 2>/dev/null || true)
_HAS_PM2=$(command -v pm2 2>/dev/null || true)
_HAS_JQ=$(command -v jq 2>/dev/null || true)

# --- 2. HELPER FUNCTIONS ---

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

# compat_tested <key> -- tested upstream version for a tool key, or "unknown"
compat_tested() {
    case "$1" in
        openclaw)  echo "$TESTED_OPENCLAW" ;;
        hermes)    echo "$TESTED_HERMES" ;;
        gemini)    echo "$TESTED_GEMINI" ;;
        pi)        echo "$TESTED_PI" ;;
        ollama)    echo "$TESTED_OLLAMA" ;;
        n8n)       echo "$TESTED_N8N" ;;
        paperclip) echo "$TESTED_PAPERCLIP" ;;
        nanobot)   echo "$TESTED_NANOBOT" ;;
        *)         echo "unknown" ;;
    esac
}

# _first_semver <text> -- first x.y.z found in a version banner
_first_semver() {
    printf '%s' "$1" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

# compat_installed <key> -- installed version, or "" when absent/unreadable
compat_installed() {
    local out=""
    case "$1" in
        openclaw) out=$(command -v openclaw >/dev/null 2>&1 && openclaw --version 2>/dev/null) ;;
        gemini)   out=$(command -v gemini   >/dev/null 2>&1 && gemini   --version 2>/dev/null) ;;
        pi)       out=$(command -v pi       >/dev/null 2>&1 && pi       --version 2>/dev/null) ;;
        n8n)      out=$(command -v n8n      >/dev/null 2>&1 && n8n      --version 2>/dev/null) ;;
        ollama)   out=$(command -v ollama   >/dev/null 2>&1 && ollama   --version 2>/dev/null) ;;
        nanobot)  out=$(command -v nanobot  >/dev/null 2>&1 && nanobot  --version 2>/dev/null) ;;
        hermes)   [ -x "$TERMUX_BIN/hermes" ] && out=$("$TERMUX_BIN/hermes" --version 2>/dev/null) ;;
        *)        out="" ;;
    esac
    _first_semver "$out"
}

# device_env -- this device's environment class, for side-by-side comparison
# with the tested list. Never used in a claim; only shown to the user.
device_env() {
    local android api mem
    android=$(getprop ro.build.version.release 2>/dev/null || true)
    api=$(getprop ro.build.version.sdk 2>/dev/null || true)
    mem=$(awk '/^MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null || true)
    echo "Android ${android:-?} (API ${api:-?}) / ${mem:-?} GB RAM / ${ARCH_TYPE}"
}

# compat_line <key> -- one-line status to print under a tool menu
compat_line() {
    local tested installed
    tested=$(compat_tested "$1")
    installed=$(compat_installed "$1")
    [ "$tested" = "unknown" ] && tested="not recorded"
    if [ -n "$installed" ]; then
        echo "tested ${tested}  |  installed ${installed}"
    else
        echo "tested ${tested}  |  not installed"
    fi
}

# compat_after_install <key> -- report-back prompt when a version differs
compat_after_install() {
    local key="$1" tested installed
    tested=$(compat_tested "$key")
    installed=$(compat_installed "$key")
    [ -z "$installed" ] && return 0
    if [ "$tested" = "unknown" ]; then
        echo -e "   ${YELLOW}Not in the tested list yet.${NC} If ${key} ${installed} works, say so — that records it for everyone:"
        echo -e "   ${BLUE}${REPORT_URL}${NC}"
    elif [ "$installed" != "$tested" ]; then
        echo -e "\n   ${YELLOW}Untested version:${NC} ${key} ${installed} (tested: ${tested})"
        echo -e "   Works, or breaks? Either answer updates the list: ${BLUE}${REPORT_URL}${NC}"
    fi
}

# show_report_block [key] [result] [detail] -- paste-ready compatibility report
show_report_block() {
    local key="${1:-none}" result="${2:-unknown}" detail="${3:-}"
    local tested installed model android mem disk
    tested=$(compat_tested "$key")
    installed=$(compat_installed "$key")
    model=$(getprop ro.product.model 2>/dev/null || true)
    android=$(getprop ro.build.version.release 2>/dev/null || true)
    mem=$(awk '/^MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null || true)
    disk=$(df -h "$HOME" 2>/dev/null | awk 'NR==2{print $4}' || true)
    echo ""
    echo -e "${MAGENTA}--- copy from here into your report ---${NC}"
    echo ""
    echo "Toolkit:  v${VERSION}"
    echo "Device:   ${model:-?} / ${ARCH_TYPE} / Android ${android:-?} / ${mem:-?} GB RAM / ${disk:-?} free"
    echo "Tool:     ${key} (installed: ${installed:-none}, tested: ${tested})"
    echo "Result:   ${result}"
    [ -n "$detail" ] && echo "Detail:   ${detail}"
    echo ""
    echo "Log tail:"
    if [ -f "$LOG_FILE" ]; then tail -n 15 "$LOG_FILE"; else echo "  (no log)"; fi
    echo ""
    echo -e "${MAGENTA}--- end of report ---${NC}"
    echo ""
    echo -e "Paste it at: ${BLUE}${REPORT_URL}${NC}"
    echo -e "${YELLOW}If a newer version worked for you, report that too — it updates the tested list.${NC}"
}

# _compat_table_render -- the compatibility table as text, for whiptail_msg.
# Must NOT be printed straight to stdout: show_whi_menu clears the screen, which
# is why a raw `echo` table vanished behind the gum title box.
_compat_table_render() {
    local key tested installed
    echo -e "${BLUE}Compatibility — versions this toolkit was tested against${NC}"
    echo -e "${YELLOW}Last updated: ${COMPAT_UPDATED}${NC}"
    echo -e "${YELLOW}Verified environments: ${TESTED_ENVS//|/ ·}${NC}"
    echo -e "${BLUE}This device:         $(device_env)${NC}"
    echo ""
    printf '  %-11s %-14s %-14s\n' "TOOL" "TESTED" "INSTALLED"
    printf '  %-11s %-14s %-14s\n' "-----------" "------------" "------------"
    for key in openclaw hermes nanobot gemini pi ollama n8n paperclip; do
        tested=$(compat_tested "$key")
        installed=$(compat_installed "$key")
        [ "$tested" = "unknown" ] && tested="-"
        [ -z "$installed" ] && installed="-"
        printf '  %-11s %-14s %-14s\n' "$key" "$tested" "$installed"
    done
    echo ""
    echo -e "${YELLOW}A version different from the tested one is untested.${NC}"
    echo "Report either outcome (works or breaks) and the list gets updated for everyone."
}

# menu_compat -- tested versions, and the report path
menu_compat() {
    local choice menu_exit
    while true; do
        whiptail_msg "$(_compat_table_render)" auto

        menu_exit=0
        choice=$(show_whi_menu "Compatibility  |  Use ↑/↓ and Enter" \
            "REPORT" "Report a result — print a paste-ready report" \
            "BACK"   "<--  BACK TO MAIN MENU") || menu_exit=$?
        [ $menu_exit -ne 0 ] && return
        case "$choice" in
            REPORT) show_report_block "none" "problem" "symptom / which tool"; wait_to_continue ;;
            BACK|*) return ;;
        esac
    done
}

ensure_deps() {
    export DEBIAN_FRONTEND=noninteractive
    local pkgs=()
    if [ -z "$_HAS_JQ" ]; then
        pkgs+=(jq)
    fi
    if ! command -v whiptail >/dev/null 2>&1; then
        pkgs+=(whiptail)
    fi
    if ! command -v gum >/dev/null 2>&1; then
        pkgs+=(gum)
    fi
    if [ ${#pkgs[@]} -gt 0 ]; then
        status_msg "Installing required toolkit dependencies (${pkgs[*]})"
        # Skip apt update if lists are fresh (< 1 hour) to avoid network hit on every launch
        local apt_lists_dir="$PREFIX/var/lib/apt/lists"
        local needs_update=1
        if [ -d "$apt_lists_dir" ] && [ -n "$(find "$apt_lists_dir" -maxdepth 0 -mmin -60 2>/dev/null)" ]; then
            needs_update=0
        fi
        if [ "$needs_update" -eq 1 ]; then
            pkg update -y -o Dpkg::Options::=--force-confold >/dev/null 2>&1 || true
        fi
        pkg install -y -o Dpkg::Options::=--force-confold "${pkgs[@]}" >/dev/null 2>&1
        success_msg
    fi
}

# Persistence Helpers
set_config() {
    local key=$1
    local value=$2
    local varname="_CACHED_CONFIG_${key//-/_}"
    eval "$varname=\"\$value\""
    local tmp; tmp=$(mktemp)
    mkdir -p "$(dirname "$TOOLKIT_CONFIG")"
    if [ ! -f "$TOOLKIT_CONFIG" ]; then echo "{}" > "$TOOLKIT_CONFIG"; fi
    jq --arg k "$key" --arg v "$value" '.[$k] = $v' "$TOOLKIT_CONFIG" > "$tmp" && mv "$tmp" "$TOOLKIT_CONFIG"
}

get_config() {
    local key=$1
    local varname="_CACHED_CONFIG_${key//-/_}"
    local val="${!varname}"
    if [ -n "$val" ]; then
        echo "$val"
        return
    fi
    if [ -f "$TOOLKIT_CONFIG" ]; then
        val=$(jq -r --arg k "$key" '.[$k] // "null"' "$TOOLKIT_CONFIG")
    else
        val="null"
    fi
    eval "$varname=\"\$val\""
    echo "$val"
}

health_check() {
    local tool_name=$1
    local check_cmd=$2
    status_msg "Verifying ${tool_name} installation"
    if eval "$check_cmd" >/dev/null 2>&1; then
        success_msg
        echo -e "${GREEN}${tool_name} is ready.${NC}"
        return 0
    else
        error_msg "${tool_name} health check failed — it may not be in PATH"
        return 1
    fi
}

get_mem_limit() {
    if [ -n "$_CACHED_MEM_LIMIT" ]; then
        echo "$_CACHED_MEM_LIMIT"
        return
    fi
    local total_ram=$(free -m | awk '/^Mem:/{print $2}')
    # Aim for 75% of total RAM, but cap at 2048MB for stability
    local calculated=$(( total_ram * 75 / 100 ))
    if [ "$calculated" -gt 2048 ]; then
        _CACHED_MEM_LIMIT="2048"
    elif [ "$calculated" -lt 512 ]; then
        _CACHED_MEM_LIMIT="512"
    else
        _CACHED_MEM_LIMIT="$calculated"
    fi
    echo "$_CACHED_MEM_LIMIT"
}

# pnpm (v10+) may print warnings to stdout when npm_config_force=true.
# This helper isolates the actual path by taking the last non-empty line.
pnpm_root_g() {
    if [ -z "$_CACHED_PNPM_ROOT" ]; then
        _CACHED_PNPM_ROOT=$(pnpm root -g 2>/dev/null | sed -n '$p')
    fi
    echo "$_CACHED_PNPM_ROOT"
}

# --- TWO-PHASE GLOBAL INSTALL (for low-memory devices) ---
# `pnpm add -g` resolves the dependency graph, fetches and links in ONE process.
# On a low-RAM device that peak is more than Android will tolerate: the process
# gets SIGKILLed part-way through and the install never completes. Splitting it
# works, because each half is affordable on its own.
#
# Measured on a 1.8 GB 32-bit Android 9 device (a 496-package global project):
#   single-process pnpm add -g   -> killed, 4 attempts, never reached "added 1"
#   phase 1  --lockfile-only     -> 496 packages resolved in 21.6s, no kill
#   phase 2  --frozen-lockfile   -> completed in 5m48s
#
# Two details are load-bearing:
#   * `--package-import-method=hardlink` when the filesystem allows it. Copying
#     the tree instead balloons the page cache, which is what drives the kill.
#   * phase 2 must run against a WARM virtual store. From an empty store it still
#     dies, so this makes upgrades viable; a first-time install on such a device
#     remains a gamble.

# pnpm_global_project_dir -- the global pnpm project that owns `-g` packages
pnpm_global_project_dir() {
    local root
    root=$(pnpm_root_g)
    [ -n "$root" ] || return 1
    dirname "$root"
}

# --- pnpm GLOBAL VIRTUAL-STORE LAYOUT ---------------------------------------
# `pnpm add -g` and a plain `pnpm install` disagree about where the virtual
# store belongs for the SAME global project directory:
#
#   pnpm add -g  <pkg>          -> <global>/5/.pnpm        (virtualStoreDir: ../.pnpm)
#   cd <global>/5 && pnpm install -> <global>/5/node_modules/.pnpm  (virtualStoreDir: .pnpm)
#
# Only one of those is acceptable at a time. Once the second exists, every
# later `pnpm add -g` aborts with:
#
#   ERR_PNPM_UNEXPECTED_VIRTUAL_STORE  Unexpected virtual store location
#   The dependencies at .../global/5/node_modules are currently symlinked from
#   .../global/5/node_modules/.pnpm, but pnpm now wants .../global/5/.pnpm
#
# That is what killed the n8n install on 8x (v1.17.9): the OpenClaw update path
# (pnpm_install_frozen, added in v1.17.8) runs `pnpm install` inside the global
# project dir, so it created the wrong layout and every subsequent global
# install — n8n, Gemini, Pi — failed with the message above. Neither command
# recovers on its own.

# pnpm_repair_global_store -- convert the nested layout back to the `-g` one.
#
# Pure relinking: package contents are moved, never re-downloaded, so this is
# cheap on a phone and safe to run on every pnpm invocation. A tree already in
# the `-g` layout is a no-op (one grep).
pnpm_repair_global_store() {
    command -v pnpm >/dev/null 2>&1 || return 0
    local dir nested flat entry base link target
    dir=$(pnpm_global_project_dir) || return 0
    nested="$dir/node_modules/.pnpm"
    flat="$dir/.pnpm"
    [ -d "$nested" ] || return 0   # healthy (`-g`) layout, or nothing installed yet

    status_msg "Repairing the pnpm global store layout"
    mkdir -p "$flat"
    for entry in "$nested"/*; do
        [ -e "$entry" ] || continue
        base=$(basename "$entry")
        rm -rf "${flat:?}/$base"
        mv "$entry" "$flat/$base" || { warn_msg "Could not move $base"; return 1; }
    done
    rmdir "$nested" 2>/dev/null || rm -rf "$nested"

    # Top-level symlinks point INTO the store, and the store just moved up one
    # directory level while the links stayed put — so every relative target needs
    # exactly one more `../`. The depth differs by link kind and BOTH shapes must
    # be handled:
    #   node_modules/<pkg>            ->  .pnpm/<pkg>...   (must become ../.pnpm/...)
    #   node_modules/@scope/<pkg>     -> ../.pnpm/<pkg>...  (must become ../../.pnpm/...)
    # Rewriting only the first shape leaves every scoped package dangling, which
    # is silent until that package is imported.
    for link in "$dir"/node_modules/* "$dir"/node_modules/@*/*; do
        [ -L "$link" ] || continue
        target=$(readlink "$link") || continue
        case "$target" in
            /*) continue ;;            # absolute target: the move does not affect it
            *.pnpm/*) ln -sfn "../$target" "$link" ;;
        esac
    done

    # pnpm validates the on-disk layout against what .modules.yaml recorded, so
    # the record has to move with the store or the next command still refuses.
    local modules="$dir/node_modules/.modules.yaml"
    if [ -f "$modules" ] && grep -qx 'virtualStoreDir: \.pnpm' "$modules"; then
        local tmp; tmp=$(mktemp)
        if sed 's|^virtualStoreDir: \.pnpm$|virtualStoreDir: ../.pnpm|' "$modules" > "$tmp"; then
            mv "$tmp" "$modules" || rm -f "$tmp"
        else
            rm -f "$tmp"
        fi
    fi
    success_msg
}

# pnpm_g <args...> -- run a GLOBAL pnpm command, repairing the store layout first.
# Every `pnpm add -g` / `pnpm remove -g` goes through this; a mismatched layout
# makes all of them fail identically.
pnpm_g() {
    pnpm_repair_global_store || true
    pnpm "$@"
}

# _fs_supports_hardlink <dir> -- can pnpm hardlink store entries into the project?
_fs_supports_hardlink() {
    local dir="$1" a b
    [ -d "$dir" ] || return 1
    a="$dir/.toolkit-hardlink-probe-$$"
    b="$a-link"
    : > "$a" 2>/dev/null || return 1
    if ln "$a" "$b" 2>/dev/null; then
        rm -f "$a" "$b"
        return 0
    fi
    rm -f "$a"
    return 1
}

# pnpm_set_global_dep <name> <spec> -- set one dependency in the global manifest
pnpm_set_global_dep() {
    local name="$1" spec="$2" dir manifest tmp
    dir=$(pnpm_global_project_dir) || return 1
    manifest="$dir/package.json"
    [ -f "$manifest" ] || printf '{\n\t"dependencies": {}\n}\n' > "$manifest"
    tmp=$(mktemp)
    if jq --arg n "$name" --arg s "$spec" \
        '.dependencies = ((.dependencies // {}) + {($n): $s})' \
        "$manifest" > "$tmp"; then
        mv "$tmp" "$manifest"
    else
        rm -f "$tmp"
        return 1
    fi
}

# pnpm_heap_limit -- heap cap for the package manager's own Node process.
#
# get_mem_limit() (75% of RAM, capped at 2048) is sized for the long-running
# gateway, not for a one-shot package manager, and every MB V8 is permitted to
# grow is a MB Android's memory killer can see. Holding a ~500-package graph does
# not need a gigabyte, so this bounds it at a third of RAM: floor 384 (pnpm will
# not fit below that), ceiling 1024 (no supported device needs more).
#
# This is a secondary measure. The primary response to a low-memory kill is the
# retry in _survive_low_memory_kill below, because a kill does not mean the work
# was wasted.
pnpm_heap_limit() {
    local total_ram mb
    total_ram=$(free -m | awk '/^Mem:/{print $2}')
    [ -n "$total_ram" ] || { printf '768'; return; }
    mb=$(( total_ram * 33 / 100 ))
    [ "$mb" -lt 384 ] && mb=384
    [ "$mb" -gt 1024 ] && mb=1024
    printf '%s' "$mb"
}

# _survive_low_memory_kill <command> <message> -- run an install step, retrying
# when Android kills it.
#
# A low-memory kill is SIGKILL: no error text, no partial-failure report, the log
# simply stops. The shell reports it as exit 137. Observed on the y6 (1.8 GB):
#
#   Progress: resolved 496, reused 427, downloaded 0, added 427
#   install.sh: line 865: 28947 Killed | pnpm install --frozen-lockfile ...
#
# That attempt had already linked 427 of 427 packages — it died at the finish
# line. Retrying is therefore the correct response rather than a fallback: the
# virtual store is warm afterwards, so each attempt has strictly less left to do
# than the one before, and the sequence converges instead of restarting from zero.
#
# A real error (bad spec, network, permissions, heap limit) is NOT retried —
# repeating it would waste five minutes to reach the same message.
_survive_low_memory_kill() {
    local cmd="$1" msg="$2" attempt=1 max=3 rc=0
    while [ "$attempt" -le "$max" ]; do
        execute "$cmd" "$msg — attempt $attempt/$max"
        rc=$?
        [ "$rc" -eq 0 ] && return 0
        # 128+n is death by signal n; 137 = SIGKILL, the memory killer.
        if [ "$rc" -lt 128 ]; then
            return "$rc"
        fi
        warn_msg "Android killed the running step (signal $((rc - 128))) — the memory killer, not a build/install error"
        if [ "$attempt" -lt "$max" ]; then
            echo -e "   The virtual store is now warm, so this attempt has less left to do."
            echo -e "   Waiting 15s for memory to settle, then retrying."
            sleep 15
        fi
        attempt=$((attempt + 1))
    done
    warn_msg "Killed on all $max attempts"
    return "$rc"
}

# pnpm_install_frozen <name> <spec> -- resolve first, then install from the lockfile
pnpm_install_frozen() {
    local name="$1" spec="$2" dir import_flag="" resolved
    dir=$(pnpm_global_project_dir) || return 1

    # Turn a moving dist-tag into a concrete version so the manifest stays
    # reproducible (`^2026.9.8`) instead of recording `latest` forever.
    if [ "$spec" = "latest" ] || [ -z "$spec" ]; then
        resolved=$(npm view "$name" version 2>/dev/null | tail -1)
        [ -n "$resolved" ] && spec="^${resolved}"
    fi

    if _fs_supports_hardlink "$(pnpm_root_g)"; then
        import_flag="--package-import-method=hardlink"
    fi

    pnpm_set_global_dep "$name" "$spec" || return 1

    # Pin the virtual store to the location `pnpm add -g` uses. Without this the
    # local install creates <global>/5/node_modules/.pnpm, after which every
    # `pnpm add -g` on the device dies with ERR_PNPM_UNEXPECTED_VIRTUAL_STORE
    # (that is what broke the n8n install on 8x in v1.17.9).
    pnpm_repair_global_store || true
    local store_flag="--config.virtual-store-dir=$dir/.pnpm"

    local heap_mb node_env
    heap_mb=$(pnpm_heap_limit)
    node_env="NODE_OPTIONS='--dns-result-order=ipv4first --max-old-space-size=$heap_mb'"

    _survive_low_memory_kill "cd '$dir' && $node_env pnpm install --lockfile-only --ignore-scripts $store_flag" \
        "Resolving the dependency graph (phase 1/2 — cheap, no download or linking)" || return 1

    # confirmModulesPurge is answered non-interactively: without it pnpm blocks on
    # a prompt, and a detached/background run hits EOF and aborts.
    _survive_low_memory_kill "cd '$dir' && printf 'y\ny\n' | $node_env pnpm install --frozen-lockfile --ignore-scripts --child-concurrency=1 --network-concurrency=1 $import_flag $store_flag --config.confirmModulesPurge=false" \
        "Installing from the resolved lockfile (phase 2/2 — no resolution needed)"
}

get_global_node_path() {
    local node_path="$PREFIX/lib/node_modules"
    if command -v pnpm >/dev/null 2>&1; then
        local pnpm_root
        pnpm_root=$(pnpm_root_g || true)
        if [ -n "$pnpm_root" ]; then
            node_path="$node_path:$pnpm_root"
        fi
    fi
    echo "$node_path"
}

# Portable timeout wrapper: falls back to direct execution if `timeout` is absent
safe_timeout() {
    local secs=$1; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        "$@"
    fi
}

# jiter has no armv8l wheels and maturin rejects armv8l.
# armv8l is backward-compatible with armv7l ABI, so install the
# manylinux2014_armv7l wheel directly into the target environment.
ensure_jiter_armv8l() {
    local pip_cmd="${1:-$(command -v pip3 || command -v pip || echo "python3 -m pip")}"
    local arch py_tag jiter_ver pypi_json url tmp_wheel whl
    arch="$(uname -m)"
    if [ "$arch" != "armv8l" ] && [ "$arch" != "armv7l" ]; then return 0; fi

    if ! command -v jq >/dev/null 2>&1; then
        warn_msg "jq not available; cannot fetch jiter armv7l wheel URL"
        return 0
    fi

    py_tag="$(python3 -c 'import sys; print(f"cp{sys.version_info.major}{sys.version_info.minor}-cp{sys.version_info.major}{sys.version_info.minor}")' 2>/dev/null || true)"
    if [ -z "$py_tag" ]; then return 0; fi

    # NOTE: Last verified 2025-05. Update this version when jiter releases new wheels.
    jiter_ver="0.14.0"
    whl="jiter-${jiter_ver}-${py_tag}-manylinux_2_17_armv7l.manylinux2014_armv7l.whl"

    status_msg "Fetching jiter armv7l wheel for ${py_tag}"
    pypi_json="$(curl -fsSL "https://pypi.org/pypi/jiter/${jiter_ver}/json" 2>/dev/null || true)"
    if [ -z "$pypi_json" ]; then
        warn_msg "Could not query PyPI for jiter; compilation may fail on armv8l/armv7l"
        return 0
    fi

    url="$(echo "$pypi_json" | jq -r --arg wheel "$whl" '.urls[] | select(.filename == $wheel) | .url' 2>/dev/null || true)"
    if [ -z "$url" ] || [ "$url" = "null" ]; then
        warn_msg "jiter ${jiter_ver} wheel not found on PyPI"
        return 0
    fi

    tmp_wheel="$(mktemp "${TMPDIR:-$PREFIX/tmp}/jiter.XXXXXXXX")"
    if ! curl -fsSL "$url" -o "$tmp_wheel" >/dev/null 2>&1; then
        rm -f "$tmp_wheel"
        warn_msg "Failed to download jiter wheel; compilation may fail"
        return 0
    fi

    rm -f "$tmp_wheel.whl"

    # Pip rejected the wheel (platform-tag mismatch: armv8l vs armv7l).
    # Extract the wheel directly into site-packages to bypass pip entirely.
    # This leaves jiter in a valid state for --no-build-isolation installs.

    py_interp="$("$pip_cmd" --version 2>/dev/null | sed -n 's/.*(python \([0-9.]*\)).*/python\1/p' || true)"
    if [ -z "$py_interp" ] || ! command -v "$py_interp" >/dev/null 2>&1; then
        # Fallback: if pip is a path like /.../bin/pip, python is likely /.../bin/python
        if [ -f "${pip_cmd%/pip}/python" ]; then
            py_interp="${pip_cmd%/pip}/python"
        elif [ -f "${pip_cmd%/pip}/python3" ]; then
            py_interp="${pip_cmd%/pip}/python3"
        else
            py_interp="python3"
        fi
    fi

    site_packages="$("$py_interp" -c "import sysconfig, site; print(site.getsitepackages()[0])" 2>/dev/null || true)"
    if [ -z "$site_packages" ] || [ ! -d "$site_packages" ]; then
        rm -f "$tmp_wheel"
        warn_msg "Could not locate site-packages for ${py_interp}; jiter extraction failed"
        return 0
    fi

    status_msg "Extracting jiter wheel to site-packages (bypassing pip tag check)"
    local extract_dir
    extract_dir="${TMPDIR:-$PREFIX/tmp}/jiter_extract_$$"
    mkdir -p "$extract_dir"
    if ! "$py_interp" -m zipfile -e "$tmp_wheel" "$extract_dir" >> "$LOG_FILE" 2>&1; then
        rm -rf "$extract_dir" "$tmp_wheel"
        warn_msg "Failed to extract jiter wheel"
        return 0
    fi

    # Remove any existing jiter installation to avoid mv conflicts
    rm -rf "$site_packages/jiter" "$site_packages/jiter-"*.dist-info
    if ! mv "$extract_dir"/* "$site_packages/" >> "$LOG_FILE" 2>&1; then
        rm -rf "$extract_dir" "$tmp_wheel"
        warn_msg "Failed to move jiter into site-packages"
        return 0
    fi

    # Fix: the wheel's .so extension is .arm-linux-gnueabihf but Termux Python
    # expects .arm-linux-androideabi. Rename so Python discovers the module.
    local so_gnu
    so_gnu=$(find "$site_packages/jiter" -maxdepth 1 -name '*.cpython-*-arm-linux-gnueabihf.so' -print -quit 2>/dev/null || true)
    if [ -n "$so_gnu" ] && [ -f "$so_gnu" ]; then
        mv "$so_gnu" "${so_gnu/arm-linux-gnueabihf/arm-linux-androideabi}" 2>>"$LOG_FILE" || true
    fi

    rm -rf "$extract_dir" "$tmp_wheel"
    success_msg
    return 0
}

# Intelligence Helpers
is_installed() {
    local tool_name=$1
    local pm=$(detect_package_manager "$tool_name")
    [[ "$pm" != "none" ]] && return 0
    return 1
}

smart_pkg_install() {
    local pkgs=("$@")
    local to_install=()
    
    # 1. Handle tur-repo priority
    if [[ " ${pkgs[*]} " =~ " tur-repo " ]]; then
        if ! dpkg -s "tur-repo" >/dev/null 2>&1; then
            execute "pkg install -y tur-repo" "Enabling Termux User Repository (TUR)"
            execute "pkg update -y" "Refreshing package database"
        fi
    fi

    # 2. Check remaining packages
    for pkg in "${pkgs[@]}"; do
        if ! dpkg -s "$pkg" >/dev/null 2>&1; then
            to_install+=("$pkg")
        fi
    done

    if [ ${#to_install[@]} -gt 0 ]; then
        if ! execute "pkg install -y ${to_install[*]}" "Installing missing system packages (${to_install[*]})"; then
            # A Termux mirror caught mid-sync serves an index whose size/hash no
            # longer matches the Release file, which aborts the whole transaction
            # ("File has unexpected size ... Mirror sync in progress?"). It clears
            # on its own, so refresh the index and try once more before giving up.
            warn_msg "Package install failed — refreshing the index and retrying once (mirror sync)"
            execute "pkg update -y" "Refreshing the package database" || true
            execute "pkg install -y ${to_install[*]}" "Installing missing system packages (${to_install[*]})" || return 1
        fi
    else
        status_msg "System packages already up to date"
        success_msg
    fi
}

detect_package_manager() {
    local tool_name=$1
    local config_key="pm_$tool_name"
    local stored_pm=$(get_config "$config_key")

    # 1. Use stored preference if it exists
    if [ "$stored_pm" != "null" ]; then echo "$stored_pm"; return; fi

    # 2. Only auto-detect if the directory actually exists
    if [ -d "$PREFIX/lib/node_modules/$tool_name" ]; then
        set_config "$config_key" "npm"; echo "npm"; return
    fi

    if command -v pnpm >/dev/null 2>&1; then
        if [ -d "$(pnpm_root_g)/$tool_name" ]; then
            set_config "$config_key" "pnpm"; echo "pnpm"; return
        fi
    fi

    echo "none"
}

select_package_manager() {
    local tool_name=$1
    if command -v pnpm >/dev/null 2>&1; then
        echo "pnpm"
    else
        echo "npm"
    fi
}

get_openclaw_root() {
    local pm=$1
    if [ "$pm" == "pnpm" ] && command -v pnpm >/dev/null 2>&1; then
        echo "$(pnpm_root_g)/openclaw"
    else
        echo "$PREFIX/lib/node_modules/openclaw"
    fi
}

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

ensure_nodejs_links() {
    if [ -d "$PREFIX/opt/nodejs-lts/bin" ]; then
        local node_opt_bin="$PREFIX/opt/nodejs-lts/bin"
        execute "ln -sf '$node_opt_bin/node' '$TERMUX_BIN/node' && ln -sf '$node_opt_bin/npm' '$TERMUX_BIN/npm'" "Verifying Node.js links"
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

check_termux() {
    if [ -z "$TERMUX_VERSION" ] && [ ! -d "/data/data/com.termux" ]; then
        error_msg "This script must be run inside Termux on Android."
        exit 1
    fi
}

# --- 4. INSTALLATION FUNCTIONS ---

install_openclaw() {
    local mode="repair"
    # Default to the tested pin, never to an unverified release. Two measured
    # reasons on the 1.8 GB class (see COMPATIBILITY.md): 2026.9.8/9.9 peak
    # ~900 MB RSS and get LMK-restarted every few minutes, while 2026.9.3 runs
    # ~470 MB and survives; and OpenClaw's schema guard refuses a downgrade
    # (9.3 supports state schema 16, 9.8+ migrate to 19) without a pre-update
    # backup. "Latest" stays available as an explicit opt-in.
    local target_version="$TESTED_OPENCLAW"

    echo -e "${YELLOW}Compatibility:${NC} $(compat_line openclaw)\n"

    if is_installed "openclaw"; then
        local choice
        choice=$(show_whi_menu "OpenClaw is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"    "[R]  Repair Patches (Fast — ~2 seconds)" \
            "UPDATE"    "[U]  Update to Tested ${TESTED_OPENCLAW} (Full re-install)" \
            "LATEST"    "[L]  Update to Latest (unverified)" \
            "VERSION"   "[V]  Install Specific Version (e.g. 2026.6.30)" \
            "ZULIP"     "[Z]  Zulip Plugin" \
            ""          "" \
            "BACK"      "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="full" ;;  # target_version is already the tested pin
            LATEST) mode="full"; target_version="latest"
                    warn_msg "Latest is unverified on this class — see COMPATIBILITY.md" ;;
            VERSION)
                mode="full"
                if command -v gum >/dev/null 2>&1; then
                    target_version=$(gum input --placeholder "2026.6.30" --prompt "Enter OpenClaw version: ")
                else
                    echo -ne "${BLUE}Enter OpenClaw version (e.g. 2026.6.30): ${NC}"
                    read -r target_version
                fi
                if [ -z "$target_version" ]; then
                    warn_msg "No version entered — defaulting to tested ${TESTED_OPENCLAW}"
                    target_version="$TESTED_OPENCLAW"
                fi
                ;;
            ZULIP) manage_zulip_plugin; return 0 ;;
            BACK|*) return 0 ;;
        esac
    else
        local choice
        choice=$(show_whi_menu "Install OpenClaw  |  Use ↑/↓ and Enter" \
            "INSTALL"   "[I]  Install Tested ${TESTED_OPENCLAW}" \
            "LATEST"    "[L]  Install Latest (unverified)" \
            "VERSION"   "[V]  Install Specific Version (e.g. 2026.6.30)" \
            ""          "" \
            "BACK"      "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            INSTALL) mode="full" ;;  # target_version is already the tested pin
            LATEST) mode="full"; target_version="latest"
                    warn_msg "Latest is unverified on this class — see COMPATIBILITY.md" ;;
            VERSION)
                mode="full"
                if command -v gum >/dev/null 2>&1; then
                    target_version=$(gum input --placeholder "2026.6.30" --prompt "Enter OpenClaw version: ")
                else
                    echo -ne "${BLUE}Enter OpenClaw version (e.g. 2026.6.30): ${NC}"
                    read -r target_version
                fi
                if [ -z "$target_version" ]; then
                    warn_msg "No version entered — defaulting to tested ${TESTED_OPENCLAW}"
                    target_version="$TESTED_OPENCLAW"
                fi
                ;;
            BACK|*) return 0 ;;
        esac
    fi

    begin_install
    prepare_for_install "openclaw" "n8n"
    rm -f "$HOME/.openclaw/tmp/openclaw.lock" "$HOME/.openclaw/tmp/openclaw-*" "$PREFIX/var/run/crond.pid"
    # Locks left by a previous version live in $PREFIX/tmp/openclaw-<uid>/ and are
    # honoured by upstream even when their owner PID is long dead. Clearing them is
    # what lets the state/schema migration and the gateway boot at all.
    _openclaw_clear_stale_gateway_locks

    if [[ "$mode" == "full" ]]; then
        # Batched package installation for performance
        smart_pkg_install tur-repo build-essential libvips openssh git python pkg-config cmake tmux binutils termux-services ffmpeg golang nodejs-lts psmisc
    fi

    ensure_nodejs_links

    PKG_MANAGER=$(select_package_manager "openclaw")
    [[ "$PKG_MANAGER" == "back" ]] && return 0
    OPENCLAW_ROOT=$(get_openclaw_root "$PKG_MANAGER")

    if [[ "$mode" == "full" ]]; then
        # Both "Install" and "Update" take this path, and it replaces the installed
        # package — so a failed download would otherwise leave nothing behind. State
        # the risk, and state what is NOT touched, since that is what users actually
        # worry about.
        #
        # Keep the previous install recoverable. With pnpm, OPENCLAW_ROOT is a
        # symlink into the pnpm store, so restoring one symlink brings the old
        # version back; with npm it is a real directory, which is moved aside
        # instead of deleted. This matters because Android's low-memory killer
        # SIGKILLs pnpm mid-download on small-RAM devices, which looks like an
        # ordinary failure but leaves no working `openclaw` at all — taking the
        # gateway down with it (observed on device y6).
        local _oc_prev_link="" _oc_prev_dir=""
        if [ -L "$OPENCLAW_ROOT" ]; then
            _oc_prev_link=$(readlink "$OPENCLAW_ROOT")
        elif [ -d "$OPENCLAW_ROOT" ]; then
            _oc_prev_dir="${OPENCLAW_ROOT}.prev-$$"
        fi

        # The two-phase pnpm install rewrites the global manifest and lockfile, so
        # snapshot them too: a failed upgrade should leave no half-applied
        # dependency change behind either (learned the hard way on the y6).
        local _oc_prev_manifest="" _oc_prev_lock="" _oc_global_dir=""
        if [ "$PKG_MANAGER" != "npm" ]; then
            _oc_global_dir=$(pnpm_global_project_dir 2>/dev/null || true)
            if [ -n "$_oc_global_dir" ] && [ -d "$_oc_global_dir" ]; then
                _oc_prev_manifest=$(mktemp)
                _oc_prev_lock=$(mktemp)
                cp "$_oc_global_dir/package.json" "$_oc_prev_manifest" 2>/dev/null || _oc_prev_manifest=""
                cp "$_oc_global_dir/pnpm-lock.yaml" "$_oc_prev_lock" 2>/dev/null || _oc_prev_lock=""
            fi
        fi

        echo -e "${YELLOW}Replacing the OpenClaw installation:${NC}"
        echo -e "  - the installed package is deleted first, then downloaded again"
        echo -e "  - if that download is killed or fails, the previous version is restored"
        echo -e "  - your settings, sessions and memories in ~/.openclaw are NOT touched"
        status_msg "Preparing clean slate"
        if [ -n "$_oc_prev_dir" ]; then
            mv "$OPENCLAW_ROOT" "$_oc_prev_dir" 2>/dev/null || rm -rf "$OPENCLAW_ROOT"
        else
            rm -rf "$OPENCLAW_ROOT"
        fi
        success_msg

        local _oc_installed=0
        if [ "$PKG_MANAGER" == "npm" ]; then
            execute "npm install -g openclaw@${target_version}" "Installing OpenClaw ${target_version} via npm" && _oc_installed=1
        else
            # Two-phase install instead of `pnpm add -g`: on a low-RAM device the
            # combined resolve+fetch+link peak is what Android kills. See
            # pnpm_install_frozen for the measurements.
            echo -e "   Keep ${GREEN}Termux in the foreground${NC} until this finishes — Android kills"
            echo -e "   background downloads on low-RAM devices."
            pnpm_install_frozen "openclaw" "${target_version}" && _oc_installed=1
        fi

        # A low-memory kill surfaces as a plain non-zero exit, so the only
        # trustworthy test is whether the CLI actually runs afterwards. Checking
        # `command -v openclaw` alone is not enough: the launcher shim survives even
        # when the package behind it does not (that was exactly the y6 failure).
        if [ "$_oc_installed" -eq 0 ] || ! openclaw --version >/dev/null 2>&1; then
            warn_msg "The upgrade did not complete (Android killed the install — the usual cause on low-RAM devices)"
            echo -e "   Restoring the previous version and its dependency files so the device keeps working."
            if [ -n "$_oc_global_dir" ]; then
                if [ -n "$_oc_prev_manifest" ] && [ -f "$_oc_prev_manifest" ]; then
                    cp "$_oc_prev_manifest" "$_oc_global_dir/package.json" 2>/dev/null || true
                fi
                if [ -n "$_oc_prev_lock" ] && [ -f "$_oc_prev_lock" ]; then
                    cp "$_oc_prev_lock" "$_oc_global_dir/pnpm-lock.yaml" 2>/dev/null || true
                fi
            fi
            if [ -n "$_oc_prev_link" ]; then
                mkdir -p "$(dirname "$OPENCLAW_ROOT")"
                ln -sfn "$_oc_prev_link" "$OPENCLAW_ROOT"
            elif [ -n "$_oc_prev_dir" ] && [ -d "$_oc_prev_dir" ]; then
                rm -rf "$OPENCLAW_ROOT"
                mv "$_oc_prev_dir" "$OPENCLAW_ROOT"
            fi
            if openclaw --version >/dev/null 2>&1; then
                success_msg "Rolled back to $(openclaw --version 2>/dev/null | head -1) — nothing changed."
                echo -e "   Nothing on this device was modified. Retry when more memory is free."
                echo -e "   If it keeps dying, update the capability packages first: see"
                echo -e "   ${BLUE}COMPATIBILITY.md${NC} (this device's class may not be able to install the newer tree)."
            else
                error_msg "Rollback failed — this device is left without a working OpenClaw."
                if [ -n "$_oc_prev_link" ]; then
                    echo -e "   Restore it by hand: ${BLUE}ln -sfn '$_oc_prev_link' '$OPENCLAW_ROOT'${NC}"
                fi
                if [ -n "$_oc_prev_dir" ]; then
                    echo -e "   The previous install was kept at: ${BLUE}$_oc_prev_dir${NC}"
                fi
            fi
            show_report_block openclaw "install failed" "pnpm/npm install did not produce a working CLI (rollback state above)"
            return 1
        fi

        # Install verified — drop the moved-aside copy.
        if [ -n "$_oc_prev_dir" ]; then
            rm -rf "$_oc_prev_dir" 2>/dev/null || true
        fi
    fi

    status_msg "Applying Android patches"
    apply_patches "" openclaw
    success_msg

    # Multi-stage legacy-state migration (2026.9.x gates the gateway on it;
    # 'doctor --fix' cannot run on Android). Runs only when legacy files exist.
    migrate_openclaw_legacy_state

    if [[ "$mode" == "full" ]]; then
        # Configure for Termux
        CONFIG_PATH="$HOME/.openclaw/openclaw.json"
        if [ -f "$CONFIG_PATH" ]; then
            status_msg "Configuring Termux-specific settings"
            local tmp_cfg; tmp_cfg=$(mktemp)
            # Single-pass jq: pin gateway mode, drop unsupported plugins, default
            # unset plugins off, remove legacy streaming keys.
            #
            # Do NOT reintroduce `.channelToken`, `.ui.showSystemPrompt` or
            # `.disableAudio` here. OpenClaw 2026.9.x rejects all three as
            # unrecognized keys, which fails config validation and stops the gateway
            # booting entirely (seen on device y6):
            #   ui: Unrecognized key "showSystemPrompt"
            #   <root>: Unrecognized keys "channelToken", "disableAudio"
            # `.channelToken` was also writing a placeholder ("YOUR_BOT_TOKEN") to a
            # key upstream no longer reads — the live token is
            # channels.telegram.botToken.
            jq '
                # 2026.9.x: a failed doctor run can leave a fresh config without
                # gateway.mode, which blocks gateway start ("existing config is
                # missing gateway.mode"). Pin local (PM2-managed on this toolkit).
                .gateway.mode = (.gateway.mode // "local") |
                del(.plugins.entries["kimi-coding"], .plugins.entries["speech-core"], .plugins.entries["image-generation-core"], .plugins.entries["video-generation-core"], .plugins.entries["media-understanding-core"]) |
                .plugins.entries.telegram = ((.plugins.entries.telegram // {}) + {"enabled": true}) |
                .plugins.entries.ollama = ((.plugins.entries.ollama // {}) + {"enabled": true}) |
                # memory-core is only a default: if the entry already exists, that
                # choice is kept (e.g. the user runs openclaw-honcho as the memory slot
                # and disabled memory-core). Note the jq `//` operator treats false as
                # empty, so this must branch on existence, not use `.enabled // true`.
                if (.plugins.entries["memory-core"] | type) == "object" then . else .plugins.entries["memory-core"] = {"enabled": true} end |
                # Default any remaining plugin off on low-RAM devices, but never
                # overwrite a choice the user already made. The previous form
                # (`.value |= . + {"enabled": false}`) rewrote every entry on every
                # update, which silently disabled the user plugins — on y6 that was
                # openclaw-honcho and zulip, and upstream does not re-enable them.
                .plugins.entries = ((.plugins.entries // {}) | with_entries(.value |= (if (type == "object" and (has("enabled") | not)) then . + {"enabled": false} else . end))) |
                del(.channels.telegram.streamMode, .channels.telegram.chunkMode, .channels.telegram.blockStreaming, .channels.telegram.draftChunk, .channels.telegram.blockStreamingCoalesce) |
                # 2026.9.x defaults channels.telegram.dmPolicy to "pairing", which silently
                # revokes command authorization (slash commands reply "No reply was
                # generated") unless the sender is in the pairing store. Explicitly pin
                # "allowlist" so allowFrom keeps governing access; user-set values win.
                .channels.telegram.dmPolicy = (.channels.telegram.dmPolicy // "allowlist") |
                del(.channels.slack.streamMode, .channels.slack.chunkMode, .channels.slack.blockStreaming, .channels.slack.blockStreamingCoalesce, .channels.slack.nativeStreaming) |
                if (.channels.telegram.streaming? | type) != "object" then del(.channels.telegram.streaming) else . end |
                if (.channels.slack.streaming? | type) != "object" then del(.channels.slack.streaming) else . end' "$CONFIG_PATH" > "$tmp_cfg" && mv "$tmp_cfg" "$CONFIG_PATH"
                        # Android: doctor's service-ownership step requires a service
                        # manager; the external-supervisor env vars skip it by upstream
                        # design (gateway is already stopped here — prepare_for_install
                        # killed PM2 apps). Verified on 2026.9.1 / device y6.
                        yes "" | OPENCLAW_SERVICE_REPAIR_POLICY=external OPENCLAW_SUPERVISOR_MODE=external openclaw doctor --fix >> "$LOG_FILE" 2>&1 || true
            success_msg
        fi
        apply_patches "silent" openclaw
    fi
    
    echo -e "\n${GREEN}OpenClaw successfully $([[ "$mode" == "repair" ]] && echo "repaired" || echo "installed") and patched!${NC}"
    health_check "OpenClaw" "openclaw --version" || true
    compat_after_install openclaw
    echo -e "\n${YELLOW}NEXT STEPS:${NC}"
    echo -e "1. Run ${GREEN}openclaw onboard${NC} to configure your API keys."
    echo -e "2. Select ${BLUE}SERVICES${NC} -> ${BLUE}PM2${NC} (Recommended) or ${BLUE}Native Services${NC} to configure background services."
    echo -e "\n${RED}DO NOT USE 'openclaw update'${NC}"
    echo -e "   This will break patches. Select ${BLUE}AGENTS${NC} -> ${BLUE}OpenClaw${NC} from the main menu to update."
    echo -e "\n${RED}DO NOT USE 'openclaw doctor --fix'${NC}"
    echo -e "   It cannot take gateway ownership on Android (there is no systemd), so it fails"
    echo -e "   and can hang. Use ${BLUE}AGENTS${NC} -> ${BLUE}OpenClaw${NC} -> ${BLUE}[R] Repair${NC} for state migrations instead."
    echo -e "   These subcommands DO work here (handled before the broken step):"
    echo -e "   ${GREEN}openclaw doctor --session-sqlite import${NC}  /  ${GREEN}openclaw doctor --state-sqlite${NC}"
    wait_to_continue
}

# --- ZULIP PLUGIN MANAGEMENT ---
# Sub-menu for installing/updating/uninstalling the Zulip plugin.
# OpenClaw must already be installed.
manage_zulip_plugin() {
    command -v openclaw >/dev/null 2>&1 || { error_msg "OpenClaw is not installed"; wait_to_continue; return 0; }

    local choice
    choice=$(show_whi_menu "Zulip Plugin  |  Use ↑/↓ and Enter" \
        "INSTALL"   "[I]  Install Latest" \
        "UPDATE"    "[U]  Update to Latest" \
        "VERSION"   "[S]  Install Specific Version" \
        "UNINSTALL" "[X]  Uninstall" \
        ""          "" \
        "BACK"      "<--  BACK TO OPENCLAW MENU") || return 0

    case "$choice" in
        "") return 0 ;;
        INSTALL)
            status_msg "Installing Zulip plugin (latest)"
            openclaw plugins install clawhub:@niyazmft/openclaw-zulip 2>&1 | tee -a "$LOG_FILE"
            success_msg
            ;;
        UPDATE)
            status_msg "Updating Zulip plugin to latest"
            openclaw plugins update zulip 2>&1 | tee -a "$LOG_FILE" || \
                openclaw plugins install clawhub:@niyazmft/openclaw-zulip@latest 2>&1 | tee -a "$LOG_FILE"
            success_msg
            ;;
        VERSION)
            local zulip_ver=""
            if command -v gum >/dev/null 2>&1; then
                zulip_ver=$(gum input --placeholder "2026.7.0" --prompt "Enter Zulip version: ")
            else
                echo -ne "${BLUE}Enter Zulip version (e.g. 2026.7.0): ${NC}"
                read -r zulip_ver
            fi
            if [ -z "$zulip_ver" ]; then
                warn_msg "No version entered — aborting"
                return 0
            fi
            status_msg "Installing Zulip plugin ${zulip_ver}"
            openclaw plugins install "clawhub:@niyazmft/openclaw-zulip@${zulip_ver}" 2>&1 | tee -a "$LOG_FILE"
            success_msg
            ;;
        UNINSTALL)
            confirm_action "Uninstall Zulip plugin" || return 0
            status_msg "Uninstalling Zulip plugin"
            openclaw plugins uninstall zulip 2>&1 | tee -a "$LOG_FILE"
            success_msg
            ;;
        BACK|*) return 0 ;;
    esac

    wait_to_continue
}

# --- 4.1. PATCH ENGINE ---
# Modular patch functions: each handles one tool's Android-specific fixes.
# Called individually or via apply_patches() coordinator.
#
# Every patch here edits a file inside the installed package. When upstream
# renames a chunk or reformats a function, the patch does nothing while the
# repair still reports success. That is not hypothetical: on OpenClaw 2026.9.8
# four patches no-op'd exactly that way —
#   plugin-module-loader-cache-*.js       renamed to *.mjs
#   doctor-session-sqlite-restore-*.js    removed
#   openclaw/node_modules/koffi           never created in pnpm's layout
#   the workspace bootstrap code          moved out of workspace-*.js
# and the only way that was discovered was by reading the installed files by
# hand. So patches resolve their target through patch_find_first() and call
# patch_missing() when it is absent; apply_patches() prints the total at the end.
PATCH_STALE=()

# patch_find_first <dir> <maxdepth> <glob>... -- first matching file, or empty.
# Several globs are tried in order, so a chunk upstream renamed from .js to
# .mjs is still found.
patch_find_first() {
    local dir="$1" depth="$2" glob found
    shift 2
    [ -d "$dir" ] || return 1
    for glob in "$@"; do
        found=$(find "$dir" -maxdepth "$depth" -name "$glob" -print -quit 2>/dev/null)
        if [ -n "$found" ]; then
            printf '%s\n' "$found"
            return 0
        fi
    done
    return 1
}

# patch_missing <patch-name> <what-it-looked-for> -- record and report loudly.
# Deliberately noisy: a silently skipped patch is indistinguishable from a
# working one until the device misbehaves days later.
patch_missing() {
    PATCH_STALE+=("$1")
    warn_msg "$1: target not found — $2"
    echo -e "   Upstream moved or renamed what this patch edits, so its Android fix is"
    echo -e "   NOT active here. This is a gap in the toolkit for this release, not"
    echo -e "   something that can be fixed on the device — see the summary below."
}

# Where the birthtime emulation lives once installed. Kept in the OpenClaw state
# dir so an uninstall that removes that dir takes it too.
OC_BTIME_SHIM="$HOME/.openclaw/btime-shim.cjs"

# _oc_btime_shim_needed -- true (exit 0) when this platform needs the emulation.
#
# Gated on the platform, not on a timing probe, and both halves of that were
# corrections. The first version measured birthtime across a write: a real
# defect, but an unreliable *test*. This kernel stamps files on 4 ms ticks
# (measured on the y6), so a probe that writes inside the same tick reads an
# unchanged birthtime and concludes the platform is healthy. It skipped the shim
# on the very device that needs it, and intermittently at that — the right answer
# when run alone, the wrong one when called from inside the patch.
#
# The defect is a property of the platform, and Node states it directly: Termux
# runs with process.platform === "android", while Linux and macOS — where
# birthtime really is a birth time — report "linux"/"darwin".
#
# It returns 0 for "needed" so callers read naturally:
#     if ! _oc_btime_shim_needed; then <platform is fine>; fi
# The first version returned 1 for "needed" and was still called as `if ! ...`,
# which inverted the meaning and made every Android device skip the fix — while
# every unit check passed. Keep the polarity explicit.
_oc_btime_shim_needed() {
    command -v node >/dev/null 2>&1 || return 1
    node -e 'process.exit(process.platform === "android" ? 0 : 1);' 2>/dev/null
}

# _oc_node_options <heap-limit-mb> -- NODE_OPTIONS for OpenClaw processes.
# One definition so the runit script and PM2 cannot drift apart; the shim is
# appended only when it is actually installed.
_oc_node_options() {
    local opts="--dns-result-order=ipv4first --max-old-space-size=$1"
    [ -f "$OC_BTIME_SHIM" ] && opts="$opts --require $OC_BTIME_SHIM"
    printf '%s' "$opts"
}

# _oc_live_node_options <pid> <pm2-id> -- NODE_OPTIONS of the running process.
# The live environment is authoritative; PM2's stored copy is only a fallback for
# kernels that mount /proc with hidepid.
_oc_live_node_options() {
    if [ -r "/proc/$1/environ" ]; then
        tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null | sed -n 's/^NODE_OPTIONS=//p'
    else
        pm2 env "$2" 2>/dev/null | sed -n 's/^NODE_OPTIONS: *//p'
    fi
}

# _oc_verify_launch_env -- confirm the RUNNING gateway actually received the
# Android fixes that live in its environment, and say so either way.
#
# Why this exists: the birthtime shim is a --require preload, so it exists only
# if it is in NODE_OPTIONS at the instant the process starts. PM2 stores that
# environment in its dump, and the dump is what `pm2 resurrect` restores —
# including the boot script and any user guard. So an update that recreates the
# process, or a dump saved before the shim existed, leaves the gateway running
# unshimmed while the file sits on disk looking healthy. Measured on the y6:
#
#   shim present: yes
#   NODE_OPTIONS on the running gateway: ... --max-old-space-size=512   (no --require)
#
# A fix that silently unwires itself is worse than no fix, because every later
# symptom gets blamed on the thing it was meant to solve. This is the check that
# makes the state observable instead of assumed.
_oc_verify_launch_env() {
    command -v pm2 >/dev/null 2>&1 || return 0

    local pid opts
    pid=$(pm2 pid openclaw 2>/dev/null | tail -1 | tr -d '[:space:]')
    [ -n "$pid" ] && [ "$pid" != "0" ] || return 0   # not supervised by pm2 here

    opts=$(_oc_live_node_options "$pid" 0)

    if ! _oc_btime_shim_needed; then
        status_msg "Launch environment: birthtime emulation not needed on this platform"
        success_msg
        return 0
    fi
    if [ ! -f "$OC_BTIME_SHIM" ]; then
        warn_msg "Launch environment: birthtime shim is missing from disk"
        return 0
    fi
    case "$opts" in
        *btime-shim.cjs*)
            status_msg "Launch environment: birthtime emulation is active"
            success_msg
            return 0
            ;;
    esac

    warn_msg "Launch environment: the running gateway is NOT using the birthtime shim"
    echo -e "   The shim is on disk but the process started without it — PM2's saved"
    echo -e "   environment predates it, which is what an update or a resurrect leaves behind."
    echo -e "   Rewiring now so the Android fix is actually in effect."
    NODE_OPTIONS="$(_oc_node_options "$(get_mem_limit)")" OPENCLAW_TMP="$HOME/.openclaw/tmp" \
        pm2 restart openclaw --update-env >/dev/null 2>&1 || true
    pm2 save >/dev/null 2>&1 || true
    sleep 5
    pid=$(pm2 pid openclaw 2>/dev/null | tail -1 | tr -d '[:space:]')
    opts=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^NODE_OPTIONS=//p')
    case "$opts" in
        *btime-shim.cjs*)
            status_msg "Launch environment: birthtime emulation active (rewired)"
            success_msg
            ;;
        *)
            warn_msg "Launch environment: still inactive after rewiring — restart it from SERVICES -> PM2"
            ;;
    esac
}

# _openclaw_koffi_dir -- locate the koffi package directory.
# npm installs it at <package>/node_modules/koffi. pnpm does NOT create that
# path (it hoists into the virtual store), which is why this patch used to no-op
# on every pnpm install. Resolve it the way Node does, then fall back to the
# pnpm store.
# _openclaw_koffi_dir -- locate the koffi package directory.
# Prefer what Node actually resolves. An installed tree can hold a STALE virtual
# store: the y6 kept koffi@3.1.6 in global/5/.pnpm while openclaw actually used
# koffi@3.3.1 from global/5/node_modules/.pnpm. Patching the stale copy changes a
# package nothing loads, which is worse than not patching at all.
_openclaw_koffi_dir() {
    local candidate resolved store_dir
    candidate="$OPENCLAW_ROOT/node_modules/koffi"
    if [ -d "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
    fi

    # Resolve from the package directory. NB: require.resolve's `paths` option
    # does NOT find this (verified on device: returns nothing) while resolving
    # with the package as cwd does — so cd, do not pass paths.
    if command -v node >/dev/null 2>&1; then
        resolved=$(cd "$OPENCLAW_ROOT" 2>/dev/null && node -e "try{process.stdout.write(require('path').dirname(require.resolve('koffi')))}catch(e){}" 2>/dev/null)
        if [ -n "$resolved" ] && [ -d "$resolved" ]; then
            printf '%s\n' "$resolved"
            return 0
        fi
    fi

    # Fallback search: the LIVE store first (sibling of the package), then the
    # legacy location. Highest version wins so a stale lower version cannot be
    # chosen over the live one.
    for store_dir in "$(dirname "$OPENCLAW_ROOT")/.pnpm" "$(dirname "$(dirname "$OPENCLAW_ROOT")")/.pnpm"; do
        [ -d "$store_dir" ] || continue
        resolved=$(find "$store_dir" -maxdepth 4 -type d -path '*koffi@*/node_modules/koffi' 2>/dev/null | sort -V | tail -1)
        if [ -n "$resolved" ] && [ -d "$resolved" ]; then
            printf '%s\n' "$resolved"
            return 0
        fi
    done

    return 1
}

patch_koffi() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0

    # Not every release depends on koffi; absence is only a problem when the
    # package still declares it.
    if [ -f "$OPENCLAW_ROOT/package.json" ] && ! grep -q '"koffi"' "$OPENCLAW_ROOT/package.json" 2>/dev/null; then
        return 0
    fi

    local KOFFI_DIR KOFFI_SRC
    KOFFI_DIR=$(_openclaw_koffi_dir) || {
        patch_missing "patch_koffi" "the koffi package (checked the package's node_modules, Node resolution, and the live pnpm store)"
        return 0
    }
    KOFFI_SRC="$KOFFI_DIR/lib/native/base/base.cc"
    if [ ! -f "$KOFFI_SRC" ]; then
        patch_missing "patch_koffi" "koffi/lib/native/base/base.cc (koffi layout changed)"
        return 0
    fi

    # koffi has used three spellings for this call across versions:
    #   renameat2(AT_FDCWD, src_filename, AT_FDCWD, dest_filename, RENAME_NOREPLACE)
    #   syscall(SYS_renameat2, dirfd, src_filename, dirfd, dest_filename, rflags)   (3.1.6)
    #   syscall(__NR_renameat2, dirfd, src_filename, dirfd, dest_filename, rflags)  (3.3.1)
    # Android's kernel rejects renameat2 + RENAME_NOREPLACE here, so it becomes a
    # plain rename(). The original single pattern matched NONE of these — and a
    # sed that matches nothing is indistinguishable from one that worked.
    local call_re='renameat2\(AT_FDCWD|syscall\((SYS|__NR)_renameat2'
    local sed_prog='s/renameat2(AT_FDCWD, src_filename, AT_FDCWD, dest_filename, RENAME_NOREPLACE)/rename(src_filename, dest_filename)/g; s/syscall(SYS_renameat2, dirfd, src_filename, dirfd, dest_filename, rflags)/rename(src_filename, dest_filename)/g; s/syscall(__NR_renameat2, dirfd, src_filename, dirfd, dest_filename, rflags)/rename(src_filename, dest_filename)/g'

    local native_bin
    native_bin=$(find "$KOFFI_DIR" -name 'koffi.node' 2>/dev/null | head -1)

    # Source already rewritten and a newer binary exists: nothing to do.
    if ! grep -qE "$call_re" "$KOFFI_SRC" 2>/dev/null && [ -n "$native_bin" ] && [ "$native_bin" -nt "$KOFFI_SRC" ]; then
        return 0
    fi

    if grep -qE "$call_re" "$KOFFI_SRC" 2>/dev/null; then
        if [[ "$silent" != "silent" ]]; then
            status_msg "Patching Koffi native library"
        fi
        sed -i "$sed_prog" "$KOFFI_SRC"
        # Verify by effect: check the CALL, not the bare word — '__NR_renameat2'
        # also appears in the "#if defined(...)" guard, which is not a call site.
        if grep -qE "$call_re" "$KOFFI_SRC" 2>/dev/null; then
            patch_missing "patch_koffi" "the renameat2 call in koffi base.cc (upstream changed the call or its variable names)"
            return 0
        fi
        if [[ "$silent" != "silent" ]]; then
            success_msg
        fi
    fi

    # Build entry point. koffi 3.x ships cnoke.cjs at the package ROOT and uses
    # uppercase -P/-D. The old hardcoded 'src/cnoke/cnoke.js -p . -d ...' could
    # only ever fail with MODULE_NOT_FOUND: koffi has no src/ directory, which is
    # exactly the error this produced on device.
    local -a build_cmd=()
    if [ -f "$KOFFI_DIR/cnoke.cjs" ]; then
        build_cmd=(node ./cnoke.cjs -P . -D src/koffi --prebuild --release)
    elif [ -f "$KOFFI_DIR/src/cnoke/cnoke.js" ]; then
        build_cmd=(node src/cnoke/cnoke.js -p . -d src/koffi --prebuild)
    fi

    if [ "${#build_cmd[@]}" -eq 0 ]; then
        warn_msg "patch_koffi: no build entry point in koffi — native library not built"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Building the Koffi native library (the slow step on ARM)"
    fi

    # Subshell, so the build cannot leak its cwd into later steps — the old code
    # left the shell inside the koffi directory, which is how a stray
    # android_armsf/ directory ended up inside the package. Output goes to the
    # log: on failure the old code printed two alarming "Failed!" blocks whose
    # stack traces both belonged to the FIRST step.
    ( cd "$KOFFI_DIR" && JOBS=1 MAKEFLAGS='-j1' "${build_cmd[@]}" ) >> "$LOG_FILE" 2>&1 || true

    native_bin=$(find "$KOFFI_DIR" -name 'koffi.node' 2>/dev/null | head -1)
    if [ -n "$native_bin" ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg
        fi
        return 0
    fi

    # Honest and non-fatal: the source fix is applied, the binary is not. There is
    # no Android prebuilt to fall back on for 32-bit ARM — @koromix/koffi-android-arm
    # is not published (only -android-arm64 and -android-x64) — so compiling is the
    # only route, and it needs cmake plus a C toolchain.
    warn_msg "patch_koffi: renameat2 rewritten in source, but the native library did not build"
    echo -e "   Needs cmake and a C toolchain, and the build is heavy — a low-RAM device can"
    echo -e "   have it killed mid-build. OpenClaw still runs; koffi's native calls stay"
    echo -e "   unavailable. Retry with more free memory, or build by hand:"
    echo -e "   ${BLUE}cd ${KOFFI_DIR} && ${build_cmd[*]}${NC}"
}

patch_gemini_cli() {
    local silent=$1
    local _gemini_paths; _gemini_paths="$(get_global_node_path)"
    [ -n "$_gemini_paths" ] || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching Gemini CLI for Android"
    fi

    # This is Gemini's OWN fix, not OpenClaw's: Android returns ENOENT for
    # rename() across mount points, so the registry write becomes copy+unlink.
    # Only projectRegistry.js inside the Gemini package is touched.
    local _gp _file found=0 patched=0 already=0
    IFS=':' read -ra _gpaths <<< "$_gemini_paths"
    for _gp in "${_gpaths[@]}"; do
        [ -d "$_gp" ] || continue
        while IFS= read -r _file; do
            [ -f "$_file" ] || continue
            if grep -q 'droid-ai-toolkit: gemini rename' "$_file" 2>/dev/null; then
                already=$((already + 1))
                continue
            fi
            grep -q 'fs\.promises\.rename(' "$_file" 2>/dev/null || continue
            found=$((found + 1))
            cp "$_file" "${_file}.bak" 2>/dev/null || true
            if sed -i 's|await fs\.promises\.rename(\([^,]*\), \([^)]*\))|await fs.promises.copyFile(\1, \2); await fs.promises.unlink(\1); /* droid-ai-toolkit: gemini rename */|g' "$_file" 2>/dev/null \
                && grep -q 'droid-ai-toolkit: gemini rename' "$_file" 2>/dev/null; then
                patched=$((patched + 1))
            else
                cp "${_file}.bak" "$_file" 2>/dev/null || true
            fi
        done < <(find -L "$_gp" -maxdepth 6 -type f -name 'projectRegistry.js' 2>/dev/null)
    done

    # Verify by effect, exactly like the OpenClaw patches: the previous code ran
    # `sed ... || true` and then reported success unconditionally, so a Gemini
    # layout or formatting change would silently leave ENOENT in place.
    if [ "$patched" -eq 0 ] && [ "$already" -eq 0 ]; then
        patch_missing "patch_gemini_cli" "projectRegistry.js with an 'await fs.promises.rename(...)' call under the global node paths ($found candidate file(s))"
    elif [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            success_msg "Patched $patched file(s)"
        else
            success_msg "Already patched"
        fi
    fi
}

create_sqlite3_stub() {
    local SQLITE3_DIR="$HOME/paperclip/node_modules/.pnpm/sqlite3@5.1.7/node_modules/sqlite3"
    [ -d "$SQLITE3_DIR" ] || return 0
    [ ! -f "$SQLITE3_DIR/build/node_sqlite3.node" ] || return 0

    mkdir -p "$SQLITE3_DIR/build" "$SQLITE3_DIR/lib"
    cat > "$SQLITE3_DIR/package.json" << 'PKGEOF'
{"name":"sqlite3","version":"5.1.7","main":"./lib/sqlite3.js","type":"commonjs"}
PKGEOF
    cat > "$SQLITE3_DIR/lib/sqlite3.js" << 'JSEOF'
const Database = function() {};
Database.prototype.run = function() { return this; };
Database.prototype.get = function() { return this; };
Database.prototype.all = function() { return []; };
Database.prototype.close = function() {};
Database.prototype.serialize = function(fn) { if (fn) fn(); };
Database.prototype.parallelize = function(fn) { if (fn) fn(); };
module.exports = Database;
module.exports.Database = Database;
JSEOF
    cp "$SQLITE3_DIR/lib/sqlite3.js" "$SQLITE3_DIR/index.js"
    cp "$SQLITE3_DIR/lib/sqlite3.js" "$SQLITE3_DIR/build/node_sqlite3.node"
}

patch_paperclip() {
    local silent=$1
    [ -f "$HOME/paperclip/server/dist/index.js" ] || return 0

    # Path redirection: /tmp -> ~/.tmp, /usr/local/bin -> $PREFIX/bin
    if [[ "$silent" != "silent" ]]; then
        execute "sed -i 's|/tmp/|${HOME}/.tmp/|g; s|/usr/local/bin|${PREFIX}/bin|g' '${HOME}/paperclip/server/dist/index.js'" "Patching Paperclip paths"
    else
        sed -i 's|/tmp/|'"${HOME}"'/.tmp/|g; s|/usr/local/bin|"'"${PREFIX}"'/bin|g' "$HOME/paperclip/server/dist/index.js" 2>/dev/null || true
    fi

    # Repair workspace symlinks (pnpm v9 may not create them on Android)
    if [ -d "$HOME/paperclip/node_modules/.pnpm" ]; then
        find -L "$HOME/paperclip/node_modules/.bin" -type l -delete 2>/dev/null || true
        mkdir -p "$HOME/paperclip/node_modules/@paperclipai"
        local -a PC_NAMES=(
            db shared adapter-utils mcp-server skills-catalog plugin-sdk
            adapter-acpx-local adapter-claude-local adapter-codex-local
            adapter-cursor-cloud adapter-cursor-local adapter-gemini-local
            adapter-grok-local adapter-openclaw-gateway adapter-opencode-local
            adapter-pi-local create-paperclip-plugin plugin-fake-sandbox
            plugin-workspace-diff
        )
        local -a PC_PATHS=(
            packages/db packages/shared packages/adapter-utils packages/mcp-server
            packages/skills-catalog packages/plugins/sdk
            packages/adapters/acpx-local packages/adapters/claude-local
            packages/adapters/codex-local packages/adapters/cursor-cloud
            packages/adapters/cursor-local packages/adapters/gemini-local
            packages/adapters/grok-local packages/adapters/openclaw-gateway
            packages/adapters/opencode-local packages/adapters/pi-local
            packages/plugins/create-paperclip-plugin
            packages/plugins/paperclip-plugin-fake-sandbox
            packages/plugins/plugin-workspace-diff
        )
        local i _name _path
        for i in "${!PC_NAMES[@]}"; do
            _name="${PC_NAMES[$i]}"
            _path="${PC_PATHS[$i]}"
            if [ -d "$HOME/paperclip/$_path" ]; then
                local _dest="$HOME/paperclip/node_modules/@paperclipai/$_name"
                if [ "$(readlink "$_dest" 2>/dev/null)" != "../../$_path" ]; then
                    ln -sf "../../$_path" "$_dest" 2>/dev/null || true
                fi
            fi
        done
    fi

    create_sqlite3_stub
}

patch_openclaw_registerhooks() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    # The call site is bundled into several chunks, not just the cache chunk:
    # 2026.9.8 had it in five dist files. Patching only the cache chunk left the
    # other four able to hit the Node 24 deadlock, so patch every chunk that
    # still contains the unpatched call. Also fixes the .js -> .mjs rename, which
    # a '*.js' glob could never match.
    local candidates
    candidates=$(grep -rl 'registerHooks?\.(' "$OPENCLAW_ROOT/dist" 2>/dev/null | grep -v '\.bak$')
    if [ -z "$candidates" ]; then
        if grep -rq 'registerHooksX?\.(' "$OPENCLAW_ROOT/dist" 2>/dev/null; then
            if [[ "$silent" != "silent" ]]; then
                success_msg "Already patched"
            fi
            return 0
        fi
        patch_missing "patch_openclaw_registerhooks" \
            "'.registerHooks?.(' in any dist chunk (this patch prevents a Node 24 gateway deadlock on Android)"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw registerHooks for Android/Node 24"
    fi

    local patched=0
    while IFS= read -r TARGET; do
        [ -f "$TARGET" ] || continue
        cp "$TARGET" "${TARGET}.bak" 2>/dev/null || true

    # Rename registerHooks -> registerHooksX so the optional-chained call
    # short-circuits (the module hooks API deadlocks the Node 24 gateway on
    # Android). NOTE: a sed BRE with \? here can never match
    # ".registerHooks?.(" — GNU \? makes the preceding "s" optional, so the
    # literal "?" in the text is unmatched — use exact-string replacement.
    if python3 - "$TARGET" <<'PYOCR'
import sys

path = sys.argv[1]
data = open(path, encoding="utf-8", errors="replace").read()
old = ".registerHooks?.("
count = data.count(old)
if count == 0:
    sys.exit("registerHooks call sites not found (upstream may have fixed the deadlock)")
data = data.replace(old, ".registerHooksX?.(")
open(path, "w", encoding="utf-8", errors="replace").write(data)
print(f"renamed {count} registerHooks call(s)")
PYOCR
    then
        patched=$((patched + 1))
    else
        # Pattern missing: upstream reformatted the call. Restore the file and
        # report — this patch prevents a Node 24 gateway deadlock on Android, so
        # quietly skipping it is how a hung gateway looks like a mystery.
        cp "${TARGET}.bak" "$TARGET" 2>/dev/null || true
        patch_missing "patch_openclaw_registerhooks" "'.registerHooks?.(' inside $(basename "$TARGET") (call site reformatted upstream)"
    fi
    done < <(printf '%s\n' "$candidates")

    if [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            success_msg "Patched $patched file(s)"
        else
            success_msg "Already patched"
        fi
    fi
}

# OpenClaw 2026.9.1+ hardcodes "/tmp" in resolveStateLifecycleRuntimeDirectory()
# on non-Windows. Android/Termux has no /tmp directory.
patch_openclaw_tmp() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0

    local patched=0
    # Find all dist JS files that contain the hardcoded "/tmp" fallback
    while IFS= read -r _jsfile; do
        [ -f "$_jsfile" ] || continue
        # Replace:  ... : "/tmp"   with   ... : (process.env.TMPDIR || "/tmp")
        if grep -q ': "/tmp"' "$_jsfile" 2>/dev/null; then
            cp "$_jsfile" "${_jsfile}.bak" 2>/dev/null || true
            sed -i 's#: \"/tmp\"#: (process.env.TMPDIR || \"/tmp\")#g' "$_jsfile" 2>/dev/null || true
            patched=$((patched + 1))
        fi
    done < <(grep -rl ': "/tmp"' "$OPENCLAW_ROOT/dist" 2>/dev/null || true)

    if [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            status_msg "Patching OpenClaw /tmp paths for Android (patched $patched files)"
            success_msg
        fi
    fi
}

patch_openclaw_links() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw native hardlinks"
    fi
    # Pre-filter with grep -rl (much faster than find -exec sed on every .js in node_modules)
    grep -rlZE 'promises\.link\(|fs\.linkSync\(|[^a-zA-Z0-9_]fs\.link\(' "$OPENCLAW_ROOT" 2>/dev/null | while IFS= read -r _jsfile; do
        sed -i -E 's/promises\.link\(/promises.copyFile(/g; s/fs\.linkSync\(/fs.copyFileSync(/g; s/\bfs\.link\(/fs.copyFile(/g' "$_jsfile" 2>/dev/null || true
    done
    if [[ "$silent" != "silent" ]]; then
        success_msg
    fi
}

# OpenClaw 2026.9.x session-SQLite migration machinery relies on hardlinks
# (fs.link, nlink===2 assertions) which Android/Termux blocks with EACCES.
# Patch the defining module (doctor-session-sqlite-restore-*.js) so the
# migration falls back to a timestamp-preserving copy when link() is refused.
# OpenClaw publishes SQLite snapshots with a hardlink and falls back to a copy
# when the filesystem rejects hardlinks. That fallback exists upstream but never
# fires on Android: HARDLINK_FALLBACK_CODES lists EPERM/EXDEV/ENOTSUP/EOPNOTSUPP/
# ENOSYS, and Android returns EACCES for hardlinks. So `openclaw doctor` fails:
#   SQLite database cannot be snapshotted safely: ... EACCES: permission denied,
#   link '.../.sqlite-snapshot-*/database.sqlite' -> '.../.sqlite-publish-*/...'
#
# The fix is one error code. Earlier revisions carried three large string
# rewrites aimed at a chunk that no longer exists
# (doctor-session-sqlite-restore-*.js); the real defect is the missing code, in a
# set that is duplicated across several bundled chunks — so this patches every
# chunk that still has the unpatched set, and verifies by effect.
#
# Known limit: publish paths that pass strategy:"link-required" still throw on any
# link failure, by upstream design. Adding EACCES covers the snapshot/publication
# path doctor uses; those callers need their own handling.
patch_openclaw_sqlite_archive() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local DIST="$OPENCLAW_ROOT/dist"
    [ -d "$DIST" ] || return 0

    # Upstream's set as emitted, and the patched form. Fixed-string matching
    # throughout: the text contains backticks and a glob, hence SC2016 below —
    # the backticks are upstream's template literals, not command substitution.
    # shellcheck disable=SC2016
    local unpatched='HARDLINK_FALLBACK_CODES=/* @__PURE__ */ new Set([`EPERM`,`EXDEV`,`ENOTSUP`,`EOPNOTSUPP`,`ENOSYS`])'
    # shellcheck disable=SC2016
    local patched='HARDLINK_FALLBACK_CODES=/* @__PURE__ */ new Set([`EPERM`,`EACCES`,`EXDEV`,`ENOTSUP`,`EOPNOTSUPP`,`ENOSYS`])'

    local targets already=0
    targets=$(grep -rlF "$unpatched" "$DIST" 2>/dev/null | grep -v '\.bak$')
    already=$(grep -rlF "$patched" "$DIST" 2>/dev/null | grep -vc '\.bak$')

    if [ -z "$targets" ]; then
        if [ "$already" -gt 0 ]; then
            if [[ "$silent" != "silent" ]]; then
                success_msg "Already patched ($already chunk(s))"
            fi
            return 0
        fi
        patch_missing "patch_openclaw_sqlite_archive" \
            "HARDLINK_FALLBACK_CODES in the bundled chunks (upstream changed the set — doctor's SQLite snapshot will keep failing with EACCES on Android)"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw hardlink fallback for Android (EACCES)"
    fi

    local patched_n=0 f
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        cp "$f" "${f}.bak" 2>/dev/null || true
        if python3 - "$f" "$unpatched" "$patched" <<'PYOCARC'
import sys

path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
data = open(path, encoding="utf-8", errors="replace").read()
count = data.count(old)
if count < 1:
    sys.exit("fallback set not found")
data = data.replace(old, new)
open(path, "w", encoding="utf-8", errors="replace").write(data)
print("patched %d set(s)" % count)
PYOCARC
        then
            # Verify by effect: a replacement that did not land must not be
            # reported as success.
            if grep -qF "$patched" "$f" 2>/dev/null; then
                patched_n=$((patched_n + 1))
            else
                cp "${f}.bak" "$f" 2>/dev/null || true
            fi
        else
            cp "${f}.bak" "$f" 2>/dev/null || true
        fi
    done < <(printf '%s\n' "$targets")

    if [ "$patched_n" -gt 0 ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Patched $patched_n chunk(s)"
        fi
        return 0
    fi

    patch_missing "patch_openclaw_sqlite_archive" \
        "HARDLINK_FALLBACK_CODES in the bundled chunks (replacement did not verify; $already already-patched)"
}

# OpenClaw publishes migration artifacts (session transcripts, snapshot files) by
# hardlink, and records a filesystem *identity* receipt for each one. Android
# rejects hardlinks (EACCES), so the copy fallback publishes them as ordinary
# copies — after which every receipt fails to verify:
#     artifact identity or contents changed
# That blocks the agent-database migration outright. Observed on 2026.9.8:
#     openclaw doctor --session-sqlite recover  ->  conflicts=219
# and the agent DB never reaches the schema version the gateway requires, so the
# gateway refuses to run ("uses schema version 19") and crash-loops.
#
# Two comparisons need changing, and only for the copy case:
#
#   sameMigrationArtifact  compared dev/ino/mtimeNs, none of which a copy can
#                          preserve. Compare size+sha256 — the content — which is
#                          what these receipts actually assert. Upstream already
#                          accepts an ignoreDevice flag here, so content equality
#                          is a direction it sanctions.
#
#   the publication assert asserted dev/ino equality AND nlink===2n, i.e. "this is
#                          a hardlink of the source". Keep that strict check when
#                          dev/ino DO match, and accept a single-link copy
#                          otherwise.
#
# This is the change the toolkit previously shipped for the older
# doctor-session-sqlite-restore-*.js chunk, retargeted to 2026.9.8's code. Applied
# by content across every chunk that still carries it, verified by effect.
patch_openclaw_artifact_identity() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local DIST="$OPENCLAW_ROOT/dist"
    [ -d "$DIST" ] || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw migration-artifact identity for copy-published files"
    fi

    # Candidate files come from a C-speed grep filter. This used to read every
    # file in dist/ in Python — 11,357 files and 616 MB on one device, which took
    # minutes of CPU and made the toolkit look hung.
    local out cands
    cands=$(grep -rlF 'sameMigrationArtifact' "$DIST" 2>/dev/null | grep -v '\.bak' || true)
    out=$(python3 - "$cands" <<'PYARID'
import shutil
import sys

OLD_ID = 'function sameMigrationArtifact(Ot,Kt,Zt={}){return(Zt.ignoreDevice||Ot.dev===Kt.dev)&&Ot.ino===Kt.ino&&Ot.mtimeNs===Kt.mtimeNs&&Ot.size===Kt.size&&Ot.sha256===Kt.sha256}'
NEW_ID = 'function sameMigrationArtifact(Ot,Kt,Zt={}){return Ot.size===Kt.size&&Ot.sha256===Kt.sha256}'

THROW = 'throw new Error("publication paths changed or have unexpected aliases");'
OLD_PUB = ('if (!target.isFile() || !source.isFile() || target.dev !== source.dev || target.ino !== source.ino '
           '|| source.nlink !== 2n || !sameMigrationArtifact(readMigrationArtifactIdentity(sourcePath, 2n), expected) '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(targetPath, 2n), expected)) ' + THROW)
NEW_PUB = ('if (target.dev === source.dev && target.ino === source.ino) {\n'
           '\tif (!target.isFile() || source.nlink !== 2n '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(sourcePath, 2n), expected) '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(targetPath, 2n), expected)) ' + THROW + '\n'
           '} else if (!target.isFile() || !source.isFile() '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(sourcePath, 1n), expected) '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(targetPath, 1n), expected)) ' + THROW)

files = 0
ids = 0
pubs = 0
for path in sys.argv[1].splitlines():
    path = path.strip()
    if not path or path in done:
        continue
    try:
        data = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        continue
    n_id = data.count(OLD_ID)
    n_pub = data.count(OLD_PUB)
    if n_id == 0 and n_pub == 0:
        continue
    shutil.copy(path, path + ".bak")
    if n_id:
        data = data.replace(OLD_ID, NEW_ID)
    if n_pub:
        data = data.replace(OLD_PUB, NEW_PUB)
    open(path, "w", encoding="utf-8", errors="replace").write(data)
    files += 1
    ids += n_id
    pubs += n_pub

print("%d %d %d" % (files, ids, pubs))
PYARID
    )

    local files ids pubs
    files=$(printf '%s' "$out" | awk '{print $1}')
    ids=$(printf '%s' "$out" | awk '{print $2}')
    pubs=$(printf '%s' "$out" | awk '{print $3}')

    if [ -n "$files" ] && [ "$files" -gt 0 ] 2>/dev/null; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Patched $files file(s) — $ids identity check(s), $pubs publication assert(s)"
        fi
        return 0
    fi

    # Nothing changed: either already done, or upstream reshaped the code.
    if grep -rqF 'sameMigrationArtifact(Ot,Kt,Zt={}){return Ot.size===Kt.size' "$DIST" 2>/dev/null; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Already patched"
        fi
        return 0
    fi

    patch_missing "patch_openclaw_artifact_identity" \
        "sameMigrationArtifact / the publication assertion (upstream reshaped the migration-artifact checks)"
}

# Multi-stage legacy-state migration for OpenClaw 2026.9.x on Android/Termux.
# Upstream 'openclaw doctor --fix' cannot run on Android (it requires a
# systemd/launchd service owner), so the stages are run directly:
#   Stage 1: legacy workspace setup state (JSON) -> state DB SQLite row
#   Stage 2: legacy session store (sessions.json) -> agent SQLite via
#            'openclaw doctor --session-sqlite import' (requires the
#            hardlink copy-fallback patch above on Android)
#   Stage 3: legacy exec-approvals config (exec-approvals.json) -> state DB
#            exec_approvals_config row; otherwise gateway channels crash-loop
migrate_openclaw_legacy_state() {
    command -v openclaw >/dev/null 2>&1 || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local STATE_DIR="$HOME/.openclaw"
    [ -d "$STATE_DIR" ] || return 0

    # Detect work: stage 1 legacy workspace JSONs, stage 2 legacy session stores,
    # stage 3 legacy exec-approvals config
    local need1=0 need2=0 need3=0
    [ -f "$STATE_DIR/workspace/openclaw-workspace-state.json" ] && need1=1
    [ -f "$STATE_DIR/workspace/.openclaw/workspace-state.json" ] && need1=1
    if compgen -G "$STATE_DIR/sessions/sessions.json" >/dev/null 2>&1 \
        || compgen -G "$STATE_DIR/agents/*/sessions/sessions.json" >/dev/null 2>&1; then
        need2=1
    fi
    if [ -f "$STATE_DIR/exec-approvals.json" ] \
        || compgen -G "$STATE_DIR/exec-approvals.json.doctor-importing*" >/dev/null 2>&1; then
        need3=1
    fi
    [ "$need1" -eq 1 ] || [ "$need2" -eq 1 ] || [ "$need3" -eq 1 ] || return 0

    status_msg "Migrating legacy OpenClaw state (gateway will be paused)"

    # Stop the gateway if PM2 is running it (SQLite/file contention)
    local was_running=0
    if command -v pm2 >/dev/null 2>&1 && [ -n "$(pm2 pid openclaw 2>/dev/null)" ]; then
        was_running=1
        pm2 stop openclaw >/dev/null 2>&1 || true
        sleep 1
    fi

    local migrate_ok=1

    if [ "$need1" -eq 1 ]; then
        # Stage 1: workspace setup state. Backs up legacy files instead of
        # deleting; gateway gate only checks the original paths.
        local backup_dir="$STATE_DIR/backup-legacy-state-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$backup_dir"
        if python3 - "$STATE_DIR" "$backup_dir" <<'PYOCWS'
import hashlib, json, os, shutil, sqlite3, sys, time

state_dir, backup_dir = sys.argv[1], sys.argv[2]
ws_path = os.path.join(state_dir, "workspace")
legacy_files = [
    os.path.join(ws_path, "openclaw-workspace-state.json"),
    os.path.join(ws_path, ".openclaw", "workspace-state.json"),
]

payload = None
for legacy in legacy_files:
    if os.path.isfile(legacy):
        with open(legacy, encoding="utf-8") as fh:
            payload = json.load(fh)
        break

if payload:
    db_path = os.path.join(state_dir, "state", "openclaw.sqlite")
    if not os.path.isfile(db_path):
        sys.exit("state database missing; refusing to guess")
    wk = hashlib.sha256(ws_path.encode()).hexdigest()
    conn = sqlite3.connect(db_path)
    try:
        cur = conn.cursor()
        cur.execute("SELECT 1 FROM workspace_setup_state WHERE workspace_key = ?", (wk,))
        now_ms = int(time.time() * 1000)
        row = (wk, ws_path, int(payload.get("version") or 1),
               str(payload.get("bootstrapSeededAt") or ""),
               str(payload.get("setupCompletedAt") or ""), now_ms)
        if cur.fetchone():
            cur.execute("""UPDATE workspace_setup_state SET workspace_path=?, version=?,
                bootstrap_seeded_at=?, setup_completed_at=?, updated_at=?
                WHERE workspace_key=?""", row[1:] + (row[0],))
        else:
            cur.execute("""INSERT INTO workspace_setup_state
                (workspace_key, workspace_path, version, bootstrap_seeded_at,
                 setup_completed_at, updated_at) VALUES (?,?,?,?,?,?)""", row)
        conn.commit()
    finally:
        conn.close()
    # Archive legacy files only after a successful commit
    for legacy in legacy_files:
        if os.path.isfile(legacy):
            shutil.move(legacy, os.path.join(backup_dir, os.path.basename(legacy) + "." + os.urandom(3).hex()))
    att_dir = os.path.join(state_dir, "workspace-attestations")
    if os.path.isdir(att_dir):
        for name in os.listdir(att_dir):
            if name.endswith(".attested"):
                shutil.move(os.path.join(att_dir, name), os.path.join(backup_dir, name))
        try:
            os.rmdir(att_dir)
        except OSError:
            pass
print("workspace-state: migrated (backup in " + backup_dir + ")")
PYOCWS
        then
            : # stage 1 done
        else
            migrate_ok=0
            warn_msg "Workspace state migration failed; legacy files kept for manual retry"
        fi
    fi

    if [ "$need2" -eq 1 ] && [ "$migrate_ok" -eq 1 ]; then
        # Stage 2: session store -> agent SQLite (uses the patched archive path)
        if timeout 900 openclaw doctor --session-sqlite import --session-sqlite-all-agents >> "$LOG_FILE" 2>&1; then
            : # import reports details in $LOG_FILE
        else
            warn_msg "Session SQLite import returned non-zero; check ${LOG_FILE}"
        fi
        # Verify the gate is clear
        if compgen -G "$STATE_DIR/sessions/sessions.json" >/dev/null 2>&1 \
            || compgen -G "$STATE_DIR/agents/*/sessions/sessions.json" >/dev/null 2>&1; then
            warn_msg "Legacy sessions.json still present — run 'openclaw doctor --session-sqlite import --session-sqlite-all-agents' manually"
        else
            success_msg "Session store migrated to SQLite"
        fi
    fi

    if [ "$need3" -eq 1 ]; then
        # Stage 3: legacy exec-approvals config -> state DB exec_approvals_config.
        # Without this the gateway's channels crash-loop with
        # "Legacy exec approvals exist ..." until the file is imported+removed.
        local backup_dir3="$STATE_DIR/backup-legacy-state-exec-approvals-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$backup_dir3"
        if python3 - "$STATE_DIR" "$backup_dir3" <<'PYOCEA'
import glob, json, os, shutil, sqlite3, sys, time

state_dir, backup_dir = sys.argv[1], sys.argv[2]
source = os.path.join(state_dir, "exec-approvals.json")

with open(source, encoding="utf-8") as fh:
    doc = json.load(fh)
version = doc.get("version", 1)
defaults = doc.get("defaults") or {}
agents = doc.get("agents") or {}
socket = doc.get("socket") or {}
if not isinstance(defaults, dict) or not isinstance(agents, dict):
    sys.exit("unexpected legacy exec-approvals shape; refusing to migrate")
if version not in (None, 1):
    sys.exit("unsupported legacy exec-approvals version: %r" % (version,))

# Mirrors upstream writeExecApprovalsConfigRow(): raw document plus projection columns
agent_list = list(agents.values())
row = (
    "current",
    json.dumps(doc, indent=2) + "\n",
    socket.get("path"),
    1 if socket.get("token") else 0,
    defaults.get("security"),
    defaults.get("ask"),
    defaults.get("askFallback"),
    None if defaults.get("autoAllowSkills") is None else int(bool(defaults.get("autoAllowSkills"))),
    len(agent_list),
    sum(len(a.get("allowlist") or []) for a in agent_list if isinstance(a, dict)),
    int(time.time() * 1000),
)

db_path = os.path.join(state_dir, "state", "openclaw.sqlite")
conn = sqlite3.connect(db_path)
try:
    cur = conn.cursor()
    cur.execute("SELECT 1 FROM exec_approvals_config WHERE config_key = ?", ("current",))
    if cur.fetchone():
        cur.execute(
            "UPDATE exec_approvals_config SET raw_json=?, socket_path=?, has_socket_token=?,"
            " default_security=?, default_ask=?, default_ask_fallback=?, auto_allow_skills=?,"
            " agent_count=?, allowlist_count=?, updated_at_ms=? WHERE config_key=?",
            row[1:] + ("current",),
        )
    else:
        cur.execute(
            "INSERT INTO exec_approvals_config"
            " (config_key, raw_json, socket_path, has_socket_token, default_security,"
            "  default_ask, default_ask_fallback, auto_allow_skills, agent_count,"
            "  allowlist_count, updated_at_ms) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
            row,
        )
    conn.commit()
finally:
    conn.close()

# Archive legacy source + claim files only after a successful commit
for legacy in [source] + glob.glob(source + ".doctor-importing*"):
    if os.path.exists(legacy):
        shutil.move(legacy, os.path.join(backup_dir, os.path.basename(legacy) + "." + os.urandom(3).hex()))
print("exec-approvals: migrated to state DB (backup in " + backup_dir + ")")
PYOCEA
        then
            success_msg "Exec approvals migrated to state DB"
        else
            warn_msg "Exec-approvals migration failed; legacy file kept for manual retry"
        fi
    fi

    # Restore gateway
    if [ "$was_running" -eq 1 ]; then
        pm2 restart openclaw >/dev/null 2>&1 || pm2 start openclaw >/dev/null 2>&1 || true
        pm2 save >/dev/null 2>&1 || true
    fi

    if [ "$migrate_ok" -eq 1 ]; then
        success_msg
    else
        warn_msg "OpenClaw state migration incomplete — see log"
    fi
}

# OpenClaw's process-identity helpers (used by the cron durable fence and the
# file-lock manager) guard /proc parsing with `process.platform === "linux"`.
# On Android/Termux process.platform is "android", so getProcessStartTime()
# returns null and cron ticks fail every 2s with "cron run cannot acquire a
# durable fence without process start identity". Accept both platforms.
# Android IS Linux-like for /proc purposes, but Node on Termux reports
# process.platform === "android", so every guard written as
# `process.platform !== "linux"` silently disables process-identity parsing.
# Visible consequences on device:
#   - cron runs fail with "cannot acquire a durable fence without process start
#     identity";
#   - agent-database leases are written with owner_start_time = null, after which
#     `openclaw doctor` cannot prove the owner is dead and refuses to enter
#     maintenance ("an agent database is in use") permanently — even with no
#     OpenClaw process running.
#
# The guard is duplicated across many bundled chunks: 2026.9.8 carried it in 46
# files while the previous version of this patch covered 3 hardcoded paths, so
# dist/state/openclaw-state-lease-heartbeat.worker.js and
# dist/state/openclaw-state-read.worker.js were never fixed. This patches every
# chunk that still has the unpatched guard, and verifies by effect.
#
# Only the NEGATIVE guard is rewritten. Positive `process.platform === "linux"`
# checks are genuine Linux-only feature detection (systemd, libc, native
# identity) and must stay false on Android.
patch_openclaw_pid_platform() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local DIST="$OPENCLAW_ROOT/dist"
    [ -d "$DIST" ] || return 0

    # The readable and the minified (backtick) spelling of the same guard.
    # shellcheck disable=SC2016
    local guard='process\.platform !== "linux"|process\.platform!==`linux`'

    local targets
    targets=$(grep -rlE "$guard" "$DIST" 2>/dev/null | grep -v '\.bak$')
    if [ -z "$targets" ]; then
        patch_missing "patch_openclaw_pid_platform" \
            "the process-identity guard (process.platform !== \"linux\") in the bundled chunks"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw process-identity for Android (all chunks)"
    fi

    local patched_n=0 guards=0 already_n=0 f out
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        # One python call per file does the edit AND reports which of three
        # states it is in. The lookahead matters: the patched text still CONTAINS
        # the bare guard as a substring, so a plain count can never reach zero.
        # Without distinguishing "already patched" from "no match", a second
        # repair reported this patch as failed even though it had succeeded.
        out=$(python3 - "$f" <<'PYOCPID'
import re
import shutil
import sys

path = sys.argv[1]
data = open(path, encoding="utf-8", errors="replace").read()

dq = re.compile(r'process\.platform !== "linux"(?! && process\.platform !== "android")')
bt = re.compile(r'process\.platform!==`linux`(?!&&process\.platform!==`android`)')
found = len(dq.findall(data)) + len(bt.findall(data))

if found:
    shutil.copy(path, path + ".bak")
    data = dq.sub('(process.platform !== "linux" && process.platform !== "android")', data)
    data = bt.sub('(process.platform!==`linux`&&process.platform!==`android`)', data)
    open(path, "w", encoding="utf-8", errors="replace").write(data)
    print("patched:%d" % found)
elif 'process.platform !== "android"' in data or 'process.platform!==`android`' in data:
    print("already")
else:
    print("none")
PYOCPID
        )
        case "$out" in
            patched:*)
                patched_n=$((patched_n + 1))
                guards=$((guards + ${out#patched:}))
                ;;
            already)
                already_n=$((already_n + 1))
                ;;
            *) : ;;
        esac
    done < <(printf '%s\n' "$targets")

    if [ "$patched_n" -gt 0 ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Patched $patched_n chunk(s), $guards guard(s)"
        fi
        return 0
    fi

    # Nothing rewritten because it was already done: report that, rather than
    # raising a failure on every repair after the first.
    if [ "$already_n" -gt 0 ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Already patched ($already_n chunk(s))"
        fi
        return 0
    fi

    patch_missing "patch_openclaw_pid_platform" \
        "the process-identity guard in the bundled chunks"
}

# PM2's pidusage stats poller warns on every poll on Android:
# /proc/uptime is kernel-blocked (EACCES) for app processes, so pidusage
# falls back to os.uptime() and prints a console.warn per poll — flooding
# `pm2 logs`. pidusage upstream honors PIDUSAGE_SILENT; make the silence
# automatic on the android platform (env-var override still works).
patch_pm2_pidusage() {
    local silent=$1
    command -v pm2 >/dev/null 2>&1 || return 0

    local ROOT
    ROOT=$(npm root -g 2>/dev/null || true)
    [ -n "$ROOT" ] && [ -d "$ROOT/pm2" ] || ROOT="$PREFIX/lib/node_modules"
    [ -d "$ROOT/pm2" ] || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching PM2 pidusage stats for Android"
    fi

    local patched=0
    local TARGET
    while IFS= read -r TARGET; do
        [ -f "$TARGET" ] || continue
        if grep -q 'PIDUSAGE_SILENT && process.platform !== "android"' "$TARGET" 2>/dev/null; then
            continue
        fi
        cp "$TARGET" "${TARGET}.bak" 2>/dev/null || true
        if sed -i 's#if (!process\.env\.PIDUSAGE_SILENT) {#if (!process.env.PIDUSAGE_SILENT \u0026\u0026 process.platform !== "android") {#' "$TARGET" 2>/dev/null \
            && grep -q 'PIDUSAGE_SILENT && process.platform !== "android"' "$TARGET" 2>/dev/null; then
            patched=$((patched + 1))
        else
            cp "${TARGET}.bak" "$TARGET" 2>/dev/null || true
        fi
    done < <(find "$ROOT/pm2" -path "*pidusage/lib/helpers/cpu.js" 2>/dev/null)

    if [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            success_msg "Patched $patched file(s) — run 'pm2 update' to reload the daemon"
        else
            success_msg "Already patched"
        fi
    fi
}

# OpenClaw's workspace bootstrap (onboard/first run) publishes files by
# hardlinking a staging copy into the workspace (fs.linkSync). Android blocks
# hardlinks (EACCES), so onboarding dies with "EACCES: permission denied,
# link ...". Upstream detects the unsupported-hardlink case
# (isHardlinkFallbackError) but deliberately fails instead of degrading —
# patch that branch to publish by copy+unlink instead.
patch_openclaw_workspace_bootstrap() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw workspace bootstrap for Android"
    fi

    local patched=0 seen=0
    local TARGET
    # Search by CONTENT, not by name: 2026.9.8 moved the bootstrap publication
    # code out of workspace-*.js. The old name-based glob therefore found
    # nothing, patched nothing, and reported "Already patched or not applicable"
    # — a false success. The unpatched pattern is the filter instead.
    while IFS= read -r TARGET; do
        [ -f "$TARGET" ] || continue
        grep -q 'fs.linkSync(staging.path, targetPath)' "$TARGET" 2>/dev/null || continue
        grep -q 'droid-ai-toolkit: bootstrap copy fallback' "$TARGET" 2>/dev/null && continue
        seen=$((seen + 1))
        cp "$TARGET" "${TARGET}.bak" 2>/dev/null || true
        if python3 - "$TARGET" <<'PYOCBS'
import shutil, sys

path = sys.argv[1]
data = open(path, encoding="utf-8", errors="replace").read()

old = """\t\t\telse if (!linked \u0026\u0026 isHardlinkFallbackError(error)) outcome = {
\t\t\t\tkind: "failed",
\t\t\t\terror: new Error("Workspace filesystem does not support atomic bootstrap publication. Use a workspace on a filesystem with hard-link support.", { cause: error })
\t\t\t};"""
new = """\t\t\telse if (!linked) {
\t\t\t\t/* droid-ai-toolkit: bootstrap copy fallback — must trigger on ANY link
\t\t\t\t * error, not isHardlinkFallbackError: upstream HARDLINK_FALLBACK_CODES
\t\t\t\t * lacks EACCES (Android returns EACCES for hardlinks, not EPERM),
\t\t\t\t * so that check never fires here. */
\t\t\t\tfs.copyFileSync(staging.path, targetPath);
\t\t\t\tfs.unlinkSync(staging.path);
\t\t\t\tlinked = true;
\t\t\t\toutcome = { kind: "created" };
\t\t\t}"""

count = data.count(old)
if count != 1:
    sys.exit("bootstrap publication pattern not found or not unique (count=%d)" % count)
data = data.replace(old, new)
open(path, "w", encoding="utf-8", errors="replace").write(data)
PYOCBS
        then
            patched=$((patched + 1))
        else
            cp "${TARGET}.bak" "$TARGET" 2>/dev/null || true
            patch_missing "patch_openclaw_workspace_bootstrap" \
                "the publication pattern inside $(basename "$TARGET") (upstream changed it)"
        fi
    done < <(grep -rl 'staging.path' "$OPENCLAW_ROOT/dist" 2>/dev/null)

    if [ "$patched" -eq 0 ] && [ "$seen" -eq 0 ]; then
        patch_missing "patch_openclaw_workspace_bootstrap" \
            "the workspace bootstrap publication code (fs.linkSync(staging.path, targetPath)) — it is no longer in any dist chunk, so onboarding may fail on Android"
    elif [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            success_msg "Patched $patched file(s)"
        else
            success_msg "Already patched"
        fi
    fi
}

# --- 4.x patch_openclaw_sqlite_identity (Android 2026.9.8) ---
# Migrating the agent DB (schema 19 -> 24) with `openclaw doctor --fix` cannot
# finish on Android/Termux because three upstream assumptions are false here:
#
#   1. @openclaw/fs-safe refuses hard-links with EPERM/ENOSYS/... but Android
#      /data returns EACCES, so its verified copy fallback never fires and the
#      snapshot publication throws "SQLite database cannot be snapshotted ...
#      EACCES" -> doctor cannot enter maintenance.
#   2. The gateway's identity/"generation" checks include birthtime. This fs has
#      no btime: Node aliases birthtimeNs === ctimeNs, so OpenClaw's own writes
#      change the "generation" and the check trips on itself
#      ("Existing shared-state database generation changed", and later
#      "Session membership store changed before publication" /
#      "Agent worker lease differs from its captured native owner"). dev+ino
#      (identity.key = file:<dev>:<ino>) is the real identity and stays intact.
#   3. agent_database_leases rows whose owner_pid was recycled by another app
#      look permanently "active": the app uid cannot read /proc/<pid>/stat for
#      another app, kill(pid,0) returns EPERM (not ESRCH), so the start-time
#      mismatch branch can never fire and doctor refuses maintenance (preflight
#      "An agent database is in use").
#
# All three edits are reversible (.bak-android-* alongside) and idempotent.
# NOTE: like every patch here, this edits dist/ inside the installed package, so
# it is lost on a native `openclaw update` — re-run [R] Repair after one.
patch_openclaw_sqlite_identity() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw SQLite identity/hardlink handling for Android"
    fi

    # --- 1) @openclaw/fs-safe: EACCES must trigger the verified copy fallback ---
    local FSSAFE="" store resolved
    FSSAFE=$(patch_find_first "$OPENCLAW_ROOT" 6 'publish-file.js' 2>/dev/null || true)
    if [ -z "$FSSAFE" ]; then
        store=$(dirname "$(pnpm_root_g 2>/dev/null)" 2>/dev/null)
        if [ -n "$store" ] && [ -d "$store" ]; then
            resolved=$(find "$store" -maxdepth 5 -type d -path '*@openclaw+fs-safe@*/node_modules/@openclaw/fs-safe' 2>/dev/null | head -1)
            [ -n "$resolved" ] && FSSAFE="$resolved/dist/publish-file.js"
        fi
    fi

    if [ -n "$FSSAFE" ] && [ -f "$FSSAFE" ]; then
        if ! grep -q 'droid-ai-toolkit: android hardlink EACCES' "$FSSAFE" 2>/dev/null; then
            if python3 - "$FSSAFE" <<'PYOCFSSAFE'
import sys
p = sys.argv[1]
data = open(p, encoding="utf-8", errors="replace").read()
old = 'const HARDLINK_FALLBACK_CODES = new Set(["EPERM", "EXDEV", "ENOTSUP", "EOPNOTSUPP", "ENOSYS"]);'
new = ('const HARDLINK_FALLBACK_CODES = new Set(["EPERM", "EXDEV", "ENOTSUP", "EOPNOTSUPP", "ENOSYS", "EACCES"]); '
       '/* droid-ai-toolkit: android hardlink EACCES */')
if old not in data:
    sys.exit(3)
open(p + ".bak-android-fssafe", "w", encoding="utf-8").write(data)
open(p, "w", encoding="utf-8").write(data.replace(old, new, 1))
PYOCFSSAFE
            then
                :
            else
                patch_missing "patch_openclaw_sqlite_identity" \
                    "HARDLINK_FALLBACK_CODES in @openclaw/fs-safe/dist/publish-file.js (upstream changed the set) — doctor --fix will fail with 'EACCES: permission denied, link ...database.sqlite'"
            fi
        fi
    else
        patch_missing "patch_openclaw_sqlite_identity" \
            "@openclaw/fs-safe/dist/publish-file.js (package layout changed or fs-safe not installed)"
    fi

    # --- 2) birthtime-independent identity/generation checks ---
    # Rewrite the identity `birthtime` producer to a constant so every
    # downstream `.birthtime` equality holds, and neutralise the numeric
    # `birthtimeNs` comparisons in the minified bundles. dev+ino identity is
    # untouched. Linear/bounded patterns only: the worker bundles are ~50 MB and
    # a backtracking regex OOMs the device.
    # Candidates come from a C-speed grep filter: reading every file in dist/ in
    # Python took minutes on a 550 MB / 11k-file tree and made the toolkit look
    # hung. NOTE for anyone reading a hanging log: this step is still genuinely
    # expensive — the matching files total ~181 MB of bundled JS and four regex
    # passes over that take minutes on a phone. It is not stuck. Give it a
    # generous budget and do not tighten the timeout.
    local BT cands BT_PROGRESS
    # Per-file checkpoint. This pass costs 48 minutes on 8x (2 913 s measured) and
    # a kill used to restart it from zero. A file is recorded only after its write
    # completes, so a kill loses at most the file in flight; re-doing that one is a
    # no-op because the "bt-stable" marker makes the second pass skip it.
    BT_PROGRESS="$OPENCLAW_ROOT/.droid-bt-progress"
    : >> "$BT_PROGRESS" 2>/dev/null || BT_PROGRESS=""
    cands=$(grep -rl --include='*.js' --include='*.mjs' -F 'birthtime' "$OPENCLAW_ROOT/dist" 2>/dev/null | grep -v '\.bak' || true)
    if BT=$(python3 - "$cands" "$BT_PROGRESS" <<'PYOCBT'
import re
import sys

PROGRESS = sys.argv[2] if len(sys.argv) > 2 else ""
done = set()
if PROGRESS:
    try:
        with open(PROGRESS, encoding="utf-8", errors="replace") as fh:
            done = {line.strip() for line in fh if line.strip()}
    except OSError:
        done = set()


def mark(path):
    if not PROGRESS:
        return
    try:
        with open(PROGRESS, "a", encoding="utf-8") as fh:
            fh.write(path + "\n")
            fh.flush()
    except OSError:
        pass

PROD = re.compile(r'birthtime:\s?[A-Za-z0-9_$?.]{1,48}\.birthtimeNs\.toString\(\)')
CMP_NS = re.compile(r'([A-Za-z0-9_$?.]+)\.birthtimeNs\s*(===|!==)\s*([A-Za-z0-9_$?.]+)\.birthtimeNs')
CMP_STR = re.compile(r'([A-Za-z0-9_$?.]+)\.birthtime\s*(===|!==)\s*([A-Za-z0-9_$?.]+)\.birthtime(?!Ns)')
# The producer above is rewritten to a constant, so an assertion that compares
# the REAL file value against it can never hold. Neutralise that inequality too —
# otherwise this patch turns "gateway will not start" into a permanent restart
# loop (observed on device: 448 restarts). dev+ino identity is still untouched.
CMP_BT = re.compile(r'[A-Za-z0-9_$.]{0,24}birthtimeNs\.toString\(\)\s*!==\s*expectedBirthtime')

changed = 0
for path in sys.argv[1].splitlines():
    path = path.strip()
    if not path:
        continue
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            data = fh.read()
    except OSError:
        continue
    if "birthtime" not in data or "droid-ai-toolkit: bt-stable" in data:
        mark(path)
        continue
    orig = data
    # Each pass is guarded by a cheap C-speed substring test first. Running four
    # regexes over an 80 MB bundle is the expensive part, and most candidates hold
    # at most one marker: of 55 files matching the word "birthtime", only 13 carry
    # the producer pattern and 7 the assertion. Guarding cuts the regex work
    # sharply without changing what matches.
    k1 = k2 = k3 = k4 = 0
    if "birthtimeNs.toString()" in data:
        data, k1 = PROD.subn('birthtime:"1"', data)
        data, k4 = CMP_BT.subn('false', data)
    if ".birthtimeNs" in data:
        data, k2 = CMP_NS.subn(lambda m: "true" if m.group(2) == "===" else "false", data)
    if ".birthtime" in data:
        data, k3 = CMP_STR.subn(lambda m: "true" if m.group(2) == "===" else "false", data)
    if k1 or k2 or k3 or k4:
        with open(path + ".bak-android-bt", "w", encoding="utf-8") as fh:
            fh.write(orig)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("/* droid-ai-toolkit: bt-stable */\n" + data)
        changed += 1
    mark(path)
print(changed)
PYOCBT
    ); then
        if [ "$BT" = "0" ]; then
            patch_missing "patch_openclaw_sqlite_identity" \
                "birthtime identity/comparison patterns under dist/ (upstream removed them or already patched) — identity checks will break on filesystems without btime"
        fi
    else
        patch_missing "patch_openclaw_sqlite_identity" \
            "birthtime patch step (python failed) — identity checks will break on filesystems without btime"
    fi

    # --- 2b) prove the identity pass actually covered every copy of the guard ---
    # A partial pass is worse than none: this identity check exists in MANY
    # bundles (14 files on 2026.9.8), and this step legitimately takes minutes
    # over ~181 MB. A run that is killed mid-way leaves some copies still
    # comparing birthtime — which on Android is ctime, so EVERY CLI write dies
    # with "Existing shared-state database generation changed". Measured on 8x
    # (2026-11-18): two truncated runs left 13 files unpatched; `openclaw config`
    # and `openclaw models refresh` failed while the gateway ran fine.
    local BT_LEFT
    BT_LEFT=$(grep -rl --include='*.js' --include='*.mjs' \
        -E '[A-Za-z0-9_$?.]+\.birthtimeNs *[!=]== *[A-Za-z0-9_$?.]+\.birthtimeNs' \
        "$OPENCLAW_ROOT/dist" 2>/dev/null | grep -v '\.bak' || true)
    if [ -n "$BT_LEFT" ]; then
        warn_msg "birthtime identity check still present in the bundles below"
        echo -e "   ${BLUE}The patch pass was interrupted before it finished. Re-run AGENTS → OpenClaw → [R] Repair.${NC}"
        echo -e "   ${BLUE}Until it is clean, CLI writes fail with 'Existing shared-state database generation changed'.${NC}"
        printf '%s\n' "$BT_LEFT" | sed "s|^$OPENCLAW_ROOT/dist/|   - |" | head -8
    else
        # Complete pass: drop the checkpoint so a later repair re-scans instead of
        # skipping files that may have changed upstream in place.
        [ -n "$BT_PROGRESS" ] && rm -f "$BT_PROGRESS" 2>/dev/null
    fi

    # --- 3) reclaim phantom agent leases left by Android PID recycling ---
    # Only rows that Android PID recycling makes permanently "active":
    # kill(pid,0) is not ESRCH (EPERM -> another app) AND /proc/<pid>/stat is
    # unreadable, so OpenClaw's start-time mismatch check can never fire.
    local STATE_DB="$HOME/.openclaw/state/openclaw.sqlite"
    if [ -f "$STATE_DB" ]; then
        python3 - "$STATE_DB" <<'PYOCLEASE' || true
import os, re, sqlite3, sys
db = sys.argv[1]

def definitely_dead(pid):
    if not (isinstance(pid, int) and pid > 0):
        return True
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    try:
        s = open("/proc/%d/status" % pid).read()
        return bool(re.search(r"^State:\s+Z", s, re.M) and re.search(r"^Threads:\s+1\s*$", s, re.M))
    except OSError:
        return False

def start_time(pid):
    try:
        return int(open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()[19])
    except OSError:
        return None

try:
    c = sqlite3.connect(db)
    c.row_factory = sqlite3.Row
    rows = list(c.execute("SELECT lease_id, owner_pid, owner_start_time FROM agent_database_leases"))
except sqlite3.Error:
    sys.exit(0)
removed = 0
for r in rows:
    if (not definitely_dead(r["owner_pid"]) and start_time(r["owner_pid"]) is None
            and r["owner_start_time"] is not None):
        c.execute("DELETE FROM agent_database_leases WHERE lease_id = ?", (r["lease_id"],))
        removed += 1
if removed:
    c.commit()
c.close()
PYOCLEASE
    fi

    if [[ "$silent" != "silent" ]]; then
        success_msg "Android SQLite identity patch applied"
    fi
}

# Android has no usable birthtime, and OpenClaw leans on it everywhere.
#
# Measured on the y6 (armv7): stat().birthtime tracks ctime/mtime and moves on
# every write, so it is not a creation time at all. On the 8x (aarch64) it is one
# degenerate constant shared by every file. OpenClaw uses birthtime as the answer
# to "has this file changed since I recorded it?" in ~137 places across ~52
# files, so on such a device those guards answer "yes" the moment anything writes
# the file. The gateway then refuses to start, with a different message in each
# subsystem:
#     Session membership store changed before publication
#     SQLite database file identity changed before existing-only open
#     Existing shared-state database generation changed
#
# These are not three bugs to patch one by one — they are one platform fact, and
# upstream has no way to be told the filesystem cannot be trusted (there is no
# birthtime capability flag; only HARDLINK_FALLBACK_CODES exists). Patching each
# guard is whack-a-mole that the next release resets, so instead we make
# birthtime behave like a real birthtime and every guard — including ones
# upstream adds later — works unmodified. No capability is disabled.
#
# Scope: this covers the gateway (PM2 and the runit script) and every OpenClaw
# process the installer itself runs, which is where the guards actually fire.
# A bare interactive `openclaw ...` keeps the platform's own birthtime.
patch_openclaw_btime_shim() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0

    if ! _oc_btime_shim_needed; then
        # Real birthtime: leave the platform alone. Replace a synthetic value
        # with the true one if an earlier run installed a shim.
        if [ -f "$OC_BTIME_SHIM" ]; then
            rm -f "$OC_BTIME_SHIM" 2>/dev/null || true
            if [[ "$silent" != "silent" ]]; then
                status_msg "This platform has a real birthtime; removed the emulation shim"
                success_msg
            fi
        fi
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Emulating filesystem birthtime (Android reports ctime as birthtime)"
    fi

    mkdir -p "$(dirname "$OC_BTIME_SHIM")" 2>/dev/null || true
    cat > "$OC_BTIME_SHIM" << 'OCBTEOF'
/**
 * openclaw-btime-shim.cjs — generated by droid-ai-toolkit. Do not edit;
 * rewritten on every [R] Repair.
 *
 * Android has no usable birthtime: on the y6 it tracks ctime/mtime and moves on
 * every write; on the 8x it is one constant shared by every file. OpenClaw uses
 * birthtime to answer "has this file changed since I recorded it?" in ~137
 * places, so those guards answer "yes" whenever anything writes, and the
 * gateway refuses to start:
 *     Session membership store changed before publication
 *     SQLite database file identity changed before existing-only open
 *     Existing shared-state database generation changed
 *
 * This replaces birthtime with a synthetic value that behaves like the real
 * thing: identical for the same (dev, ino) across processes and restarts,
 * unchanged by writes or renames, different for a different file. It is a pure
 * function of (dev, ino) — no state, no sidecar files. Nothing else about a
 * stat() result is modified.
 *
 * Fail-open: if anything here throws, the process runs unshimmed.
 * Self-test: OC_BTIME_SHIM_SELFTEST=1 node --require ./openclaw-btime-shim.cjs
 */
"use strict";

const MARK = Symbol.for("openclaw.btimeShim.patched");
let warned = false;

function warn(err) {
  if (warned) return;
  warned = true;
  try {
    process.emitWarning("[btime-shim] disabled: " + ((err && err.message) || err));
  } catch (_) {}
}

// 2020-01-01T00:00:00Z in ns, plus a one-year span, so synthetic values stay in
// a plausible range for anything that formats or sorts by birthtime.
const BASE = 1577836800000000000n;
const SPAN = 31536000000000000n;
const MEMO = new Map();
const MEMO_MAX = 10000;

let hashKey;
try {
  const crypto = require("crypto");
  hashKey = (key) => crypto.createHash("sha256").update(key).digest();
} catch (_) {
  hashKey = (key) => {
    let x = 2166136261 >>> 0;
    for (let i = 0; i < key.length; i++) {
      x ^= key.charCodeAt(i);
      x = Math.imul(x, 16777619) >>> 0;
    }
    return Buffer.from([x >>> 24, (x >>> 16) & 255, (x >>> 8) & 255, x & 255]);
  };
}

function synthNs(dev, ino) {
  const key = dev + ":" + ino;
  const hit = MEMO.get(key);
  if (hit !== undefined) return hit;
  const bytes = hashKey(key);
  let v = 0n;
  for (let i = 0; i < 8 && i < bytes.length; i++) v = (v << 8n) | BigInt(bytes[i]);
  const ns = BASE + (v % SPAN);
  if (MEMO.size >= MEMO_MAX) MEMO.clear();
  MEMO.set(key, ns);
  return ns;
}

function define(obj, key, value) {
  try {
    Object.defineProperty(obj, key, {
      value,
      writable: true,
      enumerable: true,
      configurable: true,
    });
  } catch (_) {
    try {
      obj[key] = value;
    } catch (__) {}
  }
}

function patch(st) {
  try {
    if (!st || typeof st !== "object") return st;
    if (st[MARK]) return st;
    const dev = st.dev;
    const ino = st.ino;
    if (dev === undefined || ino === undefined) return st;
    const ns = synthNs(String(dev), String(ino));
    if (typeof st.birthtimeNs === "bigint") {
      define(st, "birthtimeNs", ns);
      define(st, "birthtimeMs", ns / 1000000n);
    } else {
      const ms = Number(ns / 1000000n);
      define(st, "birthtime", new Date(ms));
      define(st, "birthtimeMs", ms);
    }
    define(st, MARK, true);
  } catch (err) {
    warn(err);
  }
  return st;
}

function wrapSync(fn) {
  const wrapped = function (...args) {
    return patch(fn.apply(this, args));
  };
  wrapped.__ocBtimeWrapped = true;
  return wrapped;
}

function wrapCallback(fn) {
  const wrapped = function (...args) {
    const last = args.length - 1;
    if (last >= 0 && typeof args[last] === "function") {
      const cb = args[last];
      args[last] = function (err, st) {
        return cb.call(this, err, err ? st : patch(st));
      };
    }
    return fn.apply(this, args);
  };
  wrapped.__ocBtimeWrapped = true;
  return wrapped;
}

function wrapPromise(fn) {
  const wrapped = function (...args) {
    const result = fn.apply(this, args);
    return result && typeof result.then === "function" ? result.then((st) => patch(st)) : result;
  };
  wrapped.__ocBtimeWrapped = true;
  return wrapped;
}

function patchInto(target, names, wrap) {
  if (!target) return;
  for (const name of names) {
    try {
      const fn = target[name];
      if (typeof fn !== "function" || fn.__ocBtimeWrapped) continue;
      const wrapped = wrap(fn);
      try {
        target[name] = wrapped;
      } catch (_) {
        Object.defineProperty(target, name, {
          value: wrapped,
          writable: true,
          configurable: true,
        });
      }
    } catch (err) {
      warn(err);
    }
  }
}

function install() {
  const SYNC = ["statSync", "lstatSync", "fstatSync"];
  const CALLBACK = ["stat", "lstat", "fstat"];
  const PROMISE = ["stat", "lstat"];

  let fs;
  try {
    fs = require("fs");
  } catch (err) {
    warn(err);
    return;
  }

  patchInto(fs, SYNC, wrapSync);
  patchInto(fs, CALLBACK, wrapCallback);
  patchInto(fs.promises, PROMISE, wrapPromise);

  // node:fs/promises is its own module object, distinct from fs.promises.
  try {
    patchInto(require("node:fs/promises"), PROMISE, wrapPromise);
  } catch (_) {}

  // FileHandle.stat() bypasses the module functions entirely.
  try {
    for (const handle of [fs.promises && fs.promises.FileHandle, fs.FileHandle]) {
      if (handle && handle.prototype && typeof handle.prototype.stat === "function") {
        const original = handle.prototype.stat;
        if (!original.__ocBtimeWrapped) {
          handle.prototype.stat = function (...args) {
            return wrapPromise(original).apply(this, args);
          };
          handle.prototype.stat.__ocBtimeWrapped = true;
        }
      }
    }
  } catch (_) {}
}

try {
  install();
} catch (err) {
  warn(err);
}

function selftest() {
  const fs = require("fs");
  const dir = process.env.HOME || "/tmp";
  const base = dir + "/.bt-shim-selftest-" + Date.now();
  const other = base + ".other";
  try {
    fs.writeFileSync(base, "a");
    const before = fs.statSync(base, { bigint: true }).birthtimeNs;
    fs.appendFileSync(base, "b");
    const after = fs.statSync(base, { bigint: true }).birthtimeNs;
    fs.writeFileSync(other, "a");
    const otherNs = fs.statSync(other, { bigint: true }).birthtimeNs;

    const moved = before !== after;
    const collided = before === otherNs;
    console.log("[btime-shim] selftest");
    console.log("  birthtime stable across a write?    " + (moved ? "NO (bad)" : "yes"));
    console.log("  distinct files get distinct btime?  " + (collided ? "NO (bad)" : "yes"));
    console.log(
      "  verdict: " +
        (!moved && !collided ? "OK - birthtime now behaves like Linux" : "FAILED")
    );
  } catch (err) {
    console.log("[btime-shim] selftest error: " + err.message);
  } finally {
    for (const f of [base, other]) {
      try {
        fs.unlinkSync(f);
      } catch (_) {}
    }
  }
}

if (process.env.OC_BTIME_SHIM_SELFTEST === "1") selftest();
OCBTEOF

    # Verify by effect, not by grep: the shim has to make birthtime survive a
    # write. A shim that cannot do that is worse than none, so it is removed.
    # -e "" is load-bearing: bare `node` reads its script from stdin, so in an
    # installer it swallows the caller's input — and on a TTY it blocks until
    # EOF, which looks exactly like a hang. The shim's self-test runs at require
    # time, so the eval body can be empty.
    if ! OC_BTIME_SHIM_SELFTEST=1 NODE_OPTIONS="--require $OC_BTIME_SHIM" node -e "" 2>/dev/null | grep -q "verdict: OK"; then
        rm -f "$OC_BTIME_SHIM" 2>/dev/null || true
        warn_msg "birthtime shim failed its self-test and was removed"
        echo -e "   The gateway will still start, but may hit Android birthtime guards."
        echo -e "   Please report it: ${BLUE}${REPORT_URL}${NC}"
        return 0
    fi

    # Use it for the rest of this install too. The migrations and the first
    # start happen below, and those are exactly where the guards fire.
    case "${NODE_OPTIONS:-}" in
        *btime-shim.cjs*) : ;;
        *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--require $OC_BTIME_SHIM" ;;
    esac

    if [[ "$silent" != "silent" ]]; then
        success_msg "birthtime emulation active"
    fi
}

# Thin coordinator: invokes all patch modules.
# apply_patches [silent] [scope]
#
# scope limits a repair to one tool's own files. Without it, repairing OpenClaw
# also rewrote Gemini's projectRegistry.js and Paperclip's sources, and repairing
# Paperclip rewrote OpenClaw's — a repair could touch a tool the user was not
# repairing. Defaults to "all" for an explicit re-apply-everything.
#   all (default) | openclaw | gemini | paperclip
apply_patches() {
    local silent=$1
    local scope="${2:-all}"
    PATCH_STALE=()

    # PM2's pidusage fix lives in pm2's own files, so it is shared machinery
    # rather than a tool's code: apply it for every scope.
    patch_pm2_pidusage "$silent"

    case "$scope" in
        gemini)
            patch_gemini_cli "$silent"
            ;;
        paperclip)
            patch_paperclip "$silent"
            ;;
        openclaw)
            patch_openclaw_btime_shim "$silent"
            patch_koffi "$silent"
            patch_openclaw_tmp "$silent"
            patch_openclaw_registerhooks "$silent"
            patch_openclaw_links "$silent"
            patch_openclaw_sqlite_archive "$silent"
            patch_openclaw_artifact_identity "$silent"
            patch_openclaw_pid_platform "$silent"
            patch_openclaw_workspace_bootstrap "$silent"
            patch_openclaw_sqlite_identity "$silent"
            ;;
        all|*)
            patch_openclaw_btime_shim "$silent"
            patch_koffi "$silent"
            patch_gemini_cli "$silent"
            patch_paperclip "$silent"
            patch_openclaw_tmp "$silent"
            patch_openclaw_registerhooks "$silent"
            patch_openclaw_links "$silent"
            patch_openclaw_sqlite_archive "$silent"
            patch_openclaw_artifact_identity "$silent"
            patch_openclaw_pid_platform "$silent"
            patch_openclaw_workspace_bootstrap "$silent"
            patch_openclaw_sqlite_identity "$silent"
            ;;
    esac

    # Patches that found nothing to edit are the single most misleading failure
    # mode in this script: the repair reports success while an Android fix is
    # simply absent. Always name them, even in silent mode — and say what the
    # user can actually do, because "the toolkit needs updating" is not an action
    # a user can take.
    if [ "${#PATCH_STALE[@]}" -gt 0 ]; then
        echo ""
        warn_msg "${#PATCH_STALE[@]} Android patch(es) did NOT apply: ${PATCH_STALE[*]}"
        echo -e "   Those fixes are inactive on this OpenClaw version. Everything else keeps"
        echo -e "   working, and this is a toolkit-side gap — there is nothing to change here."
        echo -e "   Reporting it is what gets the patch updated for this release:"
        echo -e "   ${BLUE}${REPORT_URL}${NC}"
        echo -e "   Known issues, and the commands that still work: ${BLUE}COMPATIBILITY.md${NC}."
    fi
}

# --- 5. PI CODING AGENT INSTALLATION ---

install_pi() {
    local mode="full"
    if is_installed "@earendil-works/pi-coding-agent" || is_installed "@mariozechner/pi-coding-agent"; then
        local choice
        choice=$(show_whi_menu "Pi Coding Agent is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"   "[R]  Repair / Reinstall (regenerate context)" \
            "UPDATE"   "[U]  Update to Latest (full re-install)" \
            ""         "" \
            "BACK"     "<--  BACK TO UTILITIES MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="full" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Pi Coding Agent" || return 0
    fi

    echo -e "\n${BLUE}$([[ "$mode" == "repair" ]] && echo "Repairing" || echo "Setting up") Pi Coding Agent...${NC}"

    # Handle EEXIST conflicts surgically
    if [ -f "$TERMUX_BIN/pi" ]; then
        status_msg "Handling existing 'pi' binary conflict"
        rm -f "$TERMUX_BIN/pi"
        success_msg
    fi

    PKG_MANAGER=$(select_package_manager "pi-coding-agent")

    if [[ "$mode" == "full" ]]; then
        if [ "$PKG_MANAGER" == "npm" ]; then
            execute "npm uninstall -g @mariozechner/pi-coding-agent 2>/dev/null || true; npm install -g @earendil-works/pi-coding-agent@latest" "Installing Pi Coding Agent via npm"
        else
            execute "pnpm_g remove -g @mariozechner/pi-coding-agent 2>/dev/null || true; pnpm_g add -g @earendil-works/pi-coding-agent@latest --force --ignore-scripts" "Installing Pi Coding Agent via pnpm"
        fi
    fi

    status_msg "Optimizing Pi environment context"
    mkdir -p "$HOME/.pi/agent"
    cat <<EOF > "$HOME/.pi/agent/AGENTS.md"
# Agent Environment: Termux on Android

## Location
- **OS**: Android (Termux terminal emulator)
- **Home**: $HOME
- **Prefix**: $PREFIX
- **Shared storage**: /storage/emulated/0 (Downloads, Documents, etc.)

## Opening URLs
\`\`\`bash
termux-open-url "https://example.com"
\`\`\`
EOF
    success_msg

    if command -v pi >/dev/null 2>&1; then
        echo -e "\n${GREEN}Pi Coding Agent successfully $([[ "$mode" == "repair" ]] && echo "repaired" || echo "installed")!${NC}"
        health_check "Pi Coding Agent" "command -v pi" || true
        echo -e "\n${YELLOW}NEXT STEPS:${NC}"
        echo -e "1. Run interactively: ${BLUE}pi --help${NC}"
    else
        error_msg "Installation finished but 'pi' command not found in PATH."
    fi
    wait_to_continue
}

# --- 6. GEMINI CLI INSTALLATION ---

install_gemini_cli() {
    local mode="full"
    if is_installed "gemini-cli"; then
        local choice
        choice=$(show_whi_menu "Gemini CLI is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"   "[R]  Repair (re-apply Android patches)" \
            "UPDATE"   "[U]  Update to Latest (full re-install)" \
            ""         "" \
            "BACK"     "<--  BACK TO UTILITIES MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="full" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Gemini CLI" || return 0
    fi

    echo -e "\n${BLUE}Installing Gemini CLI...${NC}"
    smart_pkg_install python make clang pkg-config

    PKG_MANAGER=$(select_package_manager "gemini-cli")
    [[ "$PKG_MANAGER" == "back" ]] && return 0

    if [[ "$mode" == "full" ]]; then
        if [ "$PKG_MANAGER" == "npm" ]; then
            execute "npm install -g @google/gemini-cli@latest" "Installing Gemini CLI via npm"
        else
            execute "pnpm_g add -g @google/gemini-cli@latest --force --ignore-scripts" "Installing Gemini CLI via pnpm"
        fi
    fi

# Apply patches to prevent ENOENT errors during registry writes
    local gemini_root_paths; gemini_root_paths="$(get_global_node_path)"
    if command -v gemini >/dev/null 2>&1 || [ -d "$gemini_root_paths" ]; then
        status_msg "Patching Gemini CLI for Android"
        IFS=':' read -ra _gemini_roots <<< "$gemini_root_paths"
        for _groot in "${_gemini_roots[@]}"; do
            [ -d "$_groot" ] || continue
            find -L "$_groot" -maxdepth 6 -type f -name 'projectRegistry.js' -exec sed -i 's|await fs.promises.rename(\([^,]*\), \([^)]*\))|await fs.promises.copyFile(\1, \2); await fs.promises.unlink(\1)|g' {} + 2>/dev/null || true
        done
        success_msg

        echo -e "${GREEN}\nGemini CLI successfully $([[ "$mode" == "repair" ]] && echo "repaired" || echo "installed")!${NC}"
        health_check "Gemini CLI" "command -v gemini" || true
        echo -e "\n${YELLOW}NEXT STEPS:${NC}"
        echo -e "1. Run interactively: ${BLUE}gemini --help${NC}"
    else
        error_msg "Installation finished but 'gemini' command not found in PATH."
    fi
    wait_to_continue
}

# --- n8n NATIVE MODULES -------------------------------------------------------
# Every global install here passes --ignore-scripts (an install hook can fetch
# binaries or compile mid-install — slow, and a prime memory-killer target).
# For n8n that skips sqlite3's own step, `prebuild-install -r napi ||
# node-gyp rebuild`, so the package lands with NO native binding:
#
#   Initial database connection attempt 1 failed: SQLite package has not been
#   found installed. Try to install it: npm install sqlite3 --save
#
# n8n retries that forever and never binds 5678 — while `n8n --version` still
# exits 0, because the launcher short-circuits before it touches the database.
# That is exactly the state v1.17.10 left 8x in with n8n 2.48.7.
#
# isolated-vm is the same story, except n8n 2.x loads it lazily for expressions,
# so a missing binding breaks workflows rather than startup. Both are C/C++
# addons (sqlite3 vendors the amalgamated source) and the toolchain they need —
# python3, make, clang — is already a toolkit dependency.

# n8n_install_root -- where the installed n8n package lives (pnpm or npm layout)
n8n_install_root() {
    local root
    root=$(pnpm_root_g 2>/dev/null || true)
    if [ -n "$root" ] && [ -e "$root/n8n" ]; then
        echo "$root/n8n"
        return 0
    fi
    root=$(npm root -g 2>/dev/null || true)
    if [ -n "$root" ] && [ -e "$root/n8n" ]; then
        echo "$root/n8n"
        return 0
    fi
    return 1
}

# n8n_resolve_module <module> -- the directory n8n actually loads <module> from.
# Resolution starts INSIDE the package: pnpm's isolated layout keeps a package's
# dependencies beside it (.pnpm/<pkg>@<ver>_<hash>/node_modules), never in the
# package's own node_modules — resolving from the symlink's parent misses them.
n8n_resolve_module() {
    local mod="$1" root real
    root=$(n8n_install_root) || return 1
    real=$(readlink -f "$root") || return 1
    ( cd "$real" && node -e 'try{console.log(require.resolve(process.argv[1]+"/package.json").replace(/\/package\.json$/,""))}catch(e){process.exit(1)}' "$mod" ) 2>/dev/null
}

# n8n_module_loads <module> -- can it be require()d exactly as n8n would?
n8n_module_loads() {
    local mod="$1" root real
    root=$(n8n_install_root) || return 1
    real=$(readlink -f "$root") || return 1
    ( cd "$real" && node -e 'require(process.argv[1])' "$mod" ) >/dev/null 2>&1
}

# _n8n_build_native <module> [jobs] -- compile a missing addon in place.
# Two attempts: node-gyp's default (it fetches the matching headers once into
# ~/.cache/node-gyp), then Termux's own header tree. One of the two is what works
# on-device; the second only runs after the first has already failed.
_n8n_build_native() {
    local mod="$1" jobs="${2:-1}" dir
    dir=$(n8n_resolve_module "$mod") || return 1
    if [ ! -d "$dir" ] || [ ! -f "$dir/binding.gyp" ]; then
        warn_msg "$mod has no buildable source at ${dir:-<unresolved>}"
        return 1
    fi
    _survive_low_memory_kill "cd '$dir' && node-gyp rebuild -j $jobs" \
        "Building $mod from source (native addon — takes a few minutes)" && return 0
    _survive_low_memory_kill "cd '$dir' && node-gyp rebuild -j $jobs --nodedir='$PREFIX'" \
        "Rebuilding $mod against the Termux headers" && return 0
    return 1
}

# n8n_ensure_native_modules -- make sure n8n can open its database at all.
# sqlite3 is fatal (nothing starts without it). isolated-vm only disables
# expressions, so its failure is reported and the user keeps a usable n8n.
n8n_ensure_native_modules() {
    n8n_install_root >/dev/null || return 0     # not installed (e.g. bare repair)

    if ! command -v node-gyp >/dev/null 2>&1; then
        error_msg "node-gyp is missing — n8n's native modules cannot be built"
        echo -e "   ${BLUE}pkg install nodejs-lts python make clang${NC} then re-run this option."
        return 1
    fi

    if n8n_module_loads sqlite3; then
        status_msg "n8n SQLite binding"
        success_msg
    else
        echo -e "${YELLOW}n8n's SQLite binding is missing:${NC} install scripts are skipped"
        echo -e "  globally, so its database driver was never compiled. Building it now."
        if ! _n8n_build_native sqlite3 || ! n8n_module_loads sqlite3; then
            error_msg "Could not build n8n's SQLite binding — n8n cannot start without it."
            echo -e "   Build it by hand, then re-run this option:"
            echo -e "   ${BLUE}cd $(n8n_resolve_module sqlite3 2>/dev/null) && node-gyp rebuild${NC}"
            return 1
        fi
        success_msg "SQLite binding built"
    fi

    if n8n_module_loads isolated-vm; then
        status_msg "n8n expression sandbox (isolated-vm)"
        success_msg
    else
        echo -e "${YELLOW}n8n's expression sandbox (isolated-vm) is unbuilt too.${NC}"
        echo -e "  It is C++ and can take several minutes on a phone."
        if _n8n_build_native isolated-vm && n8n_module_loads isolated-vm; then
            success_msg "isolated-vm built"
        else
            warn_msg "isolated-vm did not build — n8n will start, but expressions/code nodes may fail"
            echo -e "   Retry later with: ${BLUE}cd $(n8n_resolve_module isolated-vm 2>/dev/null) && node-gyp rebuild --release${NC}"
        fi
    fi
    return 0
}

# --- n8n LAN HTTPS (automatic) ------------------------------------------------
# The toolkit used to ship n8n on 0.0.0.0:5678 with N8N_SECURE_COOKIE=false, which
# is the only way plain HTTP works from another device. That is also an
# unauthenticated command-execution surface until the owner account exists.
#
# The default is now:
#   n8n  -> 127.0.0.1:5678 (never on the LAN)
#   nginx -> 0.0.0.0:8443 TLS -> 127.0.0.1:5678
#   during owner setup, nginx requires a one-time Basic Auth password
#   after the owner exists, the password gate is removed automatically
#
# Everything is generated: LAN IP, CA, server cert, n8n.env, nginx.conf, PM2
# entries. The user only creates the owner account from any device on the Wi-Fi.
#
# In plain English:
#   1. n8n stays private on the phone (127.0.0.1:5678).
#   2. The toolkit puts a small HTTPS front door on the Wi-Fi at :8443.
#   3. On first use, open that address from any device, accept the certificate,
#      type the one-time setup password, and create the owner login.
#   4. After that the setup password disappears; the owner login is the only way in.

_n8n_lan_ip() {
    local ip
    ip=$(ip -4 addr show wlan0 2>/dev/null \
        | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
    [ -n "$ip" ] || ip=$(ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if ($i=="src"){print $(i+1); exit}}')
    printf '%s' "$ip"
}

_n8n_http_code() {
    curl -k -s -o /dev/null -w '%{http_code}' -m 3 "$1" 2>/dev/null || true
}

_n8n_wait_http() {
    local url="$1" want="$2" deadline=$((SECONDS + 240)) code
    while [ $SECONDS -lt $deadline ]; do
        code=$(_n8n_http_code "$url")
        [ "$code" = "$want" ] && return 0
        sleep 1
    done
    return 1
}

_n8n_settings_ready() {
    # During migrations n8n answers 200 with the plain text
    # "n8n is starting up. Please wait", so HTTP status alone is not readiness.
    curl -fsS http://127.0.0.1:5678/rest/settings 2>/dev/null \
        | jq -e '.data.userManagement.showSetupOnFirstLoad != null' >/dev/null 2>&1
}

_n8n_wait_settings() {
    local deadline=$((SECONDS + 900))
    while [ $SECONDS -lt $deadline ]; do
        _n8n_settings_ready && return 0
        sleep 2
    done
    return 1
}

_n8n_owner_exists() {
    _n8n_settings_ready || return 1
    curl -fsS http://127.0.0.1:5678/rest/settings 2>/dev/null \
        | jq -e '.data.userManagement.showSetupOnFirstLoad == false' >/dev/null 2>&1
}

_n8n_wait_for_owner() {
    local deadline=$((SECONDS + ${1:-3600}))
    while [ $SECONDS -lt $deadline ]; do
        _n8n_owner_exists && return 0
        sleep 3
    done
    return 1
}

_n8n_ensure_ca() {
    local dir="$1"
    mkdir -p "$dir"; chmod 700 "$dir"
    [ -f "$dir/ca.crt" ] && [ -f "$dir/ca.key" ] && return 0
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
        -keyout "$dir/ca.key" -out "$dir/ca.crt" \
        -subj "/CN=droid-ai-toolkit n8n CA" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1 || return 1
    chmod 600 "$dir/ca.key"
    chmod 644 "$dir/ca.crt"
}

# Reuses the cert only while it is valid and still covers the current Wi-Fi IP.
# A network change therefore self-heals on the next install/repair.
_n8n_ensure_cert() {
    local ip="$1" dir="$HOME/n8n_server/certs"
    local cert="$dir/n8n.crt" key="$dir/n8n.key"
    mkdir -p "$dir"; chmod 700 "$dir"

    if [ ! -f "$dir/ca.crt" ] || [ ! -f "$dir/ca.key" ]; then
        rm -f "$cert" "$key"
        _n8n_ensure_ca "$dir" || return 1
    fi

    if [ -f "$cert" ] && [ -f "$key" ] \
       && openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null 2>&1 \
       && openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null \
          | grep -q "IP Address:$ip"; then
        return 0
    fi

    openssl req -newkey rsa:2048 -sha256 -nodes \
        -keyout "$key" -out "$dir/n8n.csr" -subj "/CN=$ip" >/dev/null 2>&1 || return 1

    cat > "$dir/san.cnf" <<EOF
subjectAltName=IP:$ip,IP:127.0.0.1,DNS:n8n.local,DNS:localhost
extendedKeyUsage=serverAuth
EOF

    openssl x509 -req -in "$dir/n8n.csr" -CA "$dir/ca.crt" -CAkey "$dir/ca.key" \
        -CAcreateserial -out "$cert" -days 825 -sha256 \
        -extfile "$dir/san.cnf" >/dev/null 2>&1 || return 1

    rm -f "$dir/n8n.csr" "$dir/san.cnf"
    chmod 600 "$key"; chmod 644 "$cert"
}

_n8n_token() {
    local env="$1" token=""
    [ -f "$env" ] && token=$(sed -n \
        's/^N8N_RUNNERS_AUTH_TOKEN="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$env" 2>/dev/null | head -1)
    if [ -z "$token" ]; then
        if command -v openssl >/dev/null 2>&1; then
            token=$(openssl rand -hex 32 2>/dev/null || true)
        fi
        [ -n "$token" ] || token=$(od -An -tx1 -N32 /dev/urandom 2>/dev/null | tr -d ' \n')
    fi
    case "$token" in
        ""|*[!0-9a-f]*) return 1 ;;
    esac
    [ ${#token} -ge 32 ] || return 1
    printf '%s' "$token"
}

# One config for both phases. n8n listens HTTP on loopback; nginx terminates TLS.
# N8N_PROTOCOL=https only changes generated URLs and the Secure cookie flag;
# n8n starts a TLS listener only when N8N_SSL_CERT/N8N_SSL_KEY are also set.
_n8n_write_env() {
    local ip="$1" token="$2" env="$HOME/n8n_server/config/n8n.env"
    local limit="${SAFE_LIMIT:-$(get_mem_limit)}"
    mkdir -p "$HOME/n8n_server/config"

    umask 077
    cat > "$env" <<EOF
N8N_RUNNERS_MODE=internal
N8N_RUNNERS_AUTH_TOKEN="$token"
N8N_RUNNERS_BROKER_LISTEN_ADDRESS=127.0.0.1
N8N_PYTHON_BINARY=$PREFIX/bin/python3
N8N_NATIVE_PYTHON_RUNNER=false
NODE_OPTIONS="--max-old-space-size=$limit"
N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true
N8N_DIAGNOSTICS_ENABLED=false
N8N_BLOCK_FILE_ACCESS_TO_N8N_FILES=true

N8N_LISTEN_ADDRESS=127.0.0.1
N8N_PORT=5678
N8N_PROTOCOL=https
N8N_HOST=$ip
N8N_EDITOR_BASE_URL=https://$ip:8443
N8N_WEBHOOK_URL=https://$ip:8443
N8N_SECURE_COOKIE=true
N8N_PROXY_HOPS=1
EOF
    chmod 600 "$env"
    umask 022
}

_n8n_nginx_conf() {
    local ip="$1" auth="$2" base="$HOME/n8n_server"
    local conf="$base/config/nginx.conf" certs="$base/certs"
    local auth_block="" auth_header=""

    mkdir -p "$base/config" "$base/nginx-tmp/client" "$base/nginx-tmp/proxy" \
             "$base/nginx-tmp/fastcgi" "$base/nginx-tmp/uwsgi" "$base/nginx-tmp/scgi"

    if [ "$auth" -eq 1 ]; then
        auth_block=$(cat <<EOF
        auth_basic "n8n setup";
        auth_basic_user_file $base/config/setup.htpasswd;
EOF
)
        auth_header='            proxy_set_header Authorization "";'
    fi

    cat > "$conf" <<EOF
worker_processes 1;
pid $base/nginx.pid;
error_log $base/nginx-error.log;
events { worker_connections 256; }
http {
    client_body_temp_path $base/nginx-tmp/client;
    proxy_temp_path $base/nginx-tmp/proxy;
    fastcgi_temp_path $base/nginx-tmp/fastcgi;
    uwsgi_temp_path $base/nginx-tmp/uwsgi;
    scgi_temp_path $base/nginx-tmp/scgi;
    access_log off;
    server {
        listen 8443 ssl;
        server_name _;
        ssl_certificate $certs/n8n.crt;
        ssl_certificate_key $certs/n8n.key;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_session_cache shared:SSL:10m;
$auth_block
        location / {
            proxy_pass http://127.0.0.1:5678;
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_set_header Host \$host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
$auth_header
            proxy_read_timeout 3600s;
            client_max_body_size 100m;
        }
    }
}
EOF
    chmod 600 "$conf"
}

_n8n_setup_password() {
    local dir="$HOME/n8n_server/config" pass hash
    command -v openssl >/dev/null 2>&1 || return 1
    pass=$(openssl rand -hex 12 2>/dev/null) || return 1
    hash=$(openssl passwd -apr1 "$pass" 2>/dev/null) || return 1
    printf 'setup:%s\n' "$hash" > "$dir/setup.htpasswd" || return 1
    printf '%s\n' "$pass" > "$dir/setup-password.txt" || return 1
    chmod 600 "$dir/setup.htpasswd" "$dir/setup-password.txt"
    printf '%s' "$pass"
}

# PM2 snapshots the shell environment at create time. Source only the new env:
# a previous failed attempt (or an old n8n.env) must not leak N8N_* values into
# the new process, or PM2 ends up with a mix such as PROTOCOL=http plus
# EDITOR_BASE_URL=https.
_n8n_clear_env() {
    local v
    for v in $(compgen -v 2>/dev/null | grep '^N8N_' || true); do
        # Toolkit globals share the prefix; never unset them.
        case "$v" in
            N8N_SERVICE_DIR|N8N_CLI_MIGRATE) continue ;;
        esac
        unset "$v"
    done
}

# The Termux nginx package installs its own runit service. This toolkit manages
# nginx through PM2 on 8443; the package service must not race it.
_n8n_disable_pkg_nginx() {
    [ -d "$PREFIX/var/service/nginx" ] || return 0
    command -v sv >/dev/null 2>&1 && sv down "$PREFIX/var/service/nginx" >/dev/null 2>&1 || true
    touch "$PREFIX/var/service/nginx/down" 2>/dev/null || true
}

# Keep the legacy watchdog in sync with the proxy layout. It is only useful for
# users running n8n without PM2, but it must not restart a bare 0.0.0.0 listener.
_n8n_write_monitor() {
    local script="$HOME/n8n_server/scripts/n8n-monitor.sh"
    mkdir -p "$HOME/n8n_server/scripts"
    cat <<'EOF' > "$script"
#!/bin/bash
N8N_SESSION="n8n_server"
TUNNEL_SESSION="n8n_tunnel"
PROXY_SESSION="n8n_proxy"
ENV_FILE=~/n8n_server/config/n8n.env
NGINX_CONF=~/n8n_server/config/nginx.conf
LOG_FILE=~/n8n_monitor.log

N8N_START="set -a; source $ENV_FILE; set +a; n8n start"

if [ -f "$NGINX_CONF" ] && ! pgrep -f "nginx.*n8n_server/config/nginx.conf" >/dev/null; then
    echo "[$(date)] [PROXY] nginx not found. Restarting..." >> "$LOG_FILE"
    tmux kill-session -t "$PROXY_SESSION" 2>/dev/null
    tmux new-session -d -s "$PROXY_SESSION" "nginx -c $NGINX_CONF -g 'daemon off;'"
fi

if ! pgrep -f "n8n start" > /dev/null; then
    echo "[$(date)]  n8n not found. Restarting..." >> "$LOG_FILE"
    tmux kill-session -t "$N8N_SESSION" 2>/dev/null
    tmux new-session -d -s "$N8N_SESSION" "$N8N_START"
fi

if [ -f ~/n8n_server/config/tunnel.conf ]; then
    source ~/n8n_server/config/tunnel.conf
    if ! pgrep -f "autossh.*-R 5678:localhost:5678" > /dev/null; then
        echo "[$(date)] [TUNNEL] Tunnel not found. Re-establishing..." >> "$LOG_FILE"
        tmux kill-session -t "$TUNNEL_SESSION" 2>/dev/null
        tmux new-session -d -s "$TUNNEL_SESSION" "$TUNNEL_CMD"
    fi
fi
EOF
    chmod +x "$script"
}

_n8n_pm2_start() {
    local bin
    bin=$(_pm2_resolve_bin n8n 2>/dev/null || true)
    [ -n "$bin" ] || bin=$(command -v n8n 2>/dev/null || true)
    [ -n "$bin" ] || { error_msg "n8n binary not found"; return 1; }

    pm2 delete n8n >/dev/null 2>&1 || true
    _n8n_clear_env
    set -a
    # shellcheck disable=SC1090
    . "$HOME/n8n_server/config/n8n.env"
    set +a

    status_msg "Starting n8n on 127.0.0.1:5678"
    if pm2 start "$bin" --name n8n --interpreter none --update-env >>"$LOG_FILE" 2>&1; then
        success_msg
        pm2 save >>"$LOG_FILE" 2>&1 || true
        return 0
    fi
    error_msg "pm2 could not start n8n"
    tail -n 15 "$LOG_FILE" 2>/dev/null || true
    return 1
}

_n8n_pm2_start_proxy() {
    local bin conf
    bin=$(command -v nginx 2>/dev/null || true)
    conf="$HOME/n8n_server/config/nginx.conf"
    [ -n "$bin" ] && [ -f "$conf" ] || return 1

    pm2 delete n8n-proxy >/dev/null 2>&1 || true
    pkill -f "nginx.*n8n_server/config/nginx.conf" 2>/dev/null || true
    # nginx does not need the n8n runner token; keep it out of the proxy's PM2 env.
    _n8n_clear_env

    status_msg "Starting n8n TLS proxy on 0.0.0.0:8443"
    if pm2 start "$bin" --name n8n-proxy --interpreter none -- \
            -c "$conf" -g "daemon off;" >>"$LOG_FILE" 2>&1; then
        success_msg
        pm2 save >>"$LOG_FILE" 2>&1 || true
        return 0
    fi
    error_msg "pm2 could not start nginx"
    tail -n 20 "$LOG_FILE" 2>/dev/null || true
    return 1
}

_n8n_rollback() {
    local env="$HOME/n8n_server/config/n8n.env" backup="$1" bin
    pm2 delete n8n-proxy >/dev/null 2>&1 || true
    pm2 delete n8n >/dev/null 2>&1 || true
    if [ -n "$backup" ] && [ -f "$backup" ]; then
        cp -p "$backup" "$env"
        _n8n_clear_env
        set -a
        # shellcheck disable=SC1090
        . "$env"
        set +a
        bin=$(_pm2_resolve_bin n8n 2>/dev/null || true)
        [ -n "$bin" ] && pm2 start "$bin" --name n8n --interpreter none --update-env \
            >/dev/null 2>&1 || true
        pm2 save >/dev/null 2>&1 || true
    fi
}

# Apply the LAN HTTPS layout. wait_owner=1 blocks until the owner account exists
# (install flow); wait_owner=0 is for repair/migration, where the password gate
# is left in place if the owner has not been created yet.
_n8n_apply_lan_https() {
    local wait_owner="${1:-0}" ip env token backup pass
    env="$HOME/n8n_server/config/n8n.env"

    if ! command -v nginx >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
        status_msg "Installing n8n TLS proxy dependencies"
        smart_pkg_install nginx openssl-tool || {
            error_msg "Could not install nginx/openssl-tool"
            return 1
        }
    fi
    command -v nginx >/dev/null 2>&1 || { error_msg "nginx is not installed"; return 1; }
    command -v openssl >/dev/null 2>&1 || { error_msg "openssl is not installed"; return 1; }
    _n8n_disable_pkg_nginx

    ip=$(_n8n_lan_ip)
    if [ -z "$ip" ]; then
        error_msg "No Wi-Fi IP detected — connect to Wi-Fi and re-run"
        return 1
    fi

    echo -e "\n${YELLOW} How n8n access will work:${NC}"
    echo -e "  1. n8n stays private on this phone (127.0.0.1:5678)."
    echo -e "  2. The toolkit adds an HTTPS front door for your Wi-Fi at ${BLUE}https://$ip:8443${NC}."
    echo -e "  3. If no owner account exists yet, it prints a one-time setup password."
    echo -e "     Open that address from any device, accept the certificate, and create the owner."

    mkdir -p "$HOME/n8n_server/config" "$HOME/n8n_server/scripts"
    backup=""
    if [ -f "$env" ]; then
        backup="$env.pre-lan-https.$(date +%Y%m%d-%H%M%S)"
        cp -p "$env" "$backup" 2>/dev/null || backup=""
    fi

    token=$(_n8n_token "$env") || {
        error_msg "Could not read or generate N8N_RUNNERS_AUTH_TOKEN"
        return 1
    }

    _n8n_ensure_cert "$ip" || { error_msg "Could not generate the TLS certificate"; return 1; }

    pm2 delete n8n-proxy >/dev/null 2>&1 || true
    pm2 delete n8n >/dev/null 2>&1 || true

    if ! _n8n_write_env "$ip" "$token"; then
        error_msg "Could not write n8n.env"
        _n8n_rollback "$backup"
        return 1
    fi
    _n8n_write_monitor

    if ! _n8n_pm2_start; then
        _n8n_rollback "$backup"
        return 1
    fi
    if ! _n8n_wait_settings; then
        error_msg "n8n did not finish starting on 127.0.0.1:5678"
        _n8n_rollback "$backup"
        return 1
    fi

    if _n8n_owner_exists; then
        _n8n_nginx_conf "$ip" 0
        if ! _n8n_pm2_start_proxy \
           || ! _n8n_wait_http "https://127.0.0.1:8443/rest/settings" 200; then
            error_msg "The TLS proxy did not answer on 8443"
            _n8n_rollback "$backup"
            return 1
        fi
        rm -f "$HOME/n8n_server/config/setup.htpasswd" \
              "$HOME/n8n_server/config/setup-password.txt"
        _n8n_access_hint "$ip"
        return 0
    fi

    # No owner yet: expose only the password-gated setup page.
    pass=$(_n8n_setup_password) || {
        error_msg "Could not generate the setup password"
        _n8n_rollback "$backup"
        return 1
    }
    _n8n_nginx_conf "$ip" 1
    if ! _n8n_pm2_start_proxy \
       || ! _n8n_wait_http "https://127.0.0.1:8443/rest/settings" 401; then
        error_msg "The setup proxy did not answer on 8443"
        _n8n_rollback "$backup"
        return 1
    fi

    echo -e "\n${GREEN}n8n setup is ready from any device on the same Wi-Fi:${NC} https://$ip:8443"
    echo -e "${YELLOW}Setup password:${NC} $pass"
    echo -e "Accept the self-signed certificate once, then create the owner account."

    if [ "$wait_owner" -eq 1 ]; then
        status_msg "Waiting for the owner account (create it at https://$ip:8443)"
        if _n8n_wait_for_owner; then
            _n8n_nginx_conf "$ip" 0
            if ! _n8n_pm2_start_proxy \
               || ! _n8n_wait_http "https://127.0.0.1:8443/rest/settings" 200; then
                warn_msg "Owner created, but the proxy did not reload cleanly"
                return 1
            fi
            rm -f "$HOME/n8n_server/config/setup.htpasswd" \
                  "$HOME/n8n_server/config/setup-password.txt"
            success_msg "Owner created — setup password removed"
            _n8n_access_hint "$ip"
            return 0
        fi
        warn_msg "Owner not created yet — the setup password gate remains active"
        _n8n_access_hint "$ip"
        return 1
    fi

    _n8n_access_hint "$ip"
    return 0
}

# _n8n_access_hint -- tell the user where the editor actually is.
_n8n_access_hint() {
    local ip="${1:-$(_n8n_lan_ip)}"
    echo -e "\n${YELLOW}  OPEN THE n8n EDITOR:${NC}"
    if [ -n "$ip" ]; then
        echo -e "  - same Wi-Fi:     ${BLUE}https://$ip:8443${NC}"
        echo -e "  Open this from any device on the same Wi-Fi (laptop, tablet, phone)."
        if [ -f "$HOME/n8n_server/config/setup-password.txt" ]; then
            echo -e "  First visit: accept the certificate, enter the setup password below,"
            echo -e "  then create the owner account. The password is removed automatically."
        else
            echo -e "  First visit: accept the certificate warning, then log in with the owner account."
        fi
        echo -e "  Remove the warning by installing ${BLUE}$HOME/n8n_server/certs/ca.crt${NC} on the client."
        echo -e "  If the phone's Wi-Fi address changes, re-run WORKFLOWS -> n8n -> Repair."
    else
        echo -e "  No Wi-Fi IP detected. n8n is loopback-only (127.0.0.1:5678)."
    fi
    if [ -f "$HOME/n8n_server/config/setup-password.txt" ]; then
        echo -e "  ${YELLOW}Setup password:${NC} $(cat "$HOME/n8n_server/config/setup-password.txt")"
    fi
    echo -e "  The GCP bridge still tunnels 5678; put TLS and auth on the VM side."
}

# --- 7. N8N INSTALLATION ---

install_n8n() {
    local mode="full"
    if is_installed "n8n"; then
        local choice
        choice=$(show_whi_menu "n8n is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"   "[R]  Repair Config/Watchdog (Fast)" \
            "UPDATE"   "[U]  Update to Latest (Full re-install)" \
            ""         "" \
            "BACK"     "<--  BACK TO WORKFLOWS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="full" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install n8n Server" || return 0
    fi

    begin_install
    echo -e "\n${BLUE} $([[ "$mode" == "repair" ]] && echo "Repairing" || echo "Setting up") n8n Android Infrastructure...${NC}"
    prepare_for_install "n8n" "openclaw"

    if [[ "$mode" == "full" ]]; then
        smart_pkg_install nodejs-lts python autossh tmux cronie nginx openssl-tool

    ensure_nodejs_links
    fi

    PKG_MANAGER=$(select_package_manager "n8n")
    [[ "$PKG_MANAGER" == "back" ]] && return 0

    if [[ "$mode" == "full" ]]; then
        local n8n_root=""
        if [ "$PKG_MANAGER" == "pnpm" ]; then
            n8n_root="$(pnpm_root_g)/n8n"
        else
            n8n_root="$(npm root -g 2>/dev/null)/n8n"
        fi
        
        echo -e "${YELLOW}Replacing the n8n installation:${NC}"
        echo -e "  - the installed package is deleted first, then downloaded again"
        echo -e "  - your workflows, credentials and settings in ~/.n8n are NOT touched"
        status_msg "Preparing clean slate"
        rm -rf "$n8n_root"
        success_msg

        if [ "$PKG_MANAGER" == "npm" ]; then
            execute "npm install -g n8n@latest" "Installing n8n globally via npm" || {
                error_msg "n8n was NOT installed — the download failed (see above)."
                echo -e "   Your workflows and credentials in ${BLUE}~/.n8n${NC} are untouched. Re-run the install."
                wait_to_continue
                return 1
            }
        else
            execute "pnpm_g add -g n8n@latest --force --ignore-scripts" "Installing n8n globally via pnpm" || {
                error_msg "n8n was NOT installed — the pnpm step failed (see above)."
                echo -e "   Your workflows and credentials in ${BLUE}~/.n8n${NC} are untouched. Re-run the install."
                wait_to_continue
                return 1
            }
        fi
    fi

    # `--ignore-scripts` above means the database driver was never built (see the
    # header note). Both modes run this: a repair on a half-installed n8n is
    # exactly the case that needs it.
    n8n_ensure_native_modules || { wait_to_continue; return 1; }

    TOTAL_RAM=$(free -m | awk '/^Mem:/{print $2}')
    SAFE_LIMIT=$(get_mem_limit)
    
    echo -e "\n${YELLOW} MEMORY ALLOCATION:${NC}"
    echo -e "Detected Total RAM: ${BLUE}${TOTAL_RAM}MB${NC}"
    echo -e "Applying Safe Limit: ${GREEN}${SAFE_LIMIT}MB${NC}"
    
    status_msg "Creating directories"
    mkdir -p "$HOME/n8n_server/config" "$HOME/n8n_server/scripts" "$HOME/n8n_server/python" "$HOME/.termux/boot"
    success_msg

    if [[ "$mode" == "full" ]] || [ ! -f "$HOME/n8n_server/scripts/n8n-monitor.sh" ]; then
        status_msg "Creating monitoring script"
        cat <<'EOF' > "$HOME/n8n_server/scripts/n8n-monitor.sh"
#!/bin/bash
N8N_SESSION="n8n_server"
TUNNEL_SESSION="n8n_tunnel"
PROXY_SESSION="n8n_proxy"
ENV_FILE=~/n8n_server/config/n8n.env
NGINX_CONF=~/n8n_server/config/nginx.conf
LOG_FILE=~/n8n_monitor.log

N8N_START="set -a; source $ENV_FILE; set +a; n8n start"

if [ -f "$NGINX_CONF" ] && ! pgrep -f "nginx.*n8n_server/config/nginx.conf" >/dev/null; then
    echo "[$(date)] [PROXY] nginx not found. Restarting..." >> "$LOG_FILE"
    tmux kill-session -t "$PROXY_SESSION" 2>/dev/null
    tmux new-session -d -s "$PROXY_SESSION" "nginx -c $NGINX_CONF -g 'daemon off;'"
fi

if ! pgrep -f "n8n start" > /dev/null; then
    echo "[$(date)]  n8n not found. Restarting..." >> "$LOG_FILE"
    tmux kill-session -t "$N8N_SESSION" 2>/dev/null
    tmux new-session -d -s "$N8N_SESSION" "$N8N_START"
fi

if [ -f ~/n8n_server/config/tunnel.conf ]; then
    source ~/n8n_server/config/tunnel.conf
    if ! pgrep -f "autossh.*-R 5678:localhost:5678" > /dev/null; then
        echo "[$(date)] [TUNNEL] Tunnel not found. Re-establishing..." >> "$LOG_FILE"
        tmux kill-session -t "$TUNNEL_SESSION" 2>/dev/null
        tmux new-session -d -s "$TUNNEL_SESSION" "$TUNNEL_CMD"
    fi
fi
EOF
        chmod +x "$HOME/n8n_server/scripts/n8n-monitor.sh"
        success_msg
    fi

    status_msg "Configuring n8n LAN HTTPS"
    if ! _n8n_apply_lan_https 1; then
        error_msg "n8n LAN HTTPS setup did not complete"
        echo -e "   n8n may still be loopback-only. Check ${BLUE}$LOG_FILE${NC}, then re-run Repair."
        wait_to_continue
        return 1
    fi
    success_msg

    # Two independent proofs, because either one alone has lied on this device:
    # `command -v n8n` passes while the package is deleted (the pnpm shim
    # survives), and `n8n --version` passes while the database driver is missing
    # (the launcher exits before it opens the DB — the v1.17.10 state on 8x).
    if health_check "n8n" "n8n --version" && n8n_module_loads sqlite3 \
       && [ "$(_n8n_http_code "https://127.0.0.1:8443/rest/settings")" = "200" ]; then
        echo -e "\n${GREEN} n8n successfully $([[ "$mode" == "repair" ]] && echo "repaired" || echo "installed")!${NC}"
    else
        error_msg "n8n did not run after installing — the package is incomplete."
        echo -e "   Re-run this option, or check ${BLUE}$LOG_FILE${NC} for the failing step."
        wait_to_continue
        return 1
    fi
    echo -e "\n${YELLOW}  NEXT STEPS:${NC}"
    echo -e "1. n8n is running in PM2 as ${BLUE}n8n${NC} and ${BLUE}n8n-proxy${NC}; pm2 save is already done."
    echo -e "2. Open the HTTPS URL above from any device on the same Wi-Fi."
    echo -e "   Accept the self-signed certificate once, or install ca.crt to remove the warning."
    wait_to_continue
}

# --- 7.1. GCP BRIDGE SETUP ---

setup_n8n_gcp() {
    confirm_action "Configure GCP Bridge" || return 0
    echo -e "\n${BLUE}[GCP] GCP BRIDGE (SSH TUNNEL) CONFIGURATION${NC}"

    local valid_ip=0
    while [ $valid_ip -eq 0 ]; do
        read -p "Enter your GCP VM IP (e.g., 35.192.123.45): " GCP_IP
        if [[ "$GCP_IP" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
            local oct1 oct2 oct3 oct4
            IFS='.' read -r oct1 oct2 oct3 oct4 <<< "$GCP_IP"
            # Strip leading zeros to prevent octal interpretation in bash
            oct1=${oct1#0}; oct2=${oct2#0}; oct3=${oct3#0}; oct4=${oct4#0}
            # Use pattern matching to avoid octal issues
            if [[ "$oct1" =~ ^[0-9]+$ ]] && [[ "$oct2" =~ ^[0-9]+$ ]] && [[ "$oct3" =~ ^[0-9]+$ ]] && [[ "$oct4" =~ ^[0-9]+$ ]]; then
                if [ "$oct1" -le 255 ] && [ "$oct2" -le 255 ] && [ "$oct3" -le 255 ] && [ "$oct4" -le 255 ]; then
                    valid_ip=1
                else
                    error_msg "Invalid IP address octets"
                fi
            else
                error_msg "Invalid IP address octets"
            fi
        else
            error_msg "Invalid IP format (use x.x.x.x)"
        fi
    done

    local valid_user=0
    while [ $valid_user -eq 0 ]; do
        read -p "Enter your GCP VM Username (e.g., n8n_admin): " GCP_USER
        if [[ "$GCP_USER" =~ ^[a-zA-Z][a-zA-Z0-9_-]*$ ]]; then
            valid_user=1
        else
            error_msg "Invalid username (alphanumeric, dash, underscore only)"
        fi
    done

    status_msg "Creating tunnel configuration"
    cat <<EOF > "$HOME/n8n_server/config/tunnel.conf"
TUNNEL_CMD="autossh -M 0 -o 'ServerAliveInterval 30' -o 'ServerAliveCountMax 3' -o 'StrictHostKeyChecking=no' -i ~/.ssh/gcp_vm -N -R 5678:localhost:5678 ${GCP_USER}@${GCP_IP}"
EOF
    success_msg
    
    echo -e "\n${GREEN}GCP Bridge configured!${NC}"
    echo -e "Ensure your GCP VM firewall allows port 5678 and that you have SSH keys set up."
    echo -e "Test: ${YELLOW}~/n8n_server/scripts/n8n-monitor.sh${NC}"
    wait_to_continue
}

# --- 8. OLLAMA INSTALLATION ---

install_ollama() {
    local mode="install"
    if is_installed "ollama"; then
        local choice
        choice=$(show_whi_menu "Ollama is already installed  |  Use ↑/↓ and Enter" \
            "REINSTALL" "[R]  Reinstall (reset package)" \
            "UPDATE"    "[U]  Update (refresh package list)" \
            ""          "" \
            "BACK"      "<--  BACK TO UTILITIES MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REINSTALL) mode="reinstall" ;;
            UPDATE) mode="update" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Ollama" || return 0
    fi

    echo -e "\n${BLUE}${mode^}ing Ollama...${NC}"
    
    smart_pkg_install ollama

    if command -v ollama >/dev/null 2>&1; then
        echo -e "\n${GREEN}Ollama successfully installed!${NC}"
        health_check "Ollama" "command -v ollama" || true
        echo -e "\n${YELLOW}NEXT STEPS:${NC}"
        echo -e "1. Start server: ${BLUE}ollama serve${NC}"
        echo -e "   Or start background service via ${BLUE}SERVICES${NC} -> ${BLUE}PM2${NC} menu."
        echo -e "2. Pull a model: ${BLUE}ollama pull llama3${NC}"
        echo -e "3. Run a model:  ${BLUE}ollama run llama3${NC}"
    else
        error_msg "Ollama installation failed."
    fi
    wait_to_continue
}

# Architecture guard for armv8l/armv7l (shared by Hermes and Nanobot)
_guard_armv8l() {
    local arch; arch="$(uname -m)"
    if [ "$arch" = "armv8l" ] || [ "$arch" = "armv7l" ]; then
        echo -e "\n${YELLOW}ℹ️  $1 is not supported on ${arch}.${NC}"
        echo -e "   Reason: jiter requires Rust compilation via maturin, which${NC}"
        echo -e "   does not support the ${arch} architecture.${NC}"
        echo -e "   Workaround: Run on a device with aarch64 or x86_64.${NC}"
        wait_to_continue
        return 1
    fi
    return 0
}

# Detect Hermes installation state: returns yes, partial, or no
_detect_hermes_state() {
    local hcmd=""
    hcmd=$(type -P hermes 2>/dev/null || true)
    if [ -n "$hcmd" ] || [ -f "$HOME/.hermes/bin/hermes" ]; then
        # A `pkg upgrade` can leave the venv interpreter pointing at a new
        # Python major version while its site-packages stay behind; Hermes then
        # crash-loops on "No module named yaml" even though the launcher exists.
        # Report that as broken so the menu offers [F] Fix instead of [U] Update.
        # Only downgrade when a venv actually exists — an install without one
        # (pip-installed elsewhere) cannot be judged by this test.
        if [ ! -f "$HOME/.hermes/hermes-agent/venv/pyvenv.cfg" ] || _hermes_venv_resolves; then
            # The launcher existing proves nothing: a checkout left with merge
            # conflict markers (an interrupted merge / conflicted stash pop) has
            # a launcher that dies on import, and that state must offer [F] Fix.
            if _hermes_checkout_broken; then
                echo "partial"
            else
                echo "yes"
            fi
        else
            echo "partial"
        fi
    elif grep -q 'hermes' "$HOME/.bashrc" 2>/dev/null || [ -d "$HOME/.hermes" ]; then
        echo "partial"
    else
        echo "no"
    fi
}

# Export Rust/Cargo environment for low-RAM Termux builds
_setup_rust_env() {
    export CARGO_BUILD_JOBS=1
    export CARGO_NET_GIT_FETCH_WITH_CLI=true
    export RUSTFLAGS="-C opt-level=2"
    local android_api_level=$(getprop ro.build.version.sdk 2>/dev/null || echo "34")
    export ANDROID_API_LEVEL=${android_api_level}
    export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=clang
    echo "$android_api_level"  # Return for caller reuse
}

# Run the official Termux extra install to pull in all tested Android deps.
# The upstream installer's pip step often silently falls back to a base
# (incomplete) install when .[termux-all] fails. We run .[termux] explicitly
# after every install/update to ensure the venv is complete.
# --- Hermes wheel-cache helpers ---
# Compiling cryptography, pydantic-core, jiter, Pillow, etc. from source
# takes 30–90 min on Android. After a successful install we persist pip's
# built wheels to ~/.hermes/wheel-cache. On future reinstalls the
# PIP_FIND_LINKS env var tells pip to use these prebuilt wheels first,
# skipping compilation entirely.
HERMES_WHEEL_CACHE="$HOME/.hermes/wheel-cache"

_hermes_prepare_wheel_cache() {
    mkdir -p "$HERMES_WHEEL_CACHE"
    local count=0
    count=$(find "$HERMES_WHEEL_CACHE" -maxdepth 1 -name "*.whl" 2>/dev/null | wc -l)
    if [ "$count" -gt 0 ]; then
        status_msg "Found $count cached wheels — compilation will be skipped for cached packages"
        success_msg
    fi
    export PIP_FIND_LINKS="$HERMES_WHEEL_CACHE"

    # Pip on Android reports compatible tags as linux_aarch64, but wheels built
    # on-device via maturin/setuptools have android_29_arm64_v8a tags. Create
    # symlink aliases with linux_aarch64 tags so pip matches them during
    # --find-links resolution. The .so inside is identical; only the platform tag
    # in the filename differs.
    local w alias_name
    find "$HERMES_WHEEL_CACHE" -maxdepth 1 -name "*-android_*_arm64_v8a.whl" 2>/dev/null | while IFS= read -r w; do
        alias_name=$(basename "$w" | sed 's/-android_[0-9]*_arm64_v8a/-linux_aarch64/')
        [ -e "$HERMES_WHEEL_CACHE/$alias_name" ] || ln -sf "$w" "$HERMES_WHEEL_CACHE/$alias_name" 2>/dev/null || true
    done
}

_hermes_save_wheel_cache() {
    local pip_cache_dir count=0
    mkdir -p "$HERMES_WHEEL_CACHE"
    pip_cache_dir=$(python3 -m pip cache dir 2>/dev/null) || return 0
    if [ -d "$pip_cache_dir/wheels" ]; then
        find "$pip_cache_dir/wheels" -maxdepth 4 -name "*.whl" -mmin -120 -exec cp -n {} "$HERMES_WHEEL_CACHE/" \; 2>/dev/null
    fi
    count=$(find "$HERMES_WHEEL_CACHE" -maxdepth 1 -name "*.whl" 2>/dev/null | wc -l)
    if [ "$count" -gt 0 ]; then
        status_msg "Saved $count prebuilt wheels to cache for fast future reinstalls"
        success_msg
    fi
}

# Apply the Termux fast-version fix to hermes_cli/main.py.
# Handles both the old (v0.18.x) _try_termux_ultrafast_version() and
# the new (v0.20.0+) _try_ultrafast_version() call site.
# Idempotent — safe to call multiple times.
_hermes_apply_termux_fix() {
    local _src_dir="${1:-$HOME/.hermes/hermes-agent}"
    local _main="$_src_dir/hermes_cli/main.py"
    [ -f "$_main" ] || return 0

    # v0.18.x: if _try_termux_ultrafast_version():
    if grep -q '_try_termux_ultrafast_version' "$_main" 2>/dev/null; then
        sed -i 's/if _try_termux_ultrafast_version():/if False:  # Termux fix (upstream PROJECT_ROOT race)/' "$_main" 2>/dev/null || true
    fi
    # v0.20.0+: if _try_ultrafast_version():  (only the call site, not the def)
    if grep -q '^if _try_ultrafast_version():' "$_main" 2>/dev/null; then
        sed -i 's/^if _try_ultrafast_version():/if False:  # Termux fix (upstream PROJECT_ROOT race)/' "$_main" 2>/dev/null || true
    fi
    # 2026.9.24+ has NEITHER call site: the fast path is now
    # `if _startup_fast.try_fast_version():`, preceded by
    # _startup_fast.ensure_project_root_on_path(), and it works on Termux as-is
    # (verified on 8x: `hermes --version` answers correctly with no patch). Both
    # patterns above therefore no-op on current upstream — kept only for installs
    # still sitting on the older call sites. Do not "fix" the grep by adding the
    # new call site: disabling it would reintroduce the slow path it replaced.
}

# --- Hermes venv interpreter hardening ---
# `pkg upgrade` reinstalls the Termux `python` package, which rewrites the
# UNVERSIONED $PREFIX/bin/python symlink to the newest major version (3.11 ->
# 3.14, for example). Upstream creates the venv with `python -m venv`, so the
# venv records its interpreter as venv/bin/python -> /usr/bin/python, i.e. the
# unversioned name. When that symlink moves, the venv silently switches ABI
# while its site-packages stay in lib/python3.11 -- every import then fails
# ("No module named 'pip'", "'yaml'") and Hermes crash-loops (observed on
# device 8x: 323 restart attempts, gateway dead for hours).
#
# Pinning venv/bin/python to the ABSOLUTE VERSIONED binary ($PREFIX/bin/python3.11)
# makes the venv immune: `pkg upgrade` never rewrites a versioned path. Verified
# on-device that a pinned venv keeps working across a 3.11 -> 3.14 flip.
#
# Reads the target version from the venv's own pyvenv.cfg, so it also works for
# a 3.12/3.13 venv. Idempotent: a healthy venv is left untouched.
_hermes_venv_want_minor() {
    local cfg="${1:-$HOME/.hermes/hermes-agent/venv}/pyvenv.cfg"
    [ -f "$cfg" ] || return 1
    sed -n 's/^version *= *\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' "$cfg" 2>/dev/null | head -n1
}

# Filesystem-only check (no interpreter spawn) so it is cheap enough to run on
# menu rendering. Returns 0 when the venv's interpreter currently resolves to the
# version recorded at creation time AND its site-packages still exist.
#
# NOTE: this is a NOW test, not a SAFE test. An unpinned venv whose
# venv/bin/python -> /usr/bin/python -> python3.11 passes it today and fails
# tomorrow, the moment `pkg upgrade` moves the unversioned symlink. Use
# _hermes_venv_is_pinned to decide whether the venv still needs hardening.
_hermes_venv_resolves() {
    local venv="${1:-$HOME/.hermes/hermes-agent}"
    [ "$(basename "$venv")" = "venv" ] || venv="$venv/venv"
    local want resolved
    want=$(_hermes_venv_want_minor "$venv") || return 1
    [ -n "$want" ] || return 1
    [ -d "$venv/lib/python$want/site-packages" ] || return 1
    resolved=$(readlink -f "$venv/bin/python" 2>/dev/null) || return 1
    [ "$(basename "$resolved")" = "python$want" ] || return 1
    return 0
}

# Returns 0 only when the venv cannot be re-pointed by a system-level
# `pkg upgrade`: its unversioned alias must point at the versioned alias inside
# the venv, and that versioned alias must be an absolute path to the versioned
# system binary. Any other layout is repaired by _hermes_pin_venv_interpreter.
_hermes_venv_is_pinned() {
    local venv="${1:-$HOME/.hermes/hermes-agent}"
    [ "$(basename "$venv")" = "venv" ] || venv="$venv/venv"
    local want
    want=$(_hermes_venv_want_minor "$venv") || return 1
    [ -n "$want" ] || return 1
    [ "$(readlink "$venv/bin/python" 2>/dev/null)" = "python$want" ] || return 1
    [ "$(readlink "$venv/bin/python$want" 2>/dev/null)" = "$TERMUX_BIN/python$want" ] || return 1
    return 0
}

_hermes_pin_venv_interpreter() {
    local src_dir="${1:-$HOME/.hermes/hermes-agent}"
    local venv="$src_dir/venv"
    [ -f "$venv/pyvenv.cfg" ] || return 0
    [ -d "$venv/bin" ] || return 0

    local want target
    want=$(_hermes_venv_want_minor "$venv") || return 1
    if [ -z "$want" ]; then
        warn_msg "Cannot read the Python version from $venv/pyvenv.cfg"
        return 1
    fi

    target="$TERMUX_BIN/python$want"
    if [ ! -x "$target" ]; then
        warn_msg "Hermes venv needs python$want but $target is missing"
        echo -e "  ${BLUE}Restore it with:${NC} ${YELLOW}pkg install tur-repo && pkg install python$want${NC}"
        return 1
    fi
    if [ ! -d "$venv/lib/python$want/site-packages" ]; then
        warn_msg "Hermes venv is missing lib/python$want/site-packages"
        return 1
    fi

    # Already hardened -- the normal case after the first run of this version.
    _hermes_venv_is_pinned "$venv" && return 0

    # Distinguish "unpinned but working today" (silent hardening) from "already
    # broken by a pkg upgrade" (needs to be reported loudly).
    local have=""
    have=$("$venv/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true)

    # Record the layout before touching it so the repair is auditable.
    local was_link; was_link=$(readlink "$venv/bin/python" 2>/dev/null || true)

    # Point the versioned link at the absolute versioned binary first, then have
    # the unversioned aliases follow it (this is the layout `python3.X -m venv`
    # produces, so nothing downstream can tell the difference).
    ln -sfn "$target" "$venv/bin/python$want" 2>/dev/null || true
    ln -sfn "python$want" "$venv/bin/python" 2>/dev/null || true
    ln -sfn "python$want" "$venv/bin/python3" 2>/dev/null || true

    local now
    now=$("$venv/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true)
    if [ "$now" != "$want" ]; then
        warn_msg "Could not pin the venv to python$want (runs: ${now:-nothing})"
        return 1
    fi

    # pip is a console script whose shebang is venv/bin/python, so it comes back
    # with the interpreter. Bootstrap only when the module is genuinely missing.
    if ! "$venv/bin/python" -c 'import pip' >/dev/null 2>&1; then
        status_msg "Bootstrapping pip inside the Hermes venv"
        "$venv/bin/python" -m ensurepip --upgrade >>"$LOG_FILE" 2>&1 || true
    fi

    if [ "$have" != "$want" ]; then
        warn_msg "Hermes venv was broken (ran ${have:-nothing}, needs $want) — repaired; no reinstall required"
    else
        status_msg "Hardened Hermes venv against pkg upgrade (was $was_link)"
        success_msg
    fi
    return 0
}

# --- Hermes Android platform shims (sitecustomize) ---
# Two host assumptions are wrong on Termux, and both are fixed from OUTSIDE the
# git checkout: a venv file survives `git pull`, cannot be clobbered by upstream,
# and keeps the tree clean (the updater refuses to pull over local edits, and any
# edit we did make to a tracked file would have to be regenerated every update).
#
# 1. `os.link` may not exist at all. Some Termux Python builds ship without it
#    (HAVE_LINK/HAVE_LINKAT not detected), so every `os.link(...)` raises
#    AttributeError instead of the OSError upstream code is written against.
#    On Android, bionic link() itself fails with EACCES under /data/data — the
#    very "filesystem has no hard links" path upstream already falls back from.
#    Restoring the attribute through libc therefore restores the contract.
#    (8x, 2026-11-05: `hermes` died in hermes_cli/update_lock._publish_exclusive
#    with "source-update completion failed: module 'os' has no attribute 'link'".)
#
# 2. `HERMES_DISABLE_LAZY_INSTALLS`. Finishing a git checkout upstream-side means
#    syncing dependencies through Hermes' own PM store (pinned uv + a pinned
#    CPython from the Termux repo, resolved from uv.lock). On these devices that
#    path is the one that OOMs or installs a dependency generation the install
#    cannot use — install.sh owns the dependencies (pip into the venv, wheel
#    cache, pythonX.Y pin above). This documented escape hatch makes
#    hermes_cli/venv_sync.prepare_launch return immediately, so a launch from
#    the source checkout never re-syncs behind our back. Export
#    HERMES_DISABLE_LAZY_INSTALLS=0 to opt back in.
HERMES_SHIM_MARKER="# Installed by droid-ai-toolkit (install.sh). Do not edit by hand."

_hermes_shim_payload() {
    cat <<'HERMES_SITECUSTOMIZE'
# Installed by droid-ai-toolkit (install.sh). Do not edit by hand.
#
# Two platform shims for Hermes on Android/Termux.  Both are no-ops on a host
# where the condition they compensate for does not hold.
#
# 1) os.link
#    Termux Python builds can be compiled WITHOUT os.link (HAVE_LINK/HAVE_LINKAT
#    not detected), so every `os.link(...)` raises
#        AttributeError: module 'os' has no attribute 'link'
#    instead of the OSError upstream code is written against. On Android, bionic
#    link() itself fails with EACCES inside /data/data, which is exactly the
#    "filesystem has no hard links" path upstream already falls back from.
#    Restoring the attribute through libc restores the contract: callers get an
#    OSError they already catch, instead of an AttributeError that bricks them.
#    (Observed on 8x: `hermes` died in hermes_cli/update_lock._publish_exclusive
#    with "source-update completion failed: module 'os' has no attribute 'link'".)
#
# 2) HERMES_DISABLE_LAZY_INSTALLS
#    Upstream finishes a git checkout by syncing dependencies through its own PM
#    store (pinned uv + pinned python 3.14, uv.lock resolution). On Termux that
#    path is the one that OOMs or installs a generation this device cannot use,
#    and this install's dependencies are owned by install.sh (pip into the 3.11
#    venv, with the wheel cache). Setting this documented escape hatch keeps
#    `hermes` launched from a source checkout from re-syncing behind our back:
#    hermes_cli/venv_sync.prepare_launch returns immediately when it is set.
#    Export HERMES_DISABLE_LAZY_INSTALLS=0 to opt back in.
import os as _os

if not hasattr(_os, "link"):
    import ctypes as _ctypes

    _libc = _ctypes.CDLL(None, use_errno=True)
    _libc_link = _libc.link
    _libc_link.argtypes = [_ctypes.c_char_p, _ctypes.c_char_p]
    _libc_link.restype = _ctypes.c_int

    def _termux_link(src, dst, *, src_dir_fd=None, dst_dir_fd=None,
                     follow_symlinks=True):
        """os.link(2) through libc (droid-ai-toolkit shim for Termux)."""
        if src_dir_fd is not None or dst_dir_fd is not None:
            raise NotImplementedError(
                "os.link dir_fd arguments are not supported on this platform")
        if _libc_link(_os.fsencode(src), _os.fsencode(dst)) != 0:
            err = _ctypes.get_errno()
            raise OSError(err, _os.strerror(err), _os.fsdecode(src),
                          None, _os.fsdecode(dst))
        return None

    _os.link = _termux_link

_os.environ.setdefault("HERMES_DISABLE_LAZY_INSTALLS", "1")
HERMES_SITECUSTOMIZE
}
# Writes the shim into the venv's site-packages. Idempotent: an identical file is
# left alone, and a foreign sitecustomize.py is never overwritten.
_hermes_install_platform_shims() {
    local src_dir="${1:-$HOME/.hermes/hermes-agent}"
    local venv="$src_dir/venv"
    [ -f "$venv/pyvenv.cfg" ] || return 0

    local want
    want=$(_hermes_venv_want_minor "$venv") || return 0
    [ -n "$want" ] || return 0
    local site_packages="$venv/lib/python$want/site-packages"
    [ -d "$site_packages" ] || return 0

    local target="$site_packages/sitecustomize.py"
    if [ -e "$target" ] && ! grep -qF "$HERMES_SHIM_MARKER" "$target" 2>/dev/null; then
        warn_msg "sitecustomize.py already exists and is not ours — skipping Hermes platform shims"
        return 1
    fi

    local tmp
    tmp=$(mktemp) || return 1
    _hermes_shim_payload > "$tmp"
    if [ -f "$target" ] && cmp -s "$tmp" "$target"; then
        rm -f "$tmp"
        return 0
    fi
    if cp "$tmp" "$target" 2>>"$LOG_FILE"; then
        chmod 644 "$target" 2>/dev/null || true
        status_msg "Installed Hermes platform shims (os.link, dependency ownership)"
    else
        warn_msg "Could not write $target"
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"

    # A shim that does not load is worse than no shim: it is silent. os.link is
    # only defined by the shim when the platform lacks it, so this proves it ran.
    if ! "$venv/bin/python" -c 'import os, sys; sys.exit(0 if hasattr(os, "link") else 1)' \
         >/dev/null 2>&1; then
        warn_msg "Hermes platform shims did not load from $target"
        return 1
    fi
    success_msg
}

# A checkout can end up unparsable: an interrupted merge, or (8x, 2026-11-05) a
# `git stash pop` that conflicted left `<<<<<<< Updated upstream` in
# hermes_cli/main.py, so every launch died with SyntaxError line 334 and pm2
# restart-looped. `command -v hermes` still succeeds in that state — the launcher
# exists, importing it is what fails — which is why the update reported success.
_hermes_checkout_broken() {
    local src="${1:-$HOME/.hermes/hermes-agent}"
    local main="$src/hermes_cli/main.py"
    [ -f "$main" ] || return 1
    grep -qE '^(<<<<<<< |>>>>>>> )' "$main" 2>/dev/null || return 1
    return 0
}

# Prints the CLI version when the checkout actually runs; non-zero when it does
# not, so callers report a broken install instead of a missing PATH entry.
_hermes_cli_smoke_test() {
    local out="" rc=0
    if command -v timeout >/dev/null 2>&1; then
        out=$(timeout 180 hermes --version 2>&1) || rc=$?
    else
        out=$(hermes --version 2>&1) || rc=$?
    fi
    printf '%s\n' "$out"
    return "$rc"
}

# --- Hermes git pre-flight ---
# A `git stash pop` that conflicts (upstream touched the same lines) leaves
# stage-1/2/3 entries in the index with conflict markers in the worktree. While
# that state persists BOTH `git stash push` and `git pull` refuse to run
# ("Pulling is not possible because you have unmerged files"), so every later
# update silently becomes a no-op and the source tree stays frozen at whatever
# commit it reached (observed on 8x: stuck at the 2026-08-04 commit while
# upstream HEAD had moved months ahead).
#
# The Termux fix is regenerated from scratch after every pull, so keeping
# upstream's side of the conflict loses nothing.
_hermes_clear_unmerged_index() {
    local src="${1:-$HOME/.hermes/hermes-agent}"
    [ -d "$src/.git" ] || return 0

    local unmerged
    unmerged=$( (cd "$src" && git ls-files -u 2>/dev/null) | awk '{print $4}' | sort -u )
    [ -n "$unmerged" ] || return 0

    warn_msg "Hermes repo has an unfinished merge — resetting it before update"
    local f
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        # Resets index and worktree to HEAD in one step, clearing the conflict.
        (cd "$src" && git checkout HEAD -- "$f" 2>/dev/null) || true
    done <<HERMES_UNMERGED
$unmerged
HERMES_UNMERGED

    # Stashes left behind by the same interrupted run are now redundant. Drop
    # only stashes this toolkit created (both the current name and the older
    # "toolkit-termux-fix" one) — never a stash the user made themselves.
    #
    # Recompute the ref on every pass instead of caching a list: dropping an
    # entry renumbers stash@{N}, so a cached list would silently fail on the
    # second removal and leave a toolkit stash behind.
    local ref
    while :; do
        ref=$( (cd "$src" && git stash list --format='%gd %s' 2>/dev/null) \
            | grep -E ': (toolkit-termux-fix|termux-fix-pre-update)$' \
            | tail -n1 | awk '{print $1}' ) || true
        [ -n "$ref" ] || break
        (cd "$src" && git stash drop "$ref" >/dev/null 2>&1) || break
    done
    success_msg
}

# --- Hermes left-core memory providers (honcho) ---
# 2026.9.24 moved honcho (plus hindsight, mem0, supermemory, openviking,
# retaindb, byterover, holographic) out of the bundled `plugins/memory/<name>`
# tree into catalog plugins. The in-tree directory survives as an EMPTY stub, so
# plugins.memory.find_provider_dir() returns None and agent init reports
# "Memory provider 'honcho' is not installed, so external memory is off for this
# session" — silent memory loss on a home that configured
# memory.provider: honcho.
#
# The documented remedy, `hermes plugins install honcho`, goes through the PM
# runtime (isolated env + `uv lock`) and CANNOT work on Termux:
#   error: No solution found when resolving dependencies for split
#          (markers: python_full_version == '3.14.*' and sys_platform == 'android')
#   cause: sherpa-onnx-core==1.13.8 has no ... android-compatible wheels
# The plugin's only dependency is honcho-ai (already in the venv), so it is
# installed the way find_provider_dir() reads it: the published subdirectory of
# plastic-labs/honcho cloned into HERMES_HOME/plugins/honcho.
_hermes_home_wants_honcho() {
    local config="${1:-$HOME/.hermes}/config.yaml"
    [ -f "$config" ] || return 1
    # Scope to the memory: block; model.provider is a different key entirely.
    awk '
        /^memory:/ { inside = 1; next }
        inside && /^[^[:space:]#]/ { inside = 0 }
        inside && /^[[:space:]]+provider:[[:space:]]*["'"'"']?honcho["'"'"']?[[:space:]]*$/ { found = 1 }
        END { exit !found }
    ' "$config" 2>/dev/null
}

_hermes_ensure_honcho_memory_plugin() {
    local src_dir="${1:-$HOME/.hermes/hermes-agent}"
    local home="${HERMES_HOME:-$HOME/.hermes}"
    local venv="$src_dir/venv"

    [ -x "$venv/bin/python" ] || return 0
    _hermes_home_wants_honcho "$home" || return 0
    [ -d "$home/plugins/honcho" ] && return 0
    # The provider may still resolve on an older checkout that bundles it.
    if (cd "$src_dir" && "$venv/bin/python" -c \
            'from plugins.memory import find_provider_dir; raise SystemExit(0 if find_provider_dir("honcho") else 1)') \
            >>"$LOG_FILE" 2>&1; then
        return 0
    fi

    status_msg "Restoring the honcho memory plugin (upstream moved it out of core)"
    local tmp="$HOME/.honcho-plugin-src"
    rm -rf "$tmp"
    if ! git clone --depth 1 --filter=blob:none --sparse \
            https://github.com/plastic-labs/honcho "$tmp" >>"$LOG_FILE" 2>&1; then
        warn_msg "Could not clone the honcho plugin — external memory stays off until it is installed"
        rm -rf "$tmp"
        return 1
    fi
    (cd "$tmp" && git sparse-checkout set hermes-plugin-honcho) >>"$LOG_FILE" 2>&1 || true
    mkdir -p "$home/plugins"
    if ! cp -R "$tmp/hermes-plugin-honcho" "$home/plugins/honcho" >>"$LOG_FILE" 2>&1; then
        warn_msg "Could not copy the honcho plugin into $home/plugins"
        rm -rf "$tmp"
        return 1
    fi
    rm -rf "$tmp"

    if (cd "$src_dir" && "$venv/bin/python" -c \
            'from plugins.memory import find_provider_dir; raise SystemExit(0 if find_provider_dir("honcho") else 1)') \
            >>"$LOG_FILE" 2>&1; then
        success_msg
        return 0
    fi
    warn_msg "honcho plugin copied but the provider still does not resolve — check $LOG_FILE"
    return 1
}

# --- Hermes PM store left half-built by a failed PM operation ---
# `hermes plugins install <name>` / `hermes pm install` cannot finish on Termux
# (uv: "No solution found ... markers: python_full_version == '3.14.*' and
# sys_platform == 'android'"), but they get far enough to download a pinned
# python 3.14 and uv into ~/.hermes/tools and write facts.json naming them.
# That half-store is not merely noisy:
#   * pm.install.drift() compares the lockfile against those facts and every
#     `hermes` command prints "⚠ install out of sync (ffmpeg: not installed or
#     outdated; node: …; npm: …; ripgrep: …) — run `hermes pm install`";
#   * pm.install._store_path_dirs() then PREPENDS the store's python 3.14 bin
#     directory to PATH for every hermes process, so cron jobs and tool
#     subprocesses resolve `python`/`python3` to 3.14 while the venv and the
#     Termux `python` this toolkit pins are 3.11 (Hermes requires 3.11-3.13).
# A store that records a "venv" package is a real (completed) PM install and is
# left alone.
_hermes_clean_abandoned_pm_store() {
    local home="${HERMES_HOME:-$HOME/.hermes}"
    local store="$home/tools"
    local facts="$store/facts.json"

    [ -f "$facts" ] || return 0
    grep -q '"venv"' "$facts" 2>/dev/null && return 0

    status_msg "Discarding a half-built PM tool store (hermes pm install cannot finish on Termux)"
    if rm -rf "$store" 2>>"$LOG_FILE"; then
        success_msg
        return 0
    fi
    warn_msg "Could not remove $store — Hermes will keep reporting 'install out of sync'"
    return 1
}

_hermes_ensure_termux_deps() {
    local venv_pip="$HOME/.hermes/hermes-agent/venv/bin/pip"
    local src_dir="$HOME/.hermes/hermes-agent"

    # Repair a venv whose interpreter was re-pointed by a `pkg upgrade` before
    # any pip call: on a drifted venv venv/bin/pip exists but cannot import pip,
    # so the -x guard below would pass and every following pip call would fail.
    _hermes_pin_venv_interpreter "$src_dir" || return 0

    # Platform shims (os.link, dependency ownership) belong with the interpreter
    # fix: both are properties of this venv, and a launch that beats the pip run
    # below must already have them.
    _hermes_install_platform_shims "$src_dir" || true

    # Drop a PM store a failed `hermes plugins install` left behind: it puts a
    # python 3.14 on PATH ahead of this venv and makes every command warn.
    _hermes_clean_abandoned_pm_store || true

    [ -x "$venv_pip" ] || return 0
    [ -d "$src_dir" ] || return 0

    # Defensive: ensure Rust build env is exported for maturin builds.
    # Called from UPDATE mode where _setup_rust_env may not have run.
    if [ -z "${ANDROID_API_LEVEL:-}" ]; then
        local _api_lvl
        _api_lvl=$(getprop ro.build.version.sdk 2>/dev/null || echo "34")
        export ANDROID_API_LEVEL="$_api_lvl"
        export CARGO_BUILD_JOBS=1
        export CARGO_NET_GIT_FETCH_WITH_CLI=true
        export RUSTFLAGS="-C opt-level=2"
        export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=clang
    fi

    # Ensure wheel cache is visible to pip even if caller didn't run
    # _hermes_prepare_wheel_cache in the same shell context.
    if [ -d "$HERMES_WHEEL_CACHE" ]; then
        export PIP_FIND_LINKS="$HERMES_WHEEL_CACHE"
    fi

    # Ensure venv bin is on PATH so pip build subprocesses can find
    # maturin, pybind11, and other build backends installed in the venv.
    local _venv_bin; _venv_bin="$(dirname "$venv_pip")"
    case ":$PATH:" in
        *:"$_venv_bin":*) ;;
        *) export PATH="$_venv_bin:$PATH" ;;
    esac

    status_msg "Installing Termux-tested dependencies"

    # Pre-install build backends that pip's --no-build-isolation subprocess
    # needs on PATH. maturin (for pydantic-core, jiter, cryptography) and
    # pybind11 (for Pillow) are not guaranteed to be in the venv after a
    # git pull that bumps dependency versions. The wheel cache may have
    # linux_aarch64 wheels that work on Android but pip rejects them at
    # metadata-generation time, forcing a source build.
    "$venv_pip" install maturin pybind11 setuptools-rust \
        --no-build-isolation 2>>"$LOG_FILE" || true

    # Force-reinstall editable metadata first so the version mapping stays
    # in sync with whatever git HEAD now points to (prevents stale v0.18.2
    # .pth files after a version bump).
    local _pip_exit=0
    "$venv_pip" install --force-reinstall --no-deps -e "$src_dir" \
        --no-build-isolation 2>>"$LOG_FILE" || _pip_exit=$?

    # snowballstemmer is declared for python_version >= '3.14' but imported
    # unconditionally by tools/tool_search_catalog.py, so a 3.11 venv warns
    # "Tool search assembly skipped: No module named 'snowballstemmer'" and
    # loses tool search. Pure python, ~1s, idempotent.
    if [ "$_pip_exit" -eq 0 ]; then
        "$venv_pip" install snowballstemmer \
            2>>"$LOG_FILE" || true
    fi

    if [ "$_pip_exit" -eq 0 ] && [ -f "$src_dir/constraints-termux.txt" ]; then
        "$venv_pip" install -e "${src_dir}[termux]" \
            -c "$src_dir/constraints-termux.txt" \
            --no-build-isolation 2>>"$LOG_FILE" || _pip_exit=$?
    fi

    if [ "$_pip_exit" -eq 0 ]; then
        success_msg
    else
        warn_msg "pip install exited with code $_pip_exit — check $LOG_FILE"
    fi

    # honcho memory left core in 2026.9.24 and its catalog install needs the PM
    # runtime, which cannot resolve on Termux — restore it from the published
    # plugin subdirectory instead (see _hermes_ensure_honcho_memory_plugin).
    _hermes_ensure_honcho_memory_plugin "$src_dir" || true
}

# Hermes requires Python 3.11–3.13. Termux's default 'python' package is now
# 3.14, which fails with 'requires a different Python: 3.14.x not in <3.14,>=3.11'.
# The upstream installer's check_python() only verifies >= 3.11, so 3.14 passes
# then pip explodes. We ensure 'python' resolves to a compatible version before
# the upstream installer runs, and check for python3.11/3.12/3.13 from TUR.
_hermes_ensure_compatible_python() {
    local py_ver="" major minor candidate=""

    # Check current 'python' command
    if command -v python >/dev/null 2>&1; then
        py_ver=$(python --version 2>&1 | awk '{print $2}')
        major=$(echo "$py_ver" | cut -d. -f1)
        minor=$(echo "$py_ver" | cut -d. -f2)

        if [ "$major" -eq 3 ] && [ "$minor" -ge 11 ] && [ "$minor" -le 13 ]; then
            # Compatible version already available
            return 0
        fi
    fi

    # Current python is incompatible or missing. Search for python3.11–3.13.
    for v in 11 12 13; do
        if [ -x "$TERMUX_BIN/python3.$v" ]; then
            candidate="python3.$v"
            break
        fi
    done

    if [ -n "$candidate" ]; then
        status_msg "Python ${py_ver:-missing} is incompatible (Hermes requires 3.11–3.13). Using $candidate"
        ln -sf "$TERMUX_BIN/$candidate" "$TERMUX_BIN/python"
        success_msg
        return 0
    fi

    # No compatible python found — cannot proceed
    echo -e "\n${RED} Python version incompatible${NC}"
    echo -e "${YELLOW}Hermes requires Python 3.11–3.13.${NC}"
    if [ -n "$py_ver" ]; then
        echo -e "  Current: ${RED}Python $py_ver${NC} (too new)"
    else
        echo -e "  Current: ${RED}not installed${NC}"
    fi
    echo -e "\n${BLUE}Install Python 3.11 from the Termux User Repository (TUR):${NC}"
    echo -e "  ${YELLOW}pkg install tur-repo${NC}"
    echo -e "  ${YELLOW}pkg install python3.11${NC}"
    echo -e "\n${BLUE}Then re-run this installer.${NC}"
    return 1
}

# --- 9. HERMES INSTALLATION ---

# Remove stale Hermes PATH exports from the user's shell config.
# This edits a file outside the toolkit's own directories, so it always reports
# what it changed rather than doing it silently, and stays quiet when there is
# nothing to remove. Shared by the reinstall and uninstall paths so they behave
# identically instead of one cleaning up and the other telling the user to.
#
# The pattern requires ".hermes/bin" to be a COMPLETE path element — followed by
# a colon (normal ".../bin:$PATH") or end of line — so a line containing an
# unrelated path such as ".hermes/binstuff" is left untouched.
_remove_hermes_bashrc_path() {
    # Plain ERE with no escaped-slash trickery, so grep and sed agree. sed uses an
    # alternate delimiter (\#...#) so the pattern itself needs no escaping.
    local pat='\.hermes/bin(:|$)'
    [ -f "$HOME/.bashrc" ] || return 0
    grep -qE "$pat" "$HOME/.bashrc" 2>/dev/null || return 0
    sed -i -E "\#$pat#d" "$HOME/.bashrc" 2>/dev/null || true
    echo -e "${BLUE}Removed the stale Hermes PATH line from ~/.bashrc (nothing else in it was changed)${NC}"
}

install_hermes() {
    # Architecture guard
    _guard_armv8l "Hermes Agent" || return 0

    local hermes_exists; hermes_exists=$(_detect_hermes_state)

    local mode="install"
    if [ "$hermes_exists" == "yes" ]; then
        local choice
        choice=$(show_whi_menu "Hermes is already installed  |  Use ↑/↓ and Enter" \
            "UPDATE"     "[U]  Update (preserve data, refresh source)" \
            "REINSTALL"  "[R]  Reinstall (backup & clean slate)" \
            ""           "" \
            "BACK"       "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            UPDATE) mode="update" ;;
            REINSTALL) mode="reinstall" ;;
            BACK|*) return 0 ;;
        esac
    elif [ "$hermes_exists" == "partial" ]; then
        local choice
        choice=$(show_whi_menu "Hermes appears broken  |  Use ↑/↓ and Enter" \
            "FIX"        "[F]  Fix / Retry Install (keep data)" \
            "REINSTALL"  "[D]  Deep Clean & Reinstall (backup then wipe)" \
            ""           "" \
            "BACK"       "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            FIX) mode="fix" ;;
            REINSTALL) mode="reinstall" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Hermes Agent" || return 0
    fi

    echo -e "\n${BLUE}${mode^}ing Hermes Agent...${NC}"
    echo -e "${YELLOW}NOTE: Hermes requires compiling Rust dependencies which takes${NC}"
    echo -e "${YELLOW}a significant amount of time. This is normal - please be patient.${NC}"

    # ─── UPDATE MODE ────────────────────────────────────────────────
    # NOTE: We intentionally SKIP upstream 'hermes update' on Termux.
    #
    # Upstream PR #39138 (merged) fixed the update path to use
    # 'termux-all' extras instead of 'all', which avoids pulling
    # untested desktop dependencies. However, the MANAGED-UV BOOTSTRAP
    # issue remains explicitly UNFIXED upstream:
    #   https://github.com/NousResearch/hermes-agent/pull/39138
    #   "Out of scope: the secondary failure (managed-uv bootstrap
    #   compiling uv from source when pip install uv finds no aarch64
    #   wheel) is a separate root cause, left for a follow-up."
    #
    # On Termux, 'hermes update' internally:
    #   1. Downloads a glibc-linked 'uv' binary → fails on bionic libc
    #   2. Falls back to 'pip install uv' → no aarch64 wheel exists
    #   3. Compiles uv from source (100K+ lines of Rust) → OOM / hang
    #   4. uv then rejects Android-built wheels anyway
    #
    # Result: a corrupted venv and a frozen device. Manual git pull
    # + pip install is the only reliable Termux path.
    if [ "$mode" == "update" ]; then
        _hermes_prepare_wheel_cache
        status_msg "Preparing Hermes for update"
        pkill -9 -f hermes 2>/dev/null || true
        # pkill -9 leaves stale lock files behind; Hermes will refuse to start
        # if it sees them. Clean them before any restart.
        rm -f "$HOME/.hermes/gateway.lock" "$HOME/.hermes/gateway.pid" \
              "$HOME/.hermes/gateway_state.json"
        # Also clean the upstream update-incomplete marker from a prior
        # interrupted 'hermes update' — otherwise Hermes enters recovery
        # mode on every startup instead of running normally.
        rm -f "$HOME/.hermes/hermes-agent/.update-incomplete" \
              "$HOME/.hermes/hermes-agent/.update-incomplete.lock"
        success_msg

        # Ensure Rust build env is exported before any pip call that might
        # trigger a source build (maturin needs ANDROID_API_LEVEL on Termux).
        _setup_rust_env >/dev/null

        local _hermes_src="$HOME/.hermes/hermes-agent"

        # Repair the venv BEFORE anything pip-related. A `pkg upgrade` since the
        # last run may have re-pointed /usr/bin/python to a new major version,
        # which silently breaks every import inside the venv. See
        # _hermes_pin_venv_interpreter.
        _hermes_pin_venv_interpreter "$_hermes_src" || true

        # Clear any index left unmerged by an interrupted stash pop; otherwise
        # the pull below refuses to run and the update becomes a silent no-op.
        _hermes_clear_unmerged_index "$_hermes_src"

        # Discard our own patch instead of stashing it. The patch is regenerated
        # from scratch after the pull, so this cannot lose anything, and it
        # eliminates the stash/pop conflict that used to poison the index.
        # Only files carrying OUR marker are discarded; a hand edit the user made
        # to the same file is stashed instead of being silently thrown away.
        if [ -d "$_hermes_src/.git" ]; then
            if (cd "$_hermes_src" && git diff --quiet -- hermes_cli/main.py 2>/dev/null); then
                : # no local changes — nothing to undo
            elif (cd "$_hermes_src" && git diff -- hermes_cli/main.py 2>/dev/null | grep -q 'Termux fix'); then
                (cd "$_hermes_src" && git checkout HEAD -- hermes_cli/main.py 2>/dev/null) || true
            else
                warn_msg "hermes_cli/main.py has local edits that are not ours — stashing them"
                (cd "$_hermes_src" && git stash push -m "hermes-local-edits-pre-update" \
                    hermes_cli/main.py 2>/dev/null) || true
            fi
        fi

        status_msg "Git pulling latest code"
        local _pull_rc=0 _hermes_head_before="" _hermes_head_now=""
        _hermes_head_before=$(cd "$_hermes_src" && git rev-parse --short HEAD 2>/dev/null || true)
        (cd "$_hermes_src" && git pull origin main) 2>>"$LOG_FILE" || _pull_rc=$?
        _hermes_head_now=$(cd "$_hermes_src" && git log -1 --format='%h %cs' HEAD 2>/dev/null || true)
        if [ "$_pull_rc" -eq 0 ]; then
            success_msg
            # Print the checkout's own identity. `hermes --version` cannot prove
            # that a pull moved anything: upstream's "(YYYY.M.D)" suffix is a
            # frozen constant (`__release_date__` in hermes_cli/__init__.py), and a
            # depth-1 clone carries no tags, so the banner reports "vgit.<sha>"
            # instead of a release version. Without this line an update that
            # advanced the tree looks identical to one that did nothing.
            if [ -n "$_hermes_head_now" ]; then
                if [ -n "$_hermes_head_before" ] && \
                   [ "${_hermes_head_now%% *}" != "$_hermes_head_before" ]; then
                    echo -e "  ${BLUE}HEAD $_hermes_head_before -> $_hermes_head_now${NC}"
                else
                    echo -e "  ${BLUE}HEAD $_hermes_head_now (already current)${NC}"
                fi
            fi
        else
            warn_msg "git pull failed (exit $_pull_rc) — continuing with the current source tree"
        fi

        # Re-apply the Termux fix unconditionally: it is idempotent, and it is
        # the only local modification we ever make to the checkout.
        _hermes_apply_termux_fix "$_hermes_src"

        # Belt and braces after the pull: conflict markers mean the worktree
        # carries an unfinished merge (an older install.sh popped its own stash
        # here and conflicted). Reset that one file — the Termux fix is
        # regenerated from scratch, so upstream's side loses nothing — then
        # re-apply. Without this the update ends "successfully" on a checkout
        # that cannot even import hermes_cli.main.
        if _hermes_checkout_broken "$_hermes_src"; then
            warn_msg "hermes_cli/main.py carries merge conflict markers — resetting it to HEAD"
            (cd "$_hermes_src" && git checkout HEAD -- hermes_cli/main.py 2>>"$LOG_FILE") || true
            _hermes_apply_termux_fix "$_hermes_src"
        fi

        _hermes_ensure_termux_deps

        # Smoke test: verify the venv can import the current source tree.
        # If editable metadata is stale (e.g. v0.18.2 .pth pointing to v0.19.0
        # source), this will fail with ImportError and we force-reinstall.
        if ! "$HOME/.hermes/hermes-agent/venv/bin/python" \
             -c "import agent.prompt_builder; import agent.system_prompt" 2>/dev/null; then
            warn_msg "Editable metadata stale — forcing reinstall"
            "$HOME/.hermes/hermes-agent/venv/bin/pip" install \
                --force-reinstall --no-deps -e "$HOME/.hermes/hermes-agent" \
                --no-build-isolation 2>>"$LOG_FILE" || true
        fi

        _hermes_save_wheel_cache

        # Restart PM2 with the correct bash interpreter (the hermes binary
        # is a bash script, not a Node.js script). This ensures the PM2 dump
        # is saved with --interpreter bash for future auto-restarts.
        if command -v pm2 >/dev/null 2>&1; then
            pm2 delete hermes 2>/dev/null || true
            pm2 start "$TERMUX_BIN/hermes" --name hermes --interpreter bash -- gateway 2>/dev/null || true
            pm2 save 2>/dev/null || true
        fi

        # Verify with the CLI itself. `command -v hermes` proves nothing: the
        # $PREFIX/bin shim survives a deleted package and a checkout with
        # conflict markers still has a launcher that dies on import — that is
        # exactly how the 8x update reported success on a bricked install.
        local hermes_final_path=""
        hermes_final_path=$(type -P hermes 2>/dev/null || true)
        if [ -z "$hermes_final_path" ] || [ ! -x "$hermes_final_path" ]; then
            error_msg "Hermes update incomplete — the hermes launcher is missing"
            echo -e "  ${BLUE}Check $LOG_FILE, then run SERVICES → Hermes → [F] Fix${NC}"
            wait_to_continue
            return 0
        fi

        local hermes_smoke_out="" hermes_smoke_rc=0
        hermes_smoke_out=$(_hermes_cli_smoke_test) || hermes_smoke_rc=$?
        if [ "$hermes_smoke_rc" -eq 0 ]; then
            echo -e "\n${GREEN} Hermes successfully updated!${NC}"
            printf '%s\n' "$hermes_smoke_out" | sed -n '1p'
        else
            error_msg "Hermes updated but the CLI does not start (exit $hermes_smoke_rc)"
            printf '%s\n' "$hermes_smoke_out" | tail -n 10
            echo -e "  ${BLUE}Repair with SERVICES → Hermes → [F] Fix (details in $LOG_FILE)${NC}"
        fi
        wait_to_continue
        return 0
    fi

    # ─── INSTALL / REINSTALL / FIX MODES ──────────────────────────
    # Pre-install build dependencies that upstream often fails on
    smart_pkg_install python clang rust make pkg-config libffi openssl binutils

    if [ "$mode" == "reinstall" ]; then
        status_msg "Backing up and removing old Hermes installation"
        pkill -9 -f hermes 2>/dev/null || true
        if [ -d "$HOME/.hermes" ]; then
            local backup_dir="$HOME/.hermes.bak.$(date +%Y%m%d%H%M%S)"
            mv "$HOME/.hermes" "$backup_dir"
            echo -e "${BLUE}Backed up old install to $backup_dir${NC}"
            echo -e "${BLUE}(the backup is kept — delete it yourself once you are happy)${NC}"
        fi
        # Shared with the uninstall path so both behave identically.
        _remove_hermes_bashrc_path
        success_msg
    elif [ "$mode" == "fix" ]; then
        status_msg "Preparing broken Hermes for repair"
        pkill -9 -f hermes 2>/dev/null || true
        # Clean stale update markers that block startup
        rm -f "$HOME/.hermes/hermes-agent/.update-incomplete" \
              "$HOME/.hermes/hermes-agent/.update-incomplete.lock"
        success_msg

        local _hermes_fix_src="$HOME/.hermes/hermes-agent"

        # A conflicted `git stash pop` (an older toolkit popped its own patch
        # after a pull that moved the same lines) leaves merge markers in
        # hermes_cli/main.py, and every launch then dies with SyntaxError. That
        # is a one-file repair, not a reinstall — and it must come before any
        # "is it installed?" test, which a launcher alone always passes.
        if [ -d "$_hermes_fix_src/.git" ]; then
            _hermes_clear_unmerged_index "$_hermes_fix_src" || true
            if _hermes_checkout_broken "$_hermes_fix_src"; then
                warn_msg "hermes_cli/main.py carries merge conflict markers — resetting it to HEAD"
                (cd "$_hermes_fix_src" && git checkout HEAD -- hermes_cli/main.py \
                    2>>"$LOG_FILE") || true
                _hermes_apply_termux_fix "$_hermes_fix_src"
            fi
        fi

        # A venv whose interpreter was re-pointed by `pkg upgrade` looks exactly
        # like a broken install, but it is repaired by one symlink, not by a
        # reinstall (which can mean an hour of Rust builds). Try the cheap fix
        # first and only fall through to the upstream installer if it does not
        # bring the venv back to life.
        if _hermes_pin_venv_interpreter "$_hermes_fix_src" 2>/dev/null; then
            _hermes_install_platform_shims "$_hermes_fix_src" || true
            _hermes_clean_abandoned_pm_store || true
            if "$_hermes_fix_src/venv/bin/python" \
                 -c "import pip, yaml" >/dev/null 2>&1; then
                local fix_smoke_rc=0 fix_smoke_out=""
                fix_smoke_out=$(_hermes_cli_smoke_test) || fix_smoke_rc=$?
                if [ "$fix_smoke_rc" -eq 0 ]; then
                    echo -e "\n${GREEN} Hermes repaired in place — no reinstall needed.${NC}"
                    printf '%s\n' "$fix_smoke_out" | sed -n '1p'
                    # Same restart the update path uses: delete+start pins
                    # --interpreter bash in the PM2 dump (the hermes binary is a
                    # bash script, so a Node interpreter restart crashes).
                    if command -v pm2 >/dev/null 2>&1; then
                        pm2 delete hermes 2>/dev/null || true
                        pm2 start "$TERMUX_BIN/hermes" --name hermes --interpreter bash \
                            -- gateway 2>/dev/null || true
                        pm2 save 2>/dev/null || true
                    fi
                    wait_to_continue
                    return 0
                fi
                warn_msg "Hermes still will not start after the cheap repair"
            fi
        fi
        status_msg "Cheap repair was not enough — running the full installer"
        success_msg
    fi

    local android_api_level; android_api_level=$(_setup_rust_env)

    # Guard against Termux Python 3.14+ before upstream installer runs.
    # The upstream check_python() only verifies >= 3.11, so 3.14 passes
    # then pip fails with 'requires a different Python: 3.14 not in <3.14,>=3.11'.
    _hermes_ensure_compatible_python || { wait_to_continue; return 0; }

    _hermes_prepare_wheel_cache

    # Run upstream installer — stream output so user can see progress
    local hermes_tmp_log; hermes_tmp_log=$(mktemp)
    local hermes_exit=0
    status_msg "Running Hermes upstream installer"
    curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh | bash 2>&1 | tee "$hermes_tmp_log"
    hermes_exit=${PIPESTATUS[1]}
    cat "$hermes_tmp_log" >> "$LOG_FILE"

    # Upstream may return 0 even when pip fails inside it (maturin/jiter error).
    local hermes_bin=""
    hermes_bin=$(type -P hermes 2>/dev/null || true)
    if [ -z "$hermes_bin" ] && [ -f "$HOME/.hermes/bin/hermes" ]; then
        hermes_bin="$HOME/.hermes/bin/hermes"
    fi

    if [ "$hermes_exit" -eq 0 ] && [ -n "$hermes_bin" ] && [ -x "$hermes_bin" ]; then
        success_msg
    else
        printf "\r${CLEAR_LINE}${YELLOW}  Hermes installer exited with warnings.${NC}\n"
        tail -n 20 "$hermes_tmp_log"
    fi
    rm -f "$hermes_tmp_log"

    # If binary is missing entirely, the upstream installer likely failed early.
    # Try to recover by running the Termux extra install from the partial checkout.
    if [ -z "$hermes_bin" ]; then
        _hermes_ensure_termux_deps
    fi

    # Always run the Termux extra install after upstream finishes.
    # The upstream installer silently falls back to a base install when
    # .[termux-all] fails, leaving the venv incomplete (missing yaml, httpx, etc.).
    _hermes_ensure_termux_deps

    _hermes_save_wheel_cache

    # Verify
    [ -f "$HOME/.bashrc" ] && source "$HOME/.bashrc" 2>/dev/null || true

    local hermes_final_path=""
    hermes_final_path=$(type -P hermes 2>/dev/null || true)
    if [ -z "$hermes_final_path" ] && [ -f "$HOME/.hermes/bin/hermes" ]; then
        export PATH="$HOME/.hermes/bin:$PATH"
        hermes_final_path="$HOME/.hermes/bin/hermes"
    fi

    if [ -n "$hermes_final_path" ] && [ -x "$hermes_final_path" ]; then
        echo -e "\n${GREEN} Hermes successfully ${mode}ed!${NC}"
        health_check "Hermes" "command -v hermes" || true
        echo -e "Path: ${BLUE}$hermes_final_path${NC}"
        echo -e "Run:  ${BLUE}hermes${NC}"
    else
        echo -e "\n${YELLOW}  Hermes installation incomplete.${NC}"
        echo -e "${BLUE}Debugging steps:${NC}"
        echo -e "  1. Check upstream errors: ${YELLOW}tail -n 50 $LOG_FILE${NC}"
        echo -e "  2. Manual retry: ${BLUE}cd ~/.hermes/hermes-agent && python -m pip install -e '.[termux]' -c constraints-termux.txt --no-build-isolation${NC}"
        echo -e "  3. Ensure Rust works:      ${YELLOW}rustc --version${NC}"
    fi

    # Patch Hermes Termux fast-version bug via the shared helper.
    _hermes_apply_termux_fix "$HOME/.hermes/hermes-agent"

    wait_to_continue
}

# Restore Hermes from a timestamped backup created during [R] Reinstall.
# Offers cherry-pick (configs only) or full restore, then regenerates wrapper.
restore_hermes_backup() {
    local backups
    backups=$(find "$HOME" -maxdepth 1 -type d -name '.hermes.bak.*' | sort)
    if [ -z "$backups" ]; then
        whiptail_msg "${YELLOW}No Hermes backups found.${NC}\n\nBackups are created automatically when you select [R] Reinstall from the Hermes menu."
        return 0
    fi

    # Build menu items from backups
    local -a items=()
    local backup_dir
    while IFS= read -r backup_dir; do
        [ -n "$backup_dir" ] || continue
        local tag
        tag=$(basename "$backup_dir")
        items+=("$tag" "$tag")
    done <<< "$backups"
    items+=("" "" "CANCEL" "Cancel — do nothing")

    local choice
    choice=$(show_whi_menu "Select Hermes Backup to Restore" "${items[@]}") || return 0
    [ "$choice" = "CANCEL" ] || [ -z "$choice" ] && return 0

    local selected_backup="$HOME/.hermes.bak.${choice#*.hermes.bak.}"
    # Handle case where tag is already just the timestamp part
    [ -d "$selected_backup" ] || selected_backup="$HOME/.hermes.bak.$choice"
    if [ ! -d "$selected_backup" ]; then
        error_msg "Backup directory not found: $selected_backup"
        return 1
    fi

    local mode
    mode=$(show_whi_menu "Restore Mode  |  $choice" \
        "CHERRY" "Cherry-pick configs only (safe — keeps new install)" \
        "FULL"   "${RED}Full restore (replaces ~/.hermes with backup)${NC}" \
        ""       "" \
        "CANCEL" "Cancel") || return 0
    [ "$mode" = "CANCEL" ] || [ -z "$mode" ] && return 0

    if [ "$mode" = "FULL" ]; then
        confirm_destructive "This will REPLACE your current ~/.hermes with the backup. Continue?" || return 0
        status_msg "Restoring full backup"
        if [ -d "$HOME/.hermes" ]; then
            local safety="$HOME/.hermes.fresh.$(date +%Y%m%d%H%M%S)"
            mv "$HOME/.hermes" "$safety"
            echo -e "${BLUE}Current install moved to $safety${NC}"
        fi
        cp -a "$selected_backup" "$HOME/.hermes"
        success_msg
    else
        status_msg "Cherry-picking config files"
        local copied=0
        for f in config .env token.json credentials settings.json; do
            if [ -e "$selected_backup/$f" ]; then
                cp -a "$selected_backup/$f" "$HOME/.hermes/" 2>/dev/null && copied=$((copied + 1))
            fi
        done
        success_msg
        echo -e "${GREEN}Restored $copied config item(s).${NC}"
    fi

    # Always regenerate wrapper with venv Python fix
    status_msg "Regenerating Hermes wrapper"
    local _script="$HOME/.hermes/hermes-agent/hermes"
    local _venv_py="$HOME/.hermes/hermes-agent/venv/bin/python3"
    if [ -f "$_script" ]; then
        if [ -x "$_venv_py" ]; then
            cat > "$TERMUX_BIN/hermes" <<EOF
#!/usr/bin/env bash
unset PYTHONPATH
unset PYTHONHOME
exec "$_venv_py" "$_script" "\$@"
EOF
        else
            cat > "$TERMUX_BIN/hermes" <<EOF
#!/usr/bin/env bash
unset PYTHONPATH
unset PYTHONHOME
[ -f "$HOME/.bashrc" ] \&\& source "$HOME/.bashrc" 2>/dev/null || true
exec "$_script" "\$@"
EOF
        fi
        chmod +x "$TERMUX_BIN/hermes"
        success_msg
    else
        warn_msg "Hermes script not found after restore"
    fi

    # Restart PM2 if running
    if pgrep -f "pm2.*hermes" >/dev/null 2>&1; then
        status_msg "Restarting Hermes in PM2"
        pm2 delete hermes 2>/dev/null || true
        pm2 start "$TERMUX_BIN/hermes" --name hermes --interpreter bash -- gateway
        pm2 save
        success_msg
    fi

    whiptail_msg "${GREEN}Hermes backup restored!${NC}\n\nBackup folder still at:\n${BLUE}$selected_backup${NC}\n\nDelete it when satisfied."
}

# --- 9.1. NANOBOT INSTALLATION ---

install_nanobot() {
    # Architecture guard: armv8l/armv7l cannot build or load jiter (glibc wheels,
    # maturin rejects armv8l). Nanobot depends on anthropic → jiter.
    local arch; arch="$(uname -m)"
    if [ "$arch" = "armv8l" ] || [ "$arch" = "armv7l" ]; then
        echo -e "\n${YELLOW}ℹ️  Nanobot AI is not supported on ${arch}.${NC}"
        echo -e "   Reason: jiter (a dependency of anthropic/nanobot) requires ${NC}"
        echo -e "   Rust compilation via maturin, which does not support the ${NC}"
        echo -e "   ${arch} architecture in upstream wheels.${NC}"
        echo -e "   Workaround: Run Nanobot on a device with aarch64 or x86_64.${NC}"
        wait_to_continue
        return 0
    fi

    local nb_cmd=""
    nb_cmd=$(type -P nanobot 2>/dev/null || true)
    local mode="install"

    if [ -n "$nb_cmd" ]; then
        local choice
        choice=$(show_whi_menu "Nanobot AI is already installed  |  Use ↑/↓ and Enter" \
            "REINSTALL" "[R]  Reinstall (clean slate)" \
            "UPDATE"    "[U]  Update (refresh package)" \
            ""          "" \
            "BACK"      "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REINSTALL) mode="reinstall" ;;
            UPDATE) mode="update" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Nanobot AI" || return 0
    fi

    echo -e "\n${BLUE}${mode^}ing Nanobot AI...${NC}"
    smart_pkg_install python python-pip

    # Python on Termux does not ship setuptools by default; --no-build-isolation
    # requires it in the host environment. Install via pip, not apt.
    pip3 install setuptools wheel --quiet 2>>"$LOG_FILE" || true

    # Ensure jiter is pre-installed on armv8l/armv7l before any Anthropic-dependent package
    ensure_jiter_armv8l $(command -v pip3 || command -v pip || echo "python3 -m pip")

    if [ "$mode" == "reinstall" ]; then
        status_msg "Removing old Nanobot AI installation"
        pip3 uninstall -y nanobot-ai 2>/dev/null || true
        rm -rf "$HOME/.nanobot" 2>/dev/null || true
        success_msg
    fi

    status_msg "Installing nanobot-ai via pip"
    local mem_limit; mem_limit=$(get_mem_limit)
    # jiter is already extracted into site-packages above so --no-build-isolation
    # prevents pip from trying to compile it in its own isolated environment.
    if ! RUSTFLAGS="-C opt-level=2" CARGO_BUILD_JOBS=1 pip3 install nanobot-ai --no-build-isolation --no-cache-dir >> "$LOG_FILE" 2>&1; then
        warn_msg "pip install failed for nanobot-ai; see ${LOG_FILE}"
    fi
    success_msg

    # Verify
    if command -v nanobot >/dev/null 2>&1; then
        echo -e "\n${GREEN}Nanobot AI successfully ${mode}ed!${NC}"
        health_check "Nanobot" "command -v nanobot" || true
        echo -e "\n${YELLOW}NEXT STEPS:${NC}"
        echo -e "1. Run interactively: ${BLUE}nanobot --help${NC}"
        echo -e "2. Or start background service via ${BLUE}SERVICES${NC} -> ${BLUE}PM2${NC} menu."
    else
        echo -e "\n${YELLOW}Nanobot AI installation may be incomplete.${NC}"
    fi

    wait_to_continue
}

# --- 10. PAPERCLIP INSTALLATION (EXPERIMENTAL) ---
install_paperclip() {
    local mode="install"
    if [ -f "$HOME/paperclip/server/dist/index.js" ]; then
        local choice
        choice=$(show_whi_menu "Paperclip is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"  "[R]  Repair (restart & re-apply patches)" \
            "UPDATE"  "[U]  Update (preserve configs, re-install)" \
            ""        "" \
            "BACK"    "<--  BACK TO WORKFLOWS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="update" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Paperclip (EXPERIMENTAL, ~2GB RAM required)" || return 0
    fi

    if [ "$mode" == "repair" ]; then
        echo -e "\n${BLUE}Repairing Paperclip...${NC}"
        status_msg "Re-applying Android patches"
        apply_patches "" paperclip
        success_msg

        status_msg "Checking PostgreSQL"
        if ! safe_timeout 3 psql -d postgres -c "SELECT 1" >/dev/null 2>&1; then
            local stale_pid; stale_pid=$(pgrep -f "postgres -D $PREFIX/var/lib/postgresql" 2>/dev/null || true)
            if [ -n "$stale_pid" ]; then
                kill "$stale_pid" 2>/dev/null || true; sleep 1
            fi
            rm -f "$PREFIX/var/lib/postgresql/postmaster.pid" "$PREFIX/tmp/.s.PGSQL.5432"* 2>/dev/null || true
            pg_ctl -D "$PREFIX/var/lib/postgresql" start -l "$HOME/paperclip/postgres.log" >/dev/null 2>&1 || true
            sleep 2
        fi
        success_msg

        status_msg "Restarting Paperclip in PM2"
        pm2 delete paperclip 2>/dev/null || true
        pkill -f "paperclipai" 2>/dev/null || true
        sleep 1
        cd "$HOME/paperclip" || { error_msg "Cannot cd to ~/paperclip"; return 1; }
        DATABASE_URL='postgres://paperclip:paperclip@localhost:5432/paperclip' NODE_ENV='production' NODE_OPTIONS='--max-old-space-size=1024' PAPERCLIP_MIGRATION_AUTO_APPLY='true' PAPERCLIP_HOME="$HOME/paperclip" pm2 start npm --name paperclip --interpreter none -- run paperclipai -- run && pm2 save
        success_msg

        echo -e "\n${GREEN}Paperclip repaired and restarted!${NC}"
        echo -e "   ${BLUE}pm2 logs paperclip${NC} to view logs."
        wait_to_continue
        return 0
    fi

    # Paperclip installation is delegated entirely to the standalone
    # paperclip_manual_install.sh, which handles: clone, pre-install patches,
    # LMK-resilient pnpm install, prebuilt tarball download, symlink repair,
    # PostgreSQL bootstrap, secret generation, and PM2 ecosystem creation.
    #
    # We search multiple locations for the script (local repo checkout,
    # standalone download, or GitHub raw URL), then execute it.
    local SCRIPT=""
    local CANDIDATES=(
        "$HOME/droid-ai-toolkit/paperclip_manual_install.sh"
        "$HOME/paperclip_manual_install.sh"
        "$HOME/droid-ai-toolkit-main/paperclip_manual_install.sh"
        "$HOME/droid-ai-toolkit/assets/paperclip_manual_install.sh"
    )

    for candidate in "${CANDIDATES[@]}"; do
        if [ -f "$candidate" ]; then
            SCRIPT="$candidate"
            break
        fi
    done

    if [ -z "$SCRIPT" ]; then
        status_msg "Downloading Paperclip standalone installer"
        SCRIPT="$HOME/paperclip_manual_install.sh"
        # Use 'main' branch URL (always available) instead of v${VERSION} tag
        # which may not exist yet at release time.
        if ! curl -fsSL "https://raw.githubusercontent.com/niyazmft/droid-ai-toolkit/main/paperclip_manual_install.sh" -o "$SCRIPT" 2>>"$LOG_FILE"; then
            error_msg "Failed to download paperclip_manual_install.sh"
            echo -e "${YELLOW}Workaround: Manually download the script from:${NC}"
            echo -e "${BLUE}https://raw.githubusercontent.com/niyazmft/droid-ai-toolkit/main/paperclip_manual_install.sh${NC}"
            echo -e "Save it to ${BLUE}~/paperclip_manual_install.sh${NC}, then re-run the toolkit."
            wait_to_continue
            return 1
        fi
        success_msg
    fi

    # Update mode: backup user configs before standalone script wipes them
    if [ "$mode" == "update" ]; then
        local pc_backup="$HOME/.paperclip_backup_$(date +%Y%m%d%H%M%S)"
        mkdir -p "$pc_backup"
        [ -d "$HOME/paperclip/instances/default" ] && cp -R "$HOME/paperclip/instances/default" "$pc_backup/" 2>/dev/null || true
        [ -d "$HOME/paperclip/config" ] && cp -R "$HOME/paperclip/config" "$pc_backup/" 2>/dev/null || true
        [ -f "$HOME/paperclip/ecosystem.config.cjs" ] && cp "$HOME/paperclip/ecosystem.config.cjs" "$pc_backup/" 2>/dev/null || true
        echo -e "${BLUE}Backed up Paperclip configs to $pc_backup${NC}"
    fi

    status_msg "Delegating to standalone Paperclip installer"
    echo -e "${BLUE}   Script: $SCRIPT${NC}"
    success_msg

    bash "$SCRIPT"
    local pc_exit=$?

    # Update mode: restore backed-up configs after standalone script finishes
    if [ "$mode" == "update" ] && [ "$pc_exit" -eq 0 ] && [ -d "$pc_backup" ]; then
        status_msg "Restoring Paperclip user configs"
        [ -d "$pc_backup/default" ] && cp -R "$pc_backup/default" "$HOME/paperclip/instances/" 2>/dev/null || true
        [ -d "$pc_backup/config" ] && cp -R "$pc_backup/config" "$HOME/paperclip/" 2>/dev/null || true
        [ -f "$pc_backup/ecosystem.config.cjs" ] && cp "$pc_backup/ecosystem.config.cjs" "$HOME/paperclip/" 2>/dev/null || true
        rm -rf "$pc_backup"
        success_msg
        echo -e "${GREEN}Paperclip updated! User configs and database preserved.${NC}"
    fi

    return $pc_exit
}

# --- 11. SERVICE MANAGEMENT ---

manage_service() {
    while true; do
        local choice
        choice=$(show_whi_menu "Native Background Services  |  Use ↑/↓ to navigate, Enter to select" \
            "OPENCLAW-SETUP"   "[+]  OpenClaw   — Enable/Setup Service" \
            "OPENCLAW-REMOVE"  "[-]  OpenClaw   — Disable/Remove Service" \
            "N8N-SETUP"        "[+]  n8n        — Enable/Setup Native Service" \
            "N8N-REMOVE"       "[-]  n8n        — Disable/Remove Native Service" \
            ""                 "" \
            "BACK"             "<--  BACK TO SERVICES MENU") || return
        case "$choice" in
            "") continue ;;
            OPENCLAW-SETUP)  whiptail_confirm "Set up OpenClaw background service?" && { setup_service_files; whiptail_msg "OpenClaw service configured."; } ;;
            OPENCLAW-REMOVE) whiptail_confirm "Remove OpenClaw background service?" && { remove_service_files; whiptail_msg "OpenClaw service removed."; } ;;
            N8N-SETUP)       whiptail_confirm "Set up n8n background service?" && { setup_n8n_service_files; whiptail_msg "n8n service configured."; } ;;
            N8N-REMOVE)      whiptail_confirm "Remove n8n background service?" && { remove_n8n_service_files; whiptail_msg "n8n service removed."; } ;;
            BACK|*)           return ;;
        esac
    done
}

setup_service_files() {
    if [ ! -f "$TERMUX_BIN/openclaw" ]; then error_msg "OpenClaw is not installed."; return; fi
    local SAFE_LIMIT=$(get_mem_limit)
    status_msg "Creating OpenClaw service files"
    mkdir -p "$SERVICE_DIR/log" "$HOME/.openclaw/logs"

cat <<EOF > "$SERVICE_DIR/run"
#!/bin/bash
termux-wake-lock
TERMUX_BIN='${TERMUX_BIN}'
HOME='${HOME}'
export PATH="\$TERMUX_BIN:\$HOME/.local/share/pnpm:\$PATH"
export npm_execpath="\$TERMUX_BIN/npm"
export NODE_OPTIONS="--dns-result-order=ipv4first --max-old-space-size=${SAFE_LIMIT}"
# Android reports ctime as birthtime, which breaks OpenClaw's "has this file
# changed?" guards. Load the emulation shim when the toolkit installed one.
[ -f "\$HOME/.openclaw/btime-shim.cjs" ] && export NODE_OPTIONS="\$NODE_OPTIONS --require \$HOME/.openclaw/btime-shim.cjs"
export OPENCLAW_TMP="\$HOME/.openclaw/tmp"
PNPM_NODE_PATH=""
if command -v pnpm >/dev/null 2>&1; then
    PNPM_NODE_PATH="\$(pnpm root -g 2>/dev/null)"
fi
export NODE_PATH="${PREFIX}/lib/node_modules\${PNPM_NODE_PATH:+:\$PNPM_NODE_PATH}"
rm -f "\$HOME/.openclaw/tmp/openclaw.lock" "\$PREFIX/var/run/crond.pid"
pkill -9 -f "openclaw gateway run" 2>/dev/null || true
sleep 5
exec openclaw gateway run 2>&1
EOF
    echo -e "#!/bin/bash\nexec svlogd -tt \$HOME/.openclaw/logs" > "$SERVICE_DIR/log/run"
    chmod +x "$SERVICE_DIR/run" "$SERVICE_DIR/log/run"
    success_msg
    echo -e "${GREEN}\nOpenClaw native service configured!${NC} Manage with: sv up/down openclaw"
}

setup_n8n_service_files() {
    if ! command -v n8n >/dev/null 2>&1; then error_msg "n8n is not installed."; return; fi
    status_msg "Creating n8n service files"
    mkdir -p "$N8N_SERVICE_DIR/log" "$HOME/.n8n/logs"

    cat <<EOF > "$N8N_SERVICE_DIR/run"
#!/bin/bash
termux-wake-lock
export TERMUX_BIN='$TERMUX_BIN'
export PATH="\$TERMUX_BIN:\$PATH"
export HOME='$HOME'
[ -f "\$HOME/n8n_server/config/n8n.env" ] && set -a && source "\$HOME/n8n_server/config/n8n.env" && set +a
pkill -9 -f "n8n start" 2>/dev/null || true
sleep 2

# The n8n listener is loopback-only; nginx is the LAN TLS terminator.
NGINX_CONF="\$HOME/n8n_server/config/nginx.conf"
NGINX_PID=""
if [ -f "\$NGINX_CONF" ] && command -v nginx >/dev/null 2>&1 \
   && ! pgrep -f "nginx.*n8n_server/config/nginx.conf" >/dev/null; then
    nginx -c "\$NGINX_CONF" -g 'daemon off;' &
    NGINX_PID=\$!
    sleep 1
fi

n8n start &
N8N_PID=\$!
cleanup() {
    [ -n "\$N8N_PID" ] && kill "\$N8N_PID" 2>/dev/null
    [ -n "\$NGINX_PID" ] && kill "\$NGINX_PID" 2>/dev/null
}
trap cleanup TERM INT EXIT
wait "\$N8N_PID"
EOF
    echo -e "#!/bin/bash\nexec svlogd -tt \$HOME/.n8n/logs" > "$N8N_SERVICE_DIR/log/run"
    chmod +x "$N8N_SERVICE_DIR/run" "$N8N_SERVICE_DIR/log/run"
    success_msg
    echo -e "${GREEN}\nn8n native service configured!${NC} Manage with: sv up/down n8n"
}

remove_service_files() {
    execute "sv down '$SERVICE_DIR' 2>/dev/null || true" "Stopping service"
    execute "rm -rf '$SERVICE_DIR'" "Removing configuration"
}

remove_n8n_service_files() {
    execute "sv down '$N8N_SERVICE_DIR' 2>/dev/null || true" "Stopping n8n service"
    execute "rm -rf '$N8N_SERVICE_DIR'" "Removing n8n service configuration"
}

# Resolve a command path for `pm2 start`.
#
# The pnpm shim IS the right target: it is an executable shell script that exports
# NODE_PATH for the isolated .pnpm store and then execs the package entry, so it
# behaves exactly like the command in a shell.
#
# What must never be returned is `pnpm root -g` — that is the node_modules
# DIRECTORY, not a program. `pm2 start <directory> --interpreter none` cannot spawn
# anything, yet PM2 still reports the app as `online` with pid N/A, 0 b of memory
# and two empty log files. Measured on 8x (2026-11-17): the OpenClaw gateway was
# never started and nothing in `pm2 list` said so — the update had reported success.
_pm2_resolve_bin() {
    local cmd_name="$1"
    type -P "$cmd_name" 2>/dev/null || true
}

# _openclaw_clear_stale_gateway_locks -- drop Gateway lock files whose owner is gone.
#
# Where they live matters: 2026.9.8+ writes them under TMPDIR
# ($PREFIX/tmp/openclaw-<uid>/), NOT in ~/.openclaw/tmp — so the update preamble's
# `rm -f ~/.openclaw/tmp/openclaw.lock` removes nothing that matters.
#
# Why it matters: upstream does not treat a dead owner as "no owner". A lock whose
# PID died months ago still fails BOTH the gateway bootstrap and `doctor --fix`:
#
#   Legacy Gateway lock .../gateway.b4424d84.lock still has a live or
#   unverified owner (PID 14479)
#
# On 8x (2026-11-17) a lock written 2026-05-05 blocked the 2026.11.5 update: the
# schema migration never ran, and the gateway could not boot until the file was
# removed by hand. The SQLite `gateway-owner` lease is a different lock and is NOT
# handled here — it needs `openclaw gateway recover-lock`, which the caller runs
# when the CLI is available.
_openclaw_clear_stale_gateway_locks() {
    local f pid removed=0
    for f in "$HOME/.openclaw/tmp"/*/*.lock "$PREFIX"/tmp/openclaw-*/*.lock; do
        [ -f "$f" ] || continue
        pid=$(sed -n 's/.*"pid":\([0-9][0-9]*\).*/\1/p' "$f" 2>/dev/null | head -1)
        # A live owner keeps its lock. Anything else (dead PID, or a lock with no
        # parsable owner) cannot be honoured by anyone and would only block the
        # next boot, so it is removed.
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            continue
        fi
        rm -f "$f" && removed=$((removed + 1))
    done
    if [ "$removed" -gt 0 ]; then
        echo -e "   ${BLUE}Cleared $removed stale OpenClaw lock file(s)${NC}"
    fi
    return 0
}

# --- SSH + PM2 RESURRECT-ON-BOOT ---
# Termux has no systemd/launchd, so `pm2 startup` cannot generate a working unit
# here. Termux:Boot instead runs every executable file in ~/.termux/boot/ at device
# boot. Without this script, `pm2 save` persists ~/.pm2/dump.pm2 but NOTHING
# restores it: every service (OpenClaw gateway included) silently stays down after
# a reboot until started by hand. Verified on device y6 — after a reboot the
# gateway was absent while com.termux/com.termux.boot were both running.
#
# The same script also restarts sshd. Observed on y6 (2026-09-28): the phone still
# answered ping but EVERY port refused — the Termux app was not running, so there
# was no remote way in at all and the device could only be recovered by hand. A
# pingable-but-unreachable device is indistinguishable from an offline one.
#
# Scope note: this only helps when the device actually REBOOTS. If Android kills
# the Termux app in place (low-RAM LMK / battery optimisation), Termux:Boot never
# fires and nothing here runs — the fix for that case is exempting Termux and
# Termux:Boot from battery optimisation, which _pm2_boot_warnings() reports.
PM2_BOOT_SCRIPT="$HOME/.termux/boot/start-pm2.sh"

# Warn about the one thing that silently makes the boot script a no-op.
_pm2_boot_warnings() {
    if ! pm list packages 2>/dev/null | grep -q "package:com.termux.boot"; then
        warn_msg "Termux:Boot is not installed — the autostart script will NOT run"
        echo -e "   Install it from F-Droid, open it once, and allow it to start on boot:"
        echo -e "   ${BLUE}https://f-droid.org/packages/com.termux.boot/${NC}"
        echo -e "   Also exempt BOTH Termux and Termux:Boot from battery optimisation."
    fi
}

# Write ~/.termux/boot/start-pm2.sh so SSH and PM2 come back at boot.
# Idempotent: rewrites only when the content actually differs, so a hand edit is
# preserved until the generated content changes. Pass "silent" to hide progress.
setup_pm2_boot() {
    local silent="${1:-}"
    [ "$silent" != "silent" ] && status_msg "Configuring PM2 autostart on boot"

    if ! mkdir -p "$HOME/.termux/boot"; then
        error_msg "Could not create $HOME/.termux/boot"
        return 1
    fi

    # $TERMUX_BIN expands now (derived from $PREFIX, never hardcoded); $PATH and
    # $HOME stay literal so they resolve in the boot environment instead.
    local desired
    desired=$(cat <<EOF
#!$TERMUX_BIN/sh
# Written by droid-ai-toolkit — restores SSH and the saved PM2 process list at boot.
# Termux:Boot executes every executable file in ~/.termux/boot/ on device boot.
#
# This file is MANAGED: opening SERVICES -> PM2 rewrites it whenever the template
# changes, so do not put your own commands here. Termux:Boot runs EVERY script in
# this folder without needing the toolkit's help — put customisations in
# start-user.sh instead. It sorts after start-pm2.sh, so PM2 resumes first.
command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock
export PATH="$TERMUX_BIN:\$PATH"
cd "\$HOME" 2>/dev/null || true

# Bring SSH back first. Without this the phone answers ping but every port
# refuses, so the device is unreachable until someone opens Termux by hand and
# starts sshd. Skipped when sshd is not installed; running it twice is harmless
# (the second bind fails, which the redirect hides).
command -v sshd >/dev/null 2>&1 && sshd >/dev/null 2>&1

pm2 resurrect
EOF
)

    if [ -f "$PM2_BOOT_SCRIPT" ] && [ "$(cat "$PM2_BOOT_SCRIPT")" = "$desired" ]; then
        [ "$silent" != "silent" ] && success_msg
        _pm2_boot_warnings
        return 0
    fi

    if ! printf '%s\n' "$desired" > "$PM2_BOOT_SCRIPT"; then
        error_msg "Could not write $PM2_BOOT_SCRIPT"
        return 1
    fi
    chmod +x "$PM2_BOOT_SCRIPT" 2>/dev/null || true

    if [ "$silent" != "silent" ]; then
        success_msg
    else
        # Announce even in silent mode: this writes a file into the user's home
        # directory, and they should not be surprised by it later.
        echo -e "${GREEN}Autostart enabled:${NC} services saved with PM2 will start by themselves after a reboot."
        echo -e "   Details and requirements: SERVICES -> PM2 -> [B] Autostart on Boot"
    fi
    _pm2_boot_warnings
}

manage_pm2() {
    if ! command -v pm2 >/dev/null 2>&1; then
        whiptail_confirm "Install PM2 globally first?" || return 0
        execute "npm install -g pm2" "Installing PM2 Globally"
    fi
    # Ensure the autostart hook exists before any service is started, so a reboot
    # never leaves the user with silently-dead services.
    setup_pm2_boot silent
    while true; do
        local choice
        choice=$(show_whi_menu "PM2 Management  |  Use ↑/↓ and Enter" \
            "OPENCLAW"  "[+]  Start OpenClaw" \
            "N8N"       "[+]  Start n8n" \
            "HERMES"    "[+]  Start Hermes" \
            "OLLAMA"    "[+]  Start Ollama" \
            "PAPERCLIP" "[+]  Start Paperclip" \
            "NANOBOT"   "[+]  Start Nanobot" \
            ""          "" \
            "LOGS"      "[i]  View Logs (Live)" \
            "STATUS"    "[i]  View Status (Table)" \
            "BOOT"      "[B]  Autostart on Boot" \
            "RESTART"   "[~]  Restart All Apps" \
            "STOP"      "[-]  Stop All Apps" \
            ""          "" \
            "BACK"      "<--  BACK TO SERVICES MENU") || return
        case "$choice" in
            "") continue ;;
            OPENCLAW)
                local openclaw_path; openclaw_path=$(_pm2_resolve_bin "openclaw")
                if [ -n "$openclaw_path" ]; then
                    status_msg "Preparing OpenClaw environment"
                    pm2 stop openclaw 2>/dev/null || true
                    pm2 delete openclaw 2>/dev/null || true
                    rm -f "$HOME/.openclaw/tmp/openclaw.lock"
                    _openclaw_clear_stale_gateway_locks
                    success_msg
                    local PNPM_NODE_PATH; PNPM_NODE_PATH=$(pnpm_root_g || true)
                    local SAFE_LIMIT; SAFE_LIMIT=$(get_mem_limit)
                    local _env="NODE_OPTIONS='$(_oc_node_options "$SAFE_LIMIT")' OPENCLAW_TMP='$HOME/.openclaw/tmp' NODE_PATH='$PREFIX/lib/node_modules${PNPM_NODE_PATH:+:$PNPM_NODE_PATH}' npm_execpath='$TERMUX_BIN/npm' PATH='$TERMUX_BIN:\$PATH'"
                    execute "$_env pm2 start '$openclaw_path' --name openclaw --interpreter none -- gateway run && pm2 save" "Starting OpenClaw in PM2"
                    # A --require shim only exists if it was in NODE_OPTIONS when the
                    # process started; verify rather than assume (see _oc_verify_launch_env).
                    _oc_verify_launch_env
                else
                    error_msg "OpenClaw is not installed."
                fi
                ;;
            N8N)
                local n8n_path; n8n_path=$(_pm2_resolve_bin "n8n")
                if [ -n "$n8n_path" ]; then
                    _n8n_apply_lan_https 0
                else
                    error_msg "n8n is not installed."
                fi
                ;;
            HERMES)
                local hermes_path=""
                hermes_path=$(type -P hermes 2>/dev/null || true)
                if [ -z "$hermes_path" ] && [ -f "$HOME/.hermes/bin/hermes" ]; then
                    hermes_path="$HOME/.hermes/bin/hermes"
                fi
                if [ -n "$hermes_path" ]; then
                    execute "pm2 delete hermes 2>/dev/null || true; pm2 start '$TERMUX_BIN/hermes' --name hermes --interpreter bash -- gateway && pm2 save" "Starting Hermes in PM2"
                else
                    error_msg "Hermes is not installed."
                fi
                ;;
            OLLAMA)
                local ollama_bin=""
                ollama_bin=$(type -P ollama 2>/dev/null || true)
                if [ -n "$ollama_bin" ]; then
                    execute "pm2 delete ollama 2>/dev/null || true; pm2 start '$ollama_bin' --name ollama --interpreter none -- serve && pm2 save" "Starting Ollama in PM2"
                else
                    error_msg "Ollama is not installed."
                fi
                ;;
            PAPERCLIP)
                if [ -f "$HOME/paperclip/server/dist/index.js" ]; then
                    status_msg "Checking PostgreSQL before Paperclip start"
                    if ! safe_timeout 3 psql -d postgres -c "SELECT 1" >/dev/null 2>&1; then
                        STALE_PID=$(pgrep -f "postgres -D $PREFIX/var/lib/postgresql" 2> /dev/null || true)
                        if [ -n "$STALE_PID" ]; then
                            warn_msg "Stale PostgreSQL process detected — stopping it cleanly"
                            kill "$STALE_PID" 2>/dev/null || true
                            sleep 1
                        fi
                        rm -f "$PREFIX/var/lib/postgresql/postmaster.pid" "$PREFIX/tmp/.s.PGSQL.5432"* 2>/dev/null || true
                        pg_ctl -D "$PREFIX/var/lib/postgresql" start -l "$HOME/paperclip/postgres.log" >/dev/null 2>&1 || true
                        sleep 2
                    fi
                    success_msg
                    # Kill any existing Paperclip process
                    pm2 delete paperclip 2>/dev/null || true
                    pkill -f "paperclipai" 2>/dev/null || true
                    sleep 1
                    
                    cd "$HOME/paperclip" || { error_msg "Cannot cd to ~/paperclip"; exit 1; }
                    
                    execute "DATABASE_URL='postgres://paperclip:paperclip@localhost:5432/paperclip' NODE_ENV='production' NODE_OPTIONS='--max-old-space-size=1024' PAPERCLIP_MIGRATION_AUTO_APPLY='true' PAPERCLIP_HOME='$HOME/paperclip' pm2 start npm --name paperclip --interpreter none -- run paperclipai -- run && pm2 save" "Starting Paperclip in PM2"
                else
                    error_msg "Paperclip is not installed."
                fi
                ;;
            NANOBOT)
                local nb_path=""
                nb_path=$(type -P nanobot 2>/dev/null || true)
                if [ -n "$nb_path" ]; then
                    execute "pm2 delete nanobot 2>/dev/null || true; pm2 start '$nb_path' --name nanobot && pm2 save" "Starting Nanobot in PM2"
                else
                    error_msg "Nanobot is not installed."
                fi
                ;;
            LOGS)    pm2 logs ;;
            STATUS)  pm2 status; ;;
            BOOT)
                echo -e "\n${YELLOW}Autostart after a reboot — what this does${NC}"
                echo -e "  Termux has no systemd, so the usual ${BLUE}pm2 startup${NC} command cannot work on Android."
                echo -e "  Instead, a small script runs when your device boots and asks PM2 to restart"
                echo -e "  every service you saved earlier with ${BLUE}pm2 save${NC}."
                echo -e "  You do not have to open Termux and start things by hand."
                echo
                echo -e "${YELLOW}What you need for it to actually work${NC}"
                echo -e "  1. Install the ${BLUE}Termux:Boot${NC} app (free, from F-Droid) and open it once."
                echo -e "     ${BLUE}https://f-droid.org/packages/com.termux.boot/${NC}"
                echo -e "  2. Let Termux and Termux:Boot run in the background:"
                echo -e "     Android Settings -> Apps -> (app) -> Battery -> Unrestricted."
                echo -e "     On Huawei/EMUI also allow both in Battery -> ${BLUE}App launch${NC}."
                echo -e "  3. Run ${BLUE}pm2 save${NC} while your services are running."
                echo
                echo -e "${YELLOW}What it does not do${NC}"
                echo -e "  It does not start Termux itself (Termux:Boot does that), and it does not"
                echo -e "  start any app by name. It restores exactly what ${BLUE}pm2 save${NC} recorded —"
                echo -e "  so a service that was not running at save time will not come back."
                echo
                setup_pm2_boot
                echo -e "${YELLOW}Script:${NC} $PM2_BOOT_SCRIPT"
                if [ -f "$PM2_BOOT_SCRIPT" ]; then
                    sed 's/^/   /' "$PM2_BOOT_SCRIPT"
                else
                    echo -e "   ${RED}not written${NC}"
                fi
                echo -e "\n${YELLOW}To try it:${NC} run 'pm2 save', then reboot, then 'pm2 list'."
                wait_to_continue
                ;;
            RESTART) execute "pm2 restart all && pm2 save" "Restarting all running PM2 processes" ;;
            STOP)    execute "pm2 stop all && pm2 save" "Stopping all PM2 apps (Daemon remains active)" ;;
            BACK|*)  return ;;
        esac
    done
}

# --- 12. UNINSTALLATION LOGIC ---

uninstall_openclaw() {
    local force_deep=$1
    echo -e "${YELLOW}Cleaning up OpenClaw...${NC}"
    
    # Stop processes
    remove_service_files
    pkill -9 -f "openclaw" 2>/dev/null || true
    command -v pm2 >/dev/null 2>&1 && pm2 delete openclaw >> "$LOG_FILE" 2>&1 || true
    
    local pm=$(detect_package_manager "openclaw")
    if [ "$pm" == "pnpm" ]; then
        execute "pnpm_g remove -g openclaw 2>/dev/null || true" "Uninstalling OpenClaw via pnpm"
    else
        execute "npm uninstall -g openclaw 2>/dev/null || true" "Uninstalling OpenClaw via npm"
    fi

    local choice="1"
    if [[ "$force_deep" != "--deep" ]]; then
        choice=$(show_whi_menu "OpenClaw Data Preservation  |  Select with ↑/↓ and Enter" \
            "SOFT" "Keep plugins, memories, and configuration" \
            "DEEP" "${RED}Wipe everything (irreversible)${NC}" \
            ""      "" \
            "BACK"  "Cancel uninstall") || return 0
        case "$choice" in
            "") return 0 ;;
            SOFT) choice="1" ;;
            DEEP) choice="2" ;;
            BACK|*) return 0 ;;
        esac
    else
        choice="2"
    fi

    if [ "$choice" == "2" ]; then
        execute "rm -rf '$HOME/.openclaw'" "Wiping user data"
    else
        execute "rm -f '$HOME/.openclaw/openclaw.json'" "Removing configuration only"
    fi
    set_config "pm_openclaw" "null"
}

uninstall_gemini() {
    echo -e "${YELLOW}Cleaning up Gemini CLI...${NC}"
    local pm=$(detect_package_manager "gemini-cli")
    if [ "$pm" == "pnpm" ]; then
        execute "pnpm_g remove -g @google/gemini-cli 2>/dev/null || true" "Uninstalling Gemini CLI via pnpm"
    else
        execute "npm uninstall -g @google/gemini-cli 2>/dev/null || true" "Uninstalling Gemini CLI via npm"
    fi
    set_config "pm_gemini-cli" "null"
}

uninstall_n8n() {
    echo -e "${YELLOW}Cleaning up n8n and GCP Tunnel...${NC}"

    # Stop processes (Surgically target n8n tunnel only)
    remove_n8n_service_files
    pkill -9 -f "nginx.*n8n_server/config/nginx.conf" 2>/dev/null || true
    pkill -9 -f "n8n" 2>/dev/null || true
    pkill -9 -f "autossh.*-R 5678:localhost:5678" 2>/dev/null || true
    command -v pm2 >/dev/null 2>&1 && pm2 delete n8n-proxy >> "$LOG_FILE" 2>&1 || true
    command -v pm2 >/dev/null 2>&1 && pm2 delete n8n >> "$LOG_FILE" 2>&1 || true
    
    local pm=$(detect_package_manager "n8n")
    if [ "$pm" == "pnpm" ]; then
        execute "pnpm_g remove -g n8n 2>/dev/null || true" "Uninstalling n8n via pnpm"
    else
        execute "npm uninstall -g n8n 2>/dev/null || true" "Uninstalling n8n via npm"
    fi
    set_config "pm_n8n" "null"
    rm -rf "$HOME/n8n_server" "$HOME/.n8n"
}

full_cleanup() {
    uninstall_openclaw "--deep"
    uninstall_n8n
    uninstall_gemini
    uninstall_hermes
    uninstall_ollama
    uninstall_pi
    uninstall_paperclip "--deep"
    uninstall_nanobot
    echo -e "\n${GREEN} Toolkit software removed. System dependencies were kept intact.${NC}"
}

uninstall_ollama() {
    echo -e "${YELLOW}Cleaning up Ollama...${NC}"
    command -v pm2 >/dev/null 2>&1 && pm2 delete ollama >> "$LOG_FILE" 2>&1 || true
    pkill -9 -f "ollama" 2>/dev/null || true
    if dpkg -s ollama >/dev/null 2>&1; then
        execute "pkg uninstall -y ollama" "Uninstalling Ollama package"
    else
        echo -e "${YELLOW}Ollama package not installed via pkg — skipping pkg removal.${NC}"
        command -v ollama >/dev/null 2>&1 && echo -e "${RED}Ollama binary still found in PATH. It may have been installed outside pkg — remove it manually.${NC}" || true
    fi
    echo -e "${BLUE}Note:${NC} Downloaded models in ~/.ollama are preserved. Remove manually if desired."
}

uninstall_hermes() {
    echo -e "${YELLOW}Cleaning up Hermes...${NC}"
    pkill -9 -f "hermes" 2>/dev/null || true
    command -v pm2 >/dev/null 2>&1 && pm2 delete hermes >> "$LOG_FILE" 2>&1 || true
    if [ -f "$HOME/.hermes/uninstall.sh" ]; then
        execute "bash '$HOME/.hermes/uninstall.sh'" "Running Hermes uninstaller"
    else
        rm -rf "$HOME/.hermes" "$HOME/.local/bin/hermes" 2>/dev/null || true
        echo -e "${YELLOW}Hermes directories removed.${NC}"
    fi
    # Neither branch above reliably cleans the PATH export, so do it here instead
    # of telling the user to go and edit ~/.bashrc themselves.
    _remove_hermes_bashrc_path
}

uninstall_nanobot() {
    echo -e "${YELLOW}Cleaning up Nanobot AI...${NC}"
    pkill -9 -f "nanobot" 2>/dev/null || true
    local pm=$(command -v pip3 || command -v pip || true)
    if [ -n "$pm" ]; then
        "$pm" uninstall -y nanobot-ai 2>/dev/null || true
    fi
    rm -rf "$HOME/.nanobot" 2>/dev/null || true
    echo -e "${YELLOW}Nanobot AI removed.${NC}"
}

uninstall_pi() {
    echo -e "${YELLOW}Cleaning up Pi Coding Agent...${NC}"
    pkill -9 -f "pi-coding-agent" 2>/dev/null || true
    command -v pm2 >/dev/null 2>&1 && pm2 delete pi >> "$LOG_FILE" 2>&1 || true
    local pm=$(detect_package_manager "@earendil-works/pi-coding-agent")
    [ "$pm" == "none" ] && pm=$(detect_package_manager "@mariozechner/pi-coding-agent")
    if [ "$pm" == "pnpm" ]; then
        execute "pnpm_g remove -g @earendil-works/pi-coding-agent @mariozechner/pi-coding-agent 2>/dev/null || true" "Uninstalling Pi via pnpm"
    else
        execute "npm uninstall -g @earendil-works/pi-coding-agent @mariozechner/pi-coding-agent 2>/dev/null || true" "Uninstalling Pi via npm"
    fi
    set_config "pm_pi" "null"
    rm -rf "$HOME/.pi" 2>/dev/null || true
    echo -e "${YELLOW}Pi Coding Agent removed.${NC}"
}

uninstall_paperclip() {
    local force_deep=$1
    echo -e "${YELLOW}Cleaning up Paperclip...${NC}"
    # Stop processes
    execute "sv down '$PAPERCLIP_SERVICE_DIR' 2>/dev/null || true" "Stopping Paperclip service"
    pkill -9 -f "node.*server/dist/index.js" 2>/dev/null || true
    command -v pm2 >/dev/null 2>&1 && pm2 delete paperclip >> "$LOG_FILE" 2>&1 || true
    # Note: PostgreSQL is a shared system service — we do NOT stop it.
    # Other tools or user data may depend on it.

    # Warn if a stale ghost postgres process is present (no postmaster.pid but port held).
    # This won't block uninstall, but the install script will clean it on next install.
    STALE_PG=$(pgrep -f "postgres -D $PREFIX/var/lib/postgresql" 2>/dev/null || true)
    if [ -n "$STALE_PG" ]; then
        warn_msg "Stale PostgreSQL process detected (PID $STALE_PG) — it will be cleaned automatically on next Paperclip install"
    fi

    local choice="1"
    if [[ "$force_deep" != "--deep" ]]; then
        choice=$(show_whi_menu "Paperclip Data Preservation  |  Select with ↑/↓ and Enter" \
            "SOFT" "Keep source code + PostgreSQL database" \
            "DEEP" "${RED}Wipe source code, PM2 state, and optionally database${NC}" \
            ""      "" \
            "BACK"  "Cancel uninstall") || return 0
        case "$choice" in
            "") return 0 ;;
            SOFT) choice="1" ;;
            DEEP) choice="2" ;;
            BACK|*) return 0 ;;
        esac
    else
        choice="2"
    fi

    if [ "$choice" == "2" ]; then
        execute "rm -f '$HOME/paperclip/ecosystem.config.cjs'" "Removing PM2 ecosystem file"
        execute "rm -rf '$HOME/paperclip'" "Removing Paperclip source code"
        execute "rm -rf '$HOME/.pm2'" "Clearing PM2 state (all saved processes)"

        # In --deep (full wipe) mode, auto-drop database without prompting.
        # In interactive mode, ask user.
        local db_choice="1"
        if [[ "$force_deep" != "--deep" ]]; then
            db_choice=$(show_whi_menu "PostgreSQL Database  |  Select with ↑/↓ and Enter" \
                "KEEP" "Keep PostgreSQL database (for other tools)" \
                "DROP" "${RED}Drop 'paperclip' database and user${NC}" \
                ""      "" \
                "BACK"  "Cancel") || return 0
            case "$db_choice" in
                "") return 0 ;;
                KEEP) db_choice="1" ;;
                DROP) db_choice="2" ;;
                BACK|*) return 0 ;;
            esac
        else
            db_choice="2"
        fi

        if [ "$db_choice" == "2" ]; then
            # Pre-check: verify PostgreSQL is actually responding before attempting DROP.
            # On Android, ghost processes or stale sockets can cause psql to hang.
            if safe_timeout 3 psql -d postgres -c "SELECT 1" >/dev/null 2>&1; then
                psql -d postgres -c "DROP DATABASE IF EXISTS paperclip;" >> "$LOG_FILE" 2>&1 || true
                psql -d postgres -c "DROP USER IF EXISTS paperclip;" >> "$LOG_FILE" 2>&1 || true
                echo -e "${GREEN}Paperclip database and user dropped.${NC}"
            else
                warn_msg "PostgreSQL not responding — cannot drop database. It will be cleaned on next install."
                echo -e "   ${BLUE}pg_ctl -D \$PREFIX/var/lib/postgresql status${NC}"
            fi
        fi
    else
        echo -e "${YELLOW}Paperclip process stopped. Source code and database preserved.${NC}"
        echo -e "   Source: ${BLUE}$HOME/paperclip${NC}"
        echo -e "   Database: ${BLUE}postgres://paperclip:paperclip@localhost:5432/paperclip${NC}"
    fi
    echo -e "   PostgreSQL is still running. Stop manually if no other services need it:"
    echo -e "   ${BLUE}pg_ctl -D \$PREFIX/var/lib/postgresql stop${NC}"
    echo -e "   Remove manually if desired."
}


# --- 13. MENUS ---

menu_agents() {
    local oc_bull="[ ]" hb_bull="[ ]" nb_bull="[ ]" rs_bull="[ ]"
    is_installed "openclaw" && oc_bull="[*]"
    (type -P hermes >/dev/null 2>&1 || [ -f "$HOME/.hermes/bin/hermes" ]) && hb_bull="[*]"
    command -v nanobot >/dev/null 2>&1 && nb_bull="[*]"
    [ -n "$(find "$HOME" -maxdepth 1 -type d -name '.hermes.bak.*' -print -quit 2>/dev/null)" ] && rs_bull="[R]"
    while true; do
        local choice menu_exit=0
        choice=$(show_whi_menu "AI Agents & LLMs  |  Use ↑/↓ to navigate, Enter to select" \
            "OPENCLAW"   "$oc_bull  OpenClaw   — Multi-Channel Agent Gateway" \
            "HERMES"     "$hb_bull  Hermes     — Autonomous Agent (Nous Research)" \
            "NANOBOT"    "$nb_bull  Nanobot    — Lightweight Python Agent (HKUDS)" \
            ""           "" \
            "RESTORE"    "$rs_bull  Restore    — Restore Hermes from Backup" \
            ""           "" \
            "BACK"       "<--  BACK TO MAIN MENU") || menu_exit=$?
        [ $menu_exit -ne 0 ] && return
        case "$choice" in
            "") continue ;;
            OPENCLAW) install_openclaw ;;
            HERMES)   install_hermes ;;
            NANOBOT)  install_nanobot ;;
            RESTORE)  restore_hermes_backup ;;
            BACK|*)    return ;;
        esac
    done
}

menu_workflows() {
    local n8_bull="[ ]" pc_bull="[ ]"
    is_installed "n8n" && n8_bull="[*]"
    [ -f "$HOME/paperclip/server/dist/index.js" ] && pc_bull="[*]"
    while true; do
        local choice
        choice=$(show_whi_menu "Workflows & Automation  |  Use ↑/↓ to navigate, Enter to select" \
            "N8N"       "$n8_bull  n8n         — Automation Server (LAN HTTPS 8443)" \
            "PAPERCLIP" "$pc_bull  Paperclip   — Multi-Agent Virtual Company ([!] 2GB+ RAM)" \
            ""          "" \
            "BACK"      "<--  BACK TO MAIN MENU") || :
        case "$choice" in
            "") continue ;;
            N8N)       install_n8n ;;
            PAPERCLIP) install_paperclip ;;
            BACK|*)    return ;;
        esac
    done
}

menu_utilities() {
    local gm_bull="[ ]" pi_bull="[ ]" ol_bull="[ ]"
    is_installed "gemini-cli" && gm_bull="[*]"
    (is_installed "@earendil-works/pi-coding-agent" || is_installed "@mariozechner/pi-coding-agent") && pi_bull="[*]"
    command -v ollama >/dev/null 2>&1 && ol_bull="[*]"
    while true; do
        local choice
        choice=$(show_whi_menu "Developer Utilities  |  Use ↑/↓ to navigate, Enter to select" \
            "GEMINI"   "$gm_bull  Gemini CLI — Google AI Developer Tool" \
            "PI"       "$pi_bull  Pi         — Minimalist Coding Agent (M. Zechner)" \
            "OLLAMA"   "$ol_bull  Ollama     — Local LLM Runner (ARM)" \
            "GCP"      "[i]  GCP Bridge — SSH Tunnel for n8n" \
            ""         "" \
            "BACK"     "<--  BACK TO MAIN MENU") || return
        case "$choice" in
            "") continue ;;
            GEMINI)   install_gemini_cli ;;
            PI)       install_pi ;;
            OLLAMA)   install_ollama ;;
            GCP)      setup_n8n_gcp ;;
            BACK|*)  return ;;
        esac
    done
}

menu_services() {
    local pm2_bull="[ ]" sv_bull="[ ]"
    [ -n "$_HAS_PM2" ] && pm2_bull="[*]"
    [ -d "$SERVICE_DIR" ] || [ -d "$N8N_SERVICE_DIR" ] && sv_bull="[*]"
    while true; do
        local choice
        choice=$(show_whi_menu "System & Background Services  |  Use ↑/↓ to navigate, Enter to select" \
            "PM2"    "$pm2_bull  PM2         — Process Manager (Recommended)" \
            "NATIVE" "$sv_bull  Native      — Termux Services (sv)" \
            ""       "" \
            "BACK"   "<--  BACK TO MAIN MENU") || return
        case "$choice" in
            "") continue ;;
            PM2)    manage_pm2 ;;
            NATIVE) manage_service ;;
            BACK|*) return ;;
        esac
    done
}

menu_uninstall() {
    while true; do
        local choice
        choice=$(show_whi_menu "Uninstall Software  |  Use ↑/↓ to navigate, Enter to select" \
            "OPENCLAW"   "[-]  OpenClaw   — Remove AI Gateway" \
            "N8N"        "[-]  n8n        — Remove Automation Server" \
            "GEMINI"     "[-]  Gemini CLI — Remove Google AI Tool" \
            "HERMES"     "[-]  Hermes     — Remove Coding Agent" \
            "OLLAMA"     "[-]  Ollama     — Remove Local LLM Runner" \
            "PI"         "[-]  Pi         — Remove Coding Agent" \
            "PAPERCLIP"  "[-]  Paperclip  — Remove Workflow Server" \
            "NANOBOT"    "[-]  Nanobot    — Remove Python AI Agent" \
            ""           "" \
            "WIPE"       "[!]  WIPE ALL   — Reset Software Stack" \
            ""           "" \
            "BACK"       "<--  BACK TO MAIN MENU") || return
        case "$choice" in
            "") continue ;;
            OPENCLAW)
                confirm_destructive "This will remove the OpenClaw global package and background services." && { uninstall_openclaw; whiptail_msg "OpenClaw removed."; } ;;
            N8N)
                confirm_destructive "This will remove n8n and its watchdog." && { uninstall_n8n; whiptail_msg "n8n removed."; } ;;
            GEMINI)
                confirm_destructive "This will remove the Gemini CLI global package." && { uninstall_gemini; whiptail_msg "Gemini CLI removed."; } ;;
            HERMES)
                confirm_destructive "This will remove the Hermes agent installation." && { uninstall_hermes; whiptail_msg "Hermes removed."; } ;;
            OLLAMA)
                confirm_destructive "This will remove Ollama and downloaded models." && { uninstall_ollama; whiptail_msg "Ollama removed."; } ;;
            PI)
                confirm_destructive "This will remove the Pi Coding Agent." && { uninstall_pi; whiptail_msg "Pi removed."; } ;;
            PAPERCLIP)
                confirm_destructive "Paperclip soft-uninstall preserves source code and database. For deep uninstall (wipe everything), use UNINSTALL -> Wipe Software Stack." && { uninstall_paperclip; whiptail_msg "Paperclip removed (soft)."; } ;;
            NANOBOT)
                confirm_destructive "This will remove Nanobot AI." && { uninstall_nanobot; whiptail_msg "Nanobot AI removed."; } ;;
            WIPE)
                confirm_destructive "This will WIPE ALL applications and data. Core system packages are NOT removed." && { full_cleanup; whiptail_msg "All toolkit software removed."; } ;;
            BACK|*) return ;;
        esac
    done
}

menu_help() {
    whiptail_msg "${BLUE}Droid AI Toolkit v${VERSION}${NC}

${GREEN}AGENTS${NC}     — AI gateways and coding agents
  OpenClaw    Multi-channel AI gateway (Telegram, Slack, Discord)
  Hermes      Autonomous agent by Nous Research
  Nanobot     Lightweight Python agent with Claude

${GREEN}WORKFLOWS${NC}  — Automation servers
  n8n         Professional workflow automation — editor on https://<phone-ip>:8443
  Paperclip   Multi-agent virtual company (EXPERIMENTAL)

${GREEN}UTILITIES${NC}  — Developer tools
  Gemini CLI  Google's command-line AI assistant
  Pi          Minimalist coding agent by M. Zechner
  Ollama      Local LLM runner for ARM devices
  GCP Bridge  SSH tunnel to expose n8n publicly

${GREEN}COMPAT${NC}    — Version compatibility
  Tested      Which upstream versions this toolkit was verified against,
              and a paste-ready report if your version differs

${GREEN}SERVICES${NC}   — Background process management
  PM2         Recommended process manager
  Native      Termux native services (sv)

${YELLOW}TIP:${NC} Use [R] Repair to fix patches without re-downloading.
Use [U] Update to get the latest version + re-apply patches.
Never run native update commands (e.g. openclaw update)."
}

if [ "$N8N_CLI_MIGRATE" -eq 1 ]; then
    check_termux
    ensure_deps
    _n8n_apply_lan_https 0
    exit $?
fi

# --- MACHINE INTERFACE (--api) ---
# TOOLKIT_DIR was resolved at the top, and a piped launch has already fetched and
# re-executed a checkout by now (unless DROIDAI_NO_BOOTSTRAP=1).
if [ "$API_MODE" -eq 1 ]; then
    if [ -z "$TOOLKIT_DIR" ] || [ ! -d "$TOOLKIT_DIR/lib" ]; then
        printf '%s\n' '{"t":"error","code":2,"msg":"lib/ not found: --api must run from a toolkit checkout"}'
        exit 2
    fi
    if ! command -v jq >/dev/null 2>&1; then
        # The TUI installs this in ensure_deps(); the API cannot, because it has no terminal to
        # answer apt with. Say what is missing and how to fix it, so the app can show a screen
        # instead of "something went wrong".
        printf '%s\n' '{"t":"error","code":3,"msg":"jq is required for the --api interface","missing":"jq","hint":"apt install -y jq"}'
        exit 3
    fi
    # shellcheck source=lib/json.sh
    . "$TOOLKIT_DIR/lib/json.sh"
    # shellcheck source=lib/state.sh
    . "$TOOLKIT_DIR/lib/state.sh"
    # shellcheck source=lib/usage.sh
    . "$TOOLKIT_DIR/lib/usage.sh"
    # shellcheck source=lib/progress.sh
    . "$TOOLKIT_DIR/lib/progress.sh"
    # shellcheck source=lib/preflight.sh
    . "$TOOLKIT_DIR/lib/preflight.sh"
    # shellcheck source=lib/health.sh
    . "$TOOLKIT_DIR/lib/health.sh"
    # Termux rewrites "#!<anything>" shebangs through libtermux-exec, which the
    # interactive shell injects via LD_PRELOAD. RUN_COMMAND does not always carry
    # it, and then every shebang script dies with
    #   pm2: /usr/bin/env: bad interpreter: No such file or directory
    # because Android has no /usr/bin/env. node itself keeps working (real binary),
    # so the failure looks like "pm2 is broken" rather than "the environment is".
    # Observed on 8x: the supervisor's restart action failed exactly this way while
    # the same command worked over SSH.
    # It has to be set BEFORE the shell starts: exporting it from inside bash is too
    # late, because ld.so only reads LD_PRELOAD at process start. Measured on 8x:
    #   export inside bash          -> pm2: /usr/bin/env: bad interpreter
    #   LD_PRELOAD=... before bash  -> 6.0.14
    # So re-exec ourselves once with the preload in place. Without this, every
    # action that shells out to pm2/n8n/openclaw fails under RUN_COMMAND while the
    # same command works over SSH — which is exactly how it presented.
    if [ -f "$PREFIX/lib/libtermux-exec.so" ]; then
        case " ${LD_PRELOAD:-} " in
            *libtermux-exec.so*) ;;
            *)
                _env_bin="$PREFIX/bin/env"
                [ -x "$_env_bin" ] || _env_bin="env"
                exec "$_env_bin" LD_PRELOAD="$PREFIX/lib/libtermux-exec.so${LD_PRELOAD:+ $LD_PRELOAD}" \
                    "${BASH:-$PREFIX/bin/bash}" "$0" "${ORIGINAL_ARGS[@]}"
                ;;
        esac
    fi

    # Every step primitive. Globbed so adding a tool does not require editing
    # this list (and does not fail silently when someone forgets to).
    for _lib in "$TOOLKIT_DIR"/lib/steps/*.sh; do
        [ -f "$_lib" ] || continue
        # shellcheck source=/dev/null
        . "$_lib"
    done
    # shellcheck source=lib/runner.sh
    . "$TOOLKIT_DIR/lib/runner.sh"
    # Read by lib/steps/status.sh. Exported rather than passed as an arg so the step
    # contract (see actions/status.json) does not change shape for a caller-side wish.
    export DROIDAI_STATUS_FAST="$API_FAST"
    # Read by lib/runner.sh: capacity gates are advisory when the caller says so.
    export API_FORCE
    # shellcheck disable=SC2119  # api_dispatch reads the parsed API_* globals, not "$@"
    api_dispatch
    exit $?
fi

check_termux
ensure_deps

# The catalog menu (Phase 7). Sourced, not copied: it renders `--api list` and runs
# `--api run`, so the text menu and the app execute the same code.
if [ -f "${TOOLKIT_DIR:-}/lib/ui/tui.sh" ]; then
    # shellcheck source=lib/ui/tui.sh
    . "${TOOLKIT_DIR}/lib/ui/tui.sh"
fi

while true; do
    choice=$(show_whi_menu "Main Menu  |  Use ↑/↓ to navigate, Enter to select" \
        "AGENTS"     "AI Agents    — OpenClaw, Hermes, Nanobot" \
        "WORKFLOWS"  "Workflows    — n8n, Paperclip" \
        "UTILITIES"  "Developer    — Gemini CLI, Pi, Ollama, GCP Bridge" \
        "SERVICES"   "Background   — PM2, Native Services" \
        ""           "" \
        "ACTIONS"    "Catalog      — run any action (same code as the app)" \
        "COMPAT"     "[C]  Tested    — Versions verified & how to report" \
        "UNINSTALL"  "Uninstall    — Remove Tools & Reset" \
        "HELP"       "[?]  Help      — What each tool does" \
        ""           "" \
        "EXIT"       "[X]  EXIT TOOLKIT") || {
        # 2 = no terminal to draw the menu on. That is NOT a user cancellation:
        # exiting 0 there reported success for a run that did nothing at all.
        _menu_rc=$?
        if [ "$_menu_rc" -eq 2 ]; then
            error_msg "No interactive terminal available. Use --api list|status|run for the machine interface."
            exit 2
        fi
        exit 0
    }
    case "$choice" in
        "") continue ;;
        AGENTS)     menu_agents ;;
        WORKFLOWS)  menu_workflows ;;
        UTILITIES)  menu_utilities ;;
        SERVICES)   menu_services ;;
        ACTIONS)    tui_catalog_menu ;;
        COMPAT)     menu_compat ;;
        UNINSTALL)  menu_uninstall ;;
        HELP)       menu_help ;;
        EXIT|*)     exit 0 ;;
    esac
done