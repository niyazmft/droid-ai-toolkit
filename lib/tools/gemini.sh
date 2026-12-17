#!/bin/bash
# lib/tools/gemini.sh -- Gemini CLI install.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

install_gemini_cli() {
    local mode="install"
    if is_installed "gemini-cli"; then
        local choice
        choice=$(show_whi_menu "Gemini CLI is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"   "[R]  Repair (re-apply the Android patch)" \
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
        confirm_action "Install Gemini CLI" || return 0
    fi

    if [ "$mode" = "repair" ]; then
        tui_run_action gemini.repair --fresh
    else
        tui_run_action gemini.install --fresh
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
