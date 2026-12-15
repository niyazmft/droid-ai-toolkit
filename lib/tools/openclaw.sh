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
            "REPAIR"    "[R]  Repair Patches (re-apply, migrate, restart gateway)" \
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

    # The specs never run `pm2 kill`, so this no longer stops Hermes and n8n. They
    # also make the gateway restart explicit (repair included).
    if [ "$mode" = "repair" ]; then
        tui_run_action openclaw.repair --fresh
    elif [ "$target_version" = "$TESTED_OPENCLAW" ]; then
        tui_run_action openclaw.install --fresh
    else
        tui_run_action openclaw.install --fresh --arg "version=$target_version"
    fi
    wait_to_continue
}
