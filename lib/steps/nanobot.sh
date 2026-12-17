#!/bin/bash
# lib/steps/nanobot.sh -- Nanobot is installed with pip.

step_nanobot_uninstall() {
    _nanobot_uninstall
}

# step_nanobot_start -- the TUI's "Start Nanobot" as a step the app can call.
step_nanobot_start() {
    local bin pid
    bin=$(command -v nanobot 2>/dev/null) || { echo "nanobot is not installed"; return 1; }
    command -v pm2 >/dev/null 2>&1 || { echo "pm2 is not installed"; return 1; }

    pm2 delete nanobot >/dev/null 2>&1 || true
    pm2 start "$bin" --name nanobot --interpreter none 2>&1 | tail -3
    pm2 save >/dev/null 2>&1 || true

    sleep 4
    pid=$(pm2 jlist 2>/dev/null | jq -r '.[] | select(.name == "nanobot") | .pid // empty' 2>/dev/null | head -1)
    if [ -z "$pid" ] || [ "$pid" = "0" ]; then
        echo "nanobot did not get a real pid"
        return 1
    fi
    echo "nanobot running: pid=$pid"
    return 0
}

# step_nanobot_prepare -- reinstall's clean slate, without a second action.
#
# The TUI's Reinstall choice passes --arg mode=reinstall; install/update leave the
# existing package and data alone and let pip update it. The app's one action sends
# no mode, so it is an install/update.
step_nanobot_prepare() {
    local step="$1" params="${3:-}" mode
    [ -n "$params" ] || params='{}'
    mode=$(printf '%s' "$params" | jq -r '.mode // empty')
    if [ "$mode" = "reinstall" ]; then
        echo "reinstall: removing the existing Nanobot package and data"
        _nanobot_uninstall
    else
        echo "install/update: keeping the existing package"
    fi
    return 0
}
