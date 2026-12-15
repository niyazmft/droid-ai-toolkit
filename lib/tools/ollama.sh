#!/bin/bash
# lib/tools/ollama.sh -- Ollama install.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

install_ollama() {
    if is_installed "ollama"; then
        local choice
        choice=$(show_whi_menu "Ollama is already installed  |  Use ↑/↓ and Enter" \
            "REINSTALL" "[R]  Reinstall (reset package)" \
            "UPDATE"    "[U]  Update (refresh package list)" \
            ""          "" \
            "BACK"      "<--  BACK TO UTILITIES MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REINSTALL|UPDATE) : ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Ollama" || return 0
    fi

    # pkg install is idempotent; --fresh re-runs it instead of skipping a checkpoint.
    tui_run_action ollama.install --fresh
    wait_to_continue
}

# _ollama_uninstall -- stop the server/PM2 entry and remove the pkg package.
#
# Ollama is a Termux package, not a pnpm tool project, so step_uninstall_tool cannot
# remove it (the app's spec used to try, and failed). Models in ~/.ollama are kept:
# the menu has always said so, and they can be gigabytes.
_ollama_uninstall() {
    if command -v pm2 >/dev/null 2>&1; then
        pm2 delete ollama >/dev/null 2>&1 || true
    fi
    # Exact name / serve pattern: the engine's own argv contains "ollama.uninstall",
    # so a broad `pkill -f ollama` would kill this run.
    pkill -9 -x ollama 2>/dev/null || true
    pkill -9 -f 'ollama serve' 2>/dev/null || true
    if dpkg -s ollama >/dev/null 2>&1; then
        execute "pkg uninstall -y ollama" "Uninstalling Ollama package" || return 1
    else
        echo "Ollama is not installed via pkg — skipping package removal."
        if command -v ollama >/dev/null 2>&1; then
            echo "warning: ollama is still on PATH; remove it manually."
        fi
    fi
    echo "Downloaded models in ~/.ollama are preserved."
    return 0
}
