#!/usr/bin/env bash
# shellcheck disable=SC2329,SC2016  # stubs are indirect; $HOME in JSON is expanded by the step
# tests/engine/uninstall_specs_test.sh -- remove a pkg tool, a pip tool and a service.
#
# Ollama is a Termux package, Nanobot is pip, and Paperclip is a standalone server:
# none of them lives in tools/<tool>, so the generic step_uninstall_tool cannot remove
# them. These specs must stop the process and remove the right thing, and must keep
# data the menu promises to keep (Ollama models), while removing data it promises to
# remove (~/.nanobot).

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: uninstall specs"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home"
# step_remove_dir expands $PREFIX; the test lives outside Termux.
export PREFIX=/usr

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/ollama.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/nanobot.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/paperclip.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/verify.sh"

export STUB_CALLS="$TMP/calls"
cat >"$TMP/bin/pm2" <<'EOF'
#!/bin/bash
printf 'PM2:%s\n' "$*" >> "$STUB_CALLS"
EOF
cat >"$TMP/bin/pkill" <<'EOF'
#!/bin/bash
printf 'PKILL:%s\n' "$*" >> "$STUB_CALLS"
EOF
cat >"$TMP/bin/pip3" <<'EOF'
#!/bin/bash
printf 'PIP:%s\n' "$*" >> "$STUB_CALLS"
EOF
cat >"$TMP/bin/dpkg" <<'EOF'
#!/bin/bash
exit 0    # pretend the package is installed
EOF
chmod +x "$TMP/bin"/*
export PATH="$TMP/bin:$PATH"
execute() { printf 'EXEC:%s\n' "$1" >> "$STUB_CALLS"; return 0; }

# ---- Ollama: stop PM2/process, remove the package, keep the models ------------------
mkdir -p "$TMP/home/.ollama/models"
HOME="$TMP/home" _ollama_uninstall
t_eq 0 "$?" "Ollama uninstall succeeds"
calls=$(cat "$TMP/calls")
t_contains "$calls" "PM2:delete ollama" "Ollama's PM2 entry is removed"
t_contains "$calls" "PKILL:-9 -x ollama" "the Ollama process is stopped by exact name"
t_contains "$calls" "EXEC:pkg uninstall -y ollama" "the pkg package is removed"
if [ -d "$TMP/home/.ollama/models" ]; then
    t_eq 0 0 "downloaded Ollama models are preserved"
else
    t_eq 1 0 "downloaded Ollama models are preserved"
fi

# ---- Nanobot: stop the process, pip uninstall, remove ~/.nanobot -------------------
: >"$TMP/calls"
mkdir -p "$TMP/home/.nanobot"
HOME="$TMP/home" _nanobot_uninstall
t_eq 0 "$?" "Nanobot uninstall succeeds"
calls=$(cat "$TMP/calls")
t_contains "$calls" "PKILL:-9 -x nanobot" "the Nanobot process is stopped by exact name"
t_contains "$calls" "PIP:uninstall -y nanobot-ai" "the pip package is uninstalled"
if [ -d "$TMP/home/.nanobot" ]; then
    t_eq 1 0 "Nanobot data is removed"
else
    t_eq 0 0 "Nanobot data is removed"
fi

# ---- Paperclip: stop service and PM2, keep source and database ---------------------
: >"$TMP/calls"
mkdir -p "$TMP/home/paperclip"
PAPERCLIP_SERVICE_DIR="$TMP/service" HOME="$TMP/home" _paperclip_uninstall_soft
t_eq 0 "$?" "Paperclip soft uninstall succeeds"
calls=$(cat "$TMP/calls")
t_contains "$calls" "PM2:delete paperclip" "Paperclip's PM2 entry is removed"
t_contains "$calls" "PM2:save" "the PM2 dump is saved after the delete"
t_contains "$calls" "EXEC:sv down" "the native service is stopped"
if [ -d "$TMP/home/paperclip" ]; then
    t_eq 0 0 "Paperclip source is preserved by the soft uninstall"
else
    t_eq 1 0 "Paperclip source is preserved by the soft uninstall"
fi

# ---- step_remove_dir: removes a child of HOME, refuses anything else ----------------
mkdir -p "$TMP/home/.pi"
HOME="$TMP/home" step_remove_dir '{"args":{"path":"$HOME/.pi"}}'
t_eq 0 "$?" "step_remove_dir removes the Pi config directory"
if [ -d "$TMP/home/.pi" ]; then
    t_eq 1 0 "the Pi config directory is gone"
else
    t_eq 0 0 "the Pi config directory is gone"
fi
HOME="$TMP/home" step_remove_dir '{"args":{"path":"/etc"}}' >/dev/null 2>&1
t_nonzero "$?" "step_remove_dir refuses a path outside Termux"
HOME="$TMP/home" step_remove_dir '{"args":{"path":"$HOME"}}' >/dev/null 2>&1
t_nonzero "$?" "step_remove_dir refuses HOME itself"

# ---- the catalog uses the new primitives -------------------------------------------
t_eq "step_ollama_uninstall" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/ollama/uninstall.json")" \
    "ollama.uninstall uses the pkg-aware step"
t_eq "step_nanobot_uninstall" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/nanobot/uninstall.json")" \
    "nanobot.uninstall exists and uses the pip-aware step"
t_eq "step_paperclip_uninstall" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/paperclip/uninstall.json")" \
    "paperclip.uninstall exists and stops the server"
t_eq "step_remove_dir" \
    "$(jq -r '.steps[] | select(.id == "config") | .run' "$REPO_ROOT/actions/pi/uninstall.json")" \
    "pi.uninstall removes ~/.pi"

t_exit
