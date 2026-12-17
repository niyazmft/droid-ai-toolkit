#!/bin/bash
# lib/services/native.sh -- Termux `sv` service files.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

manage_service() {
    while true; do
        local choice
        choice=$(show_whi_menu "Native Background Services  |  Use ↑/↓ to navigate, Enter to select" \
            "OPENCLAW-SETUP"   "[+]  OpenClaw   — Enable/Setup Service" \
            "OPENCLAW-REMOVE"  "[-]  OpenClaw   — Disable/Remove Service" \
            "N8N-SETUP"        "[+]  n8n        — Enable/Setup Native Service" \
            "N8N-REMOVE"       "[-]  n8n        — Disable/Remove Native Service" \
            ""                 "" \
            "BACK"             "<--  BACK TO SERVICES MENU") || return
        case "$choice" in
            "") continue ;;
            OPENCLAW-SETUP)  whiptail_confirm "Set up OpenClaw background service?" && { setup_service_files; whiptail_msg "OpenClaw service configured."; } ;;
            OPENCLAW-REMOVE) whiptail_confirm "Remove OpenClaw background service?" && { remove_service_files; whiptail_msg "OpenClaw service removed."; } ;;
            N8N-SETUP)       whiptail_confirm "Set up n8n background service?" && { setup_n8n_service_files; whiptail_msg "n8n service configured."; } ;;
            N8N-REMOVE)      whiptail_confirm "Remove n8n background service?" && { remove_n8n_service_files; whiptail_msg "n8n service removed."; } ;;
            BACK|*)           return ;;
        esac
    done
}

setup_service_files() {
    if [ ! -f "$TERMUX_BIN/openclaw" ]; then error_msg "OpenClaw is not installed."; return; fi
    local SAFE_LIMIT=$(get_mem_limit)
    status_msg "Creating OpenClaw service files"
    mkdir -p "$SERVICE_DIR/log" "$HOME/.openclaw/logs"

cat <<EOF > "$SERVICE_DIR/run"
#!/bin/bash
termux-wake-lock
TERMUX_BIN='${TERMUX_BIN}'
HOME='${HOME}'
export PATH="\$TERMUX_BIN:\$HOME/.local/share/pnpm:\$PATH"
export npm_execpath="\$TERMUX_BIN/npm"
export NODE_OPTIONS="--dns-result-order=ipv4first --max-old-space-size=${SAFE_LIMIT}"
# Android reports ctime as birthtime, which breaks OpenClaw's "has this file
# changed?" guards. Load the emulation shim when the toolkit installed one.
[ -f "\$HOME/.openclaw/btime-shim.cjs" ] && export NODE_OPTIONS="\$NODE_OPTIONS --require \$HOME/.openclaw/btime-shim.cjs"
export OPENCLAW_TMP="\$HOME/.openclaw/tmp"
PNPM_NODE_PATH=""
if command -v pnpm >/dev/null 2>&1; then
    PNPM_NODE_PATH="\$(pnpm root -g 2>/dev/null)"
fi
export NODE_PATH="${PREFIX}/lib/node_modules\${PNPM_NODE_PATH:+:\$PNPM_NODE_PATH}"
rm -f "\$HOME/.openclaw/tmp/openclaw.lock" "\$PREFIX/var/run/crond.pid"
pkill -9 -f "openclaw gateway run" 2>/dev/null || true
sleep 5
exec openclaw gateway run 2>&1
EOF
    echo -e "#!/bin/bash\nexec svlogd -tt \$HOME/.openclaw/logs" > "$SERVICE_DIR/log/run"
    chmod +x "$SERVICE_DIR/run" "$SERVICE_DIR/log/run"
    success_msg
    echo -e "${GREEN}\nOpenClaw native service configured!${NC} Manage with: sv up/down openclaw"
}

setup_n8n_service_files() {
    if ! command -v n8n >/dev/null 2>&1; then error_msg "n8n is not installed."; return; fi
    status_msg "Creating n8n service files"
    mkdir -p "$N8N_SERVICE_DIR/log" "$HOME/.n8n/logs"

    cat <<EOF > "$N8N_SERVICE_DIR/run"
#!/bin/bash
termux-wake-lock
export TERMUX_BIN='$TERMUX_BIN'
export PATH="\$TERMUX_BIN:\$PATH"
export HOME='$HOME'
[ -f "\$HOME/n8n_server/config/n8n.env" ] && set -a && source "\$HOME/n8n_server/config/n8n.env" && set +a
pkill -9 -f "n8n start" 2>/dev/null || true
sleep 2

# The n8n listener is loopback-only; nginx is the LAN TLS terminator.
NGINX_CONF="\$HOME/n8n_server/config/nginx.conf"
NGINX_PID=""
if [ -f "\$NGINX_CONF" ] && command -v nginx >/dev/null 2>&1 \
   && ! pgrep -f "nginx.*n8n_server/config/nginx.conf" >/dev/null; then
    nginx -c "\$NGINX_CONF" -g 'daemon off;' &
    NGINX_PID=\$!
    sleep 1
fi

n8n start &
N8N_PID=\$!
cleanup() {
    [ -n "\$N8N_PID" ] && kill "\$N8N_PID" 2>/dev/null
    [ -n "\$NGINX_PID" ] && kill "\$NGINX_PID" 2>/dev/null
}
trap cleanup TERM INT EXIT
wait "\$N8N_PID"
EOF
    echo -e "#!/bin/bash\nexec svlogd -tt \$HOME/.n8n/logs" > "$N8N_SERVICE_DIR/log/run"
    chmod +x "$N8N_SERVICE_DIR/run" "$N8N_SERVICE_DIR/log/run"
    success_msg
    echo -e "${GREEN}\nn8n native service configured!${NC} Manage with: sv up/down n8n"
}

remove_service_files() {
    execute "sv down '$SERVICE_DIR' 2>/dev/null || true" "Stopping service"
    execute "rm -rf '$SERVICE_DIR'" "Removing configuration"
}

remove_n8n_service_files() {
    execute "sv down '$N8N_SERVICE_DIR' 2>/dev/null || true" "Stopping n8n service"
    execute "rm -rf '$N8N_SERVICE_DIR'" "Removing n8n service configuration"
}
