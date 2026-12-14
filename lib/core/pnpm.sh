#!/bin/bash
# lib/core/pnpm.sh -- the two-phase global pnpm install and its store repair.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# tool_root / tool_dir -- the per-tool pnpm project layout (one project per tool).
#
# These live in core, not in lib/steps/tool_project.sh, because the TUI also needs
# them: n8n's module resolver prefers the app-installed tools/n8n project over the
# legacy global root, and install_n8n runs from the text menu.
tool_root() {
    printf '%s/tools' "${PNPM_TOOL_ROOT:-$HOME/.local/share/pnpm}"
}

tool_dir() {
    printf '%s/%s' "$(tool_root)" "$1"
}

# pnpm (v10+) may print warnings to stdout when npm_config_force=true.
# This helper isolates the actual path by taking the last non-empty line.
pnpm_root_g() {
    if [ -z "$_CACHED_PNPM_ROOT" ]; then
        _CACHED_PNPM_ROOT=$(pnpm root -g 2>/dev/null | sed -n '$p')
    fi
    echo "$_CACHED_PNPM_ROOT"
}

# --- TWO-PHASE GLOBAL INSTALL (for low-memory devices) ---
# `pnpm add -g` resolves the dependency graph, fetches and links in ONE process.
# On a low-RAM device that peak is more than Android will tolerate: the process
# gets SIGKILLed part-way through and the install never completes. Splitting it
# works, because each half is affordable on its own.
#
# Measured on a 1.8 GB 32-bit Android 9 device (a 496-package global project):
#   single-process pnpm add -g   -> killed, 4 attempts, never reached "added 1"
#   phase 1  --lockfile-only     -> 496 packages resolved in 21.6s, no kill
#   phase 2  --frozen-lockfile   -> completed in 5m48s
#
# Two details are load-bearing:
#   * `--package-import-method=hardlink` when the filesystem allows it. Copying
#     the tree instead balloons the page cache, which is what drives the kill.
#   * phase 2 must run against a WARM virtual store. From an empty store it still
#     dies, so this makes upgrades viable; a first-time install on such a device
#     remains a gamble.

# pnpm_global_project_dir -- the global pnpm project that owns `-g` packages
pnpm_global_project_dir() {
    local root
    root=$(pnpm_root_g)
    [ -n "$root" ] || return 1
    dirname "$root"
}

# --- pnpm GLOBAL VIRTUAL-STORE LAYOUT ---------------------------------------
# `pnpm add -g` and a plain `pnpm install` disagree about where the virtual
# store belongs for the SAME global project directory:
#
#   pnpm add -g  <pkg>          -> <global>/5/.pnpm        (virtualStoreDir: ../.pnpm)
#   cd <global>/5 && pnpm install -> <global>/5/node_modules/.pnpm  (virtualStoreDir: .pnpm)
#
# Only one of those is acceptable at a time. Once the second exists, every
# later `pnpm add -g` aborts with:
#
#   ERR_PNPM_UNEXPECTED_VIRTUAL_STORE  Unexpected virtual store location
#   The dependencies at .../global/5/node_modules are currently symlinked from
#   .../global/5/node_modules/.pnpm, but pnpm now wants .../global/5/.pnpm
#
# That is what killed the n8n install on 8x (v1.17.9): the OpenClaw update path
# (pnpm_install_frozen, added in v1.17.8) runs `pnpm install` inside the global
# project dir, so it created the wrong layout and every subsequent global
# install — n8n, Gemini, Pi — failed with the message above. Neither command
# recovers on its own.

