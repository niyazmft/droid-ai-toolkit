#!/bin/bash
# lib/core/compat.sh -- tested-version reporting and the toolkit config file.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# compat_tested <key> -- tested upstream version for a tool key, or "unknown"
compat_tested() {
    case "$1" in
        openclaw)  echo "$TESTED_OPENCLAW" ;;
        hermes)    echo "$TESTED_HERMES" ;;
        gemini)    echo "$TESTED_GEMINI" ;;
        pi)        echo "$TESTED_PI" ;;
        ollama)    echo "$TESTED_OLLAMA" ;;
        n8n)       echo "$TESTED_N8N" ;;
        paperclip) echo "$TESTED_PAPERCLIP" ;;
        nanobot)   echo "$TESTED_NANOBOT" ;;
        *)         echo "unknown" ;;
    esac
}

# _first_semver <text> -- first x.y.z found in a version banner
_first_semver() {
    printf '%s' "$1" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

# compat_installed <key> -- installed version, or "" when absent/unreadable
compat_installed() {
    local out=""
    case "$1" in
        openclaw) out=$(command -v openclaw >/dev/null 2>&1 && openclaw --version 2>/dev/null) ;;
        gemini)   out=$(command -v gemini   >/dev/null 2>&1 && gemini   --version 2>/dev/null) ;;
        pi)       out=$(command -v pi       >/dev/null 2>&1 && pi       --version 2>/dev/null) ;;
        n8n)      out=$(command -v n8n      >/dev/null 2>&1 && n8n      --version 2>/dev/null) ;;
        ollama)   out=$(command -v ollama   >/dev/null 2>&1 && ollama   --version 2>/dev/null) ;;
        nanobot)  out=$(command -v nanobot  >/dev/null 2>&1 && nanobot  --version 2>/dev/null) ;;
        hermes)   [ -x "$TERMUX_BIN/hermes" ] && out=$("$TERMUX_BIN/hermes" --version 2>/dev/null) ;;
        *)        out="" ;;
    esac
    _first_semver "$out"
}

