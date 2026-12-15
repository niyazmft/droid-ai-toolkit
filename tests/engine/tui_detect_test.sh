#!/usr/bin/env bash
# shellcheck disable=SC2329  # detect_package_manager is called indirectly by is_installed
# tests/engine/tui_detect_test.sh -- the TUI must see tools the app installed.
#
# The app installs one pnpm project per tool (tools/<tool>); older toolkit versions
# used the shared global tree. The TUI's is_installed() only asked the package
# manager, so a tool installed by the app looked absent in the menu.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: TUI installed detection"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home"

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/core/pkg.sh"
detect_package_manager() { printf 'none'; }

mkdir -p "$TMP/home/.local/share/pnpm/tools/gemini/node_modules/@google/gemini-cli"
mkdir -p "$TMP/home/.local/share/pnpm/tools/pi/node_modules/@earendil-works/pi-coding-agent"
mkdir -p "$TMP/home/.local/share/pnpm/tools/n8n/node_modules/n8n"

HOME="$TMP/home" is_installed "gemini-cli"
t_eq 0 "$?" "a scoped package in tools/gemini is detected"
HOME="$TMP/home" is_installed "pi-coding-agent"
t_eq 0 "$?" "a scoped package in tools/pi is detected"
HOME="$TMP/home" is_installed "n8n"
t_eq 0 "$?" "an unscoped package in tools/n8n is detected"
HOME="$TMP/home" is_installed "nanobot"
t_nonzero "$?" "an absent tool is still absent"

t_exit
