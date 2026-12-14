#!/bin/bash
# lib/tools/zulip.sh -- the Zulip plugin sub-menu.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# --- ZULIP PLUGIN MANAGEMENT ---
# Sub-menu for installing/updating/uninstalling the Zulip plugin.
# OpenClaw must already be installed.
manage_zulip_plugin() {
    command -v openclaw >/dev/null 2>&1 || { error_msg "OpenClaw is not installed"; wait_to_continue; return 0; }

    local choice
    choice=$(show_whi_menu "Zulip Plugin  |  Use ↑/↓ and Enter" \
        "INSTALL"   "[I]  Install Latest" \
        "UPDATE"    "[U]  Update to Latest" \
        "VERSION"   "[S]  Install Specific Version" \
        "UNINSTALL" "[X]  Uninstall" \
        ""          "" \
        "BACK"      "<--  BACK TO OPENCLAW MENU") || return 0

    case "$choice" in
        "") return 0 ;;
        INSTALL)
            status_msg "Installing Zulip plugin (latest)"
            openclaw plugins install clawhub:@niyazmft/openclaw-zulip 2>&1 | tee -a "$LOG_FILE"
            success_msg
            ;;
        UPDATE)
            status_msg "Updating Zulip plugin to latest"
            openclaw plugins update zulip 2>&1 | tee -a "$LOG_FILE" || \
                openclaw plugins install clawhub:@niyazmft/openclaw-zulip@latest 2>&1 | tee -a "$LOG_FILE"
            success_msg
            ;;
        VERSION)
            local zulip_ver=""
            if command -v gum >/dev/null 2>&1; then
                zulip_ver=$(gum input --placeholder "2026.7.0" --prompt "Enter Zulip version: ")
            else
                echo -ne "${BLUE}Enter Zulip version (e.g. 2026.7.0): ${NC}"
                read -r zulip_ver
            fi
            if [ -z "$zulip_ver" ]; then
                warn_msg "No version entered — aborting"
                return 0
            fi
            status_msg "Installing Zulip plugin ${zulip_ver}"
            openclaw plugins install "clawhub:@niyazmft/openclaw-zulip@${zulip_ver}" 2>&1 | tee -a "$LOG_FILE"
            success_msg
            ;;
        UNINSTALL)
            confirm_action "Uninstall Zulip plugin" || return 0
            status_msg "Uninstalling Zulip plugin"
            openclaw plugins uninstall zulip 2>&1 | tee -a "$LOG_FILE"
            success_msg
            ;;
        BACK|*) return 0 ;;
    esac

    wait_to_continue
}

# --- 4.1. PATCH ENGINE ---
# Modular patch functions: each handles one tool's Android-specific fixes.
# Called individually or via apply_patches() coordinator.
#
# Every patch here edits a file inside the installed package. When upstream
# renames a chunk or reformats a function, the patch does nothing while the
# repair still reports success. That is not hypothetical: on OpenClaw 2026.9.8
# four patches no-op'd exactly that way —
#   plugin-module-loader-cache-*.js       renamed to *.mjs
#   doctor-session-sqlite-restore-*.js    removed
#   openclaw/node_modules/koffi           never created in pnpm's layout
#   the workspace bootstrap code          moved out of workspace-*.js
# and the only way that was discovered was by reading the installed files by
# hand. So patches resolve their target through patch_find_first() and call
# patch_missing() when it is absent; apply_patches() prints the total at the end.
PATCH_STALE=()
