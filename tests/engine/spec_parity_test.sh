#!/usr/bin/env bash
# tests/engine/spec_parity_test.sh -- the app must reach the same end state as the TUI.
#
# Two drifted specs are pinned here because both made an app install useless while the
# text menu worked: n8n never configured its TLS proxy, and Paperclip looked for its
# installer in $HOME instead of the checkout the app provisions.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: spec parity"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

n8n_install="$REPO_ROOT/actions/n8n/install.json"
n8n_uninstall="$REPO_ROOT/actions/n8n/uninstall.json"
paperclip="$REPO_ROOT/actions/paperclip/install.json"

t_eq "step_n8n_lan" \
    "$(jq -r '.steps[] | select(.id == "lan") | .run' "$n8n_install")" \
    "n8n install includes the LAN HTTPS step"
t_eq "step_n8n_cleanup" \
    "$(jq -r '.steps[] | select(.id == "cleanup") | .run' "$n8n_uninstall")" \
    "n8n uninstall stops the proxy and removes its data"

hermes_install="$REPO_ROOT/actions/hermes/install.json"
hermes_update="$REPO_ROOT/actions/hermes/update.json"
t_eq "step_hermes_install" "$(jq -r '.steps[0].run' "$hermes_install")" \
    "the primary Hermes action dispatches install/repair"
t_eq "step_hermes_update" "$(jq -r '.steps[0].run' "$hermes_update")" \
    "the Hermes update action runs the shared update body"
t_eq "step_pi_agents_md" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/pi/repair.json")" \
    "pi.repair rewrites the Termux context"
t_eq "step_gemini_patch" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/gemini/repair.json")" \
    "gemini.repair re-applies the Android patch"
t_eq "step_n8n_native" \
    "$(jq -r '.steps[] | select(.id == "native") | .run' "$REPO_ROOT/actions/n8n/repair.json")" \
    "n8n.repair rebuilds native modules"
t_eq "step_pm2_stop" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/openclaw/repair.json")" \
    "openclaw.repair stops the gateway first"
t_eq "step_nanobot_prepare" \
    "$(jq -r '.steps[] | select(.id == "prepare") | .run' "$REPO_ROOT/actions/nanobot/install.json")" \
    "nanobot.install has a reinstall prepare step"
t_eq "step_paperclip_install" "$(jq -r '.steps[0].run' "$paperclip")" \
    "Paperclip's install step is the backup-aware primitive"

# The step resolves the standalone installer from the checkout first.
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/paperclip.sh"
mkdir -p "$TMP/checkout" "$TMP/home"
printf '#!/bin/sh\n' >"$TMP/checkout/paperclip_manual_install.sh"
chmod +x "$TMP/checkout/paperclip_manual_install.sh"
t_eq "$TMP/checkout/paperclip_manual_install.sh" \
    "$(TOOLKIT_DIR="$TMP/checkout" HOME="$TMP/home" _paperclip_resolve_script)" \
    "Paperclip's installer resolves against the checkout"

# The resolver itself: a toolkit-relative script must run from the checkout.
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/script.sh"
mkdir -p "$TMP/toolkit"
cat >"$TMP/toolkit/hello.sh" <<'EOF'
#!/bin/bash
echo "toolkit script ran"
EOF
step=$(jq -nc --arg s '$TOOLKIT_DIR/hello.sh' '{args:{script:$s, timeout_s:10}}')
out=$(TOOLKIT_DIR="$TMP/toolkit" step_run_script "$step" 2>&1)
rc=$?
t_eq 0 "$rc" "a \$TOOLKIT_DIR script runs"
t_contains "$out" "toolkit script ran" "the toolkit-relative script executed"

# n8n's resolver must prefer the app's per-tool project over the legacy global root.
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/core/pnpm.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/n8n.sh"
mkdir -p "$TMP/pnpm/tools/n8n/node_modules/n8n" \
    "$TMP/pnpm/tools/n8n/node_modules/sqlite3"
printf '{"name":"n8n","version":"2.48.7"}\n' >"$TMP/pnpm/tools/n8n/node_modules/n8n/package.json"
printf '{"name":"sqlite3"}\n' >"$TMP/pnpm/tools/n8n/node_modules/sqlite3/package.json"
t_eq "$TMP/pnpm/tools/n8n/node_modules/n8n" \
    "$(PNPM_TOOL_ROOT="$TMP/pnpm" n8n_install_root)" \
    "n8n resolves the tools/n8n project"
if command -v node >/dev/null 2>&1; then
    # readlink -f normalises macOS's /var -> /private/var in the resolver, so compare
    # against the physical path rather than the mktemp spelling.
    expected=$(cd "$TMP/pnpm/tools/n8n/node_modules/sqlite3" && pwd -P)
    t_eq "$expected" \
        "$(PNPM_TOOL_ROOT="$TMP/pnpm" n8n_resolve_module sqlite3)" \
        "n8n resolves a transitive module inside tools/n8n"
else
    printf '  SKIP  node is not installed\n'
fi

t_eq "2" "$(PNPM_TOOL_ROOT="$TMP/pnpm" n8n_major_version)" \
    "n8n's major version is read from the tool project"

# The token reader must accept what the env step writes (alphanumeric), not only hex.
token32="abcdefghijklmnopqrstuvwxyz012345"
printf 'N8N_RUNNERS_AUTH_TOKEN="%s"\n' "$token32" >"$TMP/n8n.env"
t_eq "$token32" "$(_n8n_token "$TMP/n8n.env")" \
    "an alphanumeric runner token is accepted"
printf 'N8N_RUNNERS_AUTH_TOKEN="short"\n' >"$TMP/n8n-bad.env"
if _n8n_token "$TMP/n8n-bad.env" >/dev/null 2>&1; then
    t_eq 1 0 "an invalid runner token is refused"
else
    t_eq 0 0 "an invalid runner token is refused"
fi

# A device where isolated-vm cannot build must still get a runnable n8n:
# the marker makes the env writer select n8n's supported in-process engine.
mkdir -p "$TMP/home/n8n_server/config"
envfile="$TMP/home/n8n_server/config/n8n.env"
HOME="$TMP/home" PREFIX=/usr SAFE_LIMIT=512 _n8n_write_env "192.0.2.1" "$token32"
if grep -q '^N8N_EXPRESSION_ENGINE=legacy' "$envfile"; then
    t_eq 1 0 "no engine override without the fallback marker"
else
    t_eq 0 0 "no engine override without the fallback marker"
fi
printf 'legacy\n' >"$TMP/home/n8n_server/config/engine-fallback"
HOME="$TMP/home" PREFIX=/usr SAFE_LIMIT=512 _n8n_write_env "192.0.2.1" "$token32"
if grep -q '^N8N_EXPRESSION_ENGINE=legacy' "$envfile"; then
    t_eq 0 0 "the fallback marker writes N8N_EXPRESSION_ENGINE=legacy"
else
    t_eq 1 0 "the fallback marker writes N8N_EXPRESSION_ENGINE=legacy"
fi

# $HOME still works, for scripts the user placed there.
cat >"$TMP/home.sh" <<'EOF'
#!/bin/bash
echo "home script ran"
EOF
step=$(jq -nc --arg s '$HOME/home.sh' '{args:{script:$s, timeout_s:10}}')
out=$(HOME="$TMP" step_run_script "$step" 2>&1)
t_contains "$out" "home script ran" "a \$HOME script still runs"

t_exit
