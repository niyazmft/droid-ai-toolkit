#!/usr/bin/env bash
# shellcheck disable=SC2329  # the stubs below are called indirectly by the step functions
# tests/engine/service_control_test.sh -- the app's Start/Stop contract.
#
# A stopped tool used to have no Start button because `service.start` was a `pm2 restart`
# and no screen called it. These assertions pin the metadata the cards read (tool,
# internal, web address) and the start/stop primitives the new actions call.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: service controls"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
HOME="$TMP/home"
PREFIX=/usr
mkdir -p "$HOME/.pm2"
printf '%s\n' "$$" >"$HOME/.pm2/pm2.pid"
export HOME PREFIX

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/status.sh"

# ---- _st_services maps each process to its tool and marks the n8n proxy internal ----
cat >"$TMP/jlist.json" <<'EOF'
[
  {"name":"n8n","pm2_env":{"status":"online","restart_time":0},"monit":{"memory":94371840}},
  {"name":"n8n-proxy","pm2_env":{"status":"online","restart_time":1},"monit":{"memory":4194304}},
  {"name":"openclaw","pm2_env":{"status":"stopped","restart_time":3},"monit":{"memory":0}}
]
EOF
_st_pm2_running() { return 0; }
_st_tmo() { shift; "$@"; }
pm2() { cat "$TMP/jlist.json"; }

services=$(_st_services)
t_eq "n8n" "$(printf '%s' "$services" | jq -r '.[] | select(.name == "n8n") | .tool')" \
    "n8n is mapped to the n8n tool"
t_eq "true" "$(printf '%s' "$services" | jq -r '.[] | select(.name == "n8n-proxy") | .internal')" \
    "the n8n TLS proxy is marked internal"
t_eq "n8n" "$(printf '%s' "$services" | jq -r '.[] | select(.name == "n8n-proxy") | .tool')" \
    "the proxy belongs to the n8n tool"
t_eq "openclaw" "$(printf '%s' "$services" | jq -r '.[] | select(.name == "openclaw") | .tool')" \
    "openclaw is mapped to its tool"

# ---- _st_web_json supplies open addresses and the setup password ---------------------
toolkit_lan_ip() { printf '192.0.2.5'; }
mkdir -p "$HOME/n8n_server/config"
printf 'setuppass\n' >"$HOME/n8n_server/config/setup-password.txt"
web=$(_st_web_json '{"n8n":true,"paperclip":true}')
t_eq "https://192.0.2.5:8443" "$(printf '%s' "$web" | jq -r '.n8n.url')" \
    "n8n's open address is the LAN HTTPS URL"
t_eq "setuppass" "$(printf '%s' "$web" | jq -r '.n8n.setup_password')" \
    "n8n's one-time setup password is in the status document"
t_eq "http://127.0.0.1:3100" "$(printf '%s' "$web" | jq -r '.paperclip.url')" \
    "Paperclip's open address is loopback"
web=$(_st_web_json '{"n8n":false,"paperclip":false}')
t_eq "{}" "$web" "an uninstalled web tool has no open address"

# Paperclip lives at ~/paperclip, not in the pnpm tools directory. Presence must come
# from its server bundle or the card reports it missing on a device that can run it.
mkdir -p "$HOME/paperclip/server/dist"
: >"$HOME/paperclip/server/dist/index.js"
t_eq "true" "$(_st_installed_json | jq -r '.paperclip')" \
    "Paperclip's own checkout counts as installed"

# ---- step_n8n_stop stops both entries and saves the stopped state -------------------
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/n8n.sh"
pm2() { printf 'pm2 %s\n' "$*" >>"$TMP/pm2.log"; }
pkill() { printf 'pkill %s\n' "$*" >>"$TMP/pkill.log"; }
step_n8n_stop
t_eq 0 "$?" "stopping n8n succeeds"
t_contains "$(cat "$TMP/pm2.log")" "stop n8n-proxy" "the TLS proxy is stopped"
t_contains "$(cat "$TMP/pm2.log")" "stop n8n" "n8n is stopped"
t_contains "$(cat "$TMP/pm2.log")" "save" "the stopped state is saved"

# ---- step_pm2_stop also saves, so a reboot does not resurrect a stopped tool --------
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/tool_project.sh"
rm -f "$TMP/pm2.log"
step=$(jq -nc '{args:{name:"hermes"}}')
step_pm2_stop "$step"
t_eq 0 "$?" "stopping a PM2 service succeeds"
t_contains "$(cat "$TMP/pm2.log")" "stop hermes" "the named service is stopped"
t_contains "$(cat "$TMP/pm2.log")" "save" "the stopped state is saved"

# ---- the new actions point at the primitives the app can run -----------------------
t_eq "step_openclaw_pm2" \
    "$(jq -r '.steps[] | select(.id == "start") | .run' "$REPO_ROOT/actions/openclaw/start.json")" \
    "openclaw.start starts and verifies the gateway"
t_eq "step_hermes_pm2" \
    "$(jq -r '.steps[] | select(.id == "start") | .run' "$REPO_ROOT/actions/hermes/start.json")" \
    "hermes.start starts the gateway"
t_eq "step_n8n_lan" \
    "$(jq -r '.steps[] | select(.id == "start") | .run' "$REPO_ROOT/actions/n8n/start.json")" \
    "n8n.start recreates the editor and proxy"
t_eq "step_paperclip_start" \
    "$(jq -r '.steps[] | select(.id == "start") | .run' "$REPO_ROOT/actions/paperclip/start.json")" \
    "paperclip.start brings PostgreSQL and the server up"
t_eq "step_ollama_start" \
    "$(jq -r '.steps[] | select(.id == "start") | .run' "$REPO_ROOT/actions/ollama/start.json")" \
    "ollama.start starts the server"
t_eq "step_nanobot_start" \
    "$(jq -r '.steps[] | select(.id == "start") | .run' "$REPO_ROOT/actions/nanobot/start.json")" \
    "nanobot.start starts the process"
t_eq "step_n8n_stop" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/n8n/stop.json")" \
    "n8n.stop stops both entries"
t_eq "step_paperclip_stop" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/paperclip/stop.json")" \
    "paperclip.stop keeps source and database"

# Every start action ensures PM2 first, so a fresh Termux can Start (not just Install).
for f in openclaw hermes n8n paperclip ollama nanobot; do
    t_eq "step_ensure_pm2" \
        "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/$f/start.json")" \
        "$f.start ensures PM2 before starting"
done

t_exit
