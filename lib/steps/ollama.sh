#!/bin/bash
# lib/steps/ollama.sh -- Ollama is a pkg package, not a pnpm tool project.

step_ollama_uninstall() {
    _ollama_uninstall
}

# step_ollama_start -- the TUI's "Start Ollama" as a step the app can call.
#
# `--interpreter none` is deliberate: PM2 otherwise assumes a Node entry point and
# fails on the native binary. A real PID is the only proof that it is serving.
step_ollama_start() {
    local bin pid
    bin=$(command -v ollama 2>/dev/null) || { echo "ollama is not installed"; return 1; }
    command -v pm2 >/dev/null 2>&1 || { echo "pm2 is not installed"; return 1; }

    pm2 delete ollama >/dev/null 2>&1 || true
    pm2 start "$bin" --name ollama --interpreter none -- serve 2>&1 | tail -3
    pm2 save >/dev/null 2>&1 || true

    sleep 4
    pid=$(pm2 jlist 2>/dev/null | jq -r '.[] | select(.name == "ollama") | .pid // empty' 2>/dev/null | head -1)
    if [ -z "$pid" ] || [ "$pid" = "0" ]; then
        echo "ollama did not get a real pid"
        return 1
    fi
    echo "ollama running: pid=$pid"
    return 0
}
