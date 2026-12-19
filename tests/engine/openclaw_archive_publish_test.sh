#!/usr/bin/env bash
# shellcheck disable=SC2329  # the stubs are called indirectly by the patch helpers
# tests/engine/openclaw_archive_publish_test.sh -- the Android copy fallback for
# OpenClaw's transcript archive publish.
#
# OpenClaw 2026.9.x publishes a deleted session's transcript with fs.linkSync(),
# which Android rejects with EACCES; the host only tolerates EEXIST, so session
# deletion and inbound dispatch wedge on "transcript archive file export(s)
# remain pending in SQLite". The patch keeps the hardlink attempt and adds an
# exclusive copy fallback for the errors a filesystem without hardlink support
# returns.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: OpenClaw transcript archive publish copy fallback"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

# UI stubs so the patch functions can report without a terminal.
status_msg() { :; }
success_msg() { :; }
warn_msg() { :; }
BLUE=""
NC=""
REPORT_URL=""

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/patches/common.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/patches/openclaw.sh"

mk_chunk() {  # mk_chunk <root>
    mkdir -p "$1/dist"
    cat >"$1/dist/session-accessor.sqlite-lifecycle-state-TEST.mjs" <<'EOF'
import fs from "node:fs";
function publishEncodedSessionTranscriptArchive(params) {
	const tempPath = `${params.archiveName}.tmp`;
	try {
		fs.linkSync(tempPath, archivePath);
	} catch (error) {
		if (error.code !== "EEXIST") throw error;
	} finally {
		fs.rmSync(tempPath, { force: true });
	}
}
EOF
}

# ---- the unpatched block gains the copy fallback --------------------------------
OPENCLAW_ROOT="$TMP/a"
mk_chunk "$OPENCLAW_ROOT"
PATCH_STALE=()
patch_openclaw_archive_publish ""
t_eq 0 "$?" "the patch succeeds on a chunk carrying the publication block"
t_eq "" "${PATCH_STALE[*]:-}" "no patch is reported stale"
chunk="$OPENCLAW_ROOT/dist/session-accessor.sqlite-lifecycle-state-TEST.mjs"
t_contains "$(cat "$chunk")" "droid-ai-toolkit: archive publish copy fallback" "the marker is written"
t_contains "$(cat "$chunk")" "fs.constants.COPYFILE_EXCL" "the copy fallback is exclusive (no clobber)"
t_contains "$(cat "$chunk")" "fs.linkSync(tempPath, archivePath);" "the hardlink attempt is kept for healthy filesystems"
t_eq "1" "$(grep -c 'droid-ai-toolkit: archive publish copy fallback' "$chunk")" "the replacement is written once"
if [ -f "${chunk}.bak-archive-publish" ]; then
    t_eq 0 0 "a backup is left beside the chunk"
else
    t_eq 0 1 "a backup is left beside the chunk"
fi
if command -v node >/dev/null 2>&1; then
    if node --check "$chunk" >/dev/null 2>&1; then
        t_eq 0 0 "the patched chunk is still valid JS"
    else
        t_eq 0 1 "the patched chunk is still valid JS"
    fi
fi

# ---- a second run is a no-op ----------------------------------------------------
cp "$chunk" "$TMP/after-first"
PATCH_STALE=()
patch_openclaw_archive_publish ""
t_eq 0 "$?" "a second run succeeds"
if cmp -s "$chunk" "$TMP/after-first"; then
    t_eq 0 0 "re-running the patch changes nothing"
else
    t_eq 0 1 "re-running the patch changes nothing"
fi
t_eq "" "${PATCH_STALE[*]:-}" "an already-patched tree is not reported stale"

# ---- when upstream moves the block, say so loudly -------------------------------
OPENCLAW_ROOT="$TMP/b"
mkdir -p "$OPENCLAW_ROOT/dist"
printf 'export const x = 1;\n' >"$OPENCLAW_ROOT/dist/unrelated.mjs"
PATCH_STALE=()
patch_openclaw_archive_publish ""
t_eq "patch_openclaw_archive_publish" "${PATCH_STALE[*]:-}" "a missing publication block is reported stale"

t_exit
