#!/bin/bash
# lib/tools/hermes_zulip.sh -- the Hermes Zulip platform plugin.
#
# This is NOT the OpenClaw plugin managed by manage_zulip_plugin(): Hermes has its
# own plugin at ~/.hermes/plugins/zulip (repo niyazmft/zulip-hermes-integration),
# and it ships updater.py/update.sh with checksum verification and a verified
# gateway restart. The toolkit wraps that rather than reimplementing it.

HERMES_ZULIP_REPO="niyazmft/zulip-hermes-integration"

hermes_zulip_dir() {
    printf '%s' "$HOME/.hermes/plugins/zulip"
}

_hermes_zulip_version() {
    sed -n 's/^__version__ *= *"\(.*\)"/\1/p' "$(hermes_zulip_dir)/version.py" 2>/dev/null | head -1
}

_hermes_zulip_repo() {
    sed -n 's/^__repo__ *= *"\(.*\)"/\1/p' "$(hermes_zulip_dir)/version.py" 2>/dev/null | head -1
}

# _hermes_zulip_platform_state -- connected|disconnected|fatal|... from the gateway.
_hermes_zulip_platform_state() {
    jq -r '.platforms.zulip.state // "unknown"' "$HOME/.hermes/gateway_state.json" 2>/dev/null
}

# hermes_zulip_report -- version, repo, gateway state and the plugin's own update check.
hermes_zulip_report() {
    local dir ver repo state
    dir=$(hermes_zulip_dir)
    if [ ! -f "$dir/plugin.yaml" ]; then
        echo "Hermes Zulip plugin is not installed at $dir."
        echo "Choose [I] Install, then add ZULIP_SITE / ZULIP_EMAIL / ZULIP_API_KEY to ~/.hermes/.env."
        return 1
    fi
    ver=$(_hermes_zulip_version)
    repo=$(_hermes_zulip_repo)
    state=$(_hermes_zulip_platform_state)
    echo "Plugin:          $dir"
    echo "Version:         ${ver:-unknown}"
    echo "Repo:            ${repo:-$HERMES_ZULIP_REPO}"
    echo "Gateway platform: ${state:-unknown}"
    if [ -f "$dir/updater.py" ]; then
        echo ""
        ( cd "$dir" && python3 updater.py --check-only 2>&1 | tail -6 )
    fi
    return 0
}

# _hermes_zulip_install -- fresh install from the plugin's GitHub repo.
# The plugin is not on ClawHub for Hermes; this is the deployment path its README uses.
_hermes_zulip_install() {
    local dir
    dir=$(hermes_zulip_dir)
    if [ -f "$dir/plugin.yaml" ]; then
        echo "Already installed at $dir."
        return 0
    fi
    mkdir -p "$(dirname "$dir")"
    rm -rf "$dir"
    if command -v git >/dev/null 2>&1 \
        && git clone --depth 1 "https://github.com/$HERMES_ZULIP_REPO.git" "$dir" >/dev/null 2>&1; then
        :
    elif command -v curl >/dev/null 2>&1 && command -v tar >/dev/null 2>&1; then
        mkdir -p "$dir"
        curl -fsSL "https://github.com/$HERMES_ZULIP_REPO/archive/refs/heads/main.tar.gz" \
            | tar -xz -C "$dir" --strip-components=1 || return 1
    else
        echo "Need git, or curl + tar, to install."
        return 1
    fi
    if [ ! -f "$dir/plugin.yaml" ]; then
        echo "Install failed: plugin.yaml is missing."
        return 1
    fi
    echo "Installed $( _hermes_zulip_version ) at $dir."
    echo ""
    echo "Next: add these to ~/.hermes/.env, then restart the gateway:"
    echo "  ZULIP_SITE=https://<org>.zulipchat.com"
    echo "  ZULIP_EMAIL=<bot>@<org>.zulipchat.com"
    echo "  ZULIP_API_KEY=<bot api key>"
    echo "and set platforms.zulip.enabled: true (or rerun the Hermes installer)."
    return 0
}

# _hermes_zulip_update -- the plugin's own updater: checksums, replace, restart, verify.
_hermes_zulip_update() {
    local dir
    dir=$(hermes_zulip_dir)
    if [ ! -f "$dir/update.sh" ]; then
        echo "No update.sh at $dir — reinstall the plugin."
        return 1
    fi
    bash "$dir/update.sh"
}

manage_hermes_zulip_plugin() {
    if [ ! -d "$HOME/.hermes" ]; then
        error_msg "Hermes is not installed"
        wait_to_continue
        return 0
    fi
    local dir
    dir=$(hermes_zulip_dir)
    while true; do
        local choice
        choice=$(show_whi_menu "Hermes Zulip Plugin  |  Use ↑/↓ and Enter" \
            "STATUS"  "[S]  Status / check for updates" \
            "UPDATE"  "[U]  Update to latest (restarts the gateway)" \
            "INSTALL" "[I]  Install plugin (fresh device)" \
            ""        "" \
            "BACK"    "<--  BACK TO HERMES MENU") || return 0
        case "$choice" in
            "") continue ;;
            STATUS)
                status_msg "Zulip plugin status"
                hermes_zulip_report
                wait_to_continue
                ;;
            UPDATE)
                if [ ! -f "$dir/update.sh" ]; then
                    error_msg "Zulip plugin is not installed — choose [I] Install"
                    wait_to_continue
                    continue
                fi
                if confirm_action "Update the Zulip plugin and restart the Hermes gateway?"; then
                    status_msg "Updating the Zulip plugin"
                    _hermes_zulip_update
                    wait_to_continue
                fi
                ;;
            INSTALL)
                status_msg "Installing the Hermes Zulip plugin"
                _hermes_zulip_install
                wait_to_continue
                ;;
            BACK|*) return 0 ;;
        esac
    done
}
