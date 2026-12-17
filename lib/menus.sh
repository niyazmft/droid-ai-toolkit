#!/bin/bash
# lib/menus.sh -- the interactive menu screens.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# menu_compat -- tested versions, and the report path
menu_compat() {
    local choice menu_exit
    while true; do
        whiptail_msg "$(_compat_table_render)" auto

        menu_exit=0
        choice=$(show_whi_menu "Compatibility  |  Use ↑/↓ and Enter" \
            "REPORT" "Report a result — print a paste-ready report" \
            "BACK"   "<--  BACK TO MAIN MENU") || menu_exit=$?
        [ $menu_exit -ne 0 ] && return
        case "$choice" in
            REPORT) show_report_block "none" "problem" "symptom / which tool"; wait_to_continue ;;
            BACK|*) return ;;
        esac
    done
}

menu_agents() {
    local oc_bull="[ ]" hb_bull="[ ]" nb_bull="[ ]" rs_bull="[ ]"
    is_installed "openclaw" && oc_bull="[*]"
    (type -P hermes >/dev/null 2>&1 || [ -f "$HOME/.hermes/bin/hermes" ]) && hb_bull="[*]"
    command -v nanobot >/dev/null 2>&1 && nb_bull="[*]"
    [ -n "$(find "$HOME" -maxdepth 1 -type d -name '.hermes.bak.*' -print -quit 2>/dev/null)" ] && rs_bull="[R]"
    while true; do
        local choice menu_exit=0
        choice=$(show_whi_menu "AI Agents & LLMs  |  Use ↑/↓ to navigate, Enter to select" \
            "OPENCLAW"   "$oc_bull  OpenClaw   — Multi-Channel Agent Gateway" \
            "HERMES"     "$hb_bull  Hermes     — Autonomous Agent (Nous Research)" \
            "NANOBOT"    "$nb_bull  Nanobot    — Lightweight Python Agent (HKUDS)" \
            ""           "" \
            "RESTORE"    "$rs_bull  Restore    — Restore Hermes from Backup" \
            ""           "" \
            "BACK"       "<--  BACK TO MAIN MENU") || menu_exit=$?
        [ $menu_exit -ne 0 ] && return
        case "$choice" in
            "") continue ;;
            OPENCLAW) install_openclaw ;;
            HERMES)   install_hermes ;;
            NANOBOT)  install_nanobot ;;
            RESTORE)  restore_hermes_backup ;;
            BACK|*)    return ;;
        esac
    done
}

menu_workflows() {
    local n8_bull="[ ]" pc_bull="[ ]"
    is_installed "n8n" && n8_bull="[*]"
    [ -f "$HOME/paperclip/server/dist/index.js" ] && pc_bull="[*]"
    while true; do
        local choice
        choice=$(show_whi_menu "Workflows & Automation  |  Use ↑/↓ to navigate, Enter to select" \
            "N8N"       "$n8_bull  n8n         — Automation Server (LAN HTTPS 8443)" \
            "PAPERCLIP" "$pc_bull  Paperclip v0.3.1 — Multi-Agent Company ([!] 2GB+ RAM)" \
            ""          "" \
            "BACK"      "<--  BACK TO MAIN MENU") || :
        case "$choice" in
            "") continue ;;
            N8N)       install_n8n ;;
            PAPERCLIP) install_paperclip ;;
            BACK|*)    return ;;
        esac
    done
}

menu_utilities() {
    local gm_bull="[ ]" pi_bull="[ ]" ol_bull="[ ]"
    is_installed "gemini-cli" && gm_bull="[*]"
    (is_installed "@earendil-works/pi-coding-agent" || is_installed "@mariozechner/pi-coding-agent") && pi_bull="[*]"
    command -v ollama >/dev/null 2>&1 && ol_bull="[*]"
    while true; do
        local choice
        choice=$(show_whi_menu "Developer Utilities  |  Use ↑/↓ to navigate, Enter to select" \
            "GEMINI"   "$gm_bull  Gemini CLI — Google AI Developer Tool" \
            "PI"       "$pi_bull  Pi         — Minimalist Coding Agent (M. Zechner)" \
            "OLLAMA"   "$ol_bull  Ollama     — Local LLM Runner (ARM)" \
            "GCP"      "[i]  GCP Bridge — SSH Tunnel for n8n" \
            ""         "" \
            "BACK"     "<--  BACK TO MAIN MENU") || return
        case "$choice" in
            "") continue ;;
            GEMINI)   install_gemini_cli ;;
            PI)       install_pi ;;
            OLLAMA)   install_ollama ;;
            GCP)      setup_n8n_gcp ;;
            BACK|*)  return ;;
        esac
    done
}

