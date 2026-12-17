#!/bin/bash
# lib/steps/hermes.sh -- Hermes, via the toolkit's own repair funnel.
#
# Hermes is the one tool whose install is mostly *repair*: a venv whose interpreter
# drifts with `pkg upgrade`, platform shims that must exist before any launch, and
# dependency ownership that pip and the PM store fight over. install.sh already has
# the single funnel for all of that (`_hermes_ensure_termux_deps`), so this calls it
# rather than reimplementing — the same reason step_n8n reuses n8n_module_loads.

step_hermes_repair() {
    local src="$HOME/.hermes/hermes-agent"

    if [ ! -d "$src" ]; then
        echo "no Hermes checkout at $src"
        echo "install it once from the toolkit TUI (AGENTS -> Hermes), then re-run this action"
        return 1
    fi

    # A conflicted checkout is the documented brick: every launch dies on
    # '<<<<<<< Updated upstream'. Reset the one file the toolkit patches, from HEAD.
    if _hermes_checkout_broken "$src"; then
        echo "checkout has conflict markers — resetting hermes_cli/main.py from HEAD"
        ( cd "$src" && git checkout HEAD -- hermes_cli/main.py ) || return 1
    fi

    # Pins the venv interpreter, installs platform shims, installs deps from the wheel
    # cache, adds the honcho plugin when the home asks for it, and discards an
    # abandoned PM store. Its own failures are non-fatal by design; the smoke test is
    # the gate that matters.
    _hermes_ensure_termux_deps
    _hermes_cli_smoke_test
}

# step_hermes_install -- install when absent, repair when present.
#
# The app has one primary action per tool, labelled "Install" on an empty device and
# "Repair" once Hermes exists. This does the same dispatch the TUI's menu does, so the
# app can install Hermes on a fresh device without a second card; update/reinstall stay
# in the TUI because they need a choice (and update pulls upstream).
step_hermes_install() {
    local state
    state=$(_detect_hermes_state)
    case "$state" in
        yes)
            echo "Hermes is present — repairing"
            step_hermes_repair "$@"
            ;;
        partial)
            # The TUI's [F] Fix path: cheap repair, then the full installer if the venv
            # is not recoverable. That is what "Repair" means on a broken install.
            echo "Hermes is partially installed — running the full fix"
            _hermes_run_mode fix
            ;;
        *)
            echo "Hermes is not installed — running the installer"
            _hermes_run_mode install
            ;;
    esac
}

# step_hermes_update -- update an existing, healthy install.
#
# The update body (git pull, Termux-fix re-apply, dependency refresh from the wheel
# cache, PM2 restart) is _hermes_run_mode update, shared with the TUI. A partial
# checkout goes to Repair, which is the cheap path.
step_hermes_update() {
    local state
    state=$(_detect_hermes_state)
    case "$state" in
        yes)
            echo "updating Hermes"
            _hermes_run_mode update
            ;;
        partial)
            echo "Hermes is partially installed — use the Repair action"
            return 1
            ;;
        *)
            echo "Hermes is not installed — use the Install action"
            return 1
            ;;
    esac
}

# step_hermes_pm2 -- restart the gateway.
#
# `--interpreter bash` is mandatory: the hermes binary is a bash script, and PM2
# defaulting to node produces "SyntaxError: Unexpected identifier" on the next
# automatic restart.
step_hermes_pm2() {
    local bin pid
    bin=$(command -v hermes 2>/dev/null) || { echo "hermes is not on PATH"; return 1; }
    command -v pm2 >/dev/null 2>&1 || { echo "pm2 is not installed"; return 1; }

    # Start the venv interpreter with the entry point as an argument. Handing PM2 the
    # `hermes` shim plus `--interpreter bash` looks right but ended up running the venv
    # entry point (a Python file) under bash:
    #     venv/bin/hermes: line 5: syntax error near unexpected token `('
    # because whatever PM2 resolves to is not the bash shim. Naming python explicitly
    # removes the guesswork: no shebang resolution, no interpreter choice.
    local venv="$HOME/.hermes/hermes-agent/venv/bin"
    if [ ! -x "$venv/python" ] || [ ! -f "$venv/hermes" ]; then
        echo "no venv entry point at $venv/hermes"
        return 1
    fi

    pm2 delete hermes >/dev/null 2>&1 || true
    pm2 start "$venv/python" --name hermes --interpreter none -- "$venv/hermes" gateway 2>&1 | tail -3
    pm2 save >/dev/null 2>&1 || true

    sleep 6
    pid=$(pm2 jlist 2>/dev/null | jq -r '.[] | select(.name == "hermes") | .pid // empty' 2>/dev/null | head -1)
    if [ -z "$pid" ] || [ "$pid" = "0" ]; then
        echo "hermes did not get a real pid"
        return 1
    fi
    echo "hermes running: pid=$pid"
}

# step_hermes_uninstall -- remove Hermes.
#
# Not step_uninstall_tool: Hermes lives in ~/.hermes (venv, checkout, plugins, state),
# not in a per-tool pnpm project, and it is managed by PM2 under a bash interpreter.
# Removing the directory without stopping the process first leaves PM2 resurrecting a
# dead path on every boot.
step_hermes_uninstall() {
    # Exact name / bin path: the engine's own argv contains "hermes.uninstall", so a
    # broad `pkill -f hermes` would kill this run.
    pkill -9 -x hermes 2>/dev/null || true
    pkill -9 -f 'bin/hermes' 2>/dev/null || true
    if command -v pm2 >/dev/null 2>&1 && [ -f "$HOME/.pm2/pm2.pid" ]; then
        pm2 delete hermes >/dev/null 2>&1 || true
        pm2 save >/dev/null 2>&1 || true
    fi

    case "$HOME/.hermes" in
        "$HOME"/.hermes) ;;
        *) echo "refusing to remove an unexpected path"; return 1 ;;
    esac

    if [ -d "$HOME/.hermes" ] || [ -e "$HOME/.local/bin/hermes" ]; then
        rm -rf "$HOME/.hermes" "$HOME/.local/bin/hermes" \
            && echo "removed ~/.hermes and ~/.local/bin/hermes"
    else
        echo "already absent: $HOME/.hermes"
    fi
    # The PATH export outlives the directory; the TUI has always cleaned it, and a
    # stale line in ~/.bashrc is a broken tool on every new shell.
    _remove_hermes_bashrc_path 2>/dev/null || true

    # Same reason as step_uninstall_tool: a stale "install: ok" checkpoint would skip the
    # reinstall and fail at verify.
    if command -v state_dir >/dev/null 2>&1; then
        rm -f "$(state_dir)"/state/hermes.*.json 2>/dev/null || true
        echo "cleared install checkpoints for hermes"
    fi
    return 0
}
