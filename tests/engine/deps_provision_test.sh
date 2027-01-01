#!/usr/bin/env bash
# tests/engine/deps_provision_test.sh -- a fresh Termux gets its runtime dependencies.
#
# The catalog declared node/pnpm under requires.tools while nothing installed them,
# and PM2 was only installed by the TUI's PM2 menu. These assertions pin the spec
# wiring and the install helpers (pkg -> apt fallback, node/npm/pnpm/PM2 install).

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: dependency provisioning"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

# ---- every pnpm action ensures Node.js + pnpm ----------------------------------------
pnpm_specs=0
for f in "$REPO_ROOT"/actions/*/*.json; do
    if jq -e 'any(.steps[]; .run == "step_pnpm_tool" or .run == "step_pnpm_global")' "$f" >/dev/null 2>&1; then
        pnpm_specs=$((pnpm_specs + 1))
        if jq -e 'any(.steps[]; .run == "step_ensure_node")' "$f" >/dev/null 2>&1; then
            t_eq 0 0 "$(basename "$(dirname "$f")").$(basename "$f") ensures node/pnpm"
        else
            t_eq 1 0 "$(basename "$(dirname "$f")").$(basename "$f") ensures node/pnpm"
        fi
    fi
done
if [ "$pnpm_specs" -ge 4 ]; then
    t_eq 0 0 "all pnpm install specs were found ($pnpm_specs)"
else
    t_eq 1 0 "all pnpm install specs were found (got $pnpm_specs)"
fi

# ---- every start action ensures PM2 before its PM2 step ------------------------------
for f in openclaw hermes n8n paperclip ollama nanobot; do
    t_eq "step_ensure_pm2" \
        "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/$f/start.json")" \
        "$f.start has an Ensure PM2 step first"
done
for f in openclaw hermes n8n paperclip; do
    t_eq 1 "$(jq -r '[.steps[] | select(.run == "step_ensure_pm2")] | length' "$REPO_ROOT/actions/$f/install.json")" \
        "$f.install ensures PM2"
done
t_eq 1 "$(jq -r '[.steps[] | select(.run == "step_ensure_pm2")] | length' "$REPO_ROOT/actions/hermes/update.json")" \
    "hermes.update ensures PM2"

# ---- Nanobot is installable on a fresh device, not dead-locked on a wheel cache ------
t_eq "" \
    "$(jq -r '(.requires.predicates // []) | join(" ")' "$REPO_ROOT/actions/nanobot/install.json")" \
    "nanobot.install no longer requires a pre-existing wheel cache"
t_contains \
    "$(jq -r '.steps[] | select(.id == "deps") | .args.packages | join(" ")' "$REPO_ROOT/actions/nanobot/install.json")" \
    "rust" \
    "nanobot's deps step installs the Rust toolchain for a source build"

# ---- droidai_pkg_install falls back from pkg to apt ----------------------------------
mkdir -p "$TMP/bin" "$TMP/log" "$TMP/home" "$TMP/prefix"
cat >"$TMP/bin/pkg" <<'EOF'
#!/bin/sh
printf 'pkg %s\n' "$*" >> "$LOG_FILE_TEST"
exit 1
EOF
cat >"$TMP/bin/apt" <<'EOF'
#!/bin/sh
printf 'apt %s\n' "$*" >> "$LOG_FILE_TEST"
exit 0
EOF
chmod +x "$TMP/bin/pkg" "$TMP/bin/apt"
export LOG_FILE_TEST="$TMP/log/calls"
: >"$LOG_FILE_TEST"
PATH="$TMP/bin:$PATH" HOME="$TMP/home" PREFIX="$TMP/prefix" \
    bash -c '. "$1"; droidai_pkg_install jq' _ "$REPO_ROOT/lib/core/pkg.sh"
t_eq 0 "$?" "droidai_pkg_install succeeds through the apt fallback"
t_contains "$(cat "$LOG_FILE_TEST")" "apt install -y -o Dpkg::Options::=--force-confold jq" \
    "the apt fallback passes --force-confold"
t_contains "$(cat "$LOG_FILE_TEST")" "pkg install -y -o Dpkg::Options::=--force-confold jq" \
    "pkg is tried first"

# ---- ensure_pnpm and ensure_pm2 install the missing tools ----------------------------
mkdir -p "$TMP/pkg-bin" "$TMP/tools-bin" "$TMP/sys-bin"
: >"$LOG_FILE_TEST"
for util in mkdir ln rm cp chmod cat tail head tr; do
    p=$(command -v "$util" 2>/dev/null || true)
    [ -n "$p" ] && ln -sf "$p" "$TMP/sys-bin/$util"
done
BASH_BIN=$(command -v bash)
cat >"$TMP/npm-template" <<'EOF'
#!/bin/sh
case "$1" in --version) echo 10; exit 0 ;; esac
printf 'npm %s\n' "$*" >> "$LOG_FILE_TEST"
case "$*" in
    *install*"-g pnpm"*)
        printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo 9.15.4; fi\nexit 0\n' >"$FAKE_BIN/pnpm"
        chmod +x "$FAKE_BIN/pnpm"
        ;;
    *install*"-g pm2"*)
        printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo 5.0.0; fi\nexit 0\n' >"$FAKE_BIN/pm2"
        chmod +x "$FAKE_BIN/pm2"
        ;;
esac
exit 0
EOF
chmod +x "$TMP/npm-template"
cat >"$TMP/pkg-bin/pkg" <<'EOF'
#!/bin/sh
printf 'pkg %s\n' "$*" >> "$LOG_FILE_TEST"
if [ "$1" = "install" ]; then
    printf '#!/bin/sh\necho v20\n' >"$FAKE_BIN/node"
    cp "$NPM_TEMPLATE" "$FAKE_BIN/npm"
    chmod +x "$FAKE_BIN/node" "$FAKE_BIN/npm"
fi
exit 0
EOF
chmod +x "$TMP/pkg-bin/pkg"
RUN_PATH="$TMP/tools-bin:$TMP/pkg-bin:$TMP/sys-bin"
# shellcheck disable=SC2016  # $1 is expanded inside the child shell
PATH="$RUN_PATH" HOME="$TMP/home" PREFIX="$TMP/prefix" \
    FAKE_BIN="$TMP/tools-bin" NPM_TEMPLATE="$TMP/npm-template" LOG_FILE_TEST="$LOG_FILE_TEST" \
    "$BASH_BIN" -c '
        . "$1"
        get_mem_limit() { echo 512; }
        ensure_pnpm || exit 10
        ensure_pm2 || exit 11
    ' _ "$REPO_ROOT/lib/core/pkg.sh"
t_eq 0 "$?" "ensure_pnpm and ensure_pm2 succeed on a bare device"
t_contains "$(cat "$LOG_FILE_TEST")" "npm install -g pnpm@9.15.4" "pnpm is installed when missing"
t_contains "$(cat "$LOG_FILE_TEST")" "npm install -g pm2" "PM2 is installed when missing"

# When the commands already work, nothing is installed again.
: >"$LOG_FILE_TEST"
# shellcheck disable=SC2016  # $1 is expanded inside the child shell
PATH="$RUN_PATH" HOME="$TMP/home" PREFIX="$TMP/prefix" \
    FAKE_BIN="$TMP/tools-bin" NPM_TEMPLATE="$TMP/npm-template" LOG_FILE_TEST="$LOG_FILE_TEST" \
    "$BASH_BIN" -c '
        . "$1"
        get_mem_limit() { echo 512; }
        ensure_pnpm || exit 10
        ensure_pm2 || exit 11
    ' _ "$REPO_ROOT/lib/core/pkg.sh"
t_eq "" "$(cat "$LOG_FILE_TEST")" "a healthy toolchain is a no-op"

t_exit
