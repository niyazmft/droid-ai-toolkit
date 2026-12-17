#!/bin/bash

# ==============================================================================
# DROID AI TOOLKIT (Termux)
# Version: 1.19.0
# Purpose: Install and manage AI tools (OpenClaw, Gemini CLI, n8n, Ollama,
#          Hermes, Paperclip) on Android via Termux with kernel patches and path fixes.
# ==============================================================================

# Do NOT enable set -e. This is an interactive installer with deliberate
# fallbacks (e.g. Hermes upstream installer failure → manual pip fallback).
# set -e would kill the shell mid-install and return user to the prompt
# without any error message, making debugging impossible on-device.
# set -o pipefail is also avoided for the same reason.

# --- 1. COLORS & GLOBALS ---
VERSION="1.19.0"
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
# The shim directory. $PREFIX/bin on a device; DROIDAI_BIN_DIR lets an isolated
# test HOME write its shims into its own bin instead of overwriting the real ones.
TERMUX_BIN="${DROIDAI_BIN_DIR:-$PREFIX/bin}"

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

# --- MODULES ---
# The tool implementations live in lib/ and are sourced by both frontends: the text
# menu below and the app's `--api` runner (which loads its step primitives after this).
# `core` first, then patches/tools/services; order only matters for readability, because
# these files define functions and simple constants.
if [ -z "${TOOLKIT_DIR:-}" ] || [ ! -d "$TOOLKIT_DIR/lib/core" ]; then
    printf 'Error: toolkit modules not found. Run from the checkout, or unset DROIDAI_NO_BOOTSTRAP.\n' >&2
    exit 1
fi
for _droidai_module in \
    "$TOOLKIT_DIR"/lib/core/*.sh \
    "$TOOLKIT_DIR"/lib/patches/*.sh \
    "$TOOLKIT_DIR"/lib/tools/*.sh \
    "$TOOLKIT_DIR"/lib/services/*.sh \
    "$TOOLKIT_DIR"/lib/uninstall.sh \
    "$TOOLKIT_DIR"/lib/menus.sh; do
    [ -f "$_droidai_module" ] || continue
    # shellcheck source=/dev/null
    . "$_droidai_module"
done
unset _droidai_module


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
