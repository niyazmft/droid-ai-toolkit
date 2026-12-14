#!/bin/bash
# lib/tools/gemini.sh -- Gemini CLI install.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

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
