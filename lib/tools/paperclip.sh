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

# --- 11. SERVICE MANAGEMENT ---
