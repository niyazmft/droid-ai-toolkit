#!/usr/bin/env bash
# shellcheck disable=SC2329  # the stubs below are invoked indirectly by the step
# tests/engine/hermes_dispatch_test.sh -- the app's one Hermes action picks a mode.
#
# The app has one primary action per tool. On an empty device it must install; on a
# device where Hermes exists it must repair (the label says "Repair"). Update is a
# secondary action and must refuse when there is nothing to update. The real install
# body is shared with the TUI (_hermes_run_mode); this test pins the dispatch only.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: Hermes action dispatch"

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/hermes.sh"

# Stubs: no device work. The step calls these; overriding after the source is the point.
_detect_hermes_state() { printf '%s' "${STATE:-no}"; }
step_hermes_repair() { echo "REPAIR"; }
_hermes_run_mode() { echo "MODE=$1"; }

out=$(STATE=no step_hermes_install '{}' '{}' '{}')
t_eq 0 "$?" "install on an empty device succeeds"
t_contains "$out" "MODE=install" "install on an empty device runs the installer"

out=$(STATE=yes step_hermes_install '{}' '{}' '{}')
t_eq 0 "$?" "install on an installed device succeeds"
t_contains "$out" "REPAIR" "install on an installed device repairs"
t_not_contains "$out" "MODE=install" "install on an installed device does not reinstall"

out=$(STATE=partial step_hermes_install '{}' '{}' '{}')
t_contains "$out" "MODE=fix" "install on a partial device runs the full fix"

out=$(STATE=yes step_hermes_update '{}' '{}' '{}')
t_eq 0 "$?" "update on an installed device succeeds"
t_contains "$out" "MODE=update" "update runs the update mode"

STATE=partial step_hermes_update '{}' '{}' '{}' >/dev/null 2>&1
t_nonzero "$?" "update refuses a partial install"
STATE=no step_hermes_update '{}' '{}' '{}' >/dev/null 2>&1
t_nonzero "$?" "update refuses an absent install"

t_exit
