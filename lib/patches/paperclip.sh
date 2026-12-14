#!/bin/bash
# lib/patches/paperclip.sh -- Paperclip's Android patches.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

create_sqlite3_stub() {
    local SQLITE3_DIR="$HOME/paperclip/node_modules/.pnpm/sqlite3@5.1.7/node_modules/sqlite3"
    [ -d "$SQLITE3_DIR" ] || return 0
    [ ! -f "$SQLITE3_DIR/build/node_sqlite3.node" ] || return 0

    mkdir -p "$SQLITE3_DIR/build" "$SQLITE3_DIR/lib"
    cat > "$SQLITE3_DIR/package.json" << 'PKGEOF'
{"name":"sqlite3","version":"5.1.7","main":"./lib/sqlite3.js","type":"commonjs"}
PKGEOF
    cat > "$SQLITE3_DIR/lib/sqlite3.js" << 'JSEOF'
const Database = function() {};
Database.prototype.run = function() { return this; };
Database.prototype.get = function() { return this; };
Database.prototype.all = function() { return []; };
Database.prototype.close = function() {};
Database.prototype.serialize = function(fn) { if (fn) fn(); };
Database.prototype.parallelize = function(fn) { if (fn) fn(); };
module.exports = Database;
module.exports.Database = Database;
JSEOF
    cp "$SQLITE3_DIR/lib/sqlite3.js" "$SQLITE3_DIR/index.js"
    cp "$SQLITE3_DIR/lib/sqlite3.js" "$SQLITE3_DIR/build/node_sqlite3.node"
}

patch_paperclip() {
    local silent=$1
    [ -f "$HOME/paperclip/server/dist/index.js" ] || return 0

    # Path redirection: /tmp -> ~/.tmp, /usr/local/bin -> $PREFIX/bin
    if [[ "$silent" != "silent" ]]; then
        execute "sed -i 's|/tmp/|${HOME}/.tmp/|g; s|/usr/local/bin|${PREFIX}/bin|g' '${HOME}/paperclip/server/dist/index.js'" "Patching Paperclip paths"
    else
        sed -i 's|/tmp/|'"${HOME}"'/.tmp/|g; s|/usr/local/bin|"'"${PREFIX}"'/bin|g' "$HOME/paperclip/server/dist/index.js" 2>/dev/null || true
    fi

    # Repair workspace symlinks (pnpm v9 may not create them on Android)
    if [ -d "$HOME/paperclip/node_modules/.pnpm" ]; then
        find -L "$HOME/paperclip/node_modules/.bin" -type l -delete 2>/dev/null || true
        mkdir -p "$HOME/paperclip/node_modules/@paperclipai"
        local -a PC_NAMES=(
            db shared adapter-utils mcp-server skills-catalog plugin-sdk
            adapter-acpx-local adapter-claude-local adapter-codex-local
            adapter-cursor-cloud adapter-cursor-local adapter-gemini-local
            adapter-grok-local adapter-openclaw-gateway adapter-opencode-local
            adapter-pi-local create-paperclip-plugin plugin-fake-sandbox
            plugin-workspace-diff
        )
        local -a PC_PATHS=(
            packages/db packages/shared packages/adapter-utils packages/mcp-server
            packages/skills-catalog packages/plugins/sdk
            packages/adapters/acpx-local packages/adapters/claude-local
            packages/adapters/codex-local packages/adapters/cursor-cloud
            packages/adapters/cursor-local packages/adapters/gemini-local
            packages/adapters/grok-local packages/adapters/openclaw-gateway
            packages/adapters/opencode-local packages/adapters/pi-local
            packages/plugins/create-paperclip-plugin
            packages/plugins/paperclip-plugin-fake-sandbox
            packages/plugins/plugin-workspace-diff
        )
        local i _name _path
        for i in "${!PC_NAMES[@]}"; do
            _name="${PC_NAMES[$i]}"
            _path="${PC_PATHS[$i]}"
            if [ -d "$HOME/paperclip/$_path" ]; then
                local _dest="$HOME/paperclip/node_modules/@paperclipai/$_name"
                if [ "$(readlink "$_dest" 2>/dev/null)" != "../../$_path" ]; then
                    ln -sf "../../$_path" "$_dest" 2>/dev/null || true
                fi
            fi
        done
    fi

    create_sqlite3_stub
}
