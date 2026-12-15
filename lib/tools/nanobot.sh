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

    echo -e "\n${BLUE}${mode^}ing Nanobot AI...${NC}"
    smart_pkg_install python python-pip

    # Python on Termux does not ship setuptools by default; --no-build-isolation
    # requires it in the host environment. Install via pip, not apt.
    pip3 install setuptools wheel --quiet 2>>"$LOG_FILE" || true

    # Ensure jiter is pre-installed on armv8l/armv7l before any Anthropic-dependent package
    ensure_jiter_armv8l $(command -v pip3 || command -v pip || echo "python3 -m pip")

    if [ "$mode" == "reinstall" ]; then
        status_msg "Removing old Nanobot AI installation"
        pip3 uninstall -y nanobot-ai 2>/dev/null || true
        rm -rf "$HOME/.nanobot" 2>/dev/null || true
        success_msg
    fi

    status_msg "Installing nanobot-ai via pip"
    local mem_limit; mem_limit=$(get_mem_limit)
    # jiter is already extracted into site-packages above so --no-build-isolation
    # prevents pip from trying to compile it in its own isolated environment.
    if ! RUSTFLAGS="-C opt-level=2" CARGO_BUILD_JOBS=1 pip3 install nanobot-ai --no-build-isolation --no-cache-dir >> "$LOG_FILE" 2>&1; then
        warn_msg "pip install failed for nanobot-ai; see ${LOG_FILE}"
    fi
    success_msg

    # Verify
    if command -v nanobot >/dev/null 2>&1; then
        echo -e "\n${GREEN}Nanobot AI successfully ${mode}ed!${NC}"
        health_check "Nanobot" "command -v nanobot" || true
        echo -e "\n${YELLOW}NEXT STEPS:${NC}"
        echo -e "1. Run interactively: ${BLUE}nanobot --help${NC}"
        echo -e "2. Or start background service via ${BLUE}SERVICES${NC} -> ${BLUE}PM2${NC} menu."
    else
        echo -e "\n${YELLOW}Nanobot AI installation may be incomplete.${NC}"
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
