#!/usr/bin/env bash
# shellcheck disable=SC2329  # the stubs are called indirectly by pnpm_repair_global_store
# tests/engine/pnpm_store_test.sh -- repair the nested pnpm global virtual store.
#
# `pnpm add -g` writes <global>/5/.pnpm; `cd <global>/5 && pnpm install` writes
# <global>/5/node_modules/.pnpm. Only one can exist, and neither repairs the other.
# The repair moves the nested store up and fixes both symlink shapes and the
# recorded virtualStoreDir.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: pnpm global store repair"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/pnpm"
chmod +x "$TMP/bin/pnpm"
PATH="$TMP/bin:$PATH"
export PATH

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/core/pnpm.sh"
status_msg() { :; }
success_msg() { :; }
warn_msg() { :; }
pnpm_root_g() { printf '%s' "${FAKE_ROOT:-}"; }

G="$TMP/global/5"
mkdir -p \
    "$G/node_modules/.pnpm/foo@1.0.0/node_modules/foo" \
    "$G/node_modules/.pnpm/@scope+bar@2.0.0/node_modules/@scope/bar" \
    "$G/node_modules/@scope"
ln -s ".pnpm/foo@1.0.0/node_modules/foo" "$G/node_modules/foo"
ln -s "../.pnpm/@scope+bar@2.0.0/node_modules/@scope/bar" "$G/node_modules/@scope/bar"
printf 'virtualStoreDir: .pnpm\nstoreDir: /tmp/store\n' >"$G/node_modules/.modules.yaml"

FAKE_ROOT="$G/node_modules" pnpm_repair_global_store
t_eq 0 "$?" "the repair succeeds"

if [ -d "$G/.pnpm/foo@1.0.0/node_modules/foo" ]; then
    t_eq 0 0 "the unscoped package moved to the flat store"
else
    t_eq 1 0 "the unscoped package moved to the flat store"
fi
if [ -d "$G/.pnpm/@scope+bar@2.0.0/node_modules/@scope/bar" ]; then
    t_eq 0 0 "the scoped package moved to the flat store"
else
    t_eq 1 0 "the scoped package moved to the flat store"
fi
if [ -d "$G/node_modules/.pnpm" ]; then
    t_eq 1 0 "the nested store is gone"
else
    t_eq 0 0 "the nested store is gone"
fi

t_eq "../.pnpm/foo@1.0.0/node_modules/foo" "$(readlink "$G/node_modules/foo")" \
    "the unscoped link gained one level"
t_eq "../../.pnpm/@scope+bar@2.0.0/node_modules/@scope/bar" "$(readlink "$G/node_modules/@scope/bar")" \
    "the scoped link gained one level"
if [ -e "$G/node_modules/foo" ] && [ -e "$G/node_modules/@scope/bar" ]; then
    t_eq 0 0 "both repaired links resolve"
else
    t_eq 1 0 "both repaired links resolve"
fi
t_eq 0 "$(grep -qx 'virtualStoreDir: ../.pnpm' "$G/node_modules/.modules.yaml"; echo $?)" \
    "the recorded virtualStoreDir is rewritten"
t_eq 0 "$(grep -qx 'storeDir: /tmp/store' "$G/node_modules/.modules.yaml"; echo $?)" \
    "unrelated .modules.yaml lines are kept"

# A healthy (-g) layout is a no-op.
H="$TMP/healthy"
mkdir -p "$H/.pnpm/keep" "$H/node_modules"
printf 'virtualStoreDir: ../.pnpm\n' >"$H/node_modules/.modules.yaml"
FAKE_ROOT="$H/node_modules" pnpm_repair_global_store
t_eq 0 "$?" "a healthy store is accepted"
if [ -d "$H/.pnpm/keep" ] && [ ! -d "$H/node_modules/.pnpm" ]; then
    t_eq 0 0 "a healthy store is untouched"
else
    t_eq 1 0 "a healthy store is untouched"
fi

t_exit
