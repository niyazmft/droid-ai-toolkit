#!/bin/bash
# lib/tools/pi.sh -- Pi coding agent install.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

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
