#!/usr/bin/env bash
# shellcheck disable=SC2329  # the stubs below are invoked indirectly by step_n8n_cleanup
# tests/engine/n8n_cleanup_test.sh -- the app's n8n uninstall must remove the proxy and data.
#
# step_uninstall_tool only knows about tools/<tool>. The TLS proxy, the n8n process and
# the data directories need step_n8n_cleanup; without it an app uninstall left n8n-proxy,
# nginx and ~/n8n_server behind (device, 2026-12-14). The destructive bits are stubbed so
# this runs on a laptop; the assertions are about what the function removes and asks PM2
# to delete.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: n8n uninstall cleanup"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/steps/n8n.sh"

# Stubs: nothing real may be killed or deleted outside $TMP.
remove_n8n_service_files() { :; }
pkill() { :; }
pm2() { printf 'pm2 %s\n' "$*" >>"$TMP/pm2.log"; }
command() {
    case "$1" in
        -v) case "$2" in pm2) return 0 ;; *) builtin command -v "$2" ;; esac ;;
        *) builtin command "$@" ;;
    esac
}

home="$TMP/home"
mkdir -p "$home/n8n_server/config" "$home/n8n_server/certs" "$home/.n8n" "$home/keep"
printf 'N8N_SECURE_COOKIE=true\n' >"$home/n8n_server/config/n8n.env"
printf 'data\n' >"$home/.n8n/database.sqlite"
printf 'keep\n' >"$home/keep/file"

HOME="$home" step_n8n_cleanup
t_eq 0 "$?" "the cleanup succeeds"
if [ -d "$home/n8n_server" ]; then
    t_eq 1 0 "n8n_server is removed"
else
    t_eq 0 0 "n8n_server is removed"
fi
if [ -d "$home/.n8n" ]; then
    t_eq 1 0 "the n8n data directory is removed"
else
    t_eq 0 0 "the n8n data directory is removed"
fi
if [ -f "$home/keep/file" ]; then
    t_eq 0 0 "unrelated files are untouched"
else
    t_eq 1 0 "unrelated files are untouched"
fi
t_contains "$(cat "$TMP/pm2.log" 2>/dev/null)" "delete n8n-proxy" "PM2 is asked to delete n8n-proxy"
if grep -qx 'pm2 delete n8n' "$TMP/pm2.log" 2>/dev/null; then
    t_eq 0 0 "PM2 is asked to delete n8n"
else
    t_eq 1 0 "PM2 is asked to delete n8n"
fi

t_exit
