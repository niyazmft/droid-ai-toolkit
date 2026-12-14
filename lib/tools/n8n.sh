#!/bin/bash
# lib/tools/n8n.sh -- n8n install, native modules and the LAN TLS proxy.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# n8n_install_root -- where the installed n8n package lives (pnpm or npm layout)
n8n_install_root() {
    local root
    # The app installs n8n into its own project (tools/n8n). Prefer that, then fall
    # back to the legacy global layout older toolkit versions used. Resolving only
    # the global root made step_n8n_native/verify fail on a device where n8n exists
    # only in tools/n8n (found on 8x, 2026-12-14: the native build was never tried).
    root="$(tool_dir n8n)"
    if [ -e "$root/node_modules/n8n" ]; then
        printf '%s' "$root/node_modules/n8n"
        return 0
    fi
    root=$(pnpm_root_g 2>/dev/null || true)
    if [ -n "$root" ] && [ -e "$root/n8n" ]; then
        echo "$root/n8n"
        return 0
    fi
    root=$(npm root -g 2>/dev/null || true)
    if [ -n "$root" ] && [ -e "$root/n8n" ]; then
        echo "$root/n8n"
        return 0
    fi
    return 1
}

# n8n_resolve_module <module> -- the directory n8n actually loads <module> from.
# Resolution starts INSIDE the package: pnpm's isolated layout keeps a package's
# dependencies beside it (.pnpm/<pkg>@<ver>_<hash>/node_modules), never in the
# package's own node_modules — resolving from the symlink's parent misses them.
n8n_resolve_module() {
    local mod="$1" root real
    root=$(n8n_install_root) || return 1
    real=$(readlink -f "$root") || return 1
    ( cd "$real" && node -e 'try{console.log(require.resolve(process.argv[1]+"/package.json").replace(/\/package\.json$/,""))}catch(e){process.exit(1)}' "$mod" ) 2>/dev/null
}

# n8n_module_loads <module> -- can it be require()d exactly as n8n would?
n8n_module_loads() {
    local mod="$1" root real
    root=$(n8n_install_root) || return 1
    real=$(readlink -f "$root") || return 1
    ( cd "$real" && node -e 'require(process.argv[1])' "$mod" ) >/dev/null 2>&1
}

# n8n_major_version -- the installed n8n major, or 0 when unknown.
#
# n8n 2.x needs isolated-vm to start; 1.x could boot without it. The native step and
# verify use this rather than a stale "it boots either way" assumption.
n8n_major_version() {
    local root v
    root=$(n8n_install_root 2>/dev/null) || { printf '0'; return 0; }
    v=$(jq -r '.version // empty' "$root/package.json" 2>/dev/null)
    [ -n "$v" ] || { printf '0'; return 0; }
    printf '%s' "${v%%.*}"
}

