#!/usr/bin/env bash
# shellcheck disable=SC2329  # the stubs are called indirectly by the Paperclip helpers
# tests/engine/paperclip_test.sh -- install/update backup, repair, and verification.
#
# paperclip_manual_install.sh has no mode flags and wipes ~/paperclip. An update is
# therefore backup -> script -> restore, implemented in the toolkit; repair is the
# cheap patches + PostgreSQL + PM2 path and must never reinstall.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: Paperclip install, update, repair"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
HOME="$TMP/home"
PREFIX=/usr
export HOME PREFIX
mkdir -p "$HOME"

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/paperclip.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/paperclip.sh"

cat >"$TMP/fake-installer.sh" <<'EOF'
#!/bin/bash
echo "fake installer ran"
rm -rf "$HOME/paperclip"
mkdir -p "$HOME/paperclip/server/dist"
echo x >"$HOME/paperclip/server/dist/index.js"
EOF
chmod +x "$TMP/fake-installer.sh"
_paperclip_resolve_script() { printf '%s' "$TMP/fake-installer.sh"; }

# ---- a fresh install makes no backup ------------------------------------------------
_paperclip_install install
t_eq 0 "$?" "a fresh install runs the standalone installer"
if [ -f "$HOME/paperclip/server/dist/index.js" ]; then
    t_eq 0 0 "the fake installer left a server bundle"
else
    t_eq 1 0 "the fake installer left a server bundle"
fi
backups=$(compgen -G "$HOME/.paperclip_backup_*" || true)
t_eq "" "$backups" "a fresh install does not create a backup"

# ---- an update backs up and restores the user configs -------------------------------
rm -rf "$HOME/paperclip" "$HOME"/.paperclip_backup_*
mkdir -p "$HOME/paperclip/server/dist" "$HOME/paperclip/config" "$HOME/paperclip/instances/default"
: >"$HOME/paperclip/server/dist/index.js"
echo cfg >"$HOME/paperclip/config/settings.json"
echo state >"$HOME/paperclip/instances/default/state.json"
echo eco >"$HOME/paperclip/ecosystem.config.cjs"

_paperclip_install auto
t_eq 0 "$?" "an auto update runs the installer"
if [ -f "$HOME/paperclip/config/settings.json" ] && [ -f "$HOME/paperclip/instances/default/state.json" ]; then
    t_eq 0 0 "update restores config and instance data"
else
    t_eq 1 0 "update restores config and instance data"
fi
if [ -f "$HOME/paperclip/ecosystem.config.cjs" ]; then
    t_eq 0 0 "update restores the PM2 ecosystem file"
else
    t_eq 1 0 "update restores the PM2 ecosystem file"
fi
backups=$(compgen -G "$HOME/.paperclip_backup_*" || true)
t_eq "" "$backups" "a successful update removes its backup"

# ---- a failed update keeps the backup, so nothing is silently lost ------------------
cat >"$TMP/fake-fail.sh" <<'EOF'
#!/bin/bash
rm -rf "$HOME/paperclip"
exit 1
EOF
chmod +x "$TMP/fake-fail.sh"
_paperclip_resolve_script() { printf '%s' "$TMP/fake-fail.sh"; }
mkdir -p "$HOME/paperclip/server/dist" "$HOME/paperclip/config"
: >"$HOME/paperclip/server/dist/index.js"
echo cfg >"$HOME/paperclip/config/settings.json"
_paperclip_install auto
t_nonzero "$?" "a failed update reports failure"
backups=$(compgen -G "$HOME/.paperclip_backup_*" || true)
if [ -n "$backups" ]; then
    t_eq 0 0 "a failed update leaves the backup in place"
else
    t_eq 1 0 "a failed update leaves the backup in place"
fi
rm -rf "$HOME"/.paperclip_backup_*

# ---- mode parsing: auto is the default, update is explicit --------------------------
_paperclip_install() { echo "MODE=$1"; }
out=$(step_paperclip_install '{}' '{}' '{}')
t_contains "$out" "MODE=auto" "no mode means auto"
out=$(step_paperclip_install '{}' '{}' '{"mode":"update"}')
t_contains "$out" "MODE=update" "an update mode is passed through"

# ---- repair: patches, PostgreSQL, PM2; no reinstall ---------------------------------
mkdir -p "$HOME/paperclip"
apply_patches() { echo "PATCH" >>"$TMP/calls"; }
safe_timeout() { return 0; }   # psql succeeds; the pg_ctl path is skipped
pkill() { :; }
pm2() { echo "PM2:$*" >>"$TMP/calls"; }
: >"$TMP/calls"
_paperclip_repair
t_eq 0 "$?" "the repair succeeds"
calls=$(cat "$TMP/calls")
t_contains "$calls" "PATCH" "the repair re-applies the patches"
t_contains "$calls" "PM2:start npm --name paperclip" "the repair starts the PM2 process"
t_contains "$calls" "PM2:save" "the repair saves the PM2 dump"

