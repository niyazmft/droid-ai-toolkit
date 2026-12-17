#!/bin/bash
# lib/tools/hermes.sh -- Hermes install, repair and venv hardening.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# Architecture guard for armv8l/armv7l (shared by Hermes and Nanobot)
_guard_armv8l() {
    local arch; arch="$(uname -m)"
    if [ "$arch" = "armv8l" ] || [ "$arch" = "armv7l" ]; then
        echo -e "\n${YELLOW}ℹ️  $1 is not supported on ${arch}.${NC}"
        echo -e "   Reason: jiter requires Rust compilation via maturin, which${NC}"
        echo -e "   does not support the ${arch} architecture.${NC}"
        echo -e "   Workaround: Run on a device with aarch64 or x86_64.${NC}"
        wait_to_continue
        return 1
    fi
    return 0
}

# Detect Hermes installation state: returns yes, partial, or no
_detect_hermes_state() {
    local hcmd=""
    hcmd=$(type -P hermes 2>/dev/null || true)
    if [ -n "$hcmd" ] || [ -f "$HOME/.hermes/bin/hermes" ]; then
        # A `pkg upgrade` can leave the venv interpreter pointing at a new
        # Python major version while its site-packages stay behind; Hermes then
        # crash-loops on "No module named yaml" even though the launcher exists.
        # Report that as broken so the menu offers [F] Fix instead of [U] Update.
        # Only downgrade when a venv actually exists — an install without one
        # (pip-installed elsewhere) cannot be judged by this test.
        if [ ! -f "$HOME/.hermes/hermes-agent/venv/pyvenv.cfg" ] || _hermes_venv_resolves; then
            # The launcher existing proves nothing: a checkout left with merge
            # conflict markers (an interrupted merge / conflicted stash pop) has
            # a launcher that dies on import, and that state must offer [F] Fix.
            if _hermes_checkout_broken; then
                echo "partial"
            else
                echo "yes"
            fi
        else
            echo "partial"
        fi
    elif grep -q 'hermes' "$HOME/.bashrc" 2>/dev/null || [ -d "$HOME/.hermes" ]; then
        echo "partial"
    else
        echo "no"
    fi
}

# Export Rust/Cargo environment for low-RAM Termux builds
_setup_rust_env() {
    export CARGO_BUILD_JOBS=1
    export CARGO_NET_GIT_FETCH_WITH_CLI=true
    export RUSTFLAGS="-C opt-level=2"
    local android_api_level=$(getprop ro.build.version.sdk 2>/dev/null || echo "34")
    export ANDROID_API_LEVEL=${android_api_level}
    export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=clang
    echo "$android_api_level"  # Return for caller reuse
}

# Run the official Termux extra install to pull in all tested Android deps.
# The upstream installer's pip step often silently falls back to a base
# (incomplete) install when .[termux-all] fails. We run .[termux] explicitly
# after every install/update to ensure the venv is complete.
# --- Hermes wheel-cache helpers ---
# Compiling cryptography, pydantic-core, jiter, Pillow, etc. from source
# takes 30–90 min on Android. After a successful install we persist pip's
# built wheels to ~/.hermes/wheel-cache. On future reinstalls the
# PIP_FIND_LINKS env var tells pip to use these prebuilt wheels first,
# skipping compilation entirely.
HERMES_WHEEL_CACHE="$HOME/.hermes/wheel-cache"

_hermes_prepare_wheel_cache() {
    mkdir -p "$HERMES_WHEEL_CACHE"
    local count=0
    count=$(find "$HERMES_WHEEL_CACHE" -maxdepth 1 -name "*.whl" 2>/dev/null | wc -l)
    if [ "$count" -gt 0 ]; then
        status_msg "Found $count cached wheels — compilation will be skipped for cached packages"
        success_msg
    fi
    export PIP_FIND_LINKS="$HERMES_WHEEL_CACHE"

    # Pip on Android reports compatible tags as linux_aarch64, but wheels built
    # on-device via maturin/setuptools have android_29_arm64_v8a tags. Create
    # symlink aliases with linux_aarch64 tags so pip matches them during
    # --find-links resolution. The .so inside is identical; only the platform tag
    # in the filename differs.
    local w alias_name
    find "$HERMES_WHEEL_CACHE" -maxdepth 1 -name "*-android_*_arm64_v8a.whl" 2>/dev/null | while IFS= read -r w; do
        alias_name=$(basename "$w" | sed 's/-android_[0-9]*_arm64_v8a/-linux_aarch64/')
        [ -e "$HERMES_WHEEL_CACHE/$alias_name" ] || ln -sf "$w" "$HERMES_WHEEL_CACHE/$alias_name" 2>/dev/null || true
    done
}

_hermes_save_wheel_cache() {
    local pip_cache_dir count=0
    mkdir -p "$HERMES_WHEEL_CACHE"
    pip_cache_dir=$(python3 -m pip cache dir 2>/dev/null) || return 0
    if [ -d "$pip_cache_dir/wheels" ]; then
        find "$pip_cache_dir/wheels" -maxdepth 4 -name "*.whl" -mmin -120 -exec cp -n {} "$HERMES_WHEEL_CACHE/" \; 2>/dev/null
    fi
    count=$(find "$HERMES_WHEEL_CACHE" -maxdepth 1 -name "*.whl" 2>/dev/null | wc -l)
    if [ "$count" -gt 0 ]; then
        status_msg "Saved $count prebuilt wheels to cache for fast future reinstalls"
        success_msg
    fi
}

# Apply the Termux fast-version fix to hermes_cli/main.py.
# Handles both the old (v0.18.x) _try_termux_ultrafast_version() and
# the new (v0.20.0+) _try_ultrafast_version() call site.
# Idempotent — safe to call multiple times.
_hermes_apply_termux_fix() {
    local _src_dir="${1:-$HOME/.hermes/hermes-agent}"
    local _main="$_src_dir/hermes_cli/main.py"
    [ -f "$_main" ] || return 0

    # v0.18.x: if _try_termux_ultrafast_version():
    if grep -q '_try_termux_ultrafast_version' "$_main" 2>/dev/null; then
        sed -i 's/if _try_termux_ultrafast_version():/if False:  # Termux fix (upstream PROJECT_ROOT race)/' "$_main" 2>/dev/null || true
    fi
    # v0.20.0+: if _try_ultrafast_version():  (only the call site, not the def)
    if grep -q '^if _try_ultrafast_version():' "$_main" 2>/dev/null; then
        sed -i 's/^if _try_ultrafast_version():/if False:  # Termux fix (upstream PROJECT_ROOT race)/' "$_main" 2>/dev/null || true
    fi
    # 2026.9.24+ has NEITHER call site: the fast path is now
    # `if _startup_fast.try_fast_version():`, preceded by
    # _startup_fast.ensure_project_root_on_path(), and it works on Termux as-is
    # (verified on 8x: `hermes --version` answers correctly with no patch). Both
    # patterns above therefore no-op on current upstream — kept only for installs
    # still sitting on the older call sites. Do not "fix" the grep by adding the
    # new call site: disabling it would reintroduce the slow path it replaced.
}

