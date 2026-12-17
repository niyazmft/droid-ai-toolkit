#!/bin/bash
# lib/services/pm2.sh -- PM2 management and the boot/resurrect hook.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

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
