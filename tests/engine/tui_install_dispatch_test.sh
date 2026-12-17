#!/usr/bin/env bash
# shellcheck disable=SC2329  # the stubs are called indirectly by the install functions
# tests/engine/tui_install_dispatch_test.sh -- the TUI install menus run the app's specs.
#
# Pi/Gemini/Ollama keep their REPAIR/UPDATE menus, but the execution is the same
# action the app runs (and --fresh is what forces a repair or an update). This pins
# the routing without a terminal or a device.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: TUI install dispatch"

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/pi.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/gemini.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/ollama.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/n8n.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/openclaw.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/nanobot.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/hermes.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/paperclip.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/tool_project.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/nanobot.sh"

is_installed() { [ "${INSTALLED:-0}" = "1" ]; }
confirm_action() { return 0; }
wait_to_continue() { :; }
show_whi_menu() { printf '%s' "${CHOICE:-}"; }
tui_run_action() { printf 'ACTION:%s\n' "$*"; }
compat_line() { printf 'compat'; }
warn_msg() { :; }
pf_mem_available_mb() { echo "${TEST_MEM:-4096}"; }
pf_disk_free_mb() { echo "${TEST_DISK:-99999}"; }
manage_zulip_plugin() { printf 'ZULIP\n'; }
manage_hermes_zulip_plugin() { printf 'HERMES-ZULIP\n'; }
_detect_hermes_state() { printf 'yes'; }
TESTED_OPENCLAW="2026.9.8"
YELLOW=""
NC=""
BLUE=""

# ---- Pi ---------------------------------------------------------------------------
out=$(INSTALLED=0 install_pi)
t_contains "$out" "ACTION:pi.install --fresh" "a fresh Pi install runs pi.install"
out=$(INSTALLED=1 CHOICE=REPAIR install_pi)
t_contains "$out" "ACTION:pi.repair --fresh" "Pi Repair runs pi.repair"
out=$(INSTALLED=1 CHOICE=UPDATE install_pi)
t_contains "$out" "ACTION:pi.install --fresh" "Pi Update runs pi.install"
out=$(INSTALLED=1 CHOICE=BACK install_pi)
t_eq "" "$out" "Pi Back runs nothing"

# ---- Gemini -----------------------------------------------------------------------
out=$(INSTALLED=0 install_gemini_cli)
t_contains "$out" "ACTION:gemini.install --fresh" "a fresh Gemini install runs gemini.install"
out=$(INSTALLED=1 CHOICE=REPAIR install_gemini_cli)
t_contains "$out" "ACTION:gemini.repair --fresh" "Gemini Repair runs gemini.repair"
out=$(INSTALLED=1 CHOICE=UPDATE install_gemini_cli)
t_contains "$out" "ACTION:gemini.install --fresh" "Gemini Update runs gemini.install"

# ---- Ollama -----------------------------------------------------------------------
out=$(INSTALLED=0 install_ollama)
t_contains "$out" "ACTION:ollama.install --fresh" "a fresh Ollama install runs ollama.install"
out=$(INSTALLED=1 CHOICE=REINSTALL install_ollama)
t_contains "$out" "ACTION:ollama.install --fresh" "Ollama Reinstall runs ollama.install"
out=$(INSTALLED=1 CHOICE=UPDATE install_ollama)
t_contains "$out" "ACTION:ollama.install --fresh" "Ollama Update runs ollama.install"

# ---- n8n --------------------------------------------------------------------------
out=$(INSTALLED=1 CHOICE=REPAIR install_n8n)
t_contains "$out" "ACTION:n8n.repair --fresh" "n8n Repair runs n8n.repair"
out=$(INSTALLED=1 CHOICE=UPDATE install_n8n)
t_contains "$out" "ACTION:n8n.install --fresh" "n8n Update runs n8n.install"
out=$(INSTALLED=0 install_n8n)
t_contains "$out" "ACTION:n8n.install --fresh" "a fresh n8n install runs n8n.install"