# --- Hermes venv interpreter hardening ---
# `pkg upgrade` reinstalls the Termux `python` package, which rewrites the
# UNVERSIONED $PREFIX/bin/python symlink to the newest major version (3.11 ->
# 3.14, for example). Upstream creates the venv with `python -m venv`, so the
# venv records its interpreter as venv/bin/python -> /usr/bin/python, i.e. the
# unversioned name. When that symlink moves, the venv silently switches ABI
# while its site-packages stay in lib/python3.11 -- every import then fails
# ("No module named 'pip'", "'yaml'") and Hermes crash-loops (observed on
# device 8x: 323 restart attempts, gateway dead for hours).
#
# Pinning venv/bin/python to the ABSOLUTE VERSIONED binary ($PREFIX/bin/python3.11)
# makes the venv immune: `pkg upgrade` never rewrites a versioned path. Verified
# on-device that a pinned venv keeps working across a 3.11 -> 3.14 flip.
#
# Reads the target version from the venv's own pyvenv.cfg, so it also works for
# a 3.12/3.13 venv. Idempotent: a healthy venv is left untouched.
_hermes_venv_want_minor() {
    local cfg="${1:-$HOME/.hermes/hermes-agent/venv}/pyvenv.cfg"
    [ -f "$cfg" ] || return 1
    sed -n 's/^version *= *\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' "$cfg" 2>/dev/null | head -n1
}

# Filesystem-only check (no interpreter spawn) so it is cheap enough to run on
# menu rendering. Returns 0 when the venv's interpreter currently resolves to the
# version recorded at creation time AND its site-packages still exist.
#
# NOTE: this is a NOW test, not a SAFE test. An unpinned venv whose
# venv/bin/python -> /usr/bin/python -> python3.11 passes it today and fails
# tomorrow, the moment `pkg upgrade` moves the unversioned symlink. Use
# _hermes_venv_is_pinned to decide whether the venv still needs hardening.
_hermes_venv_resolves() {
    local venv="${1:-$HOME/.hermes/hermes-agent}"
    [ "$(basename "$venv")" = "venv" ] || venv="$venv/venv"
    local want resolved
    want=$(_hermes_venv_want_minor "$venv") || return 1
    [ -n "$want" ] || return 1
    [ -d "$venv/lib/python$want/site-packages" ] || return 1
    resolved=$(readlink -f "$venv/bin/python" 2>/dev/null) || return 1
    [ "$(basename "$resolved")" = "python$want" ] || return 1
    return 0
}

# Returns 0 only when the venv cannot be re-pointed by a system-level
# `pkg upgrade`: its unversioned alias must point at the versioned alias inside
# the venv, and that versioned alias must be an absolute path to the versioned
# system binary. Any other layout is repaired by _hermes_pin_venv_interpreter.
_hermes_venv_is_pinned() {
    local venv="${1:-$HOME/.hermes/hermes-agent}"
    [ "$(basename "$venv")" = "venv" ] || venv="$venv/venv"
    local want
    want=$(_hermes_venv_want_minor "$venv") || return 1
    [ -n "$want" ] || return 1
    [ "$(readlink "$venv/bin/python" 2>/dev/null)" = "python$want" ] || return 1
    [ "$(readlink "$venv/bin/python$want" 2>/dev/null)" = "$TERMUX_BIN/python$want" ] || return 1
    return 0
}

