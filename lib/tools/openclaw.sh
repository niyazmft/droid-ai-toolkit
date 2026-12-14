#!/bin/bash
# lib/tools/openclaw.sh -- OpenClaw install/repair orchestration.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

get_openclaw_root() {
    local pm=$1
    if [ "$pm" == "pnpm" ] && command -v pnpm >/dev/null 2>&1; then
        echo "$(pnpm_root_g)/openclaw"
    else
        echo "$PREFIX/lib/node_modules/openclaw"
    fi
}

# _openclaw_apply_config <config-path> -- the single Termux-safe config rewrite.
#
# Both install_openclaw() (TUI) and step_openclaw_config() (app) call this. Every
# clause below is a bug found on a device; do not "simplify" one copy and leave
# another, because that is how the two frontends drifted before.
#
# Do NOT reintroduce `.channelToken`, `.ui.showSystemPrompt` or `.disableAudio`.
# OpenClaw 2026.9.x rejects all three as unrecognized keys, which fails config
# validation and stops the gateway booting entirely (seen on device y6):
#   ui: Unrecognized key "showSystemPrompt"
#   <root>: Unrecognized keys "channelToken", "disableAudio"
# `.channelToken` was also writing a placeholder ("YOUR_BOT_TOKEN") to a key
# upstream no longer reads — the live token is channels.telegram.botToken.
_openclaw_apply_config() {
    local cfg="$1" tmp
    [ -f "$cfg" ] || return 1
    tmp=$(mktemp) || return 1
    if ! jq '
        # 2026.9.x: a failed doctor run can leave a fresh config without
        # gateway.mode, which blocks gateway start ("existing config is
        # missing gateway.mode"). Pin local (PM2-managed on this toolkit).
        .gateway.mode = (.gateway.mode // "local") |
        # A config written by an older toolkit still carries these; 2026.9.x rejects
        # them and refuses to boot, so remove them rather than only refusing to add.
        del(.channelToken, .disableAudio, .ui.showSystemPrompt) |
        del(.plugins.entries["kimi-coding"], .plugins.entries["speech-core"], .plugins.entries["image-generation-core"], .plugins.entries["video-generation-core"], .plugins.entries["media-understanding-core"]) |
        .plugins.entries.telegram = ((.plugins.entries.telegram // {}) + {"enabled": true}) |
        .plugins.entries.ollama = ((.plugins.entries.ollama // {}) + {"enabled": true}) |
        # memory-core is only a default: if the entry already exists, that
        # choice is kept (e.g. the user runs openclaw-honcho as the memory slot
        # and disabled memory-core). Note the jq `//` operator treats false as
        # empty, so this must branch on existence, not use `.enabled // true`.
        if (.plugins.entries["memory-core"] | type) == "object" then . else .plugins.entries["memory-core"] = {"enabled": true} end |
        # Default any remaining plugin off on low-RAM devices, but never
        # overwrite a choice the user already made. The previous form
        # (`.value |= . + {"enabled": false}`) rewrote every entry on every
        # update, which silently disabled the user plugins — on y6 that was
        # openclaw-honcho and zulip, and upstream does not re-enable them.
        .plugins.entries = ((.plugins.entries // {}) | with_entries(.value |= (if (type == "object" and (has("enabled") | not)) then . + {"enabled": false} else . end))) |
        del(.channels.telegram.streamMode, .channels.telegram.chunkMode, .channels.telegram.blockStreaming, .channels.telegram.draftChunk, .channels.telegram.blockStreamingCoalesce) |
        # 2026.9.x defaults channels.telegram.dmPolicy to "pairing", which silently
        # revokes command authorization (slash commands reply "No reply was
        # generated") unless the sender is in the pairing store. Explicitly pin
        # "allowlist" so allowFrom keeps governing access; user-set values win.
        .channels.telegram.dmPolicy = (.channels.telegram.dmPolicy // "allowlist") |
        del(.channels.slack.streamMode, .channels.slack.chunkMode, .channels.slack.blockStreaming, .channels.slack.blockStreamingCoalesce, .channels.slack.nativeStreaming) |
        if (.channels.telegram.streaming? | type) != "object" then del(.channels.telegram.streaming) else . end |
        if (.channels.slack.streaming? | type) != "object" then del(.channels.slack.streaming) else . end' \
        "$cfg" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$cfg"
}

install_openclaw() {
    local mode="repair"
    # Default to the tested pin, never to an unverified release. Two measured
    # reasons on the 1.8 GB class (see COMPATIBILITY.md): 2026.9.8/9.9 peak
    # ~900 MB RSS and get LMK-restarted every few minutes, while 2026.9.3 runs
    # ~470 MB and survives; and OpenClaw's schema guard refuses a downgrade
    # (9.3 supports state schema 16, 9.8+ migrate to 19) without a pre-update
    # backup. "Latest" stays available as an explicit opt-in.
    local target_version="$TESTED_OPENCLAW"

    echo -e "${YELLOW}Compatibility:${NC} $(compat_line openclaw)\n"

    if is_installed "openclaw"; then
        local choice
        choice=$(show_whi_menu "OpenClaw is already installed  |  Use ↑/↓ and Enter" \
            "REPAIR"    "[R]  Repair Patches (Fast — ~2 seconds)" \
            "UPDATE"    "[U]  Update to Tested ${TESTED_OPENCLAW} (Full re-install)" \
            "LATEST"    "[L]  Update to Latest (unverified)" \
            "VERSION"   "[V]  Install Specific Version (e.g. 2026.6.30)" \
            "ZULIP"     "[Z]  Zulip Plugin" \
            ""          "" \
            "BACK"      "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            REPAIR) mode="repair" ;;
            UPDATE) mode="full" ;;  # target_version is already the tested pin
            LATEST) mode="full"; target_version="latest"
                    warn_msg "Latest is unverified on this class — see COMPATIBILITY.md" ;;
            VERSION)
                mode="full"
                if command -v gum >/dev/null 2>&1; then
                    target_version=$(gum input --placeholder "2026.6.30" --prompt "Enter OpenClaw version: ")
                else
                    echo -ne "${BLUE}Enter OpenClaw version (e.g. 2026.6.30): ${NC}"
                    read -r target_version
                fi
                if [ -z "$target_version" ]; then
                    warn_msg "No version entered — defaulting to tested ${TESTED_OPENCLAW}"
                    target_version="$TESTED_OPENCLAW"
                fi
                ;;
            ZULIP) manage_zulip_plugin; return 0 ;;
            BACK|*) return 0 ;;
        esac
    else
        local choice
        choice=$(show_whi_menu "Install OpenClaw  |  Use ↑/↓ and Enter" \
            "INSTALL"   "[I]  Install Tested ${TESTED_OPENCLAW}" \
            "LATEST"    "[L]  Install Latest (unverified)" \
            "VERSION"   "[V]  Install Specific Version (e.g. 2026.6.30)" \
            ""          "" \
            "BACK"      "<--  BACK TO AGENTS MENU") || return 0
        case "$choice" in
            "") return 0 ;;
            INSTALL) mode="full" ;;  # target_version is already the tested pin
            LATEST) mode="full"; target_version="latest"
                    warn_msg "Latest is unverified on this class — see COMPATIBILITY.md" ;;
            VERSION)
                mode="full"
                if command -v gum >/dev/null 2>&1; then
                    target_version=$(gum input --placeholder "2026.6.30" --prompt "Enter OpenClaw version: ")
                else
                    echo -ne "${BLUE}Enter OpenClaw version (e.g. 2026.6.30): ${NC}"
                    read -r target_version
                fi
                if [ -z "$target_version" ]; then
                    warn_msg "No version entered — defaulting to tested ${TESTED_OPENCLAW}"
                    target_version="$TESTED_OPENCLAW"
                fi
                ;;
            BACK|*) return 0 ;;
        esac
    fi

    begin_install
    prepare_for_install "openclaw" "n8n"
    rm -f "$HOME/.openclaw/tmp/openclaw.lock" "$HOME/.openclaw/tmp/openclaw-*" "$PREFIX/var/run/crond.pid"
    # Locks left by a previous version live in $PREFIX/tmp/openclaw-<uid>/ and are
    # honoured by upstream even when their owner PID is long dead. Clearing them is
    # what lets the state/schema migration and the gateway boot at all.
    _openclaw_clear_stale_gateway_locks

    if [[ "$mode" == "full" ]]; then
        # Batched package installation for performance
        smart_pkg_install tur-repo build-essential libvips openssh git python pkg-config cmake tmux binutils termux-services ffmpeg golang nodejs-lts psmisc
    fi

    ensure_nodejs_links

    PKG_MANAGER=$(select_package_manager "openclaw")
    [[ "$PKG_MANAGER" == "back" ]] && return 0
    OPENCLAW_ROOT=$(get_openclaw_root "$PKG_MANAGER")

    if [[ "$mode" == "full" ]]; then
        # Both "Install" and "Update" take this path, and it replaces the installed
        # package — so a failed download would otherwise leave nothing behind. State
        # the risk, and state what is NOT touched, since that is what users actually
        # worry about.
        #
        # Keep the previous install recoverable. With pnpm, OPENCLAW_ROOT is a
        # symlink into the pnpm store, so restoring one symlink brings the old
        # version back; with npm it is a real directory, which is moved aside
        # instead of deleted. This matters because Android's low-memory killer
        # SIGKILLs pnpm mid-download on small-RAM devices, which looks like an
        # ordinary failure but leaves no working `openclaw` at all — taking the
        # gateway down with it (observed on device y6).
        local _oc_prev_link="" _oc_prev_dir=""
        if [ -L "$OPENCLAW_ROOT" ]; then
            _oc_prev_link=$(readlink "$OPENCLAW_ROOT")
        elif [ -d "$OPENCLAW_ROOT" ]; then
            _oc_prev_dir="${OPENCLAW_ROOT}.prev-$$"
        fi

        # The two-phase pnpm install rewrites the global manifest and lockfile, so
        # snapshot them too: a failed upgrade should leave no half-applied
        # dependency change behind either (learned the hard way on the y6).
        local _oc_prev_manifest="" _oc_prev_lock="" _oc_global_dir=""
        if [ "$PKG_MANAGER" != "npm" ]; then
            _oc_global_dir=$(pnpm_global_project_dir 2>/dev/null || true)
            if [ -n "$_oc_global_dir" ] && [ -d "$_oc_global_dir" ]; then
                _oc_prev_manifest=$(mktemp)
                _oc_prev_lock=$(mktemp)
                cp "$_oc_global_dir/package.json" "$_oc_prev_manifest" 2>/dev/null || _oc_prev_manifest=""
                cp "$_oc_global_dir/pnpm-lock.yaml" "$_oc_prev_lock" 2>/dev/null || _oc_prev_lock=""
            fi
        fi

        echo -e "${YELLOW}Replacing the OpenClaw installation:${NC}"
        echo -e "  - the installed package is deleted first, then downloaded again"
        echo -e "  - if that download is killed or fails, the previous version is restored"
        echo -e "  - your settings, sessions and memories in ~/.openclaw are NOT touched"
        status_msg "Preparing clean slate"
        if [ -n "$_oc_prev_dir" ]; then
            mv "$OPENCLAW_ROOT" "$_oc_prev_dir" 2>/dev/null || rm -rf "$OPENCLAW_ROOT"
        else
            rm -rf "$OPENCLAW_ROOT"
        fi
        success_msg

        local _oc_installed=0
        if [ "$PKG_MANAGER" == "npm" ]; then
            execute "npm install -g openclaw@${target_version}" "Installing OpenClaw ${target_version} via npm" && _oc_installed=1
        else
            # Two-phase install instead of `pnpm add -g`: on a low-RAM device the
            # combined resolve+fetch+link peak is what Android kills. See
            # pnpm_install_frozen for the measurements.
            echo -e "   Keep ${GREEN}Termux in the foreground${NC} until this finishes — Android kills"
            echo -e "   background downloads on low-RAM devices."
            pnpm_install_frozen "openclaw" "${target_version}" && _oc_installed=1
        fi

        # A low-memory kill surfaces as a plain non-zero exit, so the only
        # trustworthy test is whether the CLI actually runs afterwards. Checking
        # `command -v openclaw` alone is not enough: the launcher shim survives even
        # when the package behind it does not (that was exactly the y6 failure).
        if [ "$_oc_installed" -eq 0 ] || ! openclaw --version >/dev/null 2>&1; then
            warn_msg "The upgrade did not complete (Android killed the install — the usual cause on low-RAM devices)"
            echo -e "   Restoring the previous version and its dependency files so the device keeps working."
            if [ -n "$_oc_global_dir" ]; then
                if [ -n "$_oc_prev_manifest" ] && [ -f "$_oc_prev_manifest" ]; then
                    cp "$_oc_prev_manifest" "$_oc_global_dir/package.json" 2>/dev/null || true
                fi
                if [ -n "$_oc_prev_lock" ] && [ -f "$_oc_prev_lock" ]; then
                    cp "$_oc_prev_lock" "$_oc_global_dir/pnpm-lock.yaml" 2>/dev/null || true
                fi
            fi
            if [ -n "$_oc_prev_link" ]; then
                mkdir -p "$(dirname "$OPENCLAW_ROOT")"
                ln -sfn "$_oc_prev_link" "$OPENCLAW_ROOT"
            elif [ -n "$_oc_prev_dir" ] && [ -d "$_oc_prev_dir" ]; then
                rm -rf "$OPENCLAW_ROOT"
                mv "$_oc_prev_dir" "$OPENCLAW_ROOT"
            fi
            if openclaw --version >/dev/null 2>&1; then
                success_msg "Rolled back to $(openclaw --version 2>/dev/null | head -1) — nothing changed."
                echo -e "   Nothing on this device was modified. Retry when more memory is free."
                echo -e "   If it keeps dying, update the capability packages first: see"
                echo -e "   ${BLUE}COMPATIBILITY.md${NC} (this device's class may not be able to install the newer tree)."
            else
                error_msg "Rollback failed — this device is left without a working OpenClaw."
                if [ -n "$_oc_prev_link" ]; then
                    echo -e "   Restore it by hand: ${BLUE}ln -sfn '$_oc_prev_link' '$OPENCLAW_ROOT'${NC}"
                fi
                if [ -n "$_oc_prev_dir" ]; then
                    echo -e "   The previous install was kept at: ${BLUE}$_oc_prev_dir${NC}"
                fi
            fi
            show_report_block openclaw "install failed" "pnpm/npm install did not produce a working CLI (rollback state above)"
            return 1
        fi

        # Install verified — drop the moved-aside copy.
        if [ -n "$_oc_prev_dir" ]; then
            rm -rf "$_oc_prev_dir" 2>/dev/null || true
        fi
    fi

    status_msg "Applying Android patches"
    apply_patches "" openclaw
    success_msg

    # Multi-stage legacy-state migration (2026.9.x gates the gateway on it;
    # 'doctor --fix' cannot run on Android). Runs only when legacy files exist.
    migrate_openclaw_legacy_state

    if [[ "$mode" == "full" ]]; then
        # Configure for Termux
        CONFIG_PATH="$HOME/.openclaw/openclaw.json"
        if [ -f "$CONFIG_PATH" ]; then
            status_msg "Configuring Termux-specific settings"
            # The rewrite lives in _openclaw_apply_config, so the app path
            # (step_openclaw_config) applies exactly the same rules.
            _openclaw_apply_config "$CONFIG_PATH" \
                || warn_msg "Could not rewrite $CONFIG_PATH — leaving it untouched"
                        # Android: doctor's service-ownership step requires a service
                        # manager; the external-supervisor env vars skip it by upstream
                        # design (gateway is already stopped here — prepare_for_install
                        # killed PM2 apps). Verified on 2026.9.1 / device y6.
                        yes "" | OPENCLAW_SERVICE_REPAIR_POLICY=external OPENCLAW_SUPERVISOR_MODE=external openclaw doctor --fix >> "$LOG_FILE" 2>&1 || true
            success_msg
        fi
        apply_patches "silent" openclaw
    fi
    
    echo -e "\n${GREEN}OpenClaw successfully $([[ "$mode" == "repair" ]] && echo "repaired" || echo "installed") and patched!${NC}"
    health_check "OpenClaw" "openclaw --version" || true
    compat_after_install openclaw
    echo -e "\n${YELLOW}NEXT STEPS:${NC}"
    echo -e "1. Run ${GREEN}openclaw onboard${NC} to configure your API keys."
    echo -e "2. Select ${BLUE}SERVICES${NC} -> ${BLUE}PM2${NC} (Recommended) or ${BLUE}Native Services${NC} to configure background services."
    echo -e "\n${RED}DO NOT USE 'openclaw update'${NC}"
    echo -e "   This will break patches. Select ${BLUE}AGENTS${NC} -> ${BLUE}OpenClaw${NC} from the main menu to update."
    echo -e "\n${RED}DO NOT USE 'openclaw doctor --fix'${NC}"
    echo -e "   It cannot take gateway ownership on Android (there is no systemd), so it fails"
    echo -e "   and can hang. Use ${BLUE}AGENTS${NC} -> ${BLUE}OpenClaw${NC} -> ${BLUE}[R] Repair${NC} for state migrations instead."
    echo -e "   These subcommands DO work here (handled before the broken step):"
    echo -e "   ${GREEN}openclaw doctor --session-sqlite import${NC}  /  ${GREEN}openclaw doctor --state-sqlite${NC}"
    wait_to_continue
}
