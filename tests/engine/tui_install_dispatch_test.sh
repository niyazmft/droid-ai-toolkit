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

is_installed() { [ "${INSTALLED:-0}" = "1" ]; }
confirm_action() { return 0; }
wait_to_continue() { :; }
show_whi_menu() { printf '%s' "${CHOICE:-}"; }
tui_run_action() { printf 'ACTION:%s\n' "$*"; }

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

t_exit