# _n8n_build_native <module> [jobs] [timeout_s] -- compile a missing addon in place.
# Two attempts: node-gyp's default (it fetches the matching headers once into
# ~/.cache/node-gyp), then Termux's own header tree. One of the two is what works
# on-device; the second only runs after the first has already failed.
#
# timeout_s caps the *compile* (`timeout N node-gyp ...` inside the subshell; timeout
# cannot run a shell function). A timeout returns 124 and skips the second attempt.
_n8n_build_native() {
    local mod="$1" jobs="${2:-1}" cap="${3:-0}" dir timeout_prefix="" rc
    dir=$(n8n_resolve_module "$mod") || return 1
    if [ ! -d "$dir" ] || [ ! -f "$dir/binding.gyp" ]; then
        warn_msg "$mod has no buildable source at ${dir:-<unresolved>}"
        return 1
    fi
    if [ "${cap:-0}" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
        timeout_prefix="timeout $cap "
    fi
    _survive_low_memory_kill "( cd '$dir' && ${timeout_prefix}node-gyp rebuild -j $jobs )" \
        "Building $mod from source (native addon — takes a few minutes)"
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    [ "$rc" -eq 124 ] && return 124
    _survive_low_memory_kill "( cd '$dir' && ${timeout_prefix}node-gyp rebuild -j $jobs --nodedir='$PREFIX' )" \
        "Rebuilding $mod against the Termux headers"
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    return "$rc"
}

# n8n_ensure_native_modules -- make sure n8n can open its database at all.
# sqlite3 is fatal (nothing starts without it). isolated-vm only disables
# expressions, so its failure is reported and the user keeps a usable n8n.
# n8n_engine_fallback_marker -- set when isolated-vm cannot be built on this device.
#
# n8n 2.x defaults to N8N_EXPRESSION_ENGINE=vm, which needs isolated-vm and CRASHES
# at startup without it. The supported alternative is `legacy`, which evaluates in
# process. The marker makes _n8n_write_env add that line, so the install still
# produces a running n8n on a device where the C++ addon will not compile.
n8n_engine_fallback_marker() {
    printf '%s/n8n_server/config/engine-fallback' "$HOME"
}

n8n_ensure_native_modules() {
    local jobs="${1:-1}" major marker
    n8n_install_root >/dev/null 2>&1 || return 0     # not installed (e.g. bare repair)
    marker=$(n8n_engine_fallback_marker)
    major=$(n8n_major_version 2>/dev/null || echo 0)

    if ! command -v node-gyp >/dev/null 2>&1; then
        error_msg "node-gyp is missing — n8n's native modules cannot be built"
        echo -e "   ${BLUE}pkg install nodejs-lts python make clang${NC} then re-run this option."
        return 1
    fi

    if n8n_module_loads sqlite3; then
        status_msg "n8n SQLite binding"
        success_msg
    else
        echo -e "${YELLOW}n8n's SQLite binding is missing:${NC} install scripts are skipped"
        echo -e "  globally, so its database driver was never compiled. Building it now."
        if ! _n8n_build_native sqlite3 "$jobs" || ! n8n_module_loads sqlite3; then
            error_msg "Could not build n8n's SQLite binding — n8n cannot start without it."
            echo -e "   Build it by hand, then re-run this option:"
            echo -e "   ${BLUE}cd $(n8n_resolve_module sqlite3 2>/dev/null) && node-gyp rebuild${NC}"
            return 1
        fi
        success_msg "SQLite binding built"
    fi

    if n8n_module_loads isolated-vm; then
        rm -f "$marker"
        status_msg "n8n expression sandbox (isolated-vm)"
        success_msg
    else
        echo -e "${YELLOW}n8n's expression sandbox (isolated-vm) is unbuilt too.${NC}"
        echo -e "  It is C++ and can take several minutes on a phone."
        # Cap it. On a phone this build ran for over an hour without finishing (8x,
        # 2026-12-15). A working n8n on the supported legacy engine beats an install
        # that never returns; N8N_ISOLATED_VM_BUILD_SECS=0 disables the cap.
        local build_rc=0 cap="${N8N_ISOLATED_VM_BUILD_SECS:-1200}"
        _n8n_build_native isolated-vm "$jobs" "$cap" || build_rc=$?
        if [ "$build_rc" -eq 0 ] && n8n_module_loads isolated-vm; then
            rm -f "$marker"
            success_msg "isolated-vm built"
        elif [ ${build_rc:-0} -eq 124 ]; then
            warn_msg "isolated-vm build exceeded ${cap}s — stopping it"
            mkdir -p "$(dirname "$marker")"
            printf 'timeout\n' >"$marker"
            echo -e "   ${BLUE}N8N_EXPRESSION_ENGINE=legacy${NC} will be written into n8n.env."
            echo -e "   Retry the build with a longer cap when the phone is cool and idle:"
            echo -e "   ${BLUE}N8N_ISOLATED_VM_BUILD_SECS=7200${NC} re-run the native step."
        elif [ "${major:-0}" -ge 2 ]; then
            mkdir -p "$(dirname "$marker")"
            printf 'legacy\n' >"$marker"
            warn_msg "isolated-vm did not build — n8n ${major}.x will use its in-process legacy expression engine"
            echo -e "   ${BLUE}N8N_EXPRESSION_ENGINE=legacy${NC} is written into n8n.env."
            echo -e "   Build isolated-vm later for the default vm engine:"
            echo -e "   ${BLUE}cd $(n8n_resolve_module isolated-vm 2>/dev/null) && node-gyp rebuild -j 1${NC}"
        else
            warn_msg "isolated-vm did not build — expressions/code nodes may fail"
            echo -e "   Retry later with: ${BLUE}cd $(n8n_resolve_module isolated-vm 2>/dev/null) && node-gyp rebuild --release${NC}"
        fi
    fi
    return 0
}

# --- n8n LAN HTTPS (automatic) ------------------------------------------------
# The toolkit used to ship n8n on 0.0.0.0:5678 with N8N_SECURE_COOKIE=false, which
# is the only way plain HTTP works from another device. That is also an
# unauthenticated command-execution surface until the owner account exists.
#
# The default is now:
#   n8n  -> 127.0.0.1:5678 (never on the LAN)
#   nginx -> 0.0.0.0:8443 TLS -> 127.0.0.1:5678
#   during owner setup, nginx requires a one-time Basic Auth password
#   after the owner exists, the password gate is removed automatically
#
# Everything is generated: LAN IP, CA, server cert, n8n.env, nginx.conf, PM2
# entries. The user only creates the owner account from any device on the Wi-Fi.
#
# In plain English:
#   1. n8n stays private on the phone (127.0.0.1:5678).
#   2. The toolkit puts a small HTTPS front door on the Wi-Fi at :8443.
#   3. On first use, open that address from any device, accept the certificate,
#      type the one-time setup password, and create the owner login.
#   4. After that the setup password disappears; the owner login is the only way in.

_n8n_lan_ip() {
    local ip
    ip=$(ip -4 addr show wlan0 2>/dev/null \
        | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
    [ -n "$ip" ] || ip=$(ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if ($i=="src"){print $(i+1); exit}}')
    printf '%s' "$ip"
}

_n8n_http_code() {
    curl -k -s -o /dev/null -w '%{http_code}' -m 3 "$1" 2>/dev/null || true
}

_n8n_wait_http() {
    local url="$1" want="$2" deadline=$((SECONDS + 240)) code
    while [ $SECONDS -lt $deadline ]; do
        code=$(_n8n_http_code "$url")
        [ "$code" = "$want" ] && return 0
        sleep 1
    done
    return 1
}

_n8n_settings_ready() {
    # During migrations n8n answers 200 with the plain text
    # "n8n is starting up. Please wait", so HTTP status alone is not readiness.
    curl -fsS http://127.0.0.1:5678/rest/settings 2>/dev/null \
        | jq -e '.data.userManagement.showSetupOnFirstLoad != null' >/dev/null 2>&1
}

_n8n_wait_settings() {
    local deadline=$((SECONDS + 900)) restarts tick=0
    while [ $SECONDS -lt $deadline ]; do
        _n8n_settings_ready && return 0
        # A crash loop must not look like a slow start: with isolated-vm missing, n8n
        # restarts forever and this poll sat for the full 15 minutes (8x, 2026-12-14).
        tick=$((tick + 1))
        if [ $((tick % 5)) -eq 0 ]; then
            restarts=$(pm2 jlist 2>/dev/null \
                | jq -r '.[] | select(.name == "n8n") | .pm2_env.restart_time // 0' 2>/dev/null \
                | head -1)
            if [ "${restarts:-0}" -ge 3 ]; then
                error_msg "n8n restarted ${restarts} times without answering — see: pm2 logs n8n"
                return 1
            fi
        fi
        sleep 2
    done
    return 1
}

_n8n_owner_exists() {
    _n8n_settings_ready || return 1
    curl -fsS http://127.0.0.1:5678/rest/settings 2>/dev/null \
        | jq -e '.data.userManagement.showSetupOnFirstLoad == false' >/dev/null 2>&1
}

_n8n_wait_for_owner() {
    local deadline=$((SECONDS + ${1:-3600}))
    while [ $SECONDS -lt $deadline ]; do
        _n8n_owner_exists && return 0
        sleep 3
    done
    return 1
}

_n8n_ensure_ca() {
    local dir="$1"
    mkdir -p "$dir"; chmod 700 "$dir"
    [ -f "$dir/ca.crt" ] && [ -f "$dir/ca.key" ] && return 0
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
        -keyout "$dir/ca.key" -out "$dir/ca.crt" \
        -subj "/CN=droid-ai-toolkit n8n CA" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1 || return 1
    chmod 600 "$dir/ca.key"
    chmod 644 "$dir/ca.crt"
}

# Reuses the cert only while it is valid and still covers the current Wi-Fi IP.
# A network change therefore self-heals on the next install/repair.
_n8n_ensure_cert() {
    local ip="$1" dir="$HOME/n8n_server/certs"
    local cert="$dir/n8n.crt" key="$dir/n8n.key"
    mkdir -p "$dir"; chmod 700 "$dir"

    if [ ! -f "$dir/ca.crt" ] || [ ! -f "$dir/ca.key" ]; then
        rm -f "$cert" "$key"
        _n8n_ensure_ca "$dir" || return 1
    fi

    if [ -f "$cert" ] && [ -f "$key" ] \
       && openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null 2>&1 \
       && openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null \
          | grep -q "IP Address:$ip"; then
        return 0
    fi

    openssl req -newkey rsa:2048 -sha256 -nodes \
        -keyout "$key" -out "$dir/n8n.csr" -subj "/CN=$ip" >/dev/null 2>&1 || return 1

    cat > "$dir/san.cnf" <<EOF
subjectAltName=IP:$ip,IP:127.0.0.1,DNS:n8n.local,DNS:localhost
extendedKeyUsage=serverAuth
EOF

    openssl x509 -req -in "$dir/n8n.csr" -CA "$dir/ca.crt" -CAkey "$dir/ca.key" \
        -CAcreateserial -out "$cert" -days 825 -sha256 \
        -extfile "$dir/san.cnf" >/dev/null 2>&1 || return 1

    rm -f "$dir/n8n.csr" "$dir/san.cnf"
    chmod 600 "$key"; chmod 644 "$cert"
}

_n8n_token() {
    local env="$1" token=""
    [ -f "$env" ] && token=$(sed -n \
        's/^N8N_RUNNERS_AUTH_TOKEN="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$env" 2>/dev/null | head -1)
    if [ -z "$token" ]; then
        if command -v openssl >/dev/null 2>&1; then
            token=$(openssl rand -hex 32 2>/dev/null || true)
        fi
        [ -n "$token" ] || token=$(od -An -tx1 -N32 /dev/urandom 2>/dev/null | tr -d ' \n')
    fi
    # The token is opaque to n8n; both the hex form generated here and the
    # alphanumeric form written by step_n8n_env are valid. Reject only values that
    # cannot be a token (empty, whitespace/quotes, too short).
    case "$token" in
        ""|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    [ ${#token} -ge 32 ] || return 1
    printf '%s' "$token"
}

# One config for both phases. n8n listens HTTP on loopback; nginx terminates TLS.
# N8N_PROTOCOL=https only changes generated URLs and the Secure cookie flag;
# n8n starts a TLS listener only when N8N_SSL_CERT/N8N_SSL_KEY are also set.
_n8n_write_env() {
    local ip="$1" token="$2" env="$HOME/n8n_server/config/n8n.env"
    local limit="${SAFE_LIMIT:-$(get_mem_limit)}" engine_line=""
    mkdir -p "$HOME/n8n_server/config"
    # n8n 2.x defaults to the `vm` expression engine, which needs isolated-vm. If the
    # native step recorded that the addon cannot be built, run the supported in-process
    # `legacy` engine instead, so n8n starts rather than crash-looping.
    if [ -f "$(n8n_engine_fallback_marker)" ]; then
        engine_line='N8N_EXPRESSION_ENGINE=legacy'
    fi

    umask 077
    cat > "$env" <<EOF
N8N_RUNNERS_MODE=internal
N8N_RUNNERS_AUTH_TOKEN="$token"
N8N_RUNNERS_BROKER_LISTEN_ADDRESS=127.0.0.1
N8N_PYTHON_BINARY=$PREFIX/bin/python3
N8N_NATIVE_PYTHON_RUNNER=false
NODE_OPTIONS="--max-old-space-size=$limit"
N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true
N8N_DIAGNOSTICS_ENABLED=false
N8N_BLOCK_FILE_ACCESS_TO_N8N_FILES=true

N8N_LISTEN_ADDRESS=127.0.0.1
N8N_PORT=5678
N8N_PROTOCOL=https
N8N_HOST=$ip
N8N_EDITOR_BASE_URL=https://$ip:8443
N8N_WEBHOOK_URL=https://$ip:8443
N8N_SECURE_COOKIE=true
N8N_PROXY_HOPS=1
${engine_line}
EOF
    chmod 600 "$env"
    umask 022
}

_n8n_nginx_conf() {
    local ip="$1" auth="$2" base="$HOME/n8n_server"
    local conf="$base/config/nginx.conf" certs="$base/certs"
    local auth_block="" auth_header=""

    mkdir -p "$base/config" "$base/nginx-tmp/client" "$base/nginx-tmp/proxy" \
             "$base/nginx-tmp/fastcgi" "$base/nginx-tmp/uwsgi" "$base/nginx-tmp/scgi"

    if [ "$auth" -eq 1 ]; then
        auth_block=$(cat <<EOF
        auth_basic "n8n setup";
        auth_basic_user_file $base/config/setup.htpasswd;
EOF
)
        auth_header='            proxy_set_header Authorization "";'
    fi

    cat > "$conf" <<EOF
worker_processes 1;
pid $base/nginx.pid;
error_log $base/nginx-error.log;
events { worker_connections 256; }
http {
    client_body_temp_path $base/nginx-tmp/client;
    proxy_temp_path $base/nginx-tmp/proxy;
    fastcgi_temp_path $base/nginx-tmp/fastcgi;
    uwsgi_temp_path $base/nginx-tmp/uwsgi;
    scgi_temp_path $base/nginx-tmp/scgi;
    access_log off;
    server {
        listen 8443 ssl;
        server_name _;
        ssl_certificate $certs/n8n.crt;
        ssl_certificate_key $certs/n8n.key;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_session_cache shared:SSL:10m;
$auth_block
        location / {
            proxy_pass http://127.0.0.1:5678;
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_set_header Host \$host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
$auth_header
            proxy_read_timeout 3600s;
            client_max_body_size 100m;
        }
    }
}
EOF
    chmod 600 "$conf"
}

_n8n_setup_password() {
    local dir="$HOME/n8n_server/config" pass hash
    command -v openssl >/dev/null 2>&1 || return 1
    pass=$(openssl rand -hex 12 2>/dev/null) || return 1
    hash=$(openssl passwd -apr1 "$pass" 2>/dev/null) || return 1
    printf 'setup:%s\n' "$hash" > "$dir/setup.htpasswd" || return 1
    printf '%s\n' "$pass" > "$dir/setup-password.txt" || return 1
    chmod 600 "$dir/setup.htpasswd" "$dir/setup-password.txt"
    printf '%s' "$pass"
}

# PM2 snapshots the shell environment at create time. Source only the new env:
# a previous failed attempt (or an old n8n.env) must not leak N8N_* values into
# the new process, or PM2 ends up with a mix such as PROTOCOL=http plus
# EDITOR_BASE_URL=https.
_n8n_clear_env() {
    local v
    for v in $(compgen -v 2>/dev/null | grep '^N8N_' || true); do
        # Toolkit globals share the prefix; never unset them.
        case "$v" in
            N8N_SERVICE_DIR|N8N_CLI_MIGRATE) continue ;;
        esac
        unset "$v"
    done
}

# The Termux nginx package installs its own runit service. This toolkit manages
# nginx through PM2 on 8443; the package service must not race it.
_n8n_disable_pkg_nginx() {
    [ -d "$PREFIX/var/service/nginx" ] || return 0
    command -v sv >/dev/null 2>&1 && sv down "$PREFIX/var/service/nginx" >/dev/null 2>&1 || true
    touch "$PREFIX/var/service/nginx/down" 2>/dev/null || true
}

# Keep the legacy watchdog in sync with the proxy layout. It is only useful for
# users running n8n without PM2, but it must not restart a bare 0.0.0.0 listener.
_n8n_write_monitor() {
    local script="$HOME/n8n_server/scripts/n8n-monitor.sh"
    mkdir -p "$HOME/n8n_server/scripts"
    cat <<'EOF' > "$script"
#!/bin/bash
N8N_SESSION="n8n_server"
TUNNEL_SESSION="n8n_tunnel"
PROXY_SESSION="n8n_proxy"
ENV_FILE=~/n8n_server/config/n8n.env
NGINX_CONF=~/n8n_server/config/nginx.conf
LOG_FILE=~/n8n_monitor.log

N8N_START="set -a; source $ENV_FILE; set +a; n8n start"

if [ -f "$NGINX_CONF" ] && ! pgrep -f "nginx.*n8n_server/config/nginx.conf" >/dev/null; then
    echo "[$(date)] [PROXY] nginx not found. Restarting..." >> "$LOG_FILE"
    tmux kill-session -t "$PROXY_SESSION" 2>/dev/null
    tmux new-session -d -s "$PROXY_SESSION" "nginx -c $NGINX_CONF -g 'daemon off;'"
fi

if ! pgrep -f "n8n start" > /dev/null; then
    echo "[$(date)]  n8n not found. Restarting..." >> "$LOG_FILE"
    tmux kill-session -t "$N8N_SESSION" 2>/dev/null
    tmux new-session -d -s "$N8N_SESSION" "$N8N_START"
fi

if [ -f ~/n8n_server/config/tunnel.conf ]; then
    source ~/n8n_server/config/tunnel.conf
    if ! pgrep -f "autossh.*-R 5678:localhost:5678" > /dev/null; then
        echo "[$(date)] [TUNNEL] Tunnel not found. Re-establishing..." >> "$LOG_FILE"
        tmux kill-session -t "$TUNNEL_SESSION" 2>/dev/null
        tmux new-session -d -s "$TUNNEL_SESSION" "$TUNNEL_CMD"
    fi
fi
EOF
    chmod +x "$script"
}

_n8n_pm2_start() {
    local bin
    bin=$(_pm2_resolve_bin n8n 2>/dev/null || true)
    [ -n "$bin" ] || bin=$(command -v n8n 2>/dev/null || true)
    [ -n "$bin" ] || { error_msg "n8n binary not found"; return 1; }

    pm2 delete n8n >/dev/null 2>&1 || true
    _n8n_clear_env
    set -a
    # shellcheck disable=SC1090
    . "$HOME/n8n_server/config/n8n.env"
    set +a

    status_msg "Starting n8n on 127.0.0.1:5678"
    if pm2 start "$bin" --name n8n --interpreter none --update-env >>"$LOG_FILE" 2>&1; then
        success_msg
        pm2 save >>"$LOG_FILE" 2>&1 || true
        return 0
    fi
    error_msg "pm2 could not start n8n"
    tail -n 15 "$LOG_FILE" 2>/dev/null || true
    return 1
}

_n8n_pm2_start_proxy() {
    local bin conf
    bin=$(command -v nginx 2>/dev/null || true)
    conf="$HOME/n8n_server/config/nginx.conf"
    [ -n "$bin" ] && [ -f "$conf" ] || return 1

    pm2 delete n8n-proxy >/dev/null 2>&1 || true
    pkill -f "nginx.*n8n_server/config/nginx.conf" 2>/dev/null || true
    # nginx does not need the n8n runner token; keep it out of the proxy's PM2 env.
    _n8n_clear_env

    status_msg "Starting n8n TLS proxy on 0.0.0.0:8443"
    if pm2 start "$bin" --name n8n-proxy --interpreter none -- \
            -c "$conf" -g "daemon off;" >>"$LOG_FILE" 2>&1; then
        success_msg
        pm2 save >>"$LOG_FILE" 2>&1 || true
        return 0
    fi
    error_msg "pm2 could not start nginx"
    tail -n 20 "$LOG_FILE" 2>/dev/null || true
    return 1
}

_n8n_rollback() {
    local env="$HOME/n8n_server/config/n8n.env" backup="$1" bin
    pm2 delete n8n-proxy >/dev/null 2>&1 || true
    pm2 delete n8n >/dev/null 2>&1 || true
    if [ -n "$backup" ] && [ -f "$backup" ]; then
        cp -p "$backup" "$env"
        _n8n_clear_env
        set -a
        # shellcheck disable=SC1090
        . "$env"
        set +a
        bin=$(_pm2_resolve_bin n8n 2>/dev/null || true)
        [ -n "$bin" ] && pm2 start "$bin" --name n8n --interpreter none --update-env \
            >/dev/null 2>&1 || true
        pm2 save >/dev/null 2>&1 || true
    fi
}

# Apply the LAN HTTPS layout. wait_owner=1 blocks until the owner account exists
# (install flow); wait_owner=0 is for repair/migration, where the password gate
# is left in place if the owner has not been created yet.
_n8n_apply_lan_https() {
    local wait_owner="${1:-0}" ip env token backup pass
    env="$HOME/n8n_server/config/n8n.env"

    if ! command -v nginx >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
        status_msg "Installing n8n TLS proxy dependencies"
        smart_pkg_install nginx openssl-tool || {
            error_msg "Could not install nginx/openssl-tool"
            return 1
        }
    fi
    command -v nginx >/dev/null 2>&1 || { error_msg "nginx is not installed"; return 1; }
    command -v openssl >/dev/null 2>&1 || { error_msg "openssl is not installed"; return 1; }
    _n8n_disable_pkg_nginx

    ip=$(_n8n_lan_ip)
    if [ -z "$ip" ]; then
        error_msg "No Wi-Fi IP detected — connect to Wi-Fi and re-run"
        return 1
    fi

    echo -e "\n${YELLOW} How n8n access will work:${NC}"
    echo -e "  1. n8n stays private on this phone (127.0.0.1:5678)."
    echo -e "  2. The toolkit adds an HTTPS front door for your Wi-Fi at ${BLUE}https://$ip:8443${NC}."
    echo -e "  3. If no owner account exists yet, it prints a one-time setup password."
    echo -e "     Open that address from any device, accept the certificate, and create the owner."

    mkdir -p "$HOME/n8n_server/config" "$HOME/n8n_server/scripts"
    backup=""
    if [ -f "$env" ]; then
        backup="$env.pre-lan-https.$(date +%Y%m%d-%H%M%S)"
        cp -p "$env" "$backup" 2>/dev/null || backup=""
    fi

    token=$(_n8n_token "$env") || {
        error_msg "Could not read or generate N8N_RUNNERS_AUTH_TOKEN"
        return 1
    }

    _n8n_ensure_cert "$ip" || { error_msg "Could not generate the TLS certificate"; return 1; }

    pm2 delete n8n-proxy >/dev/null 2>&1 || true
    pm2 delete n8n >/dev/null 2>&1 || true

    if ! _n8n_write_env "$ip" "$token"; then
        error_msg "Could not write n8n.env"
        _n8n_rollback "$backup"
        return 1
    fi
    _n8n_write_monitor

    if ! _n8n_pm2_start; then
        _n8n_rollback "$backup"
        return 1
    fi
    if ! _n8n_wait_settings; then
        error_msg "n8n did not finish starting on 127.0.0.1:5678"
        _n8n_rollback "$backup"
        return 1
    fi

    if _n8n_owner_exists; then
        _n8n_nginx_conf "$ip" 0
        if ! _n8n_pm2_start_proxy \
           || ! _n8n_wait_http "https://127.0.0.1:8443/rest/settings" 200; then
            error_msg "The TLS proxy did not answer on 8443"
            _n8n_rollback "$backup"
            return 1
        fi
        rm -f "$HOME/n8n_server/config/setup.htpasswd" \
              "$HOME/n8n_server/config/setup-password.txt"
        _n8n_access_hint "$ip"
        return 0
    fi

    # No owner yet: expose only the password-gated setup page.
    pass=$(_n8n_setup_password) || {
        error_msg "Could not generate the setup password"
        _n8n_rollback "$backup"
        return 1
    }
    _n8n_nginx_conf "$ip" 1
    if ! _n8n_pm2_start_proxy \
       || ! _n8n_wait_http "https://127.0.0.1:8443/rest/settings" 401; then
        error_msg "The setup proxy did not answer on 8443"
        _n8n_rollback "$backup"
        return 1
    fi

    echo -e "\n${GREEN}n8n setup is ready from any device on the same Wi-Fi:${NC} https://$ip:8443"
    echo -e "${YELLOW}Setup password:${NC} $pass"
    echo -e "Accept the self-signed certificate once, then create the owner account."

    if [ "$wait_owner" -eq 1 ]; then
        status_msg "Waiting for the owner account (create it at https://$ip:8443)"
        if _n8n_wait_for_owner; then
            _n8n_nginx_conf "$ip" 0
            if ! _n8n_pm2_start_proxy \
               || ! _n8n_wait_http "https://127.0.0.1:8443/rest/settings" 200; then
                warn_msg "Owner created, but the proxy did not reload cleanly"
                return 1
            fi
            rm -f "$HOME/n8n_server/config/setup.htpasswd" \
                  "$HOME/n8n_server/config/setup-password.txt"
            success_msg "Owner created — setup password removed"
            _n8n_access_hint "$ip"
            return 0
        fi
        warn_msg "Owner not created yet — the setup password gate remains active"
        _n8n_access_hint "$ip"
        return 1
    fi

    _n8n_access_hint "$ip"
    return 0
}

# _n8n_access_hint -- tell the user where the editor actually is.
_n8n_access_hint() {
    local ip="${1:-$(_n8n_lan_ip)}"
    echo -e "\n${YELLOW}  OPEN THE n8n EDITOR:${NC}"
    if [ -n "$ip" ]; then
        echo -e "  - same Wi-Fi:     ${BLUE}https://$ip:8443${NC}"
        echo -e "  Open this from any device on the same Wi-Fi (laptop, tablet, phone)."
        if [ -f "$HOME/n8n_server/config/setup-password.txt" ]; then
            echo -e "  First visit: accept the certificate, enter the setup password below,"
            echo -e "  then create the owner account. The password is removed automatically."
        else
            echo -e "  First visit: accept the certificate warning, then log in with the owner account."
        fi
        echo -e "  Remove the warning by installing ${BLUE}$HOME/n8n_server/certs/ca.crt${NC} on the client."
        echo -e "  If the phone's Wi-Fi address changes, re-run WORKFLOWS -> n8n -> Repair."
    else
        echo -e "  No Wi-Fi IP detected. n8n is loopback-only (127.0.0.1:5678)."
    fi
    if [ -f "$HOME/n8n_server/config/setup-password.txt" ]; then
        echo -e "  ${YELLOW}Setup password:${NC} $(cat "$HOME/n8n_server/config/setup-password.txt")"
    fi
    echo -e "  The GCP bridge still tunnels 5678; put TLS and auth on the VM side."
}

# --- 7. N8N INSTALLATION ---

install_n8n() {
    local mode="full"
    if is_installed "n8n"; then
        local choice
        choice=$(show_whi_menu "n8n is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"   "[R]  Repair Config/Watchdog (Fast)" \
            "UPDATE"   "[U]  Update to Latest (Full re-install)" \
            ""         "" \
            "BACK"     "<--  BACK TO WORKFLOWS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="full" ;;
            BACK|*) return 0 ;;
        esac
    else
        confirm_action "Install n8n Server" || return 0
    fi

    begin_install
    echo -e "\n${BLUE} $([[ "$mode" == "repair" ]] && echo "Repairing" || echo "Setting up") n8n Android Infrastructure...${NC}"
    prepare_for_install "n8n" "openclaw"

    if [[ "$mode" == "full" ]]; then
        smart_pkg_install nodejs-lts python autossh tmux cronie nginx openssl-tool

    ensure_nodejs_links
    fi

    PKG_MANAGER=$(select_package_manager "n8n")
    [[ "$PKG_MANAGER" == "back" ]] && return 0

    if [[ "$mode" == "full" ]]; then
        local n8n_root=""
        if [ "$PKG_MANAGER" == "pnpm" ]; then
            n8n_root="$(pnpm_root_g)/n8n"
        else
            n8n_root="$(npm root -g 2>/dev/null)/n8n"
        fi
        
        echo -e "${YELLOW}Replacing the n8n installation:${NC}"
        echo -e "  - the installed package is deleted first, then downloaded again"
        echo -e "  - your workflows, credentials and settings in ~/.n8n are NOT touched"
        status_msg "Preparing clean slate"
        rm -rf "$n8n_root"
        success_msg

        if [ "$PKG_MANAGER" == "npm" ]; then
            execute "npm install -g n8n@latest" "Installing n8n globally via npm" || {
                error_msg "n8n was NOT installed — the download failed (see above)."
                echo -e "   Your workflows and credentials in ${BLUE}~/.n8n${NC} are untouched. Re-run the install."
                wait_to_continue
                return 1
            }
        else
            execute "pnpm_g add -g n8n@latest --force --ignore-scripts" "Installing n8n globally via pnpm" || {
                error_msg "n8n was NOT installed — the pnpm step failed (see above)."
                echo -e "   Your workflows and credentials in ${BLUE}~/.n8n${NC} are untouched. Re-run the install."
                wait_to_continue
                return 1
            }
        fi
    fi

    # `--ignore-scripts` above means the database driver was never built (see the
    # header note). Both modes run this: a repair on a half-installed n8n is
    # exactly the case that needs it.
    n8n_ensure_native_modules || { wait_to_continue; return 1; }

    TOTAL_RAM=$(free -m | awk '/^Mem:/{print $2}')
    SAFE_LIMIT=$(get_mem_limit)
    
    echo -e "\n${YELLOW} MEMORY ALLOCATION:${NC}"
    echo -e "Detected Total RAM: ${BLUE}${TOTAL_RAM}MB${NC}"
    echo -e "Applying Safe Limit: ${GREEN}${SAFE_LIMIT}MB${NC}"
    
    status_msg "Creating directories"
    mkdir -p "$HOME/n8n_server/config" "$HOME/n8n_server/scripts" "$HOME/n8n_server/python" "$HOME/.termux/boot"
    success_msg

    if [[ "$mode" == "full" ]] || [ ! -f "$HOME/n8n_server/scripts/n8n-monitor.sh" ]; then
        status_msg "Creating monitoring script"
        cat <<'EOF' > "$HOME/n8n_server/scripts/n8n-monitor.sh"
#!/bin/bash
N8N_SESSION="n8n_server"
TUNNEL_SESSION="n8n_tunnel"
PROXY_SESSION="n8n_proxy"
ENV_FILE=~/n8n_server/config/n8n.env
NGINX_CONF=~/n8n_server/config/nginx.conf
LOG_FILE=~/n8n_monitor.log

N8N_START="set -a; source $ENV_FILE; set +a; n8n start"

if [ -f "$NGINX_CONF" ] && ! pgrep -f "nginx.*n8n_server/config/nginx.conf" >/dev/null; then
    echo "[$(date)] [PROXY] nginx not found. Restarting..." >> "$LOG_FILE"
    tmux kill-session -t "$PROXY_SESSION" 2>/dev/null
    tmux new-session -d -s "$PROXY_SESSION" "nginx -c $NGINX_CONF -g 'daemon off;'"
fi

if ! pgrep -f "n8n start" > /dev/null; then
    echo "[$(date)]  n8n not found. Restarting..." >> "$LOG_FILE"
    tmux kill-session -t "$N8N_SESSION" 2>/dev/null
    tmux new-session -d -s "$N8N_SESSION" "$N8N_START"
fi

if [ -f ~/n8n_server/config/tunnel.conf ]; then
    source ~/n8n_server/config/tunnel.conf
    if ! pgrep -f "autossh.*-R 5678:localhost:5678" > /dev/null; then
        echo "[$(date)] [TUNNEL] Tunnel not found. Re-establishing..." >> "$LOG_FILE"
        tmux kill-session -t "$TUNNEL_SESSION" 2>/dev/null
        tmux new-session -d -s "$TUNNEL_SESSION" "$TUNNEL_CMD"
    fi
fi
EOF
        chmod +x "$HOME/n8n_server/scripts/n8n-monitor.sh"
        success_msg
    fi

    status_msg "Configuring n8n LAN HTTPS"
    if ! _n8n_apply_lan_https 1; then
        error_msg "n8n LAN HTTPS setup did not complete"
        echo -e "   n8n may still be loopback-only. Check ${BLUE}$LOG_FILE${NC}, then re-run Repair."
        wait_to_continue
        return 1
    fi
    success_msg

    # Two independent proofs, because either one alone has lied on this device:
    # `command -v n8n` passes while the package is deleted (the pnpm shim
    # survives), and `n8n --version` passes while the database driver is missing
    # (the launcher exits before it opens the DB — the v1.17.10 state on 8x).
    if health_check "n8n" "n8n --version" && n8n_module_loads sqlite3 \
       && [ "$(_n8n_http_code "https://127.0.0.1:8443/rest/settings")" = "200" ]; then
        echo -e "\n${GREEN} n8n successfully $([[ "$mode" == "repair" ]] && echo "repaired" || echo "installed")!${NC}"
    else
        error_msg "n8n did not run after installing — the package is incomplete."
        echo -e "   Re-run this option, or check ${BLUE}$LOG_FILE${NC} for the failing step."
        wait_to_continue
        return 1
    fi
    echo -e "\n${YELLOW}  NEXT STEPS:${NC}"
    echo -e "1. n8n is running in PM2 as ${BLUE}n8n${NC} and ${BLUE}n8n-proxy${NC}; pm2 save is already done."
    echo -e "2. Open the HTTPS URL above from any device on the same Wi-Fi."
    echo -e "   Accept the self-signed certificate once, or install ca.crt to remove the warning."
    wait_to_continue
}

# --- 7.1. GCP BRIDGE SETUP ---
