#!/bin/bash
# lib/uninstall.sh -- per-tool uninstallers and the wipe-all path.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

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