_hermes_pin_venv_interpreter() {
    local src_dir="${1:-$HOME/.hermes/hermes-agent}"
    local venv="$src_dir/venv"
    [ -f "$venv/pyvenv.cfg" ] || return 0
    [ -d "$venv/bin" ] || return 0

    local want target
    want=$(_hermes_venv_want_minor "$venv") || return 1
    if [ -z "$want" ]; then
        warn_msg "Cannot read the Python version from $venv/pyvenv.cfg"
        return 1
    fi

    target="$TERMUX_BIN/python$want"
    if [ ! -x "$target" ]; then
        warn_msg "Hermes venv needs python$want but $target is missing"
        echo -e "  ${BLUE}Restore it with:${NC} ${YELLOW}pkg install tur-repo && pkg install python$want${NC}"
        return 1
    fi
    if [ ! -d "$venv/lib/python$want/site-packages" ]; then
        warn_msg "Hermes venv is missing lib/python$want/site-packages"
        return 1
    fi

    # Already hardened -- the normal case after the first run of this version.
    _hermes_venv_is_pinned "$venv" && return 0

    # Distinguish "unpinned but working today" (silent hardening) from "already
    # broken by a pkg upgrade" (needs to be reported loudly).
    local have=""
    have=$("$venv/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true)

    # Record the layout before touching it so the repair is auditable.
    local was_link; was_link=$(readlink "$venv/bin/python" 2>/dev/null || true)

    # Point the versioned link at the absolute versioned binary first, then have
    # the unversioned aliases follow it (this is the layout `python3.X -m venv`
    # produces, so nothing downstream can tell the difference).
    ln -sfn "$target" "$venv/bin/python$want" 2>/dev/null || true
    ln -sfn "python$want" "$venv/bin/python" 2>/dev/null || true
    ln -sfn "python$want" "$venv/bin/python3" 2>/dev/null || true

    local now
    now=$("$venv/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || true)
    if [ "$now" != "$want" ]; then
        warn_msg "Could not pin the venv to python$want (runs: ${now:-nothing})"
        return 1
    fi

    # pip is a console script whose shebang is venv/bin/python, so it comes back
    # with the interpreter. Bootstrap only when the module is genuinely missing.
    if ! "$venv/bin/python" -c 'import pip' >/dev/null 2>&1; then
        status_msg "Bootstrapping pip inside the Hermes venv"
        "$venv/bin/python" -m ensurepip --upgrade >>"$LOG_FILE" 2>&1 || true
    fi

    if [ "$have" != "$want" ]; then
        warn_msg "Hermes venv was broken (ran ${have:-nothing}, needs $want) — repaired; no reinstall required"
    else
        status_msg "Hardened Hermes venv against pkg upgrade (was $was_link)"
        success_msg
    fi
    return 0
}

# --- Hermes Android platform shims (sitecustomize) ---
# Two host assumptions are wrong on Termux, and both are fixed from OUTSIDE the
# git checkout: a venv file survives `git pull`, cannot be clobbered by upstream,
# and keeps the tree clean (the updater refuses to pull over local edits, and any
# edit we did make to a tracked file would have to be regenerated every update).
#
# 1. `os.link` may not exist at all. Some Termux Python builds ship without it
#    (HAVE_LINK/HAVE_LINKAT not detected), so every `os.link(...)` raises
#    AttributeError instead of the OSError upstream code is written against.
#    On Android, bionic link() itself fails with EACCES under /data/data — the
#    very "filesystem has no hard links" path upstream already falls back from.
#    Restoring the attribute through libc therefore restores the contract.
#    (8x, 2026-11-05: `hermes` died in hermes_cli/update_lock._publish_exclusive
#    with "source-update completion failed: module 'os' has no attribute 'link'".)
#
# 2. `HERMES_DISABLE_LAZY_INSTALLS`. Finishing a git checkout upstream-side means
#    syncing dependencies through Hermes' own PM store (pinned uv + a pinned
#    CPython from the Termux repo, resolved from uv.lock). On these devices that
#    path is the one that OOMs or installs a dependency generation the install
#    cannot use — install.sh owns the dependencies (pip into the venv, wheel
#    cache, pythonX.Y pin above). This documented escape hatch makes
#    hermes_cli/venv_sync.prepare_launch return immediately, so a launch from
#    the source checkout never re-syncs behind our back. Export
#    HERMES_DISABLE_LAZY_INSTALLS=0 to opt back in.
HERMES_SHIM_MARKER="# Installed by droid-ai-toolkit (install.sh). Do not edit by hand."

_hermes_shim_payload() {
    cat <<'HERMES_SITECUSTOMIZE'
# Installed by droid-ai-toolkit (install.sh). Do not edit by hand.
#
# Two platform shims for Hermes on Android/Termux.  Both are no-ops on a host
# where the condition they compensate for does not hold.
#
# 1) os.link
#    Termux Python builds can be compiled WITHOUT os.link (HAVE_LINK/HAVE_LINKAT
#    not detected), so every `os.link(...)` raises
#        AttributeError: module 'os' has no attribute 'link'
#    instead of the OSError upstream code is written against. On Android, bionic
#    link() itself fails with EACCES inside /data/data, which is exactly the
#    "filesystem has no hard links" path upstream already falls back from.
#    Restoring the attribute through libc restores the contract: callers get an
#    OSError they already catch, instead of an AttributeError that bricks them.
#    (Observed on 8x: `hermes` died in hermes_cli/update_lock._publish_exclusive
#    with "source-update completion failed: module 'os' has no attribute 'link'".)
#
# 2) HERMES_DISABLE_LAZY_INSTALLS
#    Upstream finishes a git checkout by syncing dependencies through its own PM
#    store (pinned uv + pinned python 3.14, uv.lock resolution). On Termux that
#    path is the one that OOMs or installs a generation this device cannot use,
#    and this install's dependencies are owned by install.sh (pip into the 3.11
#    venv, with the wheel cache). Setting this documented escape hatch keeps
#    `hermes` launched from a source checkout from re-syncing behind our back:
#    hermes_cli/venv_sync.prepare_launch returns immediately when it is set.
#    Export HERMES_DISABLE_LAZY_INSTALLS=0 to opt back in.
import os as _os

if not hasattr(_os, "link"):
    import ctypes as _ctypes

    _libc = _ctypes.CDLL(None, use_errno=True)
    _libc_link = _libc.link
    _libc_link.argtypes = [_ctypes.c_char_p, _ctypes.c_char_p]
    _libc_link.restype = _ctypes.c_int

    def _termux_link(src, dst, *, src_dir_fd=None, dst_dir_fd=None,
                     follow_symlinks=True):
        """os.link(2) through libc (droid-ai-toolkit shim for Termux)."""
        if src_dir_fd is not None or dst_dir_fd is not None:
            raise NotImplementedError(
                "os.link dir_fd arguments are not supported on this platform")
        if _libc_link(_os.fsencode(src), _os.fsencode(dst)) != 0:
            err = _ctypes.get_errno()
            raise OSError(err, _os.strerror(err), _os.fsdecode(src),
                          None, _os.fsdecode(dst))
        return None

    _os.link = _termux_link

_os.environ.setdefault("HERMES_DISABLE_LAZY_INSTALLS", "1")
HERMES_SITECUSTOMIZE
}

# Writes the shim into the venv's site-packages. Idempotent: an identical file is
# left alone, and a foreign sitecustomize.py is never overwritten.
_hermes_install_platform_shims() {
    local src_dir="${1:-$HOME/.hermes/hermes-agent}"
    local venv="$src_dir/venv"
    [ -f "$venv/pyvenv.cfg" ] || return 0

    local want
    want=$(_hermes_venv_want_minor "$venv") || return 0
    [ -n "$want" ] || return 0
    local site_packages="$venv/lib/python$want/site-packages"
    [ -d "$site_packages" ] || return 0

    local target="$site_packages/sitecustomize.py"
    if [ -e "$target" ] && ! grep -qF "$HERMES_SHIM_MARKER" "$target" 2>/dev/null; then
        warn_msg "sitecustomize.py already exists and is not ours — skipping Hermes platform shims"
        return 1
    fi

    local tmp
    tmp=$(mktemp) || return 1
    _hermes_shim_payload > "$tmp"
    if [ -f "$target" ] && cmp -s "$tmp" "$target"; then
        rm -f "$tmp"
        return 0
    fi
    if cp "$tmp" "$target" 2>>"$LOG_FILE"; then
        chmod 644 "$target" 2>/dev/null || true
        status_msg "Installed Hermes platform shims (os.link, dependency ownership)"
    else
        warn_msg "Could not write $target"
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"

    # A shim that does not load is worse than no shim: it is silent. os.link is
    # only defined by the shim when the platform lacks it, so this proves it ran.
    if ! "$venv/bin/python" -c 'import os, sys; sys.exit(0 if hasattr(os, "link") else 1)' \
         >/dev/null 2>&1; then
        warn_msg "Hermes platform shims did not load from $target"
        return 1
    fi
    success_msg
}

# A checkout can end up unparsable: an interrupted merge, or (8x, 2026-11-05) a
# `git stash pop` that conflicted left `<<<<<<< Updated upstream` in
# hermes_cli/main.py, so every launch died with SyntaxError line 334 and pm2
# restart-looped. `command -v hermes` still succeeds in that state — the launcher
# exists, importing it is what fails — which is why the update reported success.
_hermes_checkout_broken() {
    local src="${1:-$HOME/.hermes/hermes-agent}"
    local main="$src/hermes_cli/main.py"
    [ -f "$main" ] || return 1
    grep -qE '^(<<<<<<< |>>>>>>> )' "$main" 2>/dev/null || return 1
    return 0
}

# Prints the CLI version when the checkout actually runs; non-zero when it does
# not, so callers report a broken install instead of a missing PATH entry.
_hermes_cli_smoke_test() {
    local out="" rc=0
    if command -v timeout >/dev/null 2>&1; then
        out=$(timeout 180 hermes --version 2>&1) || rc=$?
    else
        out=$(hermes --version 2>&1) || rc=$?
    fi
    printf '%s\n' "$out"
    return "$rc"
}

# --- Hermes git pre-flight ---
# A `git stash pop` that conflicts (upstream touched the same lines) leaves
# stage-1/2/3 entries in the index with conflict markers in the worktree. While
# that state persists BOTH `git stash push` and `git pull` refuse to run
# ("Pulling is not possible because you have unmerged files"), so every later
# update silently becomes a no-op and the source tree stays frozen at whatever
# commit it reached (observed on 8x: stuck at the 2026-08-04 commit while
# upstream HEAD had moved months ahead).
#
# The Termux fix is regenerated from scratch after every pull, so keeping
# upstream's side of the conflict loses nothing.
_hermes_clear_unmerged_index() {
    local src="${1:-$HOME/.hermes/hermes-agent}"
    [ -d "$src/.git" ] || return 0

    local unmerged
    unmerged=$( (cd "$src" && git ls-files -u 2>/dev/null) | awk '{print $4}' | sort -u )
    [ -n "$unmerged" ] || return 0

    warn_msg "Hermes repo has an unfinished merge — resetting it before update"
    local f
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        # Resets index and worktree to HEAD in one step, clearing the conflict.
        (cd "$src" && git checkout HEAD -- "$f" 2>/dev/null) || true
    done <<HERMES_UNMERGED
$unmerged
HERMES_UNMERGED

    # Stashes left behind by the same interrupted run are now redundant. Drop
    # only stashes this toolkit created (both the current name and the older
    # "toolkit-termux-fix" one) — never a stash the user made themselves.
    #
    # Recompute the ref on every pass instead of caching a list: dropping an
    # entry renumbers stash@{N}, so a cached list would silently fail on the
    # second removal and leave a toolkit stash behind.
    local ref
    while :; do
        ref=$( (cd "$src" && git stash list --format='%gd %s' 2>/dev/null) \
            | grep -E ': (toolkit-termux-fix|termux-fix-pre-update)$' \
            | tail -n1 | awk '{print $1}' ) || true
        [ -n "$ref" ] || break
        (cd "$src" && git stash drop "$ref" >/dev/null 2>&1) || break
    done
    success_msg
}

# --- Hermes left-core memory providers (honcho) ---
# 2026.9.24 moved honcho (plus hindsight, mem0, supermemory, openviking,
# retaindb, byterover, holographic) out of the bundled `plugins/memory/<name>`
# tree into catalog plugins. The in-tree directory survives as an EMPTY stub, so
# plugins.memory.find_provider_dir() returns None and agent init reports
# "Memory provider 'honcho' is not installed, so external memory is off for this
# session" — silent memory loss on a home that configured
# memory.provider: honcho.
#
# The documented remedy, `hermes plugins install honcho`, goes through the PM
# runtime (isolated env + `uv lock`) and CANNOT work on Termux:
#   error: No solution found when resolving dependencies for split
#          (markers: python_full_version == '3.14.*' and sys_platform == 'android')
#   cause: sherpa-onnx-core==1.13.8 has no ... android-compatible wheels
# The plugin's only dependency is honcho-ai (already in the venv), so it is
# installed the way find_provider_dir() reads it: the published subdirectory of
# plastic-labs/honcho cloned into HERMES_HOME/plugins/honcho.
_hermes_home_wants_honcho() {
    local config="${1:-$HOME/.hermes}/config.yaml"
    [ -f "$config" ] || return 1
    # Scope to the memory: block; model.provider is a different key entirely.
    awk '
        /^memory:/ { inside = 1; next }
        inside && /^[^[:space:]#]/ { inside = 0 }
        inside && /^[[:space:]]+provider:[[:space:]]*["'"'"']?honcho["'"'"']?[[:space:]]*$/ { found = 1 }
        END { exit !found }
    ' "$config" 2>/dev/null
}

_hermes_ensure_honcho_memory_plugin() {
    local src_dir="${1:-$HOME/.hermes/hermes-agent}"
    local home="${HERMES_HOME:-$HOME/.hermes}"
    local venv="$src_dir/venv"

    [ -x "$venv/bin/python" ] || return 0
    _hermes_home_wants_honcho "$home" || return 0
    [ -d "$home/plugins/honcho" ] && return 0
    # The provider may still resolve on an older checkout that bundles it.
    if (cd "$src_dir" && "$venv/bin/python" -c \
            'from plugins.memory import find_provider_dir; raise SystemExit(0 if find_provider_dir("honcho") else 1)') \
            >>"$LOG_FILE" 2>&1; then
        return 0
    fi

    status_msg "Restoring the honcho memory plugin (upstream moved it out of core)"
    local tmp="$HOME/.honcho-plugin-src"
    rm -rf "$tmp"
    if ! git clone --depth 1 --filter=blob:none --sparse \
            https://github.com/plastic-labs/honcho "$tmp" >>"$LOG_FILE" 2>&1; then
        warn_msg "Could not clone the honcho plugin — external memory stays off until it is installed"
        rm -rf "$tmp"
        return 1
    fi
    (cd "$tmp" && git sparse-checkout set hermes-plugin-honcho) >>"$LOG_FILE" 2>&1 || true
    mkdir -p "$home/plugins"
    if ! cp -R "$tmp/hermes-plugin-honcho" "$home/plugins/honcho" >>"$LOG_FILE" 2>&1; then
        warn_msg "Could not copy the honcho plugin into $home/plugins"
        rm -rf "$tmp"
        return 1
    fi
    rm -rf "$tmp"

    if (cd "$src_dir" && "$venv/bin/python" -c \
            'from plugins.memory import find_provider_dir; raise SystemExit(0 if find_provider_dir("honcho") else 1)') \
            >>"$LOG_FILE" 2>&1; then
        success_msg
        return 0
    fi
    warn_msg "honcho plugin copied but the provider still does not resolve — check $LOG_FILE"
    return 1
}

# --- Hermes PM store left half-built by a failed PM operation ---
# `hermes plugins install <name>` / `hermes pm install` cannot finish on Termux
# (uv: "No solution found ... markers: python_full_version == '3.14.*' and
# sys_platform == 'android'"), but they get far enough to download a pinned
# python 3.14 and uv into ~/.hermes/tools and write facts.json naming them.
# That half-store is not merely noisy:
#   * pm.install.drift() compares the lockfile against those facts and every
#     `hermes` command prints "⚠ install out of sync (ffmpeg: not installed or
#     outdated; node: …; npm: …; ripgrep: …) — run `hermes pm install`";
#   * pm.install._store_path_dirs() then PREPENDS the store's python 3.14 bin
#     directory to PATH for every hermes process, so cron jobs and tool
#     subprocesses resolve `python`/`python3` to 3.14 while the venv and the
#     Termux `python` this toolkit pins are 3.11 (Hermes requires 3.11-3.13).
# A store that records a "venv" package is a real (completed) PM install and is
# left alone.
_hermes_clean_abandoned_pm_store() {
    local home="${HERMES_HOME:-$HOME/.hermes}"
    local store="$home/tools"
    local facts="$store/facts.json"

    [ -f "$facts" ] || return 0
    grep -q '"venv"' "$facts" 2>/dev/null && return 0

    status_msg "Discarding a half-built PM tool store (hermes pm install cannot finish on Termux)"
    if rm -rf "$store" 2>>"$LOG_FILE"; then
        success_msg
        return 0
    fi
    warn_msg "Could not remove $store — Hermes will keep reporting 'install out of sync'"
    return 1
}

_hermes_ensure_termux_deps() {
    local venv_pip="$HOME/.hermes/hermes-agent/venv/bin/pip"
    local src_dir="$HOME/.hermes/hermes-agent"

    # Repair a venv whose interpreter was re-pointed by a `pkg upgrade` before
    # any pip call: on a drifted venv venv/bin/pip exists but cannot import pip,
    # so the -x guard below would pass and every following pip call would fail.
    _hermes_pin_venv_interpreter "$src_dir" || return 0

    # Platform shims (os.link, dependency ownership) belong with the interpreter
    # fix: both are properties of this venv, and a launch that beats the pip run
    # below must already have them.
    _hermes_install_platform_shims "$src_dir" || true

    # Drop a PM store a failed `hermes plugins install` left behind: it puts a
    # python 3.14 on PATH ahead of this venv and makes every command warn.
    _hermes_clean_abandoned_pm_store || true

    [ -x "$venv_pip" ] || return 0
    [ -d "$src_dir" ] || return 0

    # Defensive: ensure Rust build env is exported for maturin builds.
    # Called from UPDATE mode where _setup_rust_env may not have run.
    if [ -z "${ANDROID_API_LEVEL:-}" ]; then
        local _api_lvl
        _api_lvl=$(getprop ro.build.version.sdk 2>/dev/null || echo "34")
        export ANDROID_API_LEVEL="$_api_lvl"
        export CARGO_BUILD_JOBS=1
        export CARGO_NET_GIT_FETCH_WITH_CLI=true
        export RUSTFLAGS="-C opt-level=2"
        export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=clang
    fi

    # Ensure wheel cache is visible to pip even if caller didn't run
    # _hermes_prepare_wheel_cache in the same shell context.
    if [ -d "$HERMES_WHEEL_CACHE" ]; then
        export PIP_FIND_LINKS="$HERMES_WHEEL_CACHE"
    fi

    # Ensure venv bin is on PATH so pip build subprocesses can find
    # maturin, pybind11, and other build backends installed in the venv.
    local _venv_bin; _venv_bin="$(dirname "$venv_pip")"
    case ":$PATH:" in
        *:"$_venv_bin":*) ;;
        *) export PATH="$_venv_bin:$PATH" ;;
    esac

    status_msg "Installing Termux-tested dependencies"

    # Pre-install build backends that pip's --no-build-isolation subprocess
    # needs on PATH. maturin (for pydantic-core, jiter, cryptography) and
    # pybind11 (for Pillow) are not guaranteed to be in the venv after a
    # git pull that bumps dependency versions. The wheel cache may have
    # linux_aarch64 wheels that work on Android but pip rejects them at
    # metadata-generation time, forcing a source build.
    "$venv_pip" install maturin pybind11 setuptools-rust \
        --no-build-isolation 2>>"$LOG_FILE" || true

    # Force-reinstall editable metadata first so the version mapping stays
    # in sync with whatever git HEAD now points to (prevents stale v0.18.2
    # .pth files after a version bump).
    local _pip_exit=0
    "$venv_pip" install --force-reinstall --no-deps -e "$src_dir" \
        --no-build-isolation 2>>"$LOG_FILE" || _pip_exit=$?

    # snowballstemmer is declared for python_version >= '3.14' but imported
    # unconditionally by tools/tool_search_catalog.py, so a 3.11 venv warns
    # "Tool search assembly skipped: No module named 'snowballstemmer'" and
    # loses tool search. Pure python, ~1s, idempotent.
    if [ "$_pip_exit" -eq 0 ]; then
        "$venv_pip" install snowballstemmer \
            2>>"$LOG_FILE" || true
    fi

    if [ "$_pip_exit" -eq 0 ] && [ -f "$src_dir/constraints-termux.txt" ]; then
        "$venv_pip" install -e "${src_dir}[termux]" \
            -c "$src_dir/constraints-termux.txt" \
            --no-build-isolation 2>>"$LOG_FILE" || _pip_exit=$?
    fi

    if [ "$_pip_exit" -eq 0 ]; then
        success_msg
    else
        warn_msg "pip install exited with code $_pip_exit — check $LOG_FILE"
    fi

    # honcho memory left core in 2026.9.24 and its catalog install needs the PM
    # runtime, which cannot resolve on Termux — restore it from the published
    # plugin subdirectory instead (see _hermes_ensure_honcho_memory_plugin).
    _hermes_ensure_honcho_memory_plugin "$src_dir" || true
}

# Hermes requires Python 3.11–3.13. Termux's default 'python' package is now
# 3.14, which fails with 'requires a different Python: 3.14.x not in <3.14,>=3.11'.
# The upstream installer's check_python() only verifies >= 3.11, so 3.14 passes
# then pip explodes. We ensure 'python' resolves to a compatible version before
# the upstream installer runs, and check for python3.11/3.12/3.13 from TUR.
_hermes_ensure_compatible_python() {
    local py_ver="" major minor candidate=""

    # Check current 'python' command
    if command -v python >/dev/null 2>&1; then
        py_ver=$(python --version 2>&1 | awk '{print $2}')
        major=$(echo "$py_ver" | cut -d. -f1)
        minor=$(echo "$py_ver" | cut -d. -f2)

        if [ "$major" -eq 3 ] && [ "$minor" -ge 11 ] && [ "$minor" -le 13 ]; then
            # Compatible version already available
            return 0
        fi
    fi

    # Current python is incompatible or missing. Search for python3.11–3.13.
    for v in 11 12 13; do
        if [ -x "$TERMUX_BIN/python3.$v" ]; then
            candidate="python3.$v"
            break
        fi
    done

    if [ -n "$candidate" ]; then
        status_msg "Python ${py_ver:-missing} is incompatible (Hermes requires 3.11–3.13). Using $candidate"
        ln -sf "$TERMUX_BIN/$candidate" "$TERMUX_BIN/python"
        success_msg
        return 0
    fi

    # No compatible python found — cannot proceed
    echo -e "\n${RED} Python version incompatible${NC}"
    echo -e "${YELLOW}Hermes requires Python 3.11–3.13.${NC}"
    if [ -n "$py_ver" ]; then
        echo -e "  Current: ${RED}Python $py_ver${NC} (too new)"
    else
        echo -e "  Current: ${RED}not installed${NC}"
    fi
    echo -e "\n${BLUE}Install Python 3.11 from the Termux User Repository (TUR):${NC}"
    echo -e "  ${YELLOW}pkg install tur-repo${NC}"
    echo -e "  ${YELLOW}pkg install python3.11${NC}"
    echo -e "\n${BLUE}Then re-run this installer.${NC}"
    return 1
}

# --- 9. HERMES INSTALLATION ---

# Remove stale Hermes PATH exports from the user's shell config.
# This edits a file outside the toolkit's own directories, so it always reports
# what it changed rather than doing it silently, and stays quiet when there is
# nothing to remove. Shared by the reinstall and uninstall paths so they behave
# identically instead of one cleaning up and the other telling the user to.
#
# The pattern requires ".hermes/bin" to be a COMPLETE path element — followed by
# a colon (normal ".../bin:$PATH") or end of line — so a line containing an
# unrelated path such as ".hermes/binstuff" is left untouched.
_remove_hermes_bashrc_path() {
    # Plain ERE with no escaped-slash trickery, so grep and sed agree. sed uses an
    # alternate delimiter (\#...#) so the pattern itself needs no escaping.
    local pat='\.hermes/bin(:|$)'
    [ -f "$HOME/.bashrc" ] || return 0
    grep -qE "$pat" "$HOME/.bashrc" 2>/dev/null || return 0
    sed -i -E "\#$pat#d" "$HOME/.bashrc" 2>/dev/null || true
    echo -e "${BLUE}Removed the stale Hermes PATH line from ~/.bashrc (nothing else in it was changed)${NC}"
}

install_hermes() {
    # Architecture guard
    _guard_armv8l "Hermes Agent" || return 0

    local hermes_exists; hermes_exists=$(_detect_hermes_state)

    local mode="install"
    if [ "$hermes_exists" == "yes" ]; then
        local choice
        choice=$(show_whi_menu "Hermes is already installed  |  Use ↑/↓ and Enter" \
            "UPDATE"     "[U]  Update (preserve data, refresh source)" \
            "REINSTALL"  "[R]  Reinstall (backup & clean slate)" \
            "ZULIP"      "[Z]  Zulip Plugin" \
            ""           "" \
            "BACK"       "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            UPDATE) mode="update" ;;
            REINSTALL) mode="reinstall" ;;
            ZULIP) manage_hermes_zulip_plugin; return 0 ;;
            BACK|*) return 0 ;;
        esac
    elif [ "$hermes_exists" == "partial" ]; then
        local choice
        choice=$(show_whi_menu "Hermes appears broken  |  Use ↑/↓ and Enter" \
            "FIX"        "[F]  Fix / Retry Install (keep data)" \
            "REINSTALL"  "[D]  Deep Clean & Reinstall (backup then wipe)" \
            "ZULIP"      "[Z]  Zulip Plugin" \
            ""           "" \
            "BACK"       "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            FIX) mode="fix" ;;
            REINSTALL) mode="reinstall" ;;
            ZULIP) manage_hermes_zulip_plugin; return 0 ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install Hermes Agent" || return 0
    fi

    _hermes_run_mode "$mode"
}

