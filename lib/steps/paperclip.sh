#!/bin/bash
# lib/steps/paperclip.sh -- Paperclip is a standalone install with a PM2 server.

# The app's one-click remove is the soft path: stop the server, keep source and data.
# The TUI still offers deep removal (source + database) as its own choice.
step_paperclip_uninstall() {
    _paperclip_uninstall_soft
}