# ---- OpenClaw ---------------------------------------------------------------------
out=$(INSTALLED=1 CHOICE=REPAIR install_openclaw)
t_contains "$out" "ACTION:openclaw.repair --fresh" "OpenClaw Repair runs openclaw.repair"
out=$(INSTALLED=1 CHOICE=UPDATE install_openclaw)
t_contains "$out" "ACTION:openclaw.install --fresh" "OpenClaw Update runs the tested pin"
out=$(INSTALLED=1 CHOICE=LATEST install_openclaw)
t_contains "$out" "ACTION:openclaw.install --fresh --arg version=latest" "OpenClaw Latest passes the version"
out=$(INSTALLED=1 CHOICE=ZULIP install_openclaw)
t_contains "$out" "ZULIP" "OpenClaw Zulip keeps the plugin menu"
t_not_contains "$out" "ACTION:" "Zulip does not run an install action"
out=$(INSTALLED=0 CHOICE=INSTALL install_openclaw)
t_contains "$out" "ACTION:openclaw.install --fresh" "a fresh OpenClaw install runs openclaw.install"

# ---- Hermes keeps its own Zulip sub-menu -------------------------------------------
out=$(CHOICE=ZULIP install_hermes)
t_contains "$out" "HERMES-ZULIP" "the Hermes menu opens the Hermes Zulip sub-menu"
t_not_contains "$out" "ACTION:" "the sub-menu does not start a pip install"

# ---- Paperclip: capacity is explicit; repair is separate ---------------------------
PHOME=$(mktemp -d)
out=$(HOME="$PHOME" install_paperclip)
t_contains "$out" "ACTION:paperclip.install --fresh" "a fresh Paperclip install runs the spec without forcing capacity"
mkdir -p "$PHOME/paperclip/server/dist"
: >"$PHOME/paperclip/server/dist/index.js"
out=$(HOME="$PHOME" CHOICE=REPAIR install_paperclip)
t_contains "$out" "ACTION:paperclip.repair --fresh" "Paperclip Repair runs the repair spec"
out=$(HOME="$PHOME" CHOICE=UPDATE install_paperclip)
t_contains "$out" "ACTION:paperclip.install --fresh --arg mode=update" "Paperclip Update passes the update mode without forcing capacity"
rm -rf "$PHOME/paperclip"
out=$(HOME="$PHOME" TEST_MEM=500 install_paperclip)
t_contains "$out" "ACTION:paperclip.install --fresh --force" "low memory requires the user's Install anyway before forcing"
rm -rf "$PHOME"

# ---- Nanobot: reinstall is a mode, not a second action -----------------------------
# A PATH without a nanobot binary is the "fresh" case.
out=$(PATH=/usr/bin:/bin install_nanobot)
t_contains "$out" "ACTION:nanobot.install --fresh" "a fresh Nanobot install runs nanobot.install"

TMPBIN=$(mktemp -d)
printf '#!/bin/sh\nexit 0\n' >"$TMPBIN/nanobot"
chmod +x "$TMPBIN/nanobot"
out=$(PATH="$TMPBIN:/usr/bin:/bin" CHOICE=REINSTALL install_nanobot)
t_contains "$out" "ACTION:nanobot.install --fresh --arg mode=reinstall" "Nanobot Reinstall passes the mode"
out=$(PATH="$TMPBIN:/usr/bin:/bin" CHOICE=UPDATE install_nanobot)
t_contains "$out" "ACTION:nanobot.install --fresh" "Nanobot Update keeps the package"
rm -rf "$TMPBIN"

_nanobot_uninstall() { printf 'UNINSTALL\n'; }
out=$(step_nanobot_prepare '{}' '{}' '{}')
t_not_contains "$out" "UNINSTALL" "a normal install does not remove Nanobot"
out=$(step_nanobot_prepare '{}' '{}' '{"mode":"reinstall"}')
t_contains "$out" "UNINSTALL" "reinstall mode removes Nanobot first"

# ---- --arg version reaches step_pnpm_tool -----------------------------------------
t_eq "2026.6.30" "$(_pnpm_requested_version '{"version":"2026.6.30"}')" \
    "a version parameter is read"
t_eq "" "$(_pnpm_requested_version '{}')" "no parameter means use the spec default"

t_exit
