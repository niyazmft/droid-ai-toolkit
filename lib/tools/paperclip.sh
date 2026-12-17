#!/bin/bash
# lib/tools/paperclip.sh -- Paperclip install (delegates to its standalone script).
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# --- 10. PAPERCLIP INSTALLATION (EXPERIMENTAL) ---
install_paperclip() {
    local mode="install"
    if [ -f "$HOME/paperclip/server/dist/index.js" ]; then
        local choice
        choice=$(show_whi_menu "Paperclip is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"  "[R]  Repair (restart & re-apply patches)" \
            "UPDATE"  "[U]  Reinstall v0.3.1 (preserve configs)" \
            ""        "" \
            "BACK"    "<--  BACK TO WORKFLOWS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="update" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Paperclip v0.3.1 (free, self-hosted; ~2GB RAM required)" || return 0
    fi

    # The specs own the work and never run pm2 kill, so OpenClaw, Hermes and n8n keep
    # running. Do not force the capacity gate silently: show the numbers and make the
    # user answer, exactly like the app's "Install anyway" dialog. Repair does not
    # reinstall or resolve dependencies, so it does not need this gate.
    local force=""
    if [ "$mode" != "repair" ]; then
        local need_mem=1800 need_disk=4000 mem disk
        mem=$(pf_mem_available_mb 2>/dev/null || echo 0)
        disk=$(pf_disk_free_mb 2>/dev/null || echo 0)
        if [ "${mem:-0}" -lt "$need_mem" ] || [ "${disk:-0}" -lt "$need_disk" ]; then
            warn_msg "Paperclip needs about ${need_mem} MB RAM and ${need_disk} MB disk."
            warn_msg "This device has ${mem:-0} MB available and ${disk:-0} MB free."
            confirm_action "Install anyway?" || return 0
            force="--force"
        fi
    fi

    if [ "$mode" = "repair" ]; then
        tui_run_action paperclip.repair --fresh
    elif [ "$mode" = "update" ]; then
        if [ -n "$force" ]; then
            tui_run_action paperclip.install --fresh --force --arg mode=update
        else
            tui_run_action paperclip.install --fresh --arg mode=update
        fi
    else
        if [ -n "$force" ]; then
            tui_run_action paperclip.install --fresh --force
        else
            tui_run_action paperclip.install --fresh
        fi
    fi
    wait_to_continue
}

# _paperclip_stop -- stop the service/process and drop the PM2 entry.
# PostgreSQL is shared and is deliberately not touched.
_paperclip_stop() {
    execute "sv down '$PAPERCLIP_SERVICE_DIR' 2>/dev/null || true" "Stopping Paperclip service"
    pkill -9 -f "node.*server/dist/index.js" 2>/dev/null || true
    if command -v pm2 >/dev/null 2>&1; then
        pm2 delete paperclip >/dev/null 2>&1 || true
        pm2 save >/dev/null 2>&1 || true
    fi
}

# _paperclip_uninstall_soft -- the app's one-click remove: keep source and database.
_paperclip_uninstall_soft() {
    _paperclip_stop
    echo "Paperclip stopped. Source ($HOME/paperclip) and the database are preserved."
    return 0
}

# _paperclip_resolve_script -- the standalone installer, from the checkout first.
# The same script the app runs; it has no mode flags (install/update are the caller's
# responsibility; repair is a toolkit step and does not run it).
_paperclip_resolve_script() {
    local SCRIPT="" candidate
    local -a candidates=(
        "${TOOLKIT_DIR:-}/paperclip_manual_install.sh"
        "$HOME/droid-ai-toolkit/paperclip_manual_install.sh"
        "$HOME/paperclip_manual_install.sh"
        "$HOME/droid-ai-toolkit-main/paperclip_manual_install.sh"
        "$HOME/droid-ai-toolkit/assets/paperclip_manual_install.sh"
    )
    for candidate in "${candidates[@]}"; do
        [ -n "$candidate" ] || continue
        if [ -f "$candidate" ]; then SCRIPT="$candidate"; break; fi
    done
    if [ -z "$SCRIPT" ]; then
        SCRIPT="$HOME/paperclip_manual_install.sh"
        if ! curl -fsSL "https://raw.githubusercontent.com/niyazmft/droid-ai-toolkit/main/paperclip_manual_install.sh" \
            -o "$SCRIPT" 2>>"${LOG_FILE:-/dev/null}"; then
            echo "could not download paperclip_manual_install.sh"
            echo "get it from https://raw.githubusercontent.com/niyazmft/droid-ai-toolkit/main/paperclip_manual_install.sh"
            return 1
        fi
    fi
    printf '%s' "$SCRIPT"
}

# _paperclip_backup_configs -- the user data the standalone installer wipes.
_paperclip_backup_configs() {
    local backup="$HOME/.paperclip_backup_$(date +%Y%m%d%H%M%S)"
    mkdir -p "$backup" || return 1
    [ -d "$HOME/paperclip/instances/default" ] && cp -R "$HOME/paperclip/instances/default" "$backup/" 2>/dev/null || true
    [ -d "$HOME/paperclip/config" ] && cp -R "$HOME/paperclip/config" "$backup/" 2>/dev/null || true
    [ -f "$HOME/paperclip/ecosystem.config.cjs" ] && cp "$HOME/paperclip/ecosystem.config.cjs" "$backup/" 2>/dev/null || true
    printf '%s' "$backup"
}

_paperclip_restore_configs() {
    local backup="$1"
    [ -n "$backup" ] && [ -d "$backup" ] || return 0
    # The installer recreates ~/paperclip from scratch, but not every path the
    # backup needs (a fresh clone has no instances/ until setup runs).
    mkdir -p "$HOME/paperclip/instances" 2>/dev/null || true
    [ -d "$backup/default" ] && cp -R "$backup/default" "$HOME/paperclip/instances/" 2>/dev/null || true
    [ -d "$backup/config" ] && cp -R "$backup/config" "$HOME/paperclip/" 2>/dev/null || true
    [ -f "$backup/ecosystem.config.cjs" ] && cp "$backup/ecosystem.config.cjs" "$HOME/paperclip/" 2>/dev/null || true
    rm -rf "$backup"
}

# _paperclip_install [auto|install|update] -- run the standalone installer.
# auto treats an existing server/dist as an update (backup/restore); update forces
# the backup. A failed script leaves the backup in place, as the menu always did.
_paperclip_install() {
    local mode="${1:-auto}" script="" rc=0 backup=""
    script=$(_paperclip_resolve_script) || return 1
    if [ "$mode" = "update" ] || { [ "$mode" = "auto" ] && [ -f "$HOME/paperclip/server/dist/index.js" ]; }; then
        backup=$(_paperclip_backup_configs) || { echo "could not back up Paperclip configs"; return 1; }
        echo "backed up Paperclip configs to $backup"
    fi
    bash "$script"
    rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$backup" ]; then
        _paperclip_restore_configs "$backup"
        echo "restored Paperclip configs"
    elif [ "$rc" -ne 0 ] && [ -n "$backup" ]; then
        echo "installer failed (rc=$rc); configs remain at $backup"
    fi
    return "$rc"
}

# _paperclip_start -- make sure PostgreSQL is up, then (re)create the PM2 entry.
#
# Extracted from _paperclip_repair so the app's Start button can start Paperclip
# without re-applying patches. Repair still applies the patches first and then calls
# this, so both paths launch the server the same way.
_paperclip_start() {
    if [ ! -d "$HOME/paperclip" ]; then
        echo "Paperclip is not installed at $HOME/paperclip"
        return 1
    fi

    echo "checking PostgreSQL"
    if ! safe_timeout 3 psql -d postgres -c "SELECT 1" >/dev/null 2>&1; then
        local stale_pid
        stale_pid=$(pgrep -f "postgres -D $PREFIX/var/lib/postgresql" 2>/dev/null || true)
        if [ -n "$stale_pid" ]; then
            kill "$stale_pid" 2>/dev/null || true
            sleep 1
        fi
        rm -f "$PREFIX/var/lib/postgresql/postmaster.pid" "$PREFIX/tmp/.s.PGSQL.5432"* 2>/dev/null || true
        pg_ctl -D "$PREFIX/var/lib/postgresql" start -l "$HOME/paperclip/postgres.log" >/dev/null 2>&1 || true
        sleep 2
    fi

    command -v pm2 >/dev/null 2>&1 || { echo "pm2 is not installed"; return 1; }
    pm2 delete paperclip >/dev/null 2>&1 || true
    pkill -f "paperclipai" 2>/dev/null || true
    sleep 1
    cd "$HOME/paperclip" || { echo "cannot cd to $HOME/paperclip"; return 1; }
    DATABASE_URL='postgres://paperclip:paperclip@localhost:5432/paperclip' NODE_ENV='production' \
        NODE_OPTIONS='--max-old-space-size=1024' PAPERCLIP_MIGRATION_AUTO_APPLY='true' \
        PAPERCLIP_HOME="$HOME/paperclip" \
        pm2 start npm --name paperclip --interpreter none -- run paperclipai -- run || return 1
    pm2 save >/dev/null 2>&1 || true
    echo "Paperclip started in PM2"
    return 0
}

# _paperclip_repair -- re-apply patches, then start (no reinstall).
_paperclip_repair() {
    if [ ! -d "$HOME/paperclip" ]; then
        echo "Paperclip is not installed at $HOME/paperclip"
        return 1
    fi
    apply_patches "" paperclip || return 1
    _paperclip_start
}

# --- 11. SERVICE MANAGEMENT ---
