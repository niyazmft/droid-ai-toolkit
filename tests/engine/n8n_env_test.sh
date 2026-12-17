#!/usr/bin/env bash
# tests/engine/n8n_env_test.sh -- the n8n environment file's contents.
#
# n8n listens on loopback only and is fronted by nginx TLS on 8443. Every value
# here is one a device bug depended on: the host, the secure-cookie flag, the
# proxy hop count, the runner token, and the heap cap.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: n8n environment file"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
HOME="$TMP/home"
PREFIX=/usr
SAFE_LIMIT=512
export HOME PREFIX SAFE_LIMIT
mkdir -p "$HOME"

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/n8n.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/n8n.sh"

env="$HOME/n8n_server/config/n8n.env"
token="abcdefghijklmnopqrstuvwxyz012345"

line() { grep -qx -- "$1" "$env"; }

_n8n_write_env "192.0.2.10" "$token"
t_eq 0 "$?" "the env file is written"
t_eq 0 "$(line "N8N_RUNNERS_AUTH_TOKEN=\"$token\""; echo $?)" "the runner token is quoted and kept"
t_eq 0 "$(line 'N8N_LISTEN_ADDRESS=127.0.0.1'; echo $?)" "n8n listens on loopback"
t_eq 0 "$(line 'N8N_PORT=5678'; echo $?)" "the loopback port is 5678"
t_eq 0 "$(line 'N8N_PROTOCOL=https'; echo $?)" "the public protocol is https"
t_eq 0 "$(line 'N8N_HOST=192.0.2.10'; echo $?)" "the LAN host is written"
t_eq 0 "$(line 'N8N_EDITOR_BASE_URL=https://192.0.2.10:8443'; echo $?)" "the editor URL is https on 8443"
t_eq 0 "$(line 'N8N_WEBHOOK_URL=https://192.0.2.10:8443'; echo $?)" "the webhook URL is https on 8443"
t_eq 0 "$(line 'N8N_SECURE_COOKIE=true'; echo $?)" "the secure cookie is on"
t_eq 0 "$(line 'N8N_PROXY_HOPS=1'; echo $?)" "the proxy hop count is set"
t_eq 0 "$(line 'N8N_PYTHON_BINARY=/usr/bin/python3'; echo $?)" "the native Python runner points at Termux python"
t_eq 0 "$(line 'NODE_OPTIONS="--max-old-space-size=512"'; echo $?)" "the heap cap is written"

if grep -q 'N8N_SECURE_COOKIE=false' "$env"; then
    t_eq 1 0 "the plain-HTTP cookie workaround is not present"
else
    t_eq 0 0 "the plain-HTTP cookie workaround is not present"
fi
if grep -q 'N8N_NODES_INCLUDE' "$env"; then
    t_eq 1 0 "the removed node allowlist is not present"
else
    t_eq 0 0 "the removed node allowlist is not present"
fi

# The env step keeps an existing runner token: rotating it orphans the runners.
out=$(step_n8n_env '{"args":{"ip":"192.0.2.10"}}' '{}' '{}')
t_eq 0 "$?" "step_n8n_env succeeds"
t_eq "$token" "$(_n8n_token "$env")" "an existing runner token is preserved"
t_eq 0 "$(line 'N8N_HOST=192.0.2.10'; echo $?)" "the env step keeps the host"
t_contains "$out" "wrote " "the env step says what it wrote"

# The legacy-expression fallback is an env-file line, not a second config system.
mkdir -p "$(dirname "$(n8n_engine_fallback_marker)")"
: >"$(n8n_engine_fallback_marker)"
_n8n_write_env "192.0.2.10" "$token"
t_eq 0 "$(line 'N8N_EXPRESSION_ENGINE=legacy'; echo $?)" \
    "the fallback marker selects the legacy expression engine"
rm -f "$(n8n_engine_fallback_marker)"
_n8n_write_env "192.0.2.10" "$token"
if grep -q '^N8N_EXPRESSION_ENGINE' "$env"; then
    t_eq 1 0 "no engine override without the marker"
else
    t_eq 0 0 "no engine override without the marker"
fi

t_exit
