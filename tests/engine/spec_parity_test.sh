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
t_eq "\$TOOLKIT_DIR/paperclip_manual_install.sh" \
    "$(jq -r '.steps[] | select(.run == "step_run_script") | .args.script' "$paperclip")" \
    "Paperclip's installer resolves against the checkout"
# shellcheck disable=SC2016  # the literal $HOME path is what must not appear
t_not_contains "$(cat "$paperclip")" '$HOME/paperclip_manual_install.sh' \
    "Paperclip no longer looks in \$HOME"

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

# $HOME still works, for scripts the user placed there.
cat >"$TMP/home.sh" <<'EOF'
#!/bin/bash
echo "home script ran"
EOF
step=$(jq -nc --arg s '$HOME/home.sh' '{args:{script:$s, timeout_s:10}}')
out=$(HOME="$TMP" step_run_script "$step" 2>&1)
t_contains "$out" "home script ran" "a \$HOME script still runs"

t_exit