menu_services() {
    local pm2_bull="[ ]" sv_bull="[ ]"
    [ -n "$_HAS_PM2" ] && pm2_bull="[*]"
    [ -d "$SERVICE_DIR" ] || [ -d "$N8N_SERVICE_DIR" ] && sv_bull="[*]"
    while true; do
        local choice
        choice=$(show_whi_menu "System & Background Services  |  Use ↑/↓ to navigate, Enter to select" \
            "PM2"    "$pm2_bull  PM2         — Process Manager (Recommended)" \
            "NATIVE" "$sv_bull  Native      — Termux Services (sv)" \
            ""       "" \
            "BACK"   "<--  BACK TO MAIN MENU") || return
        case "$choice" in
            "") continue ;;
            PM2)    manage_pm2 ;;
            NATIVE) manage_service ;;
            BACK|*) return ;;
        esac
    done
}

menu_uninstall() {
    while true; do
        local choice
        choice=$(show_whi_menu "Uninstall Software  |  Use ↑/↓ to navigate, Enter to select" \
            "OPENCLAW"   "[-]  OpenClaw   — Remove AI Gateway" \
            "N8N"        "[-]  n8n        — Remove Automation Server" \
            "GEMINI"     "[-]  Gemini CLI — Remove Google AI Tool" \
            "HERMES"     "[-]  Hermes     — Remove Coding Agent" \
            "OLLAMA"     "[-]  Ollama     — Remove Local LLM Runner" \
            "PI"         "[-]  Pi         — Remove Coding Agent" \
            "PAPERCLIP"  "[-]  Paperclip  — Remove Workflow Server" \
            "NANOBOT"    "[-]  Nanobot    — Remove Python AI Agent" \
            ""           "" \
            "WIPE"       "[!]  WIPE ALL   — Reset Software Stack" \
            ""           "" \
            "BACK"       "<--  BACK TO MAIN MENU") || return
        case "$choice" in
            "") continue ;;
            OPENCLAW)
                confirm_destructive "This will remove the OpenClaw global package and background services." && { uninstall_openclaw; whiptail_msg "OpenClaw removed."; } ;;
            N8N)
                confirm_destructive "This will remove n8n, its TLS proxy and its data." && { tui_run_action n8n.uninstall --yes && whiptail_msg "n8n removed."; } ;;
            GEMINI)
                confirm_destructive "This will remove the Gemini CLI global package." && { tui_run_action gemini.uninstall --yes && whiptail_msg "Gemini CLI removed."; } ;;
            HERMES)
                confirm_destructive "This will remove the Hermes agent installation." && { tui_run_action hermes.uninstall --yes && whiptail_msg "Hermes removed."; } ;;
            OLLAMA)
                confirm_destructive "This will remove the Ollama package. Downloaded models in ~/.ollama are preserved." && { tui_run_action ollama.uninstall --yes && whiptail_msg "Ollama package removed (models preserved)."; } ;;
            PI)
                confirm_destructive "This will remove the Pi Coding Agent and its ~/.pi config." && { tui_run_action pi.uninstall --yes && whiptail_msg "Pi removed."; } ;;
            PAPERCLIP)
                confirm_destructive "Paperclip soft-uninstall preserves source code and database. For deep uninstall (wipe everything), use UNINSTALL -> Wipe Software Stack." && { tui_run_action paperclip.uninstall --yes && whiptail_msg "Paperclip stopped (soft)."; } ;;
            NANOBOT)
                confirm_destructive "This will remove Nanobot AI and its ~/.nanobot data." && { tui_run_action nanobot.uninstall --yes && whiptail_msg "Nanobot AI removed."; } ;;
            WIPE)
                confirm_destructive "This will WIPE ALL applications and data. Core system packages are NOT removed." && { full_cleanup; whiptail_msg "All toolkit software removed."; } ;;
            BACK|*) return ;;
        esac
    done
}

menu_help() {
    whiptail_msg "${BLUE}Droid AI Toolkit v${VERSION}${NC}

${GREEN}AGENTS${NC}     — AI gateways and coding agents
  OpenClaw    Multi-channel AI gateway (Telegram, Slack, Discord)
  Hermes      Autonomous agent by Nous Research
  Nanobot     Lightweight Python agent with Claude

${GREEN}WORKFLOWS${NC}  — Automation servers
  n8n         Professional workflow automation — editor on https://<phone-ip>:8443
  Paperclip   Multi-agent virtual company (v0.3.1, free, EXPERIMENTAL)

${GREEN}UTILITIES${NC}  — Developer tools
  Gemini CLI  Google's command-line AI assistant
  Pi          Minimalist coding agent by M. Zechner
  Ollama      Local LLM runner for ARM devices
  GCP Bridge  SSH tunnel to expose n8n publicly

${GREEN}COMPAT${NC}    — Version compatibility
  Tested      Which upstream versions this toolkit was verified against,
              and a paste-ready report if your version differs

${GREEN}SERVICES${NC}   — Background process management
  PM2         Recommended process manager
  Native      Termux native services (sv)

${YELLOW}TIP:${NC} Use [R] Repair to fix patches without re-downloading.
Use [U] Update to get the latest version + re-apply patches.
Never run native update commands (e.g. openclaw update)."
}
