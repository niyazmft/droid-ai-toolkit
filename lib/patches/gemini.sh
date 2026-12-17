#!/bin/bash
# lib/patches/gemini.sh -- the Android rename patch for Gemini CLI.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

patch_gemini_cli() {
    local silent=$1
    local _gemini_paths; _gemini_paths="$(get_global_node_path)"
    [ -n "$_gemini_paths" ] || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching Gemini CLI for Android"
    fi

    # This is Gemini's OWN fix, not OpenClaw's: Android returns ENOENT for
    # rename() across mount points, so the registry write becomes copy+unlink.
    # Only projectRegistry.js inside the Gemini package is touched.
    local _gp _file found=0 patched=0 already=0
    IFS=':' read -ra _gpaths <<< "$_gemini_paths"
    for _gp in "${_gpaths[@]}"; do
        [ -d "$_gp" ] || continue
        while IFS= read -r _file; do
            [ -f "$_file" ] || continue
            if grep -q 'droid-ai-toolkit: gemini rename' "$_file" 2>/dev/null; then
                already=$((already + 1))
                continue
            fi
            grep -q 'fs\.promises\.rename(' "$_file" 2>/dev/null || continue
            found=$((found + 1))
            cp "$_file" "${_file}.bak" 2>/dev/null || true
            if sed -i 's|await fs\.promises\.rename(\([^,]*\), \([^)]*\))|await fs.promises.copyFile(\1, \2); await fs.promises.unlink(\1); /* droid-ai-toolkit: gemini rename */|g' "$_file" 2>/dev/null \
                && grep -q 'droid-ai-toolkit: gemini rename' "$_file" 2>/dev/null; then
                patched=$((patched + 1))
            else
                cp "${_file}.bak" "$_file" 2>/dev/null || true
            fi
        done < <(find -L "$_gp" -maxdepth 6 -type f -name 'projectRegistry.js' 2>/dev/null)
    done

    # Verify by effect, exactly like the OpenClaw patches: the previous code ran
    # `sed ... || true` and then reported success unconditionally, so a Gemini
    # layout or formatting change would silently leave ENOENT in place.
    if [ "$patched" -eq 0 ] && [ "$already" -eq 0 ]; then
        patch_missing "patch_gemini_cli" "projectRegistry.js with an 'await fs.promises.rename(...)' call under the global node paths ($found candidate file(s))"
    elif [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            success_msg "Patched $patched file(s)"
        else
            success_msg "Already patched"
        fi
    fi
}
