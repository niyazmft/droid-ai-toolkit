#!/usr/bin/env bash
# tests/engine/hermes_zulip_test.sh -- the Hermes Zulip plugin's status helpers.
#
# The plugin is separate from OpenClaw's: it lives at ~/.hermes/plugins/zulip and
# carries its own updater. These assertions pin the metadata the menu reports and
# the "not installed" path; the update itself is the plugin's own checksum-verified
# script (not run here).

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: Hermes Zulip plugin status"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
HOME="$TMP/home"
export HOME
mkdir -p "$HOME/.hermes"

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/hermes_zulip.sh"

# ---- absent ------------------------------------------------------------------------
out=$(hermes_zulip_report)
t_nonzero "$?" "an absent plugin reports not installed"
t_contains "$out" "not installed" "the absent message says so"

# ---- present -----------------------------------------------------------------------
dir=$(hermes_zulip_dir)
mkdir -p "$dir"
cat >"$dir/version.py" <<'EOF'
__version__ = "1.2.3"
__repo__ = "owner/repo"
EOF
printf 'name: zulip\nversion: 1.2.3\n' >"$dir/plugin.yaml"
printf '{"platforms":{"zulip":{"state":"connected"}}}' >"$HOME/.hermes/gateway_state.json"

t_eq "1.2.3" "$(_hermes_zulip_version)" "the plugin version is read"
t_eq "owner/repo" "$(_hermes_zulip_repo)" "the repo is read"
t_eq "connected" "$(_hermes_zulip_platform_state)" "the gateway platform state is read"
out=$(hermes_zulip_report)
t_contains "$out" "Version:         1.2.3" "status prints the version"
t_contains "$out" "connected" "status prints the platform state"

t_exit
