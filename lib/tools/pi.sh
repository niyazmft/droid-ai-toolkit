#!/bin/bash
# lib/tools/pi.sh -- Pi coding agent install.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

install_pi() {
    local mode="install"
    if is_installed "@earendil-works/pi-coding-agent" || is_installed "@mariozechner/pi-coding-agent"; then
        local choice
        choice=$(show_whi_menu "Pi Coding Agent is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"   "[R]  Repair (regenerate the Termux context)" \
            "UPDATE"   "[U]  Update to Latest (full re-install)" \
            ""         "" \
            "BACK"     "<--  BACK TO UTILITIES MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="update" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Pi Coding Agent" || return 0
    fi

    # The same specs the app runs. --fresh re-runs the context step on Repair and lets
    # step_pnpm_tool pick up a newer latest on Update.
    if [ "$mode" = "repair" ]; then
        tui_run_action pi.repair --fresh
    else
        tui_run_action pi.install --fresh
    fi
    wait_to_continue
}

# --- 6. GEMINI CLI INSTALLATION ---