# device_env -- this device's environment class, for side-by-side comparison
# with the tested list. Never used in a claim; only shown to the user.
device_env() {
    local android api mem
    android=$(getprop ro.build.version.release 2>/dev/null || true)
    api=$(getprop ro.build.version.sdk 2>/dev/null || true)
    mem=$(awk '/^MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null || true)
    echo "Android ${android:-?} (API ${api:-?}) / ${mem:-?} GB RAM / ${ARCH_TYPE}"
}

# compat_line <key> -- one-line status to print under a tool menu
compat_line() {
    local tested installed
    tested=$(compat_tested "$1")
    installed=$(compat_installed "$1")
    [ "$tested" = "unknown" ] && tested="not recorded"
    if [ -n "$installed" ]; then
        echo "tested ${tested}  |  installed ${installed}"
    else
        echo "tested ${tested}  |  not installed"
    fi
}

# compat_after_install <key> -- report-back prompt when a version differs
compat_after_install() {
    local key="$1" tested installed
    tested=$(compat_tested "$key")
    installed=$(compat_installed "$key")
    [ -z "$installed" ] && return 0
    if [ "$tested" = "unknown" ]; then
        echo -e "   ${YELLOW}Not in the tested list yet.${NC} If ${key} ${installed} works, say so — that records it for everyone:"
        echo -e "   ${BLUE}${REPORT_URL}${NC}"
    elif [ "$installed" != "$tested" ]; then
        echo -e "\n   ${YELLOW}Untested version:${NC} ${key} ${installed} (tested: ${tested})"
        echo -e "   Works, or breaks? Either answer updates the list: ${BLUE}${REPORT_URL}${NC}"
    fi
}

# show_report_block [key] [result] [detail] -- paste-ready compatibility report
show_report_block() {
    local key="${1:-none}" result="${2:-unknown}" detail="${3:-}"
    local tested installed model android mem disk
    tested=$(compat_tested "$key")
    installed=$(compat_installed "$key")
    model=$(getprop ro.product.model 2>/dev/null || true)
    android=$(getprop ro.build.version.release 2>/dev/null || true)
    mem=$(awk '/^MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null || true)
    disk=$(df -h "$HOME" 2>/dev/null | awk 'NR==2{print $4}' || true)
    echo ""
    echo -e "${MAGENTA}--- copy from here into your report ---${NC}"
    echo ""
    echo "Toolkit:  v${VERSION}"
    echo "Device:   ${model:-?} / ${ARCH_TYPE} / Android ${android:-?} / ${mem:-?} GB RAM / ${disk:-?} free"
    echo "Tool:     ${key} (installed: ${installed:-none}, tested: ${tested})"
    echo "Result:   ${result}"
    [ -n "$detail" ] && echo "Detail:   ${detail}"
    echo ""
    echo "Log tail:"
    if [ -f "$LOG_FILE" ]; then tail -n 15 "$LOG_FILE"; else echo "  (no log)"; fi
    echo ""
    echo -e "${MAGENTA}--- end of report ---${NC}"
    echo ""
    echo -e "Paste it at: ${BLUE}${REPORT_URL}${NC}"
    echo -e "${YELLOW}If a newer version worked for you, report that too — it updates the tested list.${NC}"
}

# _compat_table_render -- the compatibility table as text, for whiptail_msg.
# Must NOT be printed straight to stdout: show_whi_menu clears the screen, which
# is why a raw `echo` table vanished behind the gum title box.
_compat_table_render() {
    local key tested installed
    echo -e "${BLUE}Compatibility — versions this toolkit was tested against${NC}"
    echo -e "${YELLOW}Last updated: ${COMPAT_UPDATED}${NC}"
    echo -e "${YELLOW}Verified environments: ${TESTED_ENVS//|/ ·}${NC}"
    echo -e "${BLUE}This device:         $(device_env)${NC}"
    echo ""
    printf '  %-11s %-14s %-14s\n' "TOOL" "TESTED" "INSTALLED"
    printf '  %-11s %-14s %-14s\n' "-----------" "------------" "------------"
    for key in openclaw hermes nanobot gemini pi ollama n8n paperclip; do
        tested=$(compat_tested "$key")
        installed=$(compat_installed "$key")
        [ "$tested" = "unknown" ] && tested="-"
        [ -z "$installed" ] && installed="-"
        printf '  %-11s %-14s %-14s\n' "$key" "$tested" "$installed"
    done
    echo ""
    echo -e "${YELLOW}A version different from the tested one is untested.${NC}"
    echo "Report either outcome (works or breaks) and the list gets updated for everyone."
}

# Persistence Helpers
set_config() {
    local key=$1
    local value=$2
    local varname="_CACHED_CONFIG_${key//-/_}"
    eval "$varname=\"\$value\""
    local tmp; tmp=$(mktemp)
    mkdir -p "$(dirname "$TOOLKIT_CONFIG")"
    if [ ! -f "$TOOLKIT_CONFIG" ]; then echo "{}" > "$TOOLKIT_CONFIG"; fi
    jq --arg k "$key" --arg v "$value" '.[$k] = $v' "$TOOLKIT_CONFIG" > "$tmp" && mv "$tmp" "$TOOLKIT_CONFIG"
}

get_config() {
    local key=$1
    local varname="_CACHED_CONFIG_${key//-/_}"
    local val="${!varname}"
    if [ -n "$val" ]; then
        echo "$val"
        return
    fi
    if [ -f "$TOOLKIT_CONFIG" ]; then
        val=$(jq -r --arg k "$key" '.[$k] // "null"' "$TOOLKIT_CONFIG")
    else
        val="null"
    fi
    eval "$varname=\"\$val\""
    echo "$val"
}

health_check() {
    local tool_name=$1
    local check_cmd=$2
    status_msg "Verifying ${tool_name} installation"
    if eval "$check_cmd" >/dev/null 2>&1; then
        success_msg
        echo -e "${GREEN}${tool_name} is ready.${NC}"
        return 0
    else
        error_msg "${tool_name} health check failed — it may not be in PATH"
        return 1
    fi
}
