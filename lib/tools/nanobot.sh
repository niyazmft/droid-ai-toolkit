#!/bin/bash
# lib/tools/nanobot.sh -- Nanobot install.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

install_nanobot() {
    # Architecture guard: armv8l/armv7l cannot build or load jiter (glibc wheels,
    # maturin rejects armv8l). Nanobot depends on anthropic → jiter.
    local arch; arch="$(uname -m)"
    if [ "$arch" = "armv8l" ] || [ "$arch" = "armv7l" ]; then
        echo -e "\n${YELLOW}ℹ️  Nanobot AI is not supported on ${arch}.${NC}"
        echo -e "   Reason: jiter (a dependency of anthropic/nanobot) requires ${NC}"
        echo -e "   Rust compilation via maturin, which does not support the ${NC}"
        echo -e "   ${arch} architecture in upstream wheels.${NC}"
        echo -e "   Workaround: Run Nanobot on a device with aarch64 or x86_64.${NC}"
        wait_to_continue
        return 0
    fi

    local nb_cmd=""
    nb_cmd=$(type -P nanobot 2>/dev/null || true)
    local mode="install"

    if [ -n "$nb_cmd" ]; then
        local choice
        choice=$(show_whi_menu "Nanobot AI is already installed  |  Use ↑/↓ and Enter" \
            "REINSTALL" "[R]  Reinstall (clean slate)" \
            "UPDATE"    "[U]  Update (refresh package)" \
            ""          "" \
            "BACK"      "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REINSTALL) mode="reinstall" ;;
            UPDATE) mode="update" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Nanobot AI" || return 0
    fi

    # One implementation: the spec the app runs. --fresh makes the prepare step and
    # the pip install run even when a previous checkpoint says they are done; the
    # reinstall mode is a --arg, not a second action.
    if [ "$mode" = "reinstall" ]; then
        tui_run_action nanobot.install --fresh --arg mode=reinstall
    else
        tui_run_action nanobot.install --fresh
    fi
    wait_to_continue
}

# _nanobot_uninstall -- stop the process, uninstall the pip package, remove its data.
#
# The engine's own argv contains "nanobot.uninstall"; use the exact process name and
# the bin path rather than a broad `pkill -f nanobot`, which would kill this run.
_nanobot_uninstall() {
    pkill -9 -x nanobot 2>/dev/null || true
    pkill -9 -f 'bin/nanobot' 2>/dev/null || true
    local pipc
    pipc=$(command -v pip3 || command -v pip || true)
    if [ -n "$pipc" ]; then
        "$pipc" uninstall -y nanobot-ai >/dev/null 2>&1 || true
    fi
    rm -rf "$HOME/.nanobot" 2>/dev/null || true
    echo "Nanobot AI removed."
    return 0
}
