#!/bin/bash
# lib/steps/n8n.sh -- n8n's non-package steps.
#
# n8n needs two native addons and a sourced env file. Its startup check is not
# `command -v n8n` (the shim survives) and not `n8n --version` (the launcher
# short-circuits before opening the database): it is
# `require("sqlite3")` resolved the way n8n itself resolves it.

step_n8n_native() {
    local step="$1" jobs
    jobs=$(printf '%s' "$step" | jq -r '.args.jobs // 1')

    # sqlite3 is fatal: without it n8n retries its database connection forever and
    # never binds the port.
    if n8n_module_loads sqlite3; then
        echo "sqlite3 already loads"
    else
        echo "sqlite3 does not load as n8n resolves it — building"
        _n8n_build_native sqlite3 "$jobs" || {
            echo "sqlite3 native build failed: n8n cannot start without it"
            return 1
        }
    fi

    # n8n 2.x initializes its expression engine at startup and CRASHES without
    # isolated-vm ("Could not initialize the vm expression engine"), so a build
    # failure is fatal there. n8n 1.x could boot without it; keep the warning for
    # an older install. Verified on 8x, 2026-12-14 (n8n 2.48.7).
    local major
    major=$(n8n_major_version 2>/dev/null || echo 0)
    if n8n_module_loads isolated-vm; then
        echo "isolated-vm already loads"
    else
        echo "isolated-vm does not load — building (n8n ${major}.x needs it to start)"
        if _n8n_build_native isolated-vm "$jobs"; then
            echo "isolated-vm built"
        elif [ "${major:-0}" -ge 2 ]; then
            echo "isolated-vm build failed: n8n ${major}.x cannot start without it"
            return 1
        else
            echo "warning: isolated-vm build failed — expressions will not work, n8n still starts"
        fi
    fi
    if ! n8n_module_loads isolated-vm && [ "${major:-0}" -ge 2 ]; then
        echo "isolated-vm still does not load: n8n ${major}.x cannot start"
        return 1
    fi
    return 0
}

step_n8n_env() {
    local step="$1" ip token env
    env="$HOME/n8n_server/config/n8n.env"

    ip=$(printf '%s' "$step" | jq -r '.args.ip // empty')
    if [ -z "$ip" ]; then
        # _n8n_lan_ip reads the `src` field (or wlan0's inet); the old
        # `ip route get 1 | awk '{print $NF}'` returned the trailing `uid 10162`
        # on 8x, so the env file named the host "10162" (found 2026-12-14).
        ip=$(_n8n_lan_ip)
    fi
    [ -n "$ip" ] || ip=127.0.0.1

    # Keep an existing runner token: rotating it orphans the runner processes.
    # _n8n_token is the one reader for this value; its validation accepts the
    # alphanumeric token this step used to generate (it rejected it as non-hex,
    # which made the LAN step fail right after the env step wrote the token).
    token=$(_n8n_token "$env" 2>/dev/null || true)
    [ -n "$token" ] || token=$(openssl rand -hex 32 2>/dev/null || true)
    [ -n "$token" ] || token=$(head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)

    _n8n_write_env "$ip" "$token" || return 1
    echo "wrote $env (host $ip, port 5678)"
    return 0
}

# step_n8n_lan -- the LAN HTTPS front door the TUI already configures.
#
# The spec used to stop at writing n8n.env, which points n8n at
# https://<ip>:8443 with no nginx listening there: an app-installed n8n was
# unreachable. Reuse _n8n_apply_lan_https, which generates the certificate,
# writes the nginx config, starts PM2 n8n and n8n-proxy, writes the watchdog and
# prints the one-time setup password.
#
# wait_owner=0 on purpose: an API run cannot sit and wait for a person to create
# the owner account, so it leaves the password-gated setup page in place.
step_n8n_lan() {
    local step="$1" wait_owner ip pass
    wait_owner=$(printf '%s' "$step" | jq -r '.args.wait_owner // 0')
    _n8n_apply_lan_https "$wait_owner" || return $?

    # The app cannot read the engine's log file, and a successful step has its
    # output replayed only on failure. The setup password is required to create
    # the owner account, so hand it over as structured data.
    ip=$(_n8n_lan_ip)
    pass=""
    if [ -f "$HOME/n8n_server/config/setup-password.txt" ]; then
        pass=$(head -1 "$HOME/n8n_server/config/setup-password.txt" 2>/dev/null)
    fi
    if [ -n "${RUNNER_RESULT:-}" ]; then
        jq -n --arg url "https://${ip}:8443" --arg pass "$pass" \
            '{url:$url} + (if $pass != "" then {setup_password:$pass} else {} end)' \
            >"$RUNNER_RESULT" 2>/dev/null || true
    fi
    return 0
}

# step_n8n_cleanup -- remove what the TUI's uninstall removes besides the project.
#
# step_uninstall_tool deletes tools/n8n and its shims; it cannot know about the
# TLS proxy, the nginx process, the GCP tunnel or the data directories. Without
# this step an app uninstall left n8n-proxy, nginx and ~/n8n_server behind.
step_n8n_cleanup() {
    remove_n8n_service_files >/dev/null 2>&1 || true
    pkill -9 -f "nginx.*n8n_server/config/nginx.conf" 2>/dev/null || true
    # Deliberately narrower than the TUI's `pkill -f n8n`: the engine's own argv
    # contains "n8n.uninstall", so a broad pattern would kill this run.
    pkill -9 -f "bin/n8n" 2>/dev/null || true
    pkill -9 -f "n8n start" 2>/dev/null || true
    pkill -9 -f "autossh.*-R 5678:localhost:5678" 2>/dev/null || true
    if command -v pm2 >/dev/null 2>&1; then
        pm2 delete n8n-proxy >/dev/null 2>&1 || true
        pm2 delete n8n >/dev/null 2>&1 || true
        pm2 save >/dev/null 2>&1 || true
    fi
    rm -rf "$HOME/n8n_server" "$HOME/.n8n"
    echo "removed n8n services, TLS proxy, monitor and data"
    return 0
}

step_n8n_verify() {
    local out

    if ! n8n_module_loads sqlite3; then
        echo "sqlite3 does not load as n8n resolves it"
        return 1
    fi
    echo "sqlite3 loads"

    if n8n_module_loads isolated-vm; then
        echo "isolated-vm loads"
    else
        local major
        major=$(n8n_major_version 2>/dev/null || echo 0)
        if [ "${major:-0}" -ge 2 ]; then
            echo "isolated-vm does not load: n8n ${major}.x cannot start"
            return 1
        fi
        echo "warning: isolated-vm missing (expressions)"
    fi

    # Startup is slow on a loaded device; do not turn a slow banner into a failure.
    if command -v timeout >/dev/null 2>&1; then
        out=$(timeout 90 n8n --version 2>/dev/null | tail -1)
    else
        out=$(n8n --version 2>/dev/null | tail -1)
    fi
    [ -n "$out" ] && echo "n8n $out"
    return 0
}