# ---- PM2 verification needs an actually online process ------------------------------
pm2() { printf '%s' "${PM2_JSON:-[]}"; }
PM2_JSON='[{"name":"paperclip","pm2_env":{"status":"online"}}]' step_paperclip_verify
t_eq 0 "$?" "an online Paperclip verifies"
PM2_JSON='[{"name":"paperclip","pm2_env":{"status":"errored"}}]' step_paperclip_verify >/dev/null 2>&1
t_nonzero "$?" "an errored Paperclip fails verification"

# ---- the catalog uses the new steps and no longer hard-gates PostgreSQL -------------
t_eq "step_paperclip_install" \
    "$(jq -r '.steps[0].run' "$REPO_ROOT/actions/paperclip/install.json")" \
    "paperclip.install uses the backup-aware step"
t_eq "" \
    "$(jq -r '(.requires.predicates // []) | join(" ")' "$REPO_ROOT/actions/paperclip/install.json")" \
    "the install no longer requires a pre-running PostgreSQL"
t_eq "step_paperclip_repair" \
    "$(jq -r '.steps[] | select(.id == "repair") | .run' "$REPO_ROOT/actions/paperclip/repair.json")" \
    "paperclip.repair uses the repair step"
t_eq "step_paperclip_start" \
    "$(jq -r '.steps[] | select(.id == "start") | .run' "$REPO_ROOT/actions/paperclip/install.json")" \
    "paperclip.install starts the server before verifying PM2"

# The standalone installer runs from the app/TUI: it must never kill the shared PM2
# daemon (Hermes is PM2-managed), nor n8n.
if grep -q 'pkill -f "pm2"' "$REPO_ROOT/paperclip_manual_install.sh"; then
    t_eq 1 0 "the installer never kills the shared PM2 daemon"
else
    t_eq 0 0 "the installer never kills the shared PM2 daemon"
fi
if grep -q 'pkill -f "node\.\*n8n"' "$REPO_ROOT/paperclip_manual_install.sh"; then
    t_eq 1 0 "the installer never kills unrelated n8n processes"
else
    t_eq 0 0 "the installer never kills unrelated n8n processes"
fi

# The assets are not on the newest (APK-only) release; the tag must be pinned.
if grep -q 'releases/latest' "$REPO_ROOT/paperclip_manual_install.sh"; then
    t_eq 1 0 "the installer does not ask the latest release for the Paperclip assets"
else
    t_eq 0 0 "the installer does not ask the latest release for the Paperclip assets"
fi
t_contains "$(grep -m1 '^TOOLKIT_VERSION=' "$REPO_ROOT/paperclip_manual_install.sh")" 'v1.12.1' \
    "the installer pins the release carrying the Paperclip assets"
t_contains "$(grep -m1 '^PAPERCLIP_TAG=' "$REPO_ROOT/paperclip_manual_install.sh")" 'v0.3.1' \
    "the Paperclip clone is pinned to the dist-asset tag"
# shellcheck disable=SC2016  # the literal variable is what the script must contain
if grep -q -- '--branch "$PAPERCLIP_TAG"' "$REPO_ROOT/paperclip_manual_install.sh"; then
    t_eq 0 0 "the clone uses the pinned tag"
else
    t_eq 1 0 "the clone uses the pinned tag"
fi
if grep -q -- '--frozen-lockfile' "$REPO_ROOT/paperclip_manual_install.sh"; then
    t_eq 0 0 "the installer requests a frozen lockfile"
else
    t_eq 1 0 "the installer requests a frozen lockfile"
fi
# v0.3.1 rejects the old config shape. Keep the generated schema in lockstep.
# shellcheck disable=SC2016  # these are literal strings that must appear in the script
for key in '"$meta": { version: 1' 'mode: "file"' 'deploymentMode: "local_trusted"' 'PAPERCLIP_AGENT_JWT_SECRET=${JWT_SECRET}'; do
    if grep -Fq "$key" "$REPO_ROOT/paperclip_manual_install.sh"; then
        t_eq 0 0 "the installer writes v0.3.1 config: $key"
    else
        t_eq 1 0 "the installer writes v0.3.1 config: $key"
    fi
done
if grep -Fq '"version":"1"' "$REPO_ROOT/paperclip_manual_install.sh" || \
   grep -Fq '"bind":"loopback"' "$REPO_ROOT/paperclip_manual_install.sh"; then
    t_eq 1 0 "the installer no longer writes the old Paperclip config"
else
    t_eq 0 0 "the installer no longer writes the old Paperclip config"
fi
lock="$REPO_ROOT/assets/paperclip-lock-v0.3.1.yaml"
if [ -f "$lock" ]; then
    t_eq 0 0 "the sanitized v0.3.1 lockfile is present"
    t_eq 0 "$(grep -c 'sharp@' "$lock")" "the v0.3.1 lockfile has no sharp native package"
    if [ "$(grep -c '@esbuild/android-arm64' "$lock")" -gt 0 ]; then
        t_eq 0 0 "the v0.3.1 lockfile has Android esbuild packages"
    else
        t_eq 1 0 "the v0.3.1 lockfile has Android esbuild packages"
    fi
else
    t_eq 1 0 "the sanitized v0.3.1 lockfile is present"
fi

t_exit
