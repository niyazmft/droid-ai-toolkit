#!/bin/bash
# lib/core/pkg.sh -- Termux detection, package installs and memory numbers.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

ensure_deps() {
    export DEBIAN_FRONTEND=noninteractive
    local pkgs=()
    if [ -z "$_HAS_JQ" ]; then
        pkgs+=(jq)
    fi
    if ! command -v whiptail >/dev/null 2>&1; then
        pkgs+=(whiptail)
    fi
    if ! command -v gum >/dev/null 2>&1; then
        pkgs+=(gum)
    fi
    if [ ${#pkgs[@]} -gt 0 ]; then
        status_msg "Installing required toolkit dependencies (${pkgs[*]})"
        # Skip apt update if lists are fresh (< 1 hour) to avoid network hit on every launch
        local apt_lists_dir="$PREFIX/var/lib/apt/lists"
        local needs_update=1
        if [ -d "$apt_lists_dir" ] && [ -n "$(find "$apt_lists_dir" -maxdepth 0 -mmin -60 2>/dev/null)" ]; then
            needs_update=0
        fi
        if [ "$needs_update" -eq 1 ]; then
            pkg update -y -o Dpkg::Options::=--force-confold >/dev/null 2>&1 || true
        fi
        pkg install -y -o Dpkg::Options::=--force-confold "${pkgs[@]}" >/dev/null 2>&1
        success_msg
    fi
}

# droidai_cmd_works <cmd> [args...] -- does the command exist AND actually run?
#
# `command -v git` passed on a fresh Termux while git died on a missing
# libcrypto.so.4, so setup silently fell back to a tarball and later git-dependent
# steps failed. Run a cheap version probe instead.
droidai_cmd_works() {
    command -v "$1" >/dev/null 2>&1 || return 1
    "$@" >/dev/null 2>&1
}

# droidai_pkg_install <packages...> -- apt packages, non-interactive, with fallback.
#
# `pkg` is a wrapper and its own curl can fail on a clean Termux ("No mirror or
# mirror group selected"); plain `apt` still works. Try pkg, refresh the index and
# retry, then fall back to apt. --force-confold keeps an upgraded conffile from
# blocking a headless run.
droidai_pkg_install() {
    local -a pkgs=("$@")
    [ "${#pkgs[@]}" -gt 0 ] || return 0
    export DEBIAN_FRONTEND=noninteractive
    local -a opts=(-o Dpkg::Options::=--force-confold)
    if command -v pkg >/dev/null 2>&1; then
        if pkg install -y "${opts[@]}" "${pkgs[@]}"; then return 0; fi
        pkg update -y "${opts[@]}" >/dev/null 2>&1 || true
        if pkg install -y "${opts[@]}" "${pkgs[@]}"; then return 0; fi
    fi
    if command -v apt >/dev/null 2>&1; then
        apt update >/dev/null 2>&1 || true
        if apt install -y "${opts[@]}" "${pkgs[@]}"; then return 0; fi
    fi
    return 1
}

# droidai_link_node_lts -- expose nodejs-lts binaries from $PREFIX/opt/nodejs-lts.
#
# Termux installs nodejs-lts under opt/, and the app's actions call `node`/`npm`
# from $TERMUX_BIN (the same symlinks paperclip_manual_install.sh creates).
droidai_link_node_lts() {
    local bin_dir="${TERMUX_BIN:-${PREFIX:-/data/data/com.termux/files/usr}/bin}"
    local opt="${PREFIX:-/data/data/com.termux/files/usr}/opt/nodejs-lts/bin" b
    [ -d "$opt" ] || return 0
    mkdir -p "$bin_dir" 2>/dev/null || true
    for b in node npm npx corepack; do
        [ -x "$opt/$b" ] || continue
        [ -e "$bin_dir/$b" ] && continue
        ln -sf "$opt/$b" "$bin_dir/$b" 2>/dev/null || true
    done
}

# ensure_nodejs -- make working node and npm available, installing them if missing.
ensure_nodejs() {
    if ! droidai_cmd_works node --version || ! droidai_cmd_works npm --version; then
        echo "Installing Node.js (nodejs-lts or nodejs)..."
        droidai_pkg_install nodejs-lts || droidai_pkg_install nodejs || {
            echo "could not install Node.js"
            return 1
        }
        droidai_link_node_lts
    fi
    droidai_cmd_works node --version || { echo "node is not runnable after install"; return 1; }
    droidai_cmd_works npm --version || { echo "npm is not runnable after install"; return 1; }
}

# ensure_pnpm -- ensure pnpm exists. Pin 9.15.4 when installing: Paperclip's locked
# workspace requires pnpm 9, and the other pnpm tools work with it too.
ensure_pnpm() {
    ensure_nodejs || return 1
    if ! droidai_cmd_works pnpm --version; then
        echo "Installing pnpm..."
        NODE_OPTIONS="--max-old-space-size=$(get_mem_limit)" npm install -g pnpm@9.15.4 || {
            echo "could not install pnpm"
            return 1
        }
    fi
    droidai_cmd_works pnpm --version || { echo "pnpm is not runnable after install"; return 1; }
}

# ensure_pm2 -- make PM2 available; every service start action needs it.
ensure_pm2() {
    ensure_nodejs || return 1
    if ! droidai_cmd_works pm2 --version; then
        echo "Installing PM2..."
        NODE_OPTIONS="--max-old-space-size=$(get_mem_limit)" npm install -g pm2 || {
            echo "could not install PM2"
            return 1
        }
    fi
    droidai_cmd_works pm2 --version || { echo "PM2 is not runnable after install"; return 1; }
}

get_mem_limit() {
    if [ -n "$_CACHED_MEM_LIMIT" ]; then
        echo "$_CACHED_MEM_LIMIT"
        return
    fi
    local total_ram=$(free -m | awk '/^Mem:/{print $2}')
    # Aim for 75% of total RAM, but cap at 2048MB for stability
    local calculated=$(( total_ram * 75 / 100 ))
    if [ "$calculated" -gt 2048 ]; then
        _CACHED_MEM_LIMIT="2048"
    elif [ "$calculated" -lt 512 ]; then
        _CACHED_MEM_LIMIT="512"
    else
        _CACHED_MEM_LIMIT="$calculated"
    fi
    echo "$_CACHED_MEM_LIMIT"
}

get_global_node_path() {
    local node_path="$PREFIX/lib/node_modules"
    if command -v pnpm >/dev/null 2>&1; then
        local pnpm_root
        pnpm_root=$(pnpm_root_g || true)
        if [ -n "$pnpm_root" ]; then
            node_path="$node_path:$pnpm_root"
        fi
    fi
    echo "$node_path"
}

# Portable timeout wrapper: falls back to direct execution if `timeout` is absent
safe_timeout() {
    local secs=$1; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        "$@"
    fi
}

# Intelligence Helpers
is_installed() {
    local tool_name=$1
    local pm
    pm=$(detect_package_manager "$tool_name")
    [[ "$pm" != "none" ]] && return 0
    # The app installs one project per tool (tools/<tool>). The TUI must see those too,
    # or a tool installed from the app looks absent in the menu. Scoped package names
    # are matched by their last component (gemini-cli -> @google/gemini-cli).
    local d p
    for d in "$HOME"/.local/share/pnpm/tools/*; do
        [ -e "$d/node_modules/$tool_name" ] && return 0
        for p in "$d"/node_modules/*/"$tool_name"; do
            [ -e "$p" ] && return 0
        done
    done
    return 1
}

smart_pkg_install() {
    local pkgs=("$@")
    local to_install=()
    
    # 1. Handle tur-repo priority
    if [[ " ${pkgs[*]} " =~ " tur-repo " ]]; then
        if ! dpkg -s "tur-repo" >/dev/null 2>&1; then
            execute "pkg install -y tur-repo" "Enabling Termux User Repository (TUR)"
            execute "pkg update -y" "Refreshing package database"
        fi
    fi

    # 2. Check remaining packages
    for pkg in "${pkgs[@]}"; do
        if ! dpkg -s "$pkg" >/dev/null 2>&1; then
            to_install+=("$pkg")
        fi
    done

    if [ ${#to_install[@]} -gt 0 ]; then
        if ! execute "pkg install -y ${to_install[*]}" "Installing missing system packages (${to_install[*]})"; then
            # A Termux mirror caught mid-sync serves an index whose size/hash no
            # longer matches the Release file, which aborts the whole transaction
            # ("File has unexpected size ... Mirror sync in progress?"). It clears
            # on its own, so refresh the index and try once more before giving up.
            warn_msg "Package install failed — refreshing the index and retrying once (mirror sync)"
            execute "droidai_pkg_install ${to_install[*]}" "Installing missing system packages (${to_install[*]})" || return 1
        fi
    else
        status_msg "System packages already up to date"
        success_msg
    fi
}

detect_package_manager() {
    local tool_name=$1
    local config_key="pm_$tool_name"
    local stored_pm=$(get_config "$config_key")

    # 1. Use stored preference if it exists
    if [ "$stored_pm" != "null" ]; then echo "$stored_pm"; return; fi

    # 2. Only auto-detect if the directory actually exists
    if [ -d "$PREFIX/lib/node_modules/$tool_name" ]; then
        set_config "$config_key" "npm"; echo "npm"; return
    fi

    if command -v pnpm >/dev/null 2>&1; then
        if [ -d "$(pnpm_root_g)/$tool_name" ]; then
            set_config "$config_key" "pnpm"; echo "pnpm"; return
        fi
    fi

    echo "none"
}



check_termux() {
    if [ -z "$TERMUX_VERSION" ] && [ ! -d "/data/data/com.termux" ]; then
        error_msg "This script must be run inside Termux on Android."
        exit 1
    fi
}

# --- 4. INSTALLATION FUNCTIONS ---
