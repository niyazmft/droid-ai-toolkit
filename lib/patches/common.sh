#!/bin/bash
# lib/patches/common.sh -- patch helpers shared by every tool.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# patch_find_first <dir> <maxdepth> <glob>... -- first matching file, or empty.
# Several globs are tried in order, so a chunk upstream renamed from .js to
# .mjs is still found.
patch_find_first() {
    local dir="$1" depth="$2" glob found
    shift 2
    [ -d "$dir" ] || return 1
    for glob in "$@"; do
        found=$(find "$dir" -maxdepth "$depth" -name "$glob" -print -quit 2>/dev/null)
        if [ -n "$found" ]; then
            printf '%s\n' "$found"
            return 0
        fi
    done
    return 1
}

# patch_missing <patch-name> <what-it-looked-for> -- record and report loudly.
# Deliberately noisy: a silently skipped patch is indistinguishable from a
# working one until the device misbehaves days later.
patch_missing() {
    PATCH_STALE+=("$1")
    warn_msg "$1: target not found — $2"
    echo -e "   Upstream moved or renamed what this patch edits, so its Android fix is"
    echo -e "   NOT active here. This is a gap in the toolkit for this release, not"
    echo -e "   something that can be fixed on the device — see the summary below."
}

# Where the birthtime emulation lives once installed. Kept in the OpenClaw state
# dir so an uninstall that removes that dir takes it too.
OC_BTIME_SHIM="$HOME/.openclaw/btime-shim.cjs"

# Thin coordinator: invokes all patch modules.
# apply_patches [silent] [scope]
#
# scope limits a repair to one tool's own files. Without it, repairing OpenClaw
# also rewrote Gemini's projectRegistry.js and Paperclip's sources, and repairing
# Paperclip rewrote OpenClaw's — a repair could touch a tool the user was not
# repairing. Defaults to "all" for an explicit re-apply-everything.
#   all (default) | openclaw | gemini | paperclip
apply_patches() {
    local silent=$1
    local scope="${2:-all}"
    PATCH_STALE=()

    # PM2's pidusage fix lives in pm2's own files, so it is shared machinery
    # rather than a tool's code: apply it for every scope.
    patch_pm2_pidusage "$silent"

    case "$scope" in
        gemini)
            patch_gemini_cli "$silent"
            ;;
        paperclip)
            patch_paperclip "$silent"
            ;;
        openclaw)
            patch_openclaw_btime_shim "$silent"
            patch_koffi "$silent"
            patch_openclaw_tmp "$silent"
            patch_openclaw_registerhooks "$silent"
            patch_openclaw_links "$silent"
            patch_openclaw_sqlite_archive "$silent"
            patch_openclaw_archive_publish "$silent"
            patch_openclaw_artifact_identity "$silent"
            patch_openclaw_pid_platform "$silent"
            patch_openclaw_workspace_bootstrap "$silent"
            patch_openclaw_sqlite_identity "$silent"
            ;;
        all|*)
            patch_openclaw_btime_shim "$silent"
            patch_koffi "$silent"
            patch_gemini_cli "$silent"
            patch_paperclip "$silent"
            patch_openclaw_tmp "$silent"
            patch_openclaw_registerhooks "$silent"
            patch_openclaw_links "$silent"
            patch_openclaw_sqlite_archive "$silent"
            patch_openclaw_archive_publish "$silent"
            patch_openclaw_artifact_identity "$silent"
            patch_openclaw_pid_platform "$silent"
            patch_openclaw_workspace_bootstrap "$silent"
            patch_openclaw_sqlite_identity "$silent"
            ;;
    esac

    # Patches that found nothing to edit are the single most misleading failure
    # mode in this script: the repair reports success while an Android fix is
    # simply absent. Always name them, even in silent mode — and say what the
    # user can actually do, because "the toolkit needs updating" is not an action
    # a user can take.
    if [ "${#PATCH_STALE[@]}" -gt 0 ]; then
        echo ""
        warn_msg "${#PATCH_STALE[@]} Android patch(es) did NOT apply: ${PATCH_STALE[*]}"
        echo -e "   Those fixes are inactive on this OpenClaw version. Everything else keeps"
        echo -e "   working, and this is a toolkit-side gap — there is nothing to change here."
        echo -e "   Reporting it is what gets the patch updated for this release:"
        echo -e "   ${BLUE}${REPORT_URL}${NC}"
        echo -e "   Known issues, and the commands that still work: ${BLUE}COMPATIBILITY.md${NC}."
    fi
}

# --- 5. PI CODING AGENT INSTALLATION ---
