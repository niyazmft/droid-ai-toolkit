#!/bin/bash
# lib/steps/nanobot.sh -- Nanobot is installed with pip.

step_nanobot_uninstall() {
    _nanobot_uninstall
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
