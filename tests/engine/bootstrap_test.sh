#!/usr/bin/env bash
# tests/engine/bootstrap_test.sh -- the piped installer's self-bootstrap.
#
# `curl .../install.sh | bash` has no checkout beside it. The script now fetches
# ~/droid-ai-toolkit and re-execs that copy, so the TUI and the app execute the same
# code. These tests use a local git fixture (and a local tarball) instead of GitHub:
# the fetch is the behaviour under test, not the network.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: piped self-bootstrap"
t_init
trap t_cleanup EXIT

# piped_install <home> <dest> <repo-url> <tgz-url> [args...]
# Runs a copy of install.sh with stdin redirected from the file, which is what a pipe
# looks like to the script (no BASH_SOURCE, no checkout). Sets PIPED_RC/PIPED_OUT.
piped_install() {
    local home="$1" dest="$2" repo="$3" tgz="$4"
    shift 4
    PIPED_OUT=$(
        HOME="$home" DROIDAI_DEST="$dest" \
            DROIDAI_BOOTSTRAP_REPO="$repo" DROIDAI_BOOTSTRAP_TGZ="$tgz" \
            bash -s -- "$@" <"$REPO_ROOT/install.sh" 2>&1
    )
    PIPED_RC=$?
}

# fixture <dir> <marker> -- a tiny git repo that proves the checkout was re-exec'd.
fixture() {
    local dir="$1" marker="$2"
    mkdir -p "$dir/lib"
    cat >"$dir/install.sh" <<EOF
#!/bin/bash
printf '%s pwd=%s args=%s\n' "$marker" "\$(pwd)" "\$*"
EOF
    : >"$dir/lib/.keep"
    (
        cd "$dir" || exit 1
        git init -q
        git add -A
        git -c user.email=test@example.invalid -c user.name=test commit -qm init
    )
}

if ! command -v git >/dev/null 2>&1; then
    printf '  SKIP  git is not installed\n'
    t_exit
fi

# ---- fetch from git and re-exec -----------------------------------------------------
repo="$TMP_ROOT/repo"
fixture "$repo" "git fixture ran"
piped_install "$TMP_ROOT/home-git" "$TMP_ROOT/dest-git" "file://$repo" "file://$TMP_ROOT/none.tar.gz" --api list
t_eq 0 "$PIPED_RC" "a piped run bootstraps and exits 0"
t_contains "$PIPED_OUT" "Fetching the toolkit" "the bootstrap says what it is doing"
t_contains "$PIPED_OUT" "git fixture ran" "the re-exec runs the fetched checkout"
t_contains "$PIPED_OUT" "args=--api list" "the bootstrap passes the original arguments"
if [ -f "$TMP_ROOT/dest-git/install.sh" ]; then
    t_eq 0 0 "the checkout is installed at the destination"
else
    t_eq 1 0 "the checkout is installed at the destination"
fi

# ---- a checkout never fetches -------------------------------------------------------
#
# This is the app's path and a developer's path. A fetch here would be a surprise, and
# in an offline session it would turn a working command into a failure.
checkout_out=$(
    cd "$REPO_ROOT" && HOME="$TMP_ROOT/home-checkout" \
        DROIDAI_BOOTSTRAP_REPO="file://$TMP_ROOT/missing" \
        bash install.sh --api list 2>&1
)
checkout_rc=$?
t_eq 0 "$checkout_rc" "running from a checkout still succeeds"
t_json "$checkout_out" "running from a checkout still returns the catalog"
t_not_contains "$checkout_out" "Fetching the toolkit" "running from a checkout never fetches"

# ---- refresh failure falls back to the existing checkout, with a warning ------------
stale="$TMP_ROOT/dest-stale"
mkdir -p "$stale/lib"
cat >"$stale/install.sh" <<'EOF'
#!/bin/bash
printf 'stale fixture ran args=%s\n' "$*"
EOF
piped_install "$TMP_ROOT/home-stale" "$stale" \
    "file://$TMP_ROOT/missing-repo" "file://$TMP_ROOT/missing.tar.gz" --api list
t_eq 0 "$PIPED_RC" "an unreachable refresh still runs an existing checkout"
t_contains "$PIPED_OUT" "may be stale" "the fallback warns that the checkout may be stale"
t_contains "$PIPED_OUT" "stale fixture ran" "the fallback runs the existing checkout"

# ---- tarball fallback ---------------------------------------------------------------
if command -v curl >/dev/null 2>&1 && command -v tar >/dev/null 2>&1; then
    pkg="$TMP_ROOT/pkg"
    fixture "$pkg" "tar fixture ran"
    tar -czf "$TMP_ROOT/pkg.tar.gz" -C "$TMP_ROOT/pkg" .
    piped_install "$TMP_ROOT/home-tar" "$TMP_ROOT/dest-tar" \
        "file://$TMP_ROOT/missing-repo" "file://$TMP_ROOT/pkg.tar.gz" --api list
    t_eq 0 "$PIPED_RC" "a piped run falls back to the tarball when git fails"
    t_contains "$PIPED_OUT" "tar fixture ran" "the tarball path re-execs the checkout"
else
    printf '  SKIP  curl/tar not installed\n'
fi

t_exit
