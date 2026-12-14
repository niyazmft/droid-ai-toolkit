#!/bin/bash
# lib/tools/ollama.sh -- Ollama install.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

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