# _hermes_run_mode <mode> -- the non-interactive install/update/reinstall/fix body.
# Extracted from install_hermes so the app's step primitive runs the same code as the TUI.
_hermes_run_mode() {
    local mode="$1"
    echo -e "\n${BLUE}${mode^}ing Hermes Agent...${NC}"
    echo -e "${YELLOW}NOTE: Hermes requires compiling Rust dependencies which takes${NC}"
    echo -e "${YELLOW}a significant amount of time. This is normal - please be patient.${NC}"

    # ─── UPDATE MODE ────────────────────────────────────────────────
    # NOTE: We intentionally SKIP upstream 'hermes update' on Termux.
    #
    # Upstream PR #39138 (merged) fixed the update path to use
    # 'termux-all' extras instead of 'all', which avoids pulling
    # untested desktop dependencies. However, the MANAGED-UV BOOTSTRAP
    # issue remains explicitly UNFIXED upstream:
    #   https://github.com/NousResearch/hermes-agent/pull/39138
    #   "Out of scope: the secondary failure (managed-uv bootstrap
    #   compiling uv from source when pip install uv finds no aarch64
    #   wheel) is a separate root cause, left for a follow-up."
    #
    # On Termux, 'hermes update' internally:
    #   1. Downloads a glibc-linked 'uv' binary → fails on bionic libc
    #   2. Falls back to 'pip install uv' → no aarch64 wheel exists
    #   3. Compiles uv from source (100K+ lines of Rust) → OOM / hang
    #   4. uv then rejects Android-built wheels anyway
    #
    # Result: a corrupted venv and a frozen device. Manual git pull
    # + pip install is the only reliable Termux path.
    if [ "$mode" == "update" ]; then
        _hermes_prepare_wheel_cache
        status_msg "Preparing Hermes for update"
        pkill -9 -f hermes 2>/dev/null || true
        # pkill -9 leaves stale lock files behind; Hermes will refuse to start
        # if it sees them. Clean them before any restart.
        rm -f "$HOME/.hermes/gateway.lock" "$HOME/.hermes/gateway.pid" \
              "$HOME/.hermes/gateway_state.json"
        # Also clean the upstream update-incomplete marker from a prior
        # interrupted 'hermes update' — otherwise Hermes enters recovery
        # mode on every startup instead of running normally.
        rm -f "$HOME/.hermes/hermes-agent/.update-incomplete" \
              "$HOME/.hermes/hermes-agent/.update-incomplete.lock"
        success_msg

        # Ensure Rust build env is exported before any pip call that might
        # trigger a source build (maturin needs ANDROID_API_LEVEL on Termux).
        _setup_rust_env >/dev/null

        local _hermes_src="$HOME/.hermes/hermes-agent"

        # Repair the venv BEFORE anything pip-related. A `pkg upgrade` since the
        # last run may have re-pointed /usr/bin/python to a new major version,
        # which silently breaks every import inside the venv. See
        # _hermes_pin_venv_interpreter.
        _hermes_pin_venv_interpreter "$_hermes_src" || true

        # Clear any index left unmerged by an interrupted stash pop; otherwise
        # the pull below refuses to run and the update becomes a silent no-op.
        _hermes_clear_unmerged_index "$_hermes_src"

        # Discard our own patch instead of stashing it. The patch is regenerated
        # from scratch after the pull, so this cannot lose anything, and it
        # eliminates the stash/pop conflict that used to poison the index.
        # Only files carrying OUR marker are discarded; a hand edit the user made
        # to the same file is stashed instead of being silently thrown away.
        if [ -d "$_hermes_src/.git" ]; then
            if (cd "$_hermes_src" && git diff --quiet -- hermes_cli/main.py 2>/dev/null); then
                : # no local changes — nothing to undo
            elif (cd "$_hermes_src" && git diff -- hermes_cli/main.py 2>/dev/null | grep -q 'Termux fix'); then
                (cd "$_hermes_src" && git checkout HEAD -- hermes_cli/main.py 2>/dev/null) || true
            else
                warn_msg "hermes_cli/main.py has local edits that are not ours — stashing them"
                (cd "$_hermes_src" && git stash push -m "hermes-local-edits-pre-update" \
                    hermes_cli/main.py 2>/dev/null) || true
            fi
        fi

        status_msg "Git pulling latest code"
        local _pull_rc=0 _hermes_head_before="" _hermes_head_now=""
        _hermes_head_before=$(cd "$_hermes_src" && git rev-parse --short HEAD 2>/dev/null || true)
        (cd "$_hermes_src" && git pull origin main) 2>>"$LOG_FILE" || _pull_rc=$?
        _hermes_head_now=$(cd "$_hermes_src" && git log -1 --format='%h %cs' HEAD 2>/dev/null || true)
        if [ "$_pull_rc" -eq 0 ]; then
            success_msg
            # Print the checkout's own identity. `hermes --version` cannot prove
            # that a pull moved anything: upstream's "(YYYY.M.D)" suffix is a
            # frozen constant (`__release_date__` in hermes_cli/__init__.py), and a
            # depth-1 clone carries no tags, so the banner reports "vgit.<sha>"
            # instead of a release version. Without this line an update that
            # advanced the tree looks identical to one that did nothing.
            if [ -n "$_hermes_head_now" ]; then
                if [ -n "$_hermes_head_before" ] && \
                   [ "${_hermes_head_now%% *}" != "$_hermes_head_before" ]; then
                    echo -e "  ${BLUE}HEAD $_hermes_head_before -> $_hermes_head_now${NC}"
                else
                    echo -e "  ${BLUE}HEAD $_hermes_head_now (already current)${NC}"
                fi
            fi
        else
            warn_msg "git pull failed (exit $_pull_rc) — continuing with the current source tree"
        fi

        # Re-apply the Termux fix unconditionally: it is idempotent, and it is
        # the only local modification we ever make to the checkout.
        _hermes_apply_termux_fix "$_hermes_src"

        # Belt and braces after the pull: conflict markers mean the worktree
        # carries an unfinished merge (an older install.sh popped its own stash
        # here and conflicted). Reset that one file — the Termux fix is
        # regenerated from scratch, so upstream's side loses nothing — then
        # re-apply. Without this the update ends "successfully" on a checkout
        # that cannot even import hermes_cli.main.
        if _hermes_checkout_broken "$_hermes_src"; then
            warn_msg "hermes_cli/main.py carries merge conflict markers — resetting it to HEAD"
            (cd "$_hermes_src" && git checkout HEAD -- hermes_cli/main.py 2>>"$LOG_FILE") || true
            _hermes_apply_termux_fix "$_hermes_src"
        fi

        _hermes_ensure_termux_deps

        # Smoke test: verify the venv can import the current source tree.
        # If editable metadata is stale (e.g. v0.18.2 .pth pointing to v0.19.0
        # source), this will fail with ImportError and we force-reinstall.
        if ! "$HOME/.hermes/hermes-agent/venv/bin/python" \
             -c "import agent.prompt_builder; import agent.system_prompt" 2>/dev/null; then
            warn_msg "Editable metadata stale — forcing reinstall"
            "$HOME/.hermes/hermes-agent/venv/bin/pip" install \
                --force-reinstall --no-deps -e "$HOME/.hermes/hermes-agent" \
                --no-build-isolation 2>>"$LOG_FILE" || true
        fi

        _hermes_save_wheel_cache

        # Restart PM2 with the correct bash interpreter (the hermes binary
        # is a bash script, not a Node.js script). This ensures the PM2 dump
        # is saved with --interpreter bash for future auto-restarts.
        if command -v pm2 >/dev/null 2>&1; then
            pm2 delete hermes 2>/dev/null || true
            pm2 start "$TERMUX_BIN/hermes" --name hermes --interpreter bash -- gateway 2>/dev/null || true
            pm2 save 2>/dev/null || true
        fi

        # Verify with the CLI itself. `command -v hermes` proves nothing: the
        # $PREFIX/bin shim survives a deleted package and a checkout with
        # conflict markers still has a launcher that dies on import — that is
        # exactly how the 8x update reported success on a bricked install.
        local hermes_final_path=""
        hermes_final_path=$(type -P hermes 2>/dev/null || true)
        if [ -z "$hermes_final_path" ] || [ ! -x "$hermes_final_path" ]; then
            error_msg "Hermes update incomplete — the hermes launcher is missing"
            echo -e "  ${BLUE}Check $LOG_FILE, then run SERVICES → Hermes → [F] Fix${NC}"
            wait_to_continue
            return 0
        fi

        local hermes_smoke_out="" hermes_smoke_rc=0
        hermes_smoke_out=$(_hermes_cli_smoke_test) || hermes_smoke_rc=$?
        if [ "$hermes_smoke_rc" -eq 0 ]; then
            echo -e "\n${GREEN} Hermes successfully updated!${NC}"
            printf '%s\n' "$hermes_smoke_out" | sed -n '1p'
        else
            error_msg "Hermes updated but the CLI does not start (exit $hermes_smoke_rc)"
            printf '%s\n' "$hermes_smoke_out" | tail -n 10
            echo -e "  ${BLUE}Repair with SERVICES → Hermes → [F] Fix (details in $LOG_FILE)${NC}"
        fi
        wait_to_continue
        return 0
    fi

    # ─── INSTALL / REINSTALL / FIX MODES ──────────────────────────
    # Pre-install build dependencies that upstream often fails on
    smart_pkg_install python clang rust make pkg-config libffi openssl binutils

    if [ "$mode" == "reinstall" ]; then
        status_msg "Backing up and removing old Hermes installation"
        pkill -9 -f hermes 2>/dev/null || true
        if [ -d "$HOME/.hermes" ]; then
            local backup_dir="$HOME/.hermes.bak.$(date +%Y%m%d%H%M%S)"
            mv "$HOME/.hermes" "$backup_dir"
            echo -e "${BLUE}Backed up old install to $backup_dir${NC}"
            echo -e "${BLUE}(the backup is kept — delete it yourself once you are happy)${NC}"
        fi
        # Shared with the uninstall path so both behave identically.
        _remove_hermes_bashrc_path
        success_msg
    elif [ "$mode" == "fix" ]; then
        status_msg "Preparing broken Hermes for repair"
        pkill -9 -f hermes 2>/dev/null || true
        # Clean stale update markers that block startup
        rm -f "$HOME/.hermes/hermes-agent/.update-incomplete" \
              "$HOME/.hermes/hermes-agent/.update-incomplete.lock"
        success_msg

        local _hermes_fix_src="$HOME/.hermes/hermes-agent"

        # A conflicted `git stash pop` (an older toolkit popped its own patch
        # after a pull that moved the same lines) leaves merge markers in
        # hermes_cli/main.py, and every launch then dies with SyntaxError. That
        # is a one-file repair, not a reinstall — and it must come before any
        # "is it installed?" test, which a launcher alone always passes.
        if [ -d "$_hermes_fix_src/.git" ]; then
            _hermes_clear_unmerged_index "$_hermes_fix_src" || true
            if _hermes_checkout_broken "$_hermes_fix_src"; then
                warn_msg "hermes_cli/main.py carries merge conflict markers — resetting it to HEAD"
                (cd "$_hermes_fix_src" && git checkout HEAD -- hermes_cli/main.py \
                    2>>"$LOG_FILE") || true
                _hermes_apply_termux_fix "$_hermes_fix_src"
            fi
        fi

        # A venv whose interpreter was re-pointed by `pkg upgrade` looks exactly
        # like a broken install, but it is repaired by one symlink, not by a
        # reinstall (which can mean an hour of Rust builds). Try the cheap fix
        # first and only fall through to the upstream installer if it does not
        # bring the venv back to life.
        if _hermes_pin_venv_interpreter "$_hermes_fix_src" 2>/dev/null; then
            _hermes_install_platform_shims "$_hermes_fix_src" || true
            _hermes_clean_abandoned_pm_store || true
            if "$_hermes_fix_src/venv/bin/python" \
                 -c "import pip, yaml" >/dev/null 2>&1; then
                local fix_smoke_rc=0 fix_smoke_out=""
                fix_smoke_out=$(_hermes_cli_smoke_test) || fix_smoke_rc=$?
                if [ "$fix_smoke_rc" -eq 0 ]; then
                    echo -e "\n${GREEN} Hermes repaired in place — no reinstall needed.${NC}"
                    printf '%s\n' "$fix_smoke_out" | sed -n '1p'
                    # Same restart the update path uses: delete+start pins
                    # --interpreter bash in the PM2 dump (the hermes binary is a
                    # bash script, so a Node interpreter restart crashes).
                    if command -v pm2 >/dev/null 2>&1; then
                        pm2 delete hermes 2>/dev/null || true
                        pm2 start "$TERMUX_BIN/hermes" --name hermes --interpreter bash \
                            -- gateway 2>/dev/null || true
                        pm2 save 2>/dev/null || true
                    fi
                    wait_to_continue
                    return 0
                fi
                warn_msg "Hermes still will not start after the cheap repair"
            fi
        fi
        status_msg "Cheap repair was not enough — running the full installer"
        success_msg
    fi

    local android_api_level; android_api_level=$(_setup_rust_env)

    # Guard against Termux Python 3.14+ before upstream installer runs.
    # The upstream check_python() only verifies >= 3.11, so 3.14 passes
    # then pip fails with 'requires a different Python: 3.14 not in <3.14,>=3.11'.
    _hermes_ensure_compatible_python || { wait_to_continue; return 0; }

    _hermes_prepare_wheel_cache

    # Run upstream installer — stream output so user can see progress
    local hermes_tmp_log; hermes_tmp_log=$(mktemp)
    local hermes_exit=0
    status_msg "Running Hermes upstream installer"
    curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh | bash 2>&1 | tee "$hermes_tmp_log"
    hermes_exit=${PIPESTATUS[1]}
    cat "$hermes_tmp_log" >> "$LOG_FILE"

    # Upstream may return 0 even when pip fails inside it (maturin/jiter error).
    local hermes_bin=""
    hermes_bin=$(type -P hermes 2>/dev/null || true)
    if [ -z "$hermes_bin" ] && [ -f "$HOME/.hermes/bin/hermes" ]; then
        hermes_bin="$HOME/.hermes/bin/hermes"
    fi

    if [ "$hermes_exit" -eq 0 ] && [ -n "$hermes_bin" ] && [ -x "$hermes_bin" ]; then
        success_msg
    else
        printf "\r${CLEAR_LINE}${YELLOW}  Hermes installer exited with warnings.${NC}\n"
        tail -n 20 "$hermes_tmp_log"
    fi
    rm -f "$hermes_tmp_log"

    # If binary is missing entirely, the upstream installer likely failed early.
    # Try to recover by running the Termux extra install from the partial checkout.
    if [ -z "$hermes_bin" ]; then
        _hermes_ensure_termux_deps
    fi

    # Always run the Termux extra install after upstream finishes.
    # The upstream installer silently falls back to a base install when
    # .[termux-all] fails, leaving the venv incomplete (missing yaml, httpx, etc.).
    _hermes_ensure_termux_deps

    _hermes_save_wheel_cache

    # Verify
    [ -f "$HOME/.bashrc" ] && source "$HOME/.bashrc" 2>/dev/null || true

    local hermes_final_path=""
    hermes_final_path=$(type -P hermes 2>/dev/null || true)
    if [ -z "$hermes_final_path" ] && [ -f "$HOME/.hermes/bin/hermes" ]; then
        export PATH="$HOME/.hermes/bin:$PATH"
        hermes_final_path="$HOME/.hermes/bin/hermes"
    fi

    if [ -n "$hermes_final_path" ] && [ -x "$hermes_final_path" ]; then
        echo -e "\n${GREEN} Hermes successfully ${mode}ed!${NC}"
        health_check "Hermes" "command -v hermes" || true
        echo -e "Path: ${BLUE}$hermes_final_path${NC}"
        echo -e "Run:  ${BLUE}hermes${NC}"
    else
        echo -e "\n${YELLOW}  Hermes installation incomplete.${NC}"
        echo -e "${BLUE}Debugging steps:${NC}"
        echo -e "  1. Check upstream errors: ${YELLOW}tail -n 50 $LOG_FILE${NC}"
        echo -e "  2. Manual retry: ${BLUE}cd ~/.hermes/hermes-agent && python -m pip install -e '.[termux]' -c constraints-termux.txt --no-build-isolation${NC}"
        echo -e "  3. Ensure Rust works:      ${YELLOW}rustc --version${NC}"
    fi

    # Patch Hermes Termux fast-version bug via the shared helper.
    _hermes_apply_termux_fix "$HOME/.hermes/hermes-agent"

    wait_to_continue
}

