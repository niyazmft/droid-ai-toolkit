#!/bin/bash
# lib/steps/deps.sh -- runtime dependencies an action can install on a fresh Termux.
#
# The catalog's `requires.tools` used to name node/pnpm while nothing provisioned
# them. These steps are the missing half: install specs call step_ensure_node before
# a pnpm install, and start/install specs call step_ensure_pm2 before any PM2 step.
# Both are idempotent: when the tool works, they return immediately.

step_ensure_node() {
    ensure_pnpm
}

step_ensure_pm2() {
    ensure_pm2
}
