#!/bin/bash
# lib/steps/paperclip.sh -- Paperclip is a standalone install with a PM2 server.

# The app's one-click remove is the soft path: stop the server, keep source and data.
# The TUI still offers deep removal (source + database) as its own choice.
step_paperclip_uninstall() {
    _paperclip_uninstall_soft
}

# step_paperclip_install -- install, or update with the user's configs preserved.
# The standalone installer has no mode flags and wipes ~/paperclip, so update is
# implemented here as backup -> script -> restore. auto means "update if installed".
step_paperclip_install() {
    local step="$1" params="${3:-}" mode
    [ -n "$params" ] || params='{}'
    mode=$(printf '%s' "$params" | jq -r '.mode // "auto"')
    _paperclip_install "$mode"
}

# step_paperclip_repair -- patches, PostgreSQL and PM2, without reinstalling.
step_paperclip_repair() {
    _paperclip_repair
}

# step_paperclip_start -- PostgreSQL and PM2 only. This is the Start button: no patches,
# no reinstall, no data changes.
step_paperclip_start() {
    _paperclip_start
}

# step_paperclip_stop -- the app's Stop: stop the server and drop its PM2 entry, keep
# source and database. PostgreSQL is shared and is deliberately left running.
step_paperclip_stop() {
    _paperclip_stop
    echo "Paperclip stopped; source and database are kept"
    return 0
}

# step_paperclip_verify -- the server is actually online in PM2, not merely present.
step_paperclip_verify() {
    command -v pm2 >/dev/null 2>&1 || { echo "pm2 is not installed"; return 1; }
    if pm2 jlist 2>/dev/null | jq -e '.[] | select(.name == "paperclip" and .pm2_env.status == "online")' >/dev/null 2>&1; then
        echo "paperclip is online in PM2"
        return 0
    fi
    echo "paperclip is not online in PM2"
    return 1
}