# pnpm_repair_global_store -- convert the nested layout back to the `-g` one.
#
# Pure relinking: package contents are moved, never re-downloaded, so this is
# cheap on a phone and safe to run on every pnpm invocation. A tree already in
# the `-g` layout is a no-op (one grep).
pnpm_repair_global_store() {
    command -v pnpm >/dev/null 2>&1 || return 0
    local dir nested flat entry base link target
    dir=$(pnpm_global_project_dir) || return 0
    nested="$dir/node_modules/.pnpm"
    flat="$dir/.pnpm"
    [ -d "$nested" ] || return 0   # healthy (`-g`) layout, or nothing installed yet

    status_msg "Repairing the pnpm global store layout"
    mkdir -p "$flat"
    for entry in "$nested"/*; do
        [ -e "$entry" ] || continue
        base=$(basename "$entry")
        rm -rf "${flat:?}/$base"
        mv "$entry" "$flat/$base" || { warn_msg "Could not move $base"; return 1; }
    done
    rmdir "$nested" 2>/dev/null || rm -rf "$nested"

    # Top-level symlinks point INTO the store, and the store just moved up one
    # directory level while the links stayed put — so every relative target needs
    # exactly one more `../`. The depth differs by link kind and BOTH shapes must
    # be handled:
    #   node_modules/<pkg>            ->  .pnpm/<pkg>...   (must become ../.pnpm/...)
    #   node_modules/@scope/<pkg>     -> ../.pnpm/<pkg>...  (must become ../../.pnpm/...)
    # Rewriting only the first shape leaves every scoped package dangling, which
    # is silent until that package is imported.
    for link in "$dir"/node_modules/* "$dir"/node_modules/@*/*; do
        [ -L "$link" ] || continue
        target=$(readlink "$link") || continue
        case "$target" in
            /*) continue ;;            # absolute target: the move does not affect it
            *.pnpm/*) ln -sfn "../$target" "$link" ;;
        esac
    done

    # pnpm validates the on-disk layout against what .modules.yaml recorded, so
    # the record has to move with the store or the next command still refuses.
    local modules="$dir/node_modules/.modules.yaml"
    if [ -f "$modules" ] && grep -qx 'virtualStoreDir: \.pnpm' "$modules"; then
        local tmp; tmp=$(mktemp)
        if sed 's|^virtualStoreDir: \.pnpm$|virtualStoreDir: ../.pnpm|' "$modules" > "$tmp"; then
            mv "$tmp" "$modules" || rm -f "$tmp"
        else
            rm -f "$tmp"
        fi
    fi
    success_msg
}

# pnpm_g <args...> -- run a GLOBAL pnpm command, repairing the store layout first.
# Every `pnpm add -g` / `pnpm remove -g` goes through this; a mismatched layout
# makes all of them fail identically.
pnpm_g() {
    pnpm_repair_global_store || true
    pnpm "$@"
}

# _fs_supports_hardlink <dir> -- can pnpm hardlink store entries into the project?
_fs_supports_hardlink() {
    local dir="$1" a b
    [ -d "$dir" ] || return 1
    a="$dir/.toolkit-hardlink-probe-$$"
    b="$a-link"
    : > "$a" 2>/dev/null || return 1
    if ln "$a" "$b" 2>/dev/null; then
        rm -f "$a" "$b"
        return 0
    fi
    rm -f "$a"
    return 1
}

# pnpm_set_global_dep <name> <spec> -- set one dependency in the global manifest
pnpm_set_global_dep() {
    local name="$1" spec="$2" dir manifest tmp
    dir=$(pnpm_global_project_dir) || return 1
    manifest="$dir/package.json"
    [ -f "$manifest" ] || printf '{\n\t"dependencies": {}\n}\n' > "$manifest"
    tmp=$(mktemp)
    if jq --arg n "$name" --arg s "$spec" \
        '.dependencies = ((.dependencies // {}) + {($n): $s})' \
        "$manifest" > "$tmp"; then
        mv "$tmp" "$manifest"
    else
        rm -f "$tmp"
        return 1
    fi
}

# pnpm_heap_limit -- heap cap for the package manager's own Node process.
#
# get_mem_limit() (75% of RAM, capped at 2048) is sized for the long-running
# gateway, not for a one-shot package manager, and every MB V8 is permitted to
# grow is a MB Android's memory killer can see. Holding a ~500-package graph does
# not need a gigabyte, so this bounds it at a third of RAM: floor 384 (pnpm will
# not fit below that), ceiling 1024 (no supported device needs more).
#
# This is a secondary measure. The primary response to a low-memory kill is the
# retry in _survive_low_memory_kill below, because a kill does not mean the work
# was wasted.
pnpm_heap_limit() {
    local total_ram mb
    total_ram=$(free -m | awk '/^Mem:/{print $2}')
    [ -n "$total_ram" ] || { printf '768'; return; }
    mb=$(( total_ram * 33 / 100 ))
    [ "$mb" -lt 384 ] && mb=384
    [ "$mb" -gt 1024 ] && mb=1024
    printf '%s' "$mb"
}

# _survive_low_memory_kill <command> <message> -- run an install step, retrying
# when Android kills it.
#
# A low-memory kill is SIGKILL: no error text, no partial-failure report, the log
# simply stops. The shell reports it as exit 137. Observed on the y6 (1.8 GB):
#
#   Progress: resolved 496, reused 427, downloaded 0, added 427
#   install.sh: line 865: 28947 Killed | pnpm install --frozen-lockfile ...
#
# That attempt had already linked 427 of 427 packages — it died at the finish
# line. Retrying is therefore the correct response rather than a fallback: the
# virtual store is warm afterwards, so each attempt has strictly less left to do
# than the one before, and the sequence converges instead of restarting from zero.
#
# A real error (bad spec, network, permissions, heap limit) is NOT retried —
# repeating it would waste five minutes to reach the same message.
_survive_low_memory_kill() {
    local cmd="$1" msg="$2" attempt=1 max=3 rc=0
    while [ "$attempt" -le "$max" ]; do
        execute "$cmd" "$msg — attempt $attempt/$max"
        rc=$?
        [ "$rc" -eq 0 ] && return 0
        # 128+n is death by signal n; 137 = SIGKILL, the memory killer.
        if [ "$rc" -lt 128 ]; then
            return "$rc"
        fi
        warn_msg "Android killed the running step (signal $((rc - 128))) — the memory killer, not a build/install error"
        if [ "$attempt" -lt "$max" ]; then
            echo -e "   The virtual store is now warm, so this attempt has less left to do."
            echo -e "   Waiting 15s for memory to settle, then retrying."
            sleep 15
        fi
        attempt=$((attempt + 1))
    done
    warn_msg "Killed on all $max attempts"
    return "$rc"
}

# pnpm_install_frozen <name> <spec> -- resolve first, then install from the lockfile
pnpm_install_frozen() {
    local name="$1" spec="$2" dir import_flag="" resolved
    dir=$(pnpm_global_project_dir) || return 1

    # Turn a moving dist-tag into a concrete version so the manifest stays
    # reproducible (`^2026.9.8`) instead of recording `latest` forever.
    if [ "$spec" = "latest" ] || [ -z "$spec" ]; then
        resolved=$(npm view "$name" version 2>/dev/null | tail -1)
        [ -n "$resolved" ] && spec="^${resolved}"
    fi

    if _fs_supports_hardlink "$(pnpm_root_g)"; then
        import_flag="--package-import-method=hardlink"
    fi

    pnpm_set_global_dep "$name" "$spec" || return 1

    # Pin the virtual store to the location `pnpm add -g` uses. Without this the
    # local install creates <global>/5/node_modules/.pnpm, after which every
    # `pnpm add -g` on the device dies with ERR_PNPM_UNEXPECTED_VIRTUAL_STORE
    # (that is what broke the n8n install on 8x in v1.17.9).
    pnpm_repair_global_store || true
    local store_flag="--config.virtual-store-dir=$dir/.pnpm"

    local heap_mb node_env
    heap_mb=$(pnpm_heap_limit)
    node_env="NODE_OPTIONS='--dns-result-order=ipv4first --max-old-space-size=$heap_mb'"

    _survive_low_memory_kill "cd '$dir' && $node_env pnpm install --lockfile-only --ignore-scripts $store_flag" \
        "Resolving the dependency graph (phase 1/2 — cheap, no download or linking)" || return 1

    # confirmModulesPurge is answered non-interactively: without it pnpm blocks on
    # a prompt, and a detached/background run hits EOF and aborts.
    _survive_low_memory_kill "cd '$dir' && printf 'y\ny\n' | $node_env pnpm install --frozen-lockfile --ignore-scripts --child-concurrency=1 --network-concurrency=1 $import_flag $store_flag --config.confirmModulesPurge=false" \
        "Installing from the resolved lockfile (phase 2/2 — no resolution needed)"
}

# jiter has no armv8l wheels and maturin rejects armv8l.
# armv8l is backward-compatible with armv7l ABI, so install the
# manylinux2014_armv7l wheel directly into the target environment.
ensure_jiter_armv8l() {
    local pip_cmd="${1:-$(command -v pip3 || command -v pip || echo "python3 -m pip")}"
    local arch py_tag jiter_ver pypi_json url tmp_wheel whl
    arch="$(uname -m)"
    if [ "$arch" != "armv8l" ] && [ "$arch" != "armv7l" ]; then return 0; fi

    if ! command -v jq >/dev/null 2>&1; then
        warn_msg "jq not available; cannot fetch jiter armv7l wheel URL"
        return 0
    fi

    py_tag="$(python3 -c 'import sys; print(f"cp{sys.version_info.major}{sys.version_info.minor}-cp{sys.version_info.major}{sys.version_info.minor}")' 2>/dev/null || true)"
    if [ -z "$py_tag" ]; then return 0; fi

    # NOTE: Last verified 2025-05. Update this version when jiter releases new wheels.
    jiter_ver="0.14.0"
    whl="jiter-${jiter_ver}-${py_tag}-manylinux_2_17_armv7l.manylinux2014_armv7l.whl"

    status_msg "Fetching jiter armv7l wheel for ${py_tag}"
    pypi_json="$(curl -fsSL "https://pypi.org/pypi/jiter/${jiter_ver}/json" 2>/dev/null || true)"
    if [ -z "$pypi_json" ]; then
        warn_msg "Could not query PyPI for jiter; compilation may fail on armv8l/armv7l"
        return 0
    fi

    url="$(echo "$pypi_json" | jq -r --arg wheel "$whl" '.urls[] | select(.filename == $wheel) | .url' 2>/dev/null || true)"
    if [ -z "$url" ] || [ "$url" = "null" ]; then
        warn_msg "jiter ${jiter_ver} wheel not found on PyPI"
        return 0
    fi

    tmp_wheel="$(mktemp "${TMPDIR:-$PREFIX/tmp}/jiter.XXXXXXXX")"
    if ! curl -fsSL "$url" -o "$tmp_wheel" >/dev/null 2>&1; then
        rm -f "$tmp_wheel"
        warn_msg "Failed to download jiter wheel; compilation may fail"
        return 0
    fi

    rm -f "$tmp_wheel.whl"

    # Pip rejected the wheel (platform-tag mismatch: armv8l vs armv7l).
    # Extract the wheel directly into site-packages to bypass pip entirely.
    # This leaves jiter in a valid state for --no-build-isolation installs.

    py_interp="$("$pip_cmd" --version 2>/dev/null | sed -n 's/.*(python \([0-9.]*\)).*/python\1/p' || true)"
    if [ -z "$py_interp" ] || ! command -v "$py_interp" >/dev/null 2>&1; then
        # Fallback: if pip is a path like /.../bin/pip, python is likely /.../bin/python
        if [ -f "${pip_cmd%/pip}/python" ]; then
            py_interp="${pip_cmd%/pip}/python"
        elif [ -f "${pip_cmd%/pip}/python3" ]; then
            py_interp="${pip_cmd%/pip}/python3"
        else
            py_interp="python3"
        fi
    fi

    site_packages="$("$py_interp" -c "import sysconfig, site; print(site.getsitepackages()[0])" 2>/dev/null || true)"
    if [ -z "$site_packages" ] || [ ! -d "$site_packages" ]; then
        rm -f "$tmp_wheel"
        warn_msg "Could not locate site-packages for ${py_interp}; jiter extraction failed"
        return 0
    fi

    status_msg "Extracting jiter wheel to site-packages (bypassing pip tag check)"
    local extract_dir
    extract_dir="${TMPDIR:-$PREFIX/tmp}/jiter_extract_$$"
    mkdir -p "$extract_dir"
    if ! "$py_interp" -m zipfile -e "$tmp_wheel" "$extract_dir" >> "$LOG_FILE" 2>&1; then
        rm -rf "$extract_dir" "$tmp_wheel"
        warn_msg "Failed to extract jiter wheel"
        return 0
    fi

    # Remove any existing jiter installation to avoid mv conflicts
    rm -rf "$site_packages/jiter" "$site_packages/jiter-"*.dist-info
    if ! mv "$extract_dir"/* "$site_packages/" >> "$LOG_FILE" 2>&1; then
        rm -rf "$extract_dir" "$tmp_wheel"
        warn_msg "Failed to move jiter into site-packages"
        return 0
    fi

    # Fix: the wheel's .so extension is .arm-linux-gnueabihf but Termux Python
    # expects .arm-linux-androideabi. Rename so Python discovers the module.
    local so_gnu
    so_gnu=$(find "$site_packages/jiter" -maxdepth 1 -name '*.cpython-*-arm-linux-gnueabihf.so' -print -quit 2>/dev/null || true)
    if [ -n "$so_gnu" ] && [ -f "$so_gnu" ]; then
        mv "$so_gnu" "${so_gnu/arm-linux-gnueabihf/arm-linux-androideabi}" 2>>"$LOG_FILE" || true
    fi

    rm -rf "$extract_dir" "$tmp_wheel"
    success_msg
    return 0
}