restore_hermes_backup() {
    local backups
    backups=$(find "$HOME" -maxdepth 1 -type d -name '.hermes.bak.*' | sort)
    if [ -z "$backups" ]; then
        whiptail_msg "${YELLOW}No Hermes backups found.${NC}\n\nBackups are created automatically when you select [R] Reinstall from the Hermes menu."
        return 0
    fi

    # Build menu items from backups
    local -a items=()
    local backup_dir
    while IFS= read -r backup_dir; do
        [ -n "$backup_dir" ] || continue
        local tag
        tag=$(basename "$backup_dir")
        items+=("$tag" "$tag")
    done <<< "$backups"
    items+=("" "" "CANCEL" "Cancel — do nothing")

    local choice
    choice=$(show_whi_menu "Select Hermes Backup to Restore" "${items[@]}") || return 0
    [ "$choice" = "CANCEL" ] || [ -z "$choice" ] && return 0

    local selected_backup="$HOME/.hermes.bak.${choice#*.hermes.bak.}"
    # Handle case where tag is already just the timestamp part
    [ -d "$selected_backup" ] || selected_backup="$HOME/.hermes.bak.$choice"
    if [ ! -d "$selected_backup" ]; then
        error_msg "Backup directory not found: $selected_backup"
        return 1
    fi

    local mode
    mode=$(show_whi_menu "Restore Mode  |  $choice" \
        "CHERRY" "Cherry-pick configs only (safe — keeps new install)" \
        "FULL"   "${RED}Full restore (replaces ~/.hermes with backup)${NC}" \
        ""       "" \
        "CANCEL" "Cancel") || return 0
    [ "$mode" = "CANCEL" ] || [ -z "$mode" ] && return 0

    if [ "$mode" = "FULL" ]; then
        confirm_destructive "This will REPLACE your current ~/.hermes with the backup. Continue?" || return 0
        status_msg "Restoring full backup"
        if [ -d "$HOME/.hermes" ]; then
            local safety="$HOME/.hermes.fresh.$(date +%Y%m%d%H%M%S)"
            mv "$HOME/.hermes" "$safety"
            echo -e "${BLUE}Current install moved to $safety${NC}"
        fi
        cp -a "$selected_backup" "$HOME/.hermes"
        success_msg
    else
        status_msg "Cherry-picking config files"
        local copied=0
        for f in config .env token.json credentials settings.json; do
            if [ -e "$selected_backup/$f" ]; then
                cp -a "$selected_backup/$f" "$HOME/.hermes/" 2>/dev/null && copied=$((copied + 1))
            fi
        done
        success_msg
        echo -e "${GREEN}Restored $copied config item(s).${NC}"
    fi

    # Always regenerate wrapper with venv Python fix
    status_msg "Regenerating Hermes wrapper"
    local _script="$HOME/.hermes/hermes-agent/hermes"
    local _venv_py="$HOME/.hermes/hermes-agent/venv/bin/python3"
    if [ -f "$_script" ]; then
        if [ -x "$_venv_py" ]; then
            cat > "$TERMUX_BIN/hermes" <<EOF
#!/usr/bin/env bash
unset PYTHONPATH
unset PYTHONHOME
exec "$_venv_py" "$_script" "\$@"
EOF
        else
            cat > "$TERMUX_BIN/hermes" <<EOF
#!/usr/bin/env bash
unset PYTHONPATH
unset PYTHONHOME
[ -f "$HOME/.bashrc" ] \&\& source "$HOME/.bashrc" 2>/dev/null || true
exec "$_script" "\$@"
EOF
        fi
        chmod +x "$TERMUX_BIN/hermes"
        success_msg
    else
        warn_msg "Hermes script not found after restore"
    fi

    # Restart PM2 if running
    if pgrep -f "pm2.*hermes" >/dev/null 2>&1; then
        status_msg "Restarting Hermes in PM2"
        pm2 delete hermes 2>/dev/null || true
        pm2 start "$TERMUX_BIN/hermes" --name hermes --interpreter bash -- gateway
        pm2 save
        success_msg
    fi

    whiptail_msg "${GREEN}Hermes backup restored!${NC}\n\nBackup folder still at:\n${BLUE}$selected_backup${NC}\n\nDelete it when satisfied."
}

# --- 9.1. NANOBOT INSTALLATION ---
