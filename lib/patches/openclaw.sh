#!/bin/bash
# lib/patches/openclaw.sh -- the OpenClaw Android patch suite and legacy-state migration.
#
# Split out of install.sh; sourced by both the TUI and --api so there is one
# implementation of every tool.

# _oc_btime_shim_needed -- true (exit 0) when this platform needs the emulation.
#
# Gated on the platform, not on a timing probe, and both halves of that were
# corrections. The first version measured birthtime across a write: a real
# defect, but an unreliable *test*. This kernel stamps files on 4 ms ticks
# (measured on the y6), so a probe that writes inside the same tick reads an
# unchanged birthtime and concludes the platform is healthy. It skipped the shim
# on the very device that needs it, and intermittently at that — the right answer
# when run alone, the wrong one when called from inside the patch.
#
# The defect is a property of the platform, and Node states it directly: Termux
# runs with process.platform === "android", while Linux and macOS — where
# birthtime really is a birth time — report "linux"/"darwin".
#
# It returns 0 for "needed" so callers read naturally:
#     if ! _oc_btime_shim_needed; then <platform is fine>; fi
# The first version returned 1 for "needed" and was still called as `if ! ...`,
# which inverted the meaning and made every Android device skip the fix — while
# every unit check passed. Keep the polarity explicit.
_oc_btime_shim_needed() {
    command -v node >/dev/null 2>&1 || return 1
    node -e 'process.exit(process.platform === "android" ? 0 : 1);' 2>/dev/null
}

# _oc_node_options <heap-limit-mb> -- NODE_OPTIONS for OpenClaw processes.
# One definition so the runit script and PM2 cannot drift apart; the shim is
# appended only when it is actually installed.
_oc_node_options() {
    local opts="--dns-result-order=ipv4first --max-old-space-size=$1"
    [ -f "$OC_BTIME_SHIM" ] && opts="$opts --require $OC_BTIME_SHIM"
    printf '%s' "$opts"
}

# _oc_live_node_options <pid> <pm2-id> -- NODE_OPTIONS of the running process.
# The live environment is authoritative; PM2's stored copy is only a fallback for
# kernels that mount /proc with hidepid.
_oc_live_node_options() {
    if [ -r "/proc/$1/environ" ]; then
        tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null | sed -n 's/^NODE_OPTIONS=//p'
    else
        pm2 env "$2" 2>/dev/null | sed -n 's/^NODE_OPTIONS: *//p'
    fi
}

# _oc_verify_launch_env -- confirm the RUNNING gateway actually received the
# Android fixes that live in its environment, and say so either way.
#
# Why this exists: the birthtime shim is a --require preload, so it exists only
# if it is in NODE_OPTIONS at the instant the process starts. PM2 stores that
# environment in its dump, and the dump is what `pm2 resurrect` restores —
# including the boot script and any user guard. So an update that recreates the
# process, or a dump saved before the shim existed, leaves the gateway running
# unshimmed while the file sits on disk looking healthy. Measured on the y6:
#
#   shim present: yes
#   NODE_OPTIONS on the running gateway: ... --max-old-space-size=512   (no --require)
#
# A fix that silently unwires itself is worse than no fix, because every later
# symptom gets blamed on the thing it was meant to solve. This is the check that
# makes the state observable instead of assumed.
_oc_verify_launch_env() {
    command -v pm2 >/dev/null 2>&1 || return 0

    local pid opts
    pid=$(pm2 pid openclaw 2>/dev/null | tail -1 | tr -d '[:space:]')
    [ -n "$pid" ] && [ "$pid" != "0" ] || return 0   # not supervised by pm2 here

    opts=$(_oc_live_node_options "$pid" 0)

    if ! _oc_btime_shim_needed; then
        status_msg "Launch environment: birthtime emulation not needed on this platform"
        success_msg
        return 0
    fi
    if [ ! -f "$OC_BTIME_SHIM" ]; then
        warn_msg "Launch environment: birthtime shim is missing from disk"
        return 0
    fi
    case "$opts" in
        *btime-shim.cjs*)
            status_msg "Launch environment: birthtime emulation is active"
            success_msg
            return 0
            ;;
    esac

    warn_msg "Launch environment: the running gateway is NOT using the birthtime shim"
    echo -e "   The shim is on disk but the process started without it — PM2's saved"
    echo -e "   environment predates it, which is what an update or a resurrect leaves behind."
    echo -e "   Rewiring now so the Android fix is actually in effect."
    NODE_OPTIONS="$(_oc_node_options "$(get_mem_limit)")" OPENCLAW_TMP="$HOME/.openclaw/tmp" \
        pm2 restart openclaw --update-env >/dev/null 2>&1 || true
    pm2 save >/dev/null 2>&1 || true
    sleep 5
    pid=$(pm2 pid openclaw 2>/dev/null | tail -1 | tr -d '[:space:]')
    opts=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^NODE_OPTIONS=//p')
    case "$opts" in
        *btime-shim.cjs*)
            status_msg "Launch environment: birthtime emulation active (rewired)"
            success_msg
            ;;
        *)
            warn_msg "Launch environment: still inactive after rewiring — restart it from SERVICES -> PM2"
            ;;
    esac
}

# _openclaw_koffi_dir -- locate the koffi package directory.
# npm installs it at <package>/node_modules/koffi. pnpm does NOT create that
# path (it hoists into the virtual store), which is why this patch used to no-op
# on every pnpm install. Resolve it the way Node does, then fall back to the
# pnpm store.
# _openclaw_koffi_dir -- locate the koffi package directory.
# Prefer what Node actually resolves. An installed tree can hold a STALE virtual
# store: the y6 kept koffi@3.1.6 in global/5/.pnpm while openclaw actually used
# koffi@3.3.1 from global/5/node_modules/.pnpm. Patching the stale copy changes a
# package nothing loads, which is worse than not patching at all.
_openclaw_koffi_dir() {
    local candidate resolved store_dir
    candidate="$OPENCLAW_ROOT/node_modules/koffi"
    if [ -d "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
    fi

    # Resolve from the package directory. NB: require.resolve's `paths` option
    # does NOT find this (verified on device: returns nothing) while resolving
    # with the package as cwd does — so cd, do not pass paths.
    if command -v node >/dev/null 2>&1; then
        resolved=$(cd "$OPENCLAW_ROOT" 2>/dev/null && node -e "try{process.stdout.write(require('path').dirname(require.resolve('koffi')))}catch(e){}" 2>/dev/null)
        if [ -n "$resolved" ] && [ -d "$resolved" ]; then
            printf '%s\n' "$resolved"
            return 0
        fi
    fi

    # Fallback search: the LIVE store first (sibling of the package), then the
    # legacy location. Highest version wins so a stale lower version cannot be
    # chosen over the live one.
    for store_dir in "$(dirname "$OPENCLAW_ROOT")/.pnpm" "$(dirname "$(dirname "$OPENCLAW_ROOT")")/.pnpm"; do
        [ -d "$store_dir" ] || continue
        resolved=$(find "$store_dir" -maxdepth 4 -type d -path '*koffi@*/node_modules/koffi' 2>/dev/null | sort -V | tail -1)
        if [ -n "$resolved" ] && [ -d "$resolved" ]; then
            printf '%s\n' "$resolved"
            return 0
        fi
    done

    return 1
}

patch_koffi() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0

    # Not every release depends on koffi; absence is only a problem when the
    # package still declares it.
    if [ -f "$OPENCLAW_ROOT/package.json" ] && ! grep -q '"koffi"' "$OPENCLAW_ROOT/package.json" 2>/dev/null; then
        return 0
    fi

    local KOFFI_DIR KOFFI_SRC
    KOFFI_DIR=$(_openclaw_koffi_dir) || {
        patch_missing "patch_koffi" "the koffi package (checked the package's node_modules, Node resolution, and the live pnpm store)"
        return 0
    }
    KOFFI_SRC="$KOFFI_DIR/lib/native/base/base.cc"
    if [ ! -f "$KOFFI_SRC" ]; then
        patch_missing "patch_koffi" "koffi/lib/native/base/base.cc (koffi layout changed)"
        return 0
    fi

    # koffi has used three spellings for this call across versions:
    #   renameat2(AT_FDCWD, src_filename, AT_FDCWD, dest_filename, RENAME_NOREPLACE)
    #   syscall(SYS_renameat2, dirfd, src_filename, dirfd, dest_filename, rflags)   (3.1.6)
    #   syscall(__NR_renameat2, dirfd, src_filename, dirfd, dest_filename, rflags)  (3.3.1)
    # Android's kernel rejects renameat2 + RENAME_NOREPLACE here, so it becomes a
    # plain rename(). The original single pattern matched NONE of these — and a
    # sed that matches nothing is indistinguishable from one that worked.
    local call_re='renameat2\(AT_FDCWD|syscall\((SYS|__NR)_renameat2'
    local sed_prog='s/renameat2(AT_FDCWD, src_filename, AT_FDCWD, dest_filename, RENAME_NOREPLACE)/rename(src_filename, dest_filename)/g; s/syscall(SYS_renameat2, dirfd, src_filename, dirfd, dest_filename, rflags)/rename(src_filename, dest_filename)/g; s/syscall(__NR_renameat2, dirfd, src_filename, dirfd, dest_filename, rflags)/rename(src_filename, dest_filename)/g'

    local native_bin
    native_bin=$(find "$KOFFI_DIR" -name 'koffi.node' 2>/dev/null | head -1)

    # Source already rewritten and a newer binary exists: nothing to do.
    if ! grep -qE "$call_re" "$KOFFI_SRC" 2>/dev/null && [ -n "$native_bin" ] && [ "$native_bin" -nt "$KOFFI_SRC" ]; then
        return 0
    fi

    if grep -qE "$call_re" "$KOFFI_SRC" 2>/dev/null; then
        if [[ "$silent" != "silent" ]]; then
            status_msg "Patching Koffi native library"
        fi
        sed -i "$sed_prog" "$KOFFI_SRC"
        # Verify by effect: check the CALL, not the bare word — '__NR_renameat2'
        # also appears in the "#if defined(...)" guard, which is not a call site.
        if grep -qE "$call_re" "$KOFFI_SRC" 2>/dev/null; then
            patch_missing "patch_koffi" "the renameat2 call in koffi base.cc (upstream changed the call or its variable names)"
            return 0
        fi
        if [[ "$silent" != "silent" ]]; then
            success_msg
        fi
    fi

    # Build entry point. koffi 3.x ships cnoke.cjs at the package ROOT and uses
    # uppercase -P/-D. The old hardcoded 'src/cnoke/cnoke.js -p . -d ...' could
    # only ever fail with MODULE_NOT_FOUND: koffi has no src/ directory, which is
    # exactly the error this produced on device.
    local -a build_cmd=()
    if [ -f "$KOFFI_DIR/cnoke.cjs" ]; then
        build_cmd=(node ./cnoke.cjs -P . -D src/koffi --prebuild --release)
    elif [ -f "$KOFFI_DIR/src/cnoke/cnoke.js" ]; then
        build_cmd=(node src/cnoke/cnoke.js -p . -d src/koffi --prebuild)
    fi

    if [ "${#build_cmd[@]}" -eq 0 ]; then
        warn_msg "patch_koffi: no build entry point in koffi — native library not built"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Building the Koffi native library (the slow step on ARM)"
    fi

    # Subshell, so the build cannot leak its cwd into later steps — the old code
    # left the shell inside the koffi directory, which is how a stray
    # android_armsf/ directory ended up inside the package. Output goes to the
    # log: on failure the old code printed two alarming "Failed!" blocks whose
    # stack traces both belonged to the FIRST step.
    ( cd "$KOFFI_DIR" && JOBS=1 MAKEFLAGS='-j1' "${build_cmd[@]}" ) >> "$LOG_FILE" 2>&1 || true

    native_bin=$(find "$KOFFI_DIR" -name 'koffi.node' 2>/dev/null | head -1)
    if [ -n "$native_bin" ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg
        fi
        return 0
    fi

    # Honest and non-fatal: the source fix is applied, the binary is not. There is
    # no Android prebuilt to fall back on for 32-bit ARM — @koromix/koffi-android-arm
    # is not published (only -android-arm64 and -android-x64) — so compiling is the
    # only route, and it needs cmake plus a C toolchain.
    warn_msg "patch_koffi: renameat2 rewritten in source, but the native library did not build"
    echo -e "   Needs cmake and a C toolchain, and the build is heavy — a low-RAM device can"
    echo -e "   have it killed mid-build. OpenClaw still runs; koffi's native calls stay"
    echo -e "   unavailable. Retry with more free memory, or build by hand:"
    echo -e "   ${BLUE}cd ${KOFFI_DIR} && ${build_cmd[*]}${NC}"
}

patch_openclaw_registerhooks() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    # The call site is bundled into several chunks, not just the cache chunk:
    # 2026.9.8 had it in five dist files. Patching only the cache chunk left the
    # other four able to hit the Node 24 deadlock, so patch every chunk that
    # still contains the unpatched call. Also fixes the .js -> .mjs rename, which
    # a '*.js' glob could never match.
    local candidates
    candidates=$(grep -rl 'registerHooks?\.(' "$OPENCLAW_ROOT/dist" 2>/dev/null | grep -v '\.bak$')
    if [ -z "$candidates" ]; then
        if grep -rq 'registerHooksX?\.(' "$OPENCLAW_ROOT/dist" 2>/dev/null; then
            if [[ "$silent" != "silent" ]]; then
                success_msg "Already patched"
            fi
            return 0
        fi
        patch_missing "patch_openclaw_registerhooks" \
            "'.registerHooks?.(' in any dist chunk (this patch prevents a Node 24 gateway deadlock on Android)"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw registerHooks for Android/Node 24"
    fi

    local patched=0
    while IFS= read -r TARGET; do
        [ -f "$TARGET" ] || continue
        cp "$TARGET" "${TARGET}.bak" 2>/dev/null || true

    # Rename registerHooks -> registerHooksX so the optional-chained call
    # short-circuits (the module hooks API deadlocks the Node 24 gateway on
    # Android). NOTE: a sed BRE with \? here can never match
    # ".registerHooks?.(" — GNU \? makes the preceding "s" optional, so the
    # literal "?" in the text is unmatched — use exact-string replacement.
    if python3 - "$TARGET" <<'PYOCR'
import sys

path = sys.argv[1]
data = open(path, encoding="utf-8", errors="replace").read()
old = ".registerHooks?.("
count = data.count(old)
if count == 0:
    sys.exit("registerHooks call sites not found (upstream may have fixed the deadlock)")
data = data.replace(old, ".registerHooksX?.(")
open(path, "w", encoding="utf-8", errors="replace").write(data)
print(f"renamed {count} registerHooks call(s)")
PYOCR
    then
        patched=$((patched + 1))
    else
        # Pattern missing: upstream reformatted the call. Restore the file and
        # report — this patch prevents a Node 24 gateway deadlock on Android, so
        # quietly skipping it is how a hung gateway looks like a mystery.
        cp "${TARGET}.bak" "$TARGET" 2>/dev/null || true
        patch_missing "patch_openclaw_registerhooks" "'.registerHooks?.(' inside $(basename "$TARGET") (call site reformatted upstream)"
    fi
    done < <(printf '%s\n' "$candidates")

    if [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            success_msg "Patched $patched file(s)"
        else
            success_msg "Already patched"
        fi
    fi
}

# OpenClaw 2026.9.1+ hardcodes "/tmp" in resolveStateLifecycleRuntimeDirectory()
# on non-Windows. Android/Termux has no /tmp directory.
patch_openclaw_tmp() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0

    local patched=0
    # Find all dist JS files that contain the hardcoded "/tmp" fallback
    while IFS= read -r _jsfile; do
        [ -f "$_jsfile" ] || continue
        # Replace:  ... : "/tmp"   with   ... : (process.env.TMPDIR || "/tmp")
        if grep -q ': "/tmp"' "$_jsfile" 2>/dev/null; then
            cp "$_jsfile" "${_jsfile}.bak" 2>/dev/null || true
            sed -i 's#: \"/tmp\"#: (process.env.TMPDIR || \"/tmp\")#g' "$_jsfile" 2>/dev/null || true
            patched=$((patched + 1))
        fi
    done < <(grep -rl ': "/tmp"' "$OPENCLAW_ROOT/dist" 2>/dev/null || true)

    if [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            status_msg "Patching OpenClaw /tmp paths for Android (patched $patched files)"
            success_msg
        fi
    fi
}

patch_openclaw_links() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw native hardlinks"
    fi
    # Pre-filter with grep -rl (much faster than find -exec sed on every .js in node_modules)
    grep -rlZE 'promises\.link\(|fs\.linkSync\(|[^a-zA-Z0-9_]fs\.link\(' "$OPENCLAW_ROOT" 2>/dev/null | while IFS= read -r _jsfile; do
        sed -i -E 's/promises\.link\(/promises.copyFile(/g; s/fs\.linkSync\(/fs.copyFileSync(/g; s/\bfs\.link\(/fs.copyFile(/g' "$_jsfile" 2>/dev/null || true
    done
    if [[ "$silent" != "silent" ]]; then
        success_msg
    fi
}

# OpenClaw 2026.9.x session-SQLite migration machinery relies on hardlinks
# (fs.link, nlink===2 assertions) which Android/Termux blocks with EACCES.
# Patch the defining module (doctor-session-sqlite-restore-*.js) so the
# migration falls back to a timestamp-preserving copy when link() is refused.
# OpenClaw publishes SQLite snapshots with a hardlink and falls back to a copy
# when the filesystem rejects hardlinks. That fallback exists upstream but never
# fires on Android: HARDLINK_FALLBACK_CODES lists EPERM/EXDEV/ENOTSUP/EOPNOTSUPP/
# ENOSYS, and Android returns EACCES for hardlinks. So `openclaw doctor` fails:
#   SQLite database cannot be snapshotted safely: ... EACCES: permission denied,
#   link '.../.sqlite-snapshot-*/database.sqlite' -> '.../.sqlite-publish-*/...'
#
# The fix is one error code. Earlier revisions carried three large string
# rewrites aimed at a chunk that no longer exists
# (doctor-session-sqlite-restore-*.js); the real defect is the missing code, in a
# set that is duplicated across several bundled chunks — so this patches every
# chunk that still has the unpatched set, and verifies by effect.
#
# Known limit: publish paths that pass strategy:"link-required" still throw on any
# link failure, by upstream design. Adding EACCES covers the snapshot/publication
# path doctor uses; those callers need their own handling.
patch_openclaw_sqlite_archive() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local DIST="$OPENCLAW_ROOT/dist"
    [ -d "$DIST" ] || return 0

    # Upstream's set as emitted, and the patched form. Fixed-string matching
    # throughout: the text contains backticks and a glob, hence SC2016 below —
    # the backticks are upstream's template literals, not command substitution.
    # shellcheck disable=SC2016
    local unpatched='HARDLINK_FALLBACK_CODES=/* @__PURE__ */ new Set([`EPERM`,`EXDEV`,`ENOTSUP`,`EOPNOTSUPP`,`ENOSYS`])'
    # shellcheck disable=SC2016
    local patched='HARDLINK_FALLBACK_CODES=/* @__PURE__ */ new Set([`EPERM`,`EACCES`,`EXDEV`,`ENOTSUP`,`EOPNOTSUPP`,`ENOSYS`])'

    local targets already=0
    targets=$(grep -rlF "$unpatched" "$DIST" 2>/dev/null | grep -v '\.bak$')
    already=$(grep -rlF "$patched" "$DIST" 2>/dev/null | grep -vc '\.bak$')

    if [ -z "$targets" ]; then
        if [ "$already" -gt 0 ]; then
            if [[ "$silent" != "silent" ]]; then
                success_msg "Already patched ($already chunk(s))"
            fi
            return 0
        fi
        patch_missing "patch_openclaw_sqlite_archive" \
            "HARDLINK_FALLBACK_CODES in the bundled chunks (upstream changed the set — doctor's SQLite snapshot will keep failing with EACCES on Android)"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw hardlink fallback for Android (EACCES)"
    fi

    local patched_n=0 f
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        cp "$f" "${f}.bak" 2>/dev/null || true
        if python3 - "$f" "$unpatched" "$patched" <<'PYOCARC'
import sys

path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
data = open(path, encoding="utf-8", errors="replace").read()
count = data.count(old)
if count < 1:
    sys.exit("fallback set not found")
data = data.replace(old, new)
open(path, "w", encoding="utf-8", errors="replace").write(data)
print("patched %d set(s)" % count)
PYOCARC
        then
            # Verify by effect: a replacement that did not land must not be
            # reported as success.
            if grep -qF "$patched" "$f" 2>/dev/null; then
                patched_n=$((patched_n + 1))
            else
                cp "${f}.bak" "$f" 2>/dev/null || true
            fi
        else
            cp "${f}.bak" "$f" 2>/dev/null || true
        fi
    done < <(printf '%s\n' "$targets")

    if [ "$patched_n" -gt 0 ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Patched $patched_n chunk(s)"
        fi
        return 0
    fi

    patch_missing "patch_openclaw_sqlite_archive" \
        "HARDLINK_FALLBACK_CODES in the bundled chunks (replacement did not verify; $already already-patched)"
}

# OpenClaw 2026.9.x deletes a session's transcript in SQLite first and then
# publishes the archive file with `fs.linkSync(tempPath, archivePath)` (an atomic
# no-clobber link) inside `publishEncodedSessionTranscriptArchive`. Android/Termux
# blocks hardlinks inside app-private storage with EACCES, and that block only
# tolerates EEXIST — so every session delete/reset that archives a transcript
# commits the deletion and then throws:
#
#   Session deletion committed, but N transcript archive file export(s) remain
#   pending in SQLite; retry the operation to publish them.
#
# The row keeps published_at NULL, and because a deletion republishes pending
# archives too, the error then fails every sessions.delete and (seen on y6,
# 2026-12-18) inbound dispatch and the heartbeat while the agent retried. The
# Zulip plugin works around it by copying the blob out of SQLite every 120s
# (extensions/zulip/dist/src/zulip/session-archive-repair.js); this patches the
# host path itself so that workaround is no longer needed.
#
# The replacement keeps the hardlink attempt and adds a copy fallback for the
# errors a filesystem without hardlink support returns. COPYFILE_EXCL preserves
# link()'s no-clobber semantics, and the existing sha256 verification still
# proves the published bytes. Applied across every chunk that carries the
# publication block, verified by effect, idempotent.
patch_openclaw_archive_publish() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local DIST="$OPENCLAW_ROOT/dist"
    [ -d "$DIST" ] || return 0

    local marker='droid-ai-toolkit: archive publish copy fallback'
    local targets already=0
    targets=$(grep -rlF 'fs.linkSync(tempPath, archivePath);' "$DIST" 2>/dev/null | grep -v '\.bak' | while IFS= read -r f; do
        grep -qF "$marker" "$f" 2>/dev/null || printf '%s\n' "$f"
    done)
    already=$(grep -rlF "$marker" "$DIST" 2>/dev/null | grep -vc '\.bak' || true)

    if [ -z "$targets" ]; then
        if [ "$already" -gt 0 ]; then
            if [[ "$silent" != "silent" ]]; then
                success_msg "Already patched ($already chunk(s))"
            fi
            return 0
        fi
        patch_missing "patch_openclaw_archive_publish" \
            "publishEncodedSessionTranscriptArchive's fs.linkSync(tempPath, archivePath) in dist — session deletes will keep failing with pending transcript archives on Android"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw transcript archive publish for Android (copy fallback)"
    fi

    local patched_n=0 f
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        grep -qF "$marker" "$f" 2>/dev/null && continue
        cp "$f" "${f}.bak-archive-publish" 2>/dev/null || true
        if python3 - "$f" <<'PYOCARP'
import sys

path = sys.argv[1]
data = open(path, encoding="utf-8", errors="replace").read()

old = "\ttry {\n\t\tfs.linkSync(tempPath, archivePath);\n\t} catch (error) {\n\t\tif (error.code !== \"EEXIST\") throw error;\n\t} finally {\n\t\tfs.rmSync(tempPath, { force: true });\n\t}"
new = "\ttry {\n\t\tfs.linkSync(tempPath, archivePath);\n\t} catch (error) {\n\t\tif (error.code === \"EEXIST\") {\n\t\t\t/* A peer published the archive first; the sha256 check below verifies it. */\n\t\t} else if ([\"EACCES\", \"EPERM\", \"ENOTSUP\", \"EOPNOTSUPP\", \"ENOSYS\", \"EXDEV\"].includes(error.code)) {\n\t\t\t/* droid-ai-toolkit: archive publish copy fallback — Android rejects hardlinks (EACCES).\n\t\t\t * COPYFILE_EXCL keeps link()'s no-clobber semantics; the sha256 check below\n\t\t\t * still verifies the published archive. */\n\t\t\ttry {\n\t\t\t\tfs.copyFileSync(tempPath, archivePath, fs.constants.COPYFILE_EXCL);\n\t\t\t} catch (copyError) {\n\t\t\t\tif (copyError.code !== \"EEXIST\") throw copyError;\n\t\t\t}\n\t\t} else throw error;\n\t} finally {\n\t\tfs.rmSync(tempPath, { force: true });\n\t}"

count = data.count(old)
if count != 1:
    sys.exit("archive publish block not found or not unique (count=%d)" % count)
data = data.replace(old, new)
open(path, "w", encoding="utf-8", errors="replace").write(data)
PYOCARP
        then
            # Verify by effect: a replacement that did not land must not be
            # reported as success.
            if grep -qF "$marker" "$f" 2>/dev/null; then
                patched_n=$((patched_n + 1))
            else
                cp "${f}.bak-archive-publish" "$f" 2>/dev/null || true
            fi
        else
            cp "${f}.bak-archive-publish" "$f" 2>/dev/null || true
        fi
    done < <(printf '%s\n' "$targets")

    if [ "$patched_n" -gt 0 ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Patched $patched_n chunk(s)"
        fi
        return 0
    fi

    patch_missing "patch_openclaw_archive_publish" \
        "publishEncodedSessionTranscriptArchive's linkSync block (replacement did not verify; $already already-patched)"
}

# OpenClaw publishes migration artifacts (session transcripts, snapshot files) by
# hardlink, and records a filesystem *identity* receipt for each one. Android
# rejects hardlinks (EACCES), so the copy fallback publishes them as ordinary
# copies — after which every receipt fails to verify:
#     artifact identity or contents changed
# That blocks the agent-database migration outright. Observed on 2026.9.8:
#     openclaw doctor --session-sqlite recover  ->  conflicts=219
# and the agent DB never reaches the schema version the gateway requires, so the
# gateway refuses to run ("uses schema version 19") and crash-loops.
#
# Two comparisons need changing, and only for the copy case:
#
#   sameMigrationArtifact  compared dev/ino/mtimeNs, none of which a copy can
#                          preserve. Compare size+sha256 — the content — which is
#                          what these receipts actually assert. Upstream already
#                          accepts an ignoreDevice flag here, so content equality
#                          is a direction it sanctions.
#
#   the publication assert asserted dev/ino equality AND nlink===2n, i.e. "this is
#                          a hardlink of the source". Keep that strict check when
#                          dev/ino DO match, and accept a single-link copy
#                          otherwise.
#
# This is the change the toolkit previously shipped for the older
# doctor-session-sqlite-restore-*.js chunk, retargeted to 2026.9.8's code. Applied
# by content across every chunk that still carries it, verified by effect.
patch_openclaw_artifact_identity() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local DIST="$OPENCLAW_ROOT/dist"
    [ -d "$DIST" ] || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw migration-artifact identity for copy-published files"
    fi

    # Candidate files come from a C-speed grep filter. This used to read every
    # file in dist/ in Python — 11,357 files and 616 MB on one device, which took
    # minutes of CPU and made the toolkit look hung.
    local out cands
    cands=$(grep -rlF 'sameMigrationArtifact' "$DIST" 2>/dev/null | grep -v '\.bak' || true)
    out=$(python3 - "$cands" <<'PYARID'
import shutil
import sys

OLD_ID = 'function sameMigrationArtifact(Ot,Kt,Zt={}){return(Zt.ignoreDevice||Ot.dev===Kt.dev)&&Ot.ino===Kt.ino&&Ot.mtimeNs===Kt.mtimeNs&&Ot.size===Kt.size&&Ot.sha256===Kt.sha256}'
NEW_ID = 'function sameMigrationArtifact(Ot,Kt,Zt={}){return Ot.size===Kt.size&&Ot.sha256===Kt.sha256}'

THROW = 'throw new Error("publication paths changed or have unexpected aliases");'
OLD_PUB = ('if (!target.isFile() || !source.isFile() || target.dev !== source.dev || target.ino !== source.ino '
           '|| source.nlink !== 2n || !sameMigrationArtifact(readMigrationArtifactIdentity(sourcePath, 2n), expected) '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(targetPath, 2n), expected)) ' + THROW)
NEW_PUB = ('if (target.dev === source.dev && target.ino === source.ino) {\n'
           '\tif (!target.isFile() || source.nlink !== 2n '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(sourcePath, 2n), expected) '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(targetPath, 2n), expected)) ' + THROW + '\n'
           '} else if (!target.isFile() || !source.isFile() '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(sourcePath, 1n), expected) '
           '|| !sameMigrationArtifact(readMigrationArtifactIdentity(targetPath, 1n), expected)) ' + THROW)

files = 0
ids = 0
pubs = 0
for path in sys.argv[1].splitlines():
    path = path.strip()
    if not path or path in done:
        continue
    try:
        data = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        continue
    n_id = data.count(OLD_ID)
    n_pub = data.count(OLD_PUB)
    if n_id == 0 and n_pub == 0:
        continue
    shutil.copy(path, path + ".bak")
    if n_id:
        data = data.replace(OLD_ID, NEW_ID)
    if n_pub:
        data = data.replace(OLD_PUB, NEW_PUB)
    open(path, "w", encoding="utf-8", errors="replace").write(data)
    files += 1
    ids += n_id
    pubs += n_pub

print("%d %d %d" % (files, ids, pubs))
PYARID
    )

    local files ids pubs
    files=$(printf '%s' "$out" | awk '{print $1}')
    ids=$(printf '%s' "$out" | awk '{print $2}')
    pubs=$(printf '%s' "$out" | awk '{print $3}')

    if [ -n "$files" ] && [ "$files" -gt 0 ] 2>/dev/null; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Patched $files file(s) — $ids identity check(s), $pubs publication assert(s)"
        fi
        return 0
    fi

    # Nothing changed: either already done, or upstream reshaped the code.
    if grep -rqF 'sameMigrationArtifact(Ot,Kt,Zt={}){return Ot.size===Kt.size' "$DIST" 2>/dev/null; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Already patched"
        fi
        return 0
    fi

    patch_missing "patch_openclaw_artifact_identity" \
        "sameMigrationArtifact / the publication assertion (upstream reshaped the migration-artifact checks)"
}

# Multi-stage legacy-state migration for OpenClaw 2026.9.x on Android/Termux.
# Upstream 'openclaw doctor --fix' cannot run on Android (it requires a
# systemd/launchd service owner), so the stages are run directly:
#   Stage 1: legacy workspace setup state (JSON) -> state DB SQLite row
#   Stage 2: legacy session store (sessions.json) -> agent SQLite via
#            'openclaw doctor --session-sqlite import' (requires the
#            hardlink copy-fallback patch above on Android)
#   Stage 3: legacy exec-approvals config (exec-approvals.json) -> state DB
#            exec_approvals_config row; otherwise gateway channels crash-loop
migrate_openclaw_legacy_state() {
    command -v openclaw >/dev/null 2>&1 || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local STATE_DIR="$HOME/.openclaw"
    [ -d "$STATE_DIR" ] || return 0

    # Detect work: stage 1 legacy workspace JSONs, stage 2 legacy session stores,
    # stage 3 legacy exec-approvals config
    local need1=0 need2=0 need3=0
    [ -f "$STATE_DIR/workspace/openclaw-workspace-state.json" ] && need1=1
    [ -f "$STATE_DIR/workspace/.openclaw/workspace-state.json" ] && need1=1
    if compgen -G "$STATE_DIR/sessions/sessions.json" >/dev/null 2>&1 \
        || compgen -G "$STATE_DIR/agents/*/sessions/sessions.json" >/dev/null 2>&1; then
        need2=1
    fi
    if [ -f "$STATE_DIR/exec-approvals.json" ] \
        || compgen -G "$STATE_DIR/exec-approvals.json.doctor-importing*" >/dev/null 2>&1; then
        need3=1
    fi
    [ "$need1" -eq 1 ] || [ "$need2" -eq 1 ] || [ "$need3" -eq 1 ] || return 0

    status_msg "Migrating legacy OpenClaw state (gateway will be paused)"

    # Stop the gateway if PM2 is running it (SQLite/file contention)
    local was_running=0
    if command -v pm2 >/dev/null 2>&1 && [ -n "$(pm2 pid openclaw 2>/dev/null)" ]; then
        was_running=1
        pm2 stop openclaw >/dev/null 2>&1 || true
        sleep 1
    fi

    local migrate_ok=1

    if [ "$need1" -eq 1 ]; then
        # Stage 1: workspace setup state. Backs up legacy files instead of
        # deleting; gateway gate only checks the original paths.
        local backup_dir="$STATE_DIR/backup-legacy-state-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$backup_dir"
        if python3 - "$STATE_DIR" "$backup_dir" <<'PYOCWS'
import hashlib, json, os, shutil, sqlite3, sys, time

state_dir, backup_dir = sys.argv[1], sys.argv[2]
ws_path = os.path.join(state_dir, "workspace")
legacy_files = [
    os.path.join(ws_path, "openclaw-workspace-state.json"),
    os.path.join(ws_path, ".openclaw", "workspace-state.json"),
]

payload = None
for legacy in legacy_files:
    if os.path.isfile(legacy):
        with open(legacy, encoding="utf-8") as fh:
            payload = json.load(fh)
        break

if payload:
    db_path = os.path.join(state_dir, "state", "openclaw.sqlite")
    if not os.path.isfile(db_path):
        sys.exit("state database missing; refusing to guess")
    wk = hashlib.sha256(ws_path.encode()).hexdigest()
    conn = sqlite3.connect(db_path)
    try:
        cur = conn.cursor()
        cur.execute("SELECT 1 FROM workspace_setup_state WHERE workspace_key = ?", (wk,))
        now_ms = int(time.time() * 1000)
        row = (wk, ws_path, int(payload.get("version") or 1),
               str(payload.get("bootstrapSeededAt") or ""),
               str(payload.get("setupCompletedAt") or ""), now_ms)
        if cur.fetchone():
            cur.execute("""UPDATE workspace_setup_state SET workspace_path=?, version=?,
                bootstrap_seeded_at=?, setup_completed_at=?, updated_at=?
                WHERE workspace_key=?""", row[1:] + (row[0],))
        else:
            cur.execute("""INSERT INTO workspace_setup_state
                (workspace_key, workspace_path, version, bootstrap_seeded_at,
                 setup_completed_at, updated_at) VALUES (?,?,?,?,?,?)""", row)
        conn.commit()
    finally:
        conn.close()
    # Archive legacy files only after a successful commit
    for legacy in legacy_files:
        if os.path.isfile(legacy):
            shutil.move(legacy, os.path.join(backup_dir, os.path.basename(legacy) + "." + os.urandom(3).hex()))
    att_dir = os.path.join(state_dir, "workspace-attestations")
    if os.path.isdir(att_dir):
        for name in os.listdir(att_dir):
            if name.endswith(".attested"):
                shutil.move(os.path.join(att_dir, name), os.path.join(backup_dir, name))
        try:
            os.rmdir(att_dir)
        except OSError:
            pass
print("workspace-state: migrated (backup in " + backup_dir + ")")
PYOCWS
        then
            : # stage 1 done
        else
            migrate_ok=0
            warn_msg "Workspace state migration failed; legacy files kept for manual retry"
        fi
    fi

    if [ "$need2" -eq 1 ] && [ "$migrate_ok" -eq 1 ]; then
        # Stage 2: session store -> agent SQLite (uses the patched archive path)
        if timeout 900 openclaw doctor --session-sqlite import --session-sqlite-all-agents >> "$LOG_FILE" 2>&1; then
            : # import reports details in $LOG_FILE
        else
            warn_msg "Session SQLite import returned non-zero; check ${LOG_FILE}"
        fi
        # Verify the gate is clear
        if compgen -G "$STATE_DIR/sessions/sessions.json" >/dev/null 2>&1 \
            || compgen -G "$STATE_DIR/agents/*/sessions/sessions.json" >/dev/null 2>&1; then
            warn_msg "Legacy sessions.json still present — run 'openclaw doctor --session-sqlite import --session-sqlite-all-agents' manually"
        else
            success_msg "Session store migrated to SQLite"
        fi
    fi

    if [ "$need3" -eq 1 ]; then
        # Stage 3: legacy exec-approvals config -> state DB exec_approvals_config.
        # Without this the gateway's channels crash-loop with
        # "Legacy exec approvals exist ..." until the file is imported+removed.
        local backup_dir3="$STATE_DIR/backup-legacy-state-exec-approvals-$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$backup_dir3"
        if python3 - "$STATE_DIR" "$backup_dir3" <<'PYOCEA'
import glob, json, os, shutil, sqlite3, sys, time

state_dir, backup_dir = sys.argv[1], sys.argv[2]
source = os.path.join(state_dir, "exec-approvals.json")

with open(source, encoding="utf-8") as fh:
    doc = json.load(fh)
version = doc.get("version", 1)
defaults = doc.get("defaults") or {}
agents = doc.get("agents") or {}
socket = doc.get("socket") or {}
if not isinstance(defaults, dict) or not isinstance(agents, dict):
    sys.exit("unexpected legacy exec-approvals shape; refusing to migrate")
if version not in (None, 1):
    sys.exit("unsupported legacy exec-approvals version: %r" % (version,))

# Mirrors upstream writeExecApprovalsConfigRow(): raw document plus projection columns
agent_list = list(agents.values())
row = (
    "current",
    json.dumps(doc, indent=2) + "\n",
    socket.get("path"),
    1 if socket.get("token") else 0,
    defaults.get("security"),
    defaults.get("ask"),
    defaults.get("askFallback"),
    None if defaults.get("autoAllowSkills") is None else int(bool(defaults.get("autoAllowSkills"))),
    len(agent_list),
    sum(len(a.get("allowlist") or []) for a in agent_list if isinstance(a, dict)),
    int(time.time() * 1000),
)

db_path = os.path.join(state_dir, "state", "openclaw.sqlite")
conn = sqlite3.connect(db_path)
try:
    cur = conn.cursor()
    cur.execute("SELECT 1 FROM exec_approvals_config WHERE config_key = ?", ("current",))
    if cur.fetchone():
        cur.execute(
            "UPDATE exec_approvals_config SET raw_json=?, socket_path=?, has_socket_token=?,"
            " default_security=?, default_ask=?, default_ask_fallback=?, auto_allow_skills=?,"
            " agent_count=?, allowlist_count=?, updated_at_ms=? WHERE config_key=?",
            row[1:] + ("current",),
        )
    else:
        cur.execute(
            "INSERT INTO exec_approvals_config"
            " (config_key, raw_json, socket_path, has_socket_token, default_security,"
            "  default_ask, default_ask_fallback, auto_allow_skills, agent_count,"
            "  allowlist_count, updated_at_ms) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
            row,
        )
    conn.commit()
finally:
    conn.close()

# Archive legacy source + claim files only after a successful commit
for legacy in [source] + glob.glob(source + ".doctor-importing*"):
    if os.path.exists(legacy):
        shutil.move(legacy, os.path.join(backup_dir, os.path.basename(legacy) + "." + os.urandom(3).hex()))
print("exec-approvals: migrated to state DB (backup in " + backup_dir + ")")
PYOCEA
        then
            success_msg "Exec approvals migrated to state DB"
        else
            warn_msg "Exec-approvals migration failed; legacy file kept for manual retry"
        fi
    fi

    # Restore gateway
    if [ "$was_running" -eq 1 ]; then
        pm2 restart openclaw >/dev/null 2>&1 || pm2 start openclaw >/dev/null 2>&1 || true
        pm2 save >/dev/null 2>&1 || true
    fi

    if [ "$migrate_ok" -eq 1 ]; then
        success_msg
    else
        warn_msg "OpenClaw state migration incomplete — see log"
    fi
}

# OpenClaw's process-identity helpers (used by the cron durable fence and the
# file-lock manager) guard /proc parsing with `process.platform === "linux"`.
# On Android/Termux process.platform is "android", so getProcessStartTime()
# returns null and cron ticks fail every 2s with "cron run cannot acquire a
# durable fence without process start identity". Accept both platforms.
# Android IS Linux-like for /proc purposes, but Node on Termux reports
# process.platform === "android", so every guard written as
# `process.platform !== "linux"` silently disables process-identity parsing.
# Visible consequences on device:
#   - cron runs fail with "cannot acquire a durable fence without process start
#     identity";
#   - agent-database leases are written with owner_start_time = null, after which
#     `openclaw doctor` cannot prove the owner is dead and refuses to enter
#     maintenance ("an agent database is in use") permanently — even with no
#     OpenClaw process running.
#
# The guard is duplicated across many bundled chunks: 2026.9.8 carried it in 46
# files while the previous version of this patch covered 3 hardcoded paths, so
# dist/state/openclaw-state-lease-heartbeat.worker.js and
# dist/state/openclaw-state-read.worker.js were never fixed. This patches every
# chunk that still has the unpatched guard, and verifies by effect.
#
# Only the NEGATIVE guard is rewritten. Positive `process.platform === "linux"`
# checks are genuine Linux-only feature detection (systemd, libc, native
# identity) and must stay false on Android.
patch_openclaw_pid_platform() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local DIST="$OPENCLAW_ROOT/dist"
    [ -d "$DIST" ] || return 0

    # The readable and the minified (backtick) spelling of the same guard.
    # shellcheck disable=SC2016
    local guard='process\.platform !== "linux"|process\.platform!==`linux`'

    local targets
    targets=$(grep -rlE "$guard" "$DIST" 2>/dev/null | grep -v '\.bak$')
    if [ -z "$targets" ]; then
        patch_missing "patch_openclaw_pid_platform" \
            "the process-identity guard (process.platform !== \"linux\") in the bundled chunks"
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw process-identity for Android (all chunks)"
    fi

    local patched_n=0 guards=0 already_n=0 f out
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        # One python call per file does the edit AND reports which of three
        # states it is in. The lookahead matters: the patched text still CONTAINS
        # the bare guard as a substring, so a plain count can never reach zero.
        # Without distinguishing "already patched" from "no match", a second
        # repair reported this patch as failed even though it had succeeded.
        out=$(python3 - "$f" <<'PYOCPID'
import re
import shutil
import sys

path = sys.argv[1]
data = open(path, encoding="utf-8", errors="replace").read()

dq = re.compile(r'process\.platform !== "linux"(?! && process\.platform !== "android")')
bt = re.compile(r'process\.platform!==`linux`(?!&&process\.platform!==`android`)')
found = len(dq.findall(data)) + len(bt.findall(data))

if found:
    shutil.copy(path, path + ".bak")
    data = dq.sub('(process.platform !== "linux" && process.platform !== "android")', data)
    data = bt.sub('(process.platform!==`linux`&&process.platform!==`android`)', data)
    open(path, "w", encoding="utf-8", errors="replace").write(data)
    print("patched:%d" % found)
elif 'process.platform !== "android"' in data or 'process.platform!==`android`' in data:
    print("already")
else:
    print("none")
PYOCPID
        )
        case "$out" in
            patched:*)
                patched_n=$((patched_n + 1))
                guards=$((guards + ${out#patched:}))
                ;;
            already)
                already_n=$((already_n + 1))
                ;;
            *) : ;;
        esac
    done < <(printf '%s\n' "$targets")

    if [ "$patched_n" -gt 0 ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Patched $patched_n chunk(s), $guards guard(s)"
        fi
        return 0
    fi

    # Nothing rewritten because it was already done: report that, rather than
    # raising a failure on every repair after the first.
    if [ "$already_n" -gt 0 ]; then
        if [[ "$silent" != "silent" ]]; then
            success_msg "Already patched ($already_n chunk(s))"
        fi
        return 0
    fi

    patch_missing "patch_openclaw_pid_platform" \
        "the process-identity guard in the bundled chunks"
}

# PM2's pidusage stats poller warns on every poll on Android:
# /proc/uptime is kernel-blocked (EACCES) for app processes, so pidusage
# falls back to os.uptime() and prints a console.warn per poll — flooding
# `pm2 logs`. pidusage upstream honors PIDUSAGE_SILENT; make the silence
# automatic on the android platform (env-var override still works).
patch_pm2_pidusage() {
    local silent=$1
    command -v pm2 >/dev/null 2>&1 || return 0

    local ROOT
    ROOT=$(npm root -g 2>/dev/null || true)
    [ -n "$ROOT" ] && [ -d "$ROOT/pm2" ] || ROOT="$PREFIX/lib/node_modules"
    [ -d "$ROOT/pm2" ] || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching PM2 pidusage stats for Android"
    fi

    local patched=0
    local TARGET
    while IFS= read -r TARGET; do
        [ -f "$TARGET" ] || continue
        if grep -q 'PIDUSAGE_SILENT && process.platform !== "android"' "$TARGET" 2>/dev/null; then
            continue
        fi
        cp "$TARGET" "${TARGET}.bak" 2>/dev/null || true
        if sed -i 's#if (!process\.env\.PIDUSAGE_SILENT) {#if (!process.env.PIDUSAGE_SILENT \u0026\u0026 process.platform !== "android") {#' "$TARGET" 2>/dev/null \
            && grep -q 'PIDUSAGE_SILENT && process.platform !== "android"' "$TARGET" 2>/dev/null; then
            patched=$((patched + 1))
        else
            cp "${TARGET}.bak" "$TARGET" 2>/dev/null || true
        fi
    done < <(find "$ROOT/pm2" -path "*pidusage/lib/helpers/cpu.js" 2>/dev/null)

    if [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            success_msg "Patched $patched file(s) — run 'pm2 update' to reload the daemon"
        else
            success_msg "Already patched"
        fi
    fi
}

# OpenClaw's workspace bootstrap (onboard/first run) publishes files by
# hardlinking a staging copy into the workspace (fs.linkSync). Android blocks
# hardlinks (EACCES), so onboarding dies with "EACCES: permission denied,
# link ...". Upstream detects the unsupported-hardlink case
# (isHardlinkFallbackError) but deliberately fails instead of degrading —
# patch that branch to publish by copy+unlink instead.
patch_openclaw_workspace_bootstrap() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw workspace bootstrap for Android"
    fi

    local patched=0 seen=0
    local TARGET
    # Search by CONTENT, not by name: 2026.9.8 moved the bootstrap publication
    # code out of workspace-*.js. The old name-based glob therefore found
    # nothing, patched nothing, and reported "Already patched or not applicable"
    # — a false success. The unpatched pattern is the filter instead.
    while IFS= read -r TARGET; do
        [ -f "$TARGET" ] || continue
        grep -q 'fs.linkSync(staging.path, targetPath)' "$TARGET" 2>/dev/null || continue
        grep -q 'droid-ai-toolkit: bootstrap copy fallback' "$TARGET" 2>/dev/null && continue
        seen=$((seen + 1))
        cp "$TARGET" "${TARGET}.bak" 2>/dev/null || true
        if python3 - "$TARGET" <<'PYOCBS'
import shutil, sys

path = sys.argv[1]
data = open(path, encoding="utf-8", errors="replace").read()

old = """\t\t\telse if (!linked \u0026\u0026 isHardlinkFallbackError(error)) outcome = {
\t\t\t\tkind: "failed",
\t\t\t\terror: new Error("Workspace filesystem does not support atomic bootstrap publication. Use a workspace on a filesystem with hard-link support.", { cause: error })
\t\t\t};"""
new = """\t\t\telse if (!linked) {
\t\t\t\t/* droid-ai-toolkit: bootstrap copy fallback — must trigger on ANY link
\t\t\t\t * error, not isHardlinkFallbackError: upstream HARDLINK_FALLBACK_CODES
\t\t\t\t * lacks EACCES (Android returns EACCES for hardlinks, not EPERM),
\t\t\t\t * so that check never fires here. */
\t\t\t\tfs.copyFileSync(staging.path, targetPath);
\t\t\t\tfs.unlinkSync(staging.path);
\t\t\t\tlinked = true;
\t\t\t\toutcome = { kind: "created" };
\t\t\t}"""

count = data.count(old)
if count != 1:
    sys.exit("bootstrap publication pattern not found or not unique (count=%d)" % count)
data = data.replace(old, new)
open(path, "w", encoding="utf-8", errors="replace").write(data)
PYOCBS
        then
            patched=$((patched + 1))
        else
            cp "${TARGET}.bak" "$TARGET" 2>/dev/null || true
            patch_missing "patch_openclaw_workspace_bootstrap" \
                "the publication pattern inside $(basename "$TARGET") (upstream changed it)"
        fi
    done < <(grep -rl 'staging.path' "$OPENCLAW_ROOT/dist" 2>/dev/null)

    if [ "$patched" -eq 0 ] && [ "$seen" -eq 0 ]; then
        patch_missing "patch_openclaw_workspace_bootstrap" \
            "the workspace bootstrap publication code (fs.linkSync(staging.path, targetPath)) — it is no longer in any dist chunk, so onboarding may fail on Android"
    elif [[ "$silent" != "silent" ]]; then
        if [ "$patched" -gt 0 ]; then
            success_msg "Patched $patched file(s)"
        else
            success_msg "Already patched"
        fi
    fi
}

# --- 4.x patch_openclaw_sqlite_identity (Android 2026.9.8) ---
# Migrating the agent DB (schema 19 -> 24) with `openclaw doctor --fix` cannot
# finish on Android/Termux because three upstream assumptions are false here:
#
#   1. @openclaw/fs-safe refuses hard-links with EPERM/ENOSYS/... but Android
#      /data returns EACCES, so its verified copy fallback never fires and the
#      snapshot publication throws "SQLite database cannot be snapshotted ...
#      EACCES" -> doctor cannot enter maintenance.
#   2. The gateway's identity/"generation" checks include birthtime. This fs has
#      no btime: Node aliases birthtimeNs === ctimeNs, so OpenClaw's own writes
#      change the "generation" and the check trips on itself
#      ("Existing shared-state database generation changed", and later
#      "Session membership store changed before publication" /
#      "Agent worker lease differs from its captured native owner"). dev+ino
#      (identity.key = file:<dev>:<ino>) is the real identity and stays intact.
#   3. agent_database_leases rows whose owner_pid was recycled by another app
#      look permanently "active": the app uid cannot read /proc/<pid>/stat for
#      another app, kill(pid,0) returns EPERM (not ESRCH), so the start-time
#      mismatch branch can never fire and doctor refuses maintenance (preflight
#      "An agent database is in use").
#
# All three edits are reversible (.bak-android-* alongside) and idempotent.
# NOTE: like every patch here, this edits dist/ inside the installed package, so
# it is lost on a native `openclaw update` — re-run [R] Repair after one.
patch_openclaw_sqlite_identity() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    if [[ "$silent" != "silent" ]]; then
        status_msg "Patching OpenClaw SQLite identity/hardlink handling for Android"
    fi

    # --- 1) @openclaw/fs-safe: EACCES must trigger the verified copy fallback ---
    local FSSAFE="" store resolved
    FSSAFE=$(patch_find_first "$OPENCLAW_ROOT" 6 'publish-file.js' 2>/dev/null || true)
    if [ -z "$FSSAFE" ]; then
        store=$(dirname "$(pnpm_root_g 2>/dev/null)" 2>/dev/null)
        if [ -n "$store" ] && [ -d "$store" ]; then
            resolved=$(find "$store" -maxdepth 5 -type d -path '*@openclaw+fs-safe@*/node_modules/@openclaw/fs-safe' 2>/dev/null | head -1)
            [ -n "$resolved" ] && FSSAFE="$resolved/dist/publish-file.js"
        fi
    fi

    if [ -n "$FSSAFE" ] && [ -f "$FSSAFE" ]; then
        if ! grep -q 'droid-ai-toolkit: android hardlink EACCES' "$FSSAFE" 2>/dev/null; then
            if python3 - "$FSSAFE" <<'PYOCFSSAFE'
import sys
p = sys.argv[1]
data = open(p, encoding="utf-8", errors="replace").read()
old = 'const HARDLINK_FALLBACK_CODES = new Set(["EPERM", "EXDEV", "ENOTSUP", "EOPNOTSUPP", "ENOSYS"]);'
new = ('const HARDLINK_FALLBACK_CODES = new Set(["EPERM", "EXDEV", "ENOTSUP", "EOPNOTSUPP", "ENOSYS", "EACCES"]); '
       '/* droid-ai-toolkit: android hardlink EACCES */')
if old not in data:
    sys.exit(3)
open(p + ".bak-android-fssafe", "w", encoding="utf-8").write(data)
open(p, "w", encoding="utf-8").write(data.replace(old, new, 1))
PYOCFSSAFE
            then
                :
            else
                patch_missing "patch_openclaw_sqlite_identity" \
                    "HARDLINK_FALLBACK_CODES in @openclaw/fs-safe/dist/publish-file.js (upstream changed the set) — doctor --fix will fail with 'EACCES: permission denied, link ...database.sqlite'"
            fi
        fi
    else
        patch_missing "patch_openclaw_sqlite_identity" \
            "@openclaw/fs-safe/dist/publish-file.js (package layout changed or fs-safe not installed)"
    fi

    # --- 2) birthtime-independent identity/generation checks ---
    # Rewrite the identity `birthtime` producer to a constant so every
    # downstream `.birthtime` equality holds, and neutralise the numeric
    # `birthtimeNs` comparisons in the minified bundles. dev+ino identity is
    # untouched. Linear/bounded patterns only: the worker bundles are ~50 MB and
    # a backtracking regex OOMs the device.
    # Candidates come from a C-speed grep filter: reading every file in dist/ in
    # Python took minutes on a 550 MB / 11k-file tree and made the toolkit look
    # hung. NOTE for anyone reading a hanging log: this step is still genuinely
    # expensive — the matching files total ~181 MB of bundled JS and four regex
    # passes over that take minutes on a phone. It is not stuck. Give it a
    # generous budget and do not tighten the timeout.
    local BT cands BT_PROGRESS
    # Per-file checkpoint. This pass costs 48 minutes on 8x (2 913 s measured) and
    # a kill used to restart it from zero. A file is recorded only after its write
    # completes, so a kill loses at most the file in flight; re-doing that one is a
    # no-op because the "bt-stable" marker makes the second pass skip it.
    BT_PROGRESS="$OPENCLAW_ROOT/.droid-bt-progress"
    : >> "$BT_PROGRESS" 2>/dev/null || BT_PROGRESS=""
    cands=$(grep -rl --include='*.js' --include='*.mjs' -F 'birthtime' "$OPENCLAW_ROOT/dist" 2>/dev/null | grep -v '\.bak' || true)
    if BT=$(python3 - "$cands" "$BT_PROGRESS" <<'PYOCBT'
import re
import sys

PROGRESS = sys.argv[2] if len(sys.argv) > 2 else ""
done = set()
if PROGRESS:
    try:
        with open(PROGRESS, encoding="utf-8", errors="replace") as fh:
            done = {line.strip() for line in fh if line.strip()}
    except OSError:
        done = set()


def mark(path):
    if not PROGRESS:
        return
    try:
        with open(PROGRESS, "a", encoding="utf-8") as fh:
            fh.write(path + "\n")
            fh.flush()
    except OSError:
        pass

PROD = re.compile(r'birthtime:\s?[A-Za-z0-9_$?.]{1,48}\.birthtimeNs\.toString\(\)')
CMP_NS = re.compile(r'([A-Za-z0-9_$?.]+)\.birthtimeNs\s*(===|!==)\s*([A-Za-z0-9_$?.]+)\.birthtimeNs')
CMP_STR = re.compile(r'([A-Za-z0-9_$?.]+)\.birthtime\s*(===|!==)\s*([A-Za-z0-9_$?.]+)\.birthtime(?!Ns)')
# The producer above is rewritten to a constant, so an assertion that compares
# the REAL file value against it can never hold. Neutralise that inequality too —
# otherwise this patch turns "gateway will not start" into a permanent restart
# loop (observed on device: 448 restarts). dev+ino identity is still untouched.
CMP_BT = re.compile(r'[A-Za-z0-9_$.]{0,24}birthtimeNs\.toString\(\)\s*!==\s*expectedBirthtime')

changed = 0
for path in sys.argv[1].splitlines():
    path = path.strip()
    if not path:
        continue
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            data = fh.read()
    except OSError:
        continue
    if "birthtime" not in data or "droid-ai-toolkit: bt-stable" in data:
        mark(path)
        continue
    orig = data
    # Each pass is guarded by a cheap C-speed substring test first. Running four
    # regexes over an 80 MB bundle is the expensive part, and most candidates hold
    # at most one marker: of 55 files matching the word "birthtime", only 13 carry
    # the producer pattern and 7 the assertion. Guarding cuts the regex work
    # sharply without changing what matches.
    k1 = k2 = k3 = k4 = 0
    if "birthtimeNs.toString()" in data:
        data, k1 = PROD.subn('birthtime:"1"', data)
        data, k4 = CMP_BT.subn('false', data)
    if ".birthtimeNs" in data:
        data, k2 = CMP_NS.subn(lambda m: "true" if m.group(2) == "===" else "false", data)
    if ".birthtime" in data:
        data, k3 = CMP_STR.subn(lambda m: "true" if m.group(2) == "===" else "false", data)
    if k1 or k2 or k3 or k4:
        with open(path + ".bak-android-bt", "w", encoding="utf-8") as fh:
            fh.write(orig)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("/* droid-ai-toolkit: bt-stable */\n" + data)
        changed += 1
    mark(path)
print(changed)
PYOCBT
    ); then
        if [ "$BT" = "0" ]; then
            patch_missing "patch_openclaw_sqlite_identity" \
                "birthtime identity/comparison patterns under dist/ (upstream removed them or already patched) — identity checks will break on filesystems without btime"
        fi
    else
        patch_missing "patch_openclaw_sqlite_identity" \
            "birthtime patch step (python failed) — identity checks will break on filesystems without btime"
    fi

    # --- 2b) prove the identity pass actually covered every copy of the guard ---
    # A partial pass is worse than none: this identity check exists in MANY
    # bundles (14 files on 2026.9.8), and this step legitimately takes minutes
    # over ~181 MB. A run that is killed mid-way leaves some copies still
    # comparing birthtime — which on Android is ctime, so EVERY CLI write dies
    # with "Existing shared-state database generation changed". Measured on 8x
    # (2026-11-18): two truncated runs left 13 files unpatched; `openclaw config`
    # and `openclaw models refresh` failed while the gateway ran fine.
    local BT_LEFT
    BT_LEFT=$(grep -rl --include='*.js' --include='*.mjs' \
        -E '[A-Za-z0-9_$?.]+\.birthtimeNs *[!=]== *[A-Za-z0-9_$?.]+\.birthtimeNs' \
        "$OPENCLAW_ROOT/dist" 2>/dev/null | grep -v '\.bak' || true)
    if [ -n "$BT_LEFT" ]; then
        warn_msg "birthtime identity check still present in the bundles below"
        echo -e "   ${BLUE}The patch pass was interrupted before it finished. Re-run AGENTS → OpenClaw → [R] Repair.${NC}"
        echo -e "   ${BLUE}Until it is clean, CLI writes fail with 'Existing shared-state database generation changed'.${NC}"
        printf '%s\n' "$BT_LEFT" | sed "s|^$OPENCLAW_ROOT/dist/|   - |" | head -8
    else
        # Complete pass: drop the checkpoint so a later repair re-scans instead of
        # skipping files that may have changed upstream in place.
        [ -n "$BT_PROGRESS" ] && rm -f "$BT_PROGRESS" 2>/dev/null
    fi

    # --- 3) reclaim phantom agent leases left by Android PID recycling ---
    # Only rows that Android PID recycling makes permanently "active":
    # kill(pid,0) is not ESRCH (EPERM -> another app) AND /proc/<pid>/stat is
    # unreadable, so OpenClaw's start-time mismatch check can never fire.
    local STATE_DB="$HOME/.openclaw/state/openclaw.sqlite"
    if [ -f "$STATE_DB" ]; then
        python3 - "$STATE_DB" <<'PYOCLEASE' || true
import os, re, sqlite3, sys
db = sys.argv[1]

def definitely_dead(pid):
    if not (isinstance(pid, int) and pid > 0):
        return True
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    try:
        s = open("/proc/%d/status" % pid).read()
        return bool(re.search(r"^State:\s+Z", s, re.M) and re.search(r"^Threads:\s+1\s*$", s, re.M))
    except OSError:
        return False

def start_time(pid):
    try:
        return int(open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()[19])
    except OSError:
        return None

try:
    c = sqlite3.connect(db)
    c.row_factory = sqlite3.Row
    rows = list(c.execute("SELECT lease_id, owner_pid, owner_start_time FROM agent_database_leases"))
except sqlite3.Error:
    sys.exit(0)
removed = 0
for r in rows:
    if (not definitely_dead(r["owner_pid"]) and start_time(r["owner_pid"]) is None
            and r["owner_start_time"] is not None):
        c.execute("DELETE FROM agent_database_leases WHERE lease_id = ?", (r["lease_id"],))
        removed += 1
if removed:
    c.commit()
c.close()
PYOCLEASE
    fi

    if [[ "$silent" != "silent" ]]; then
        success_msg "Android SQLite identity patch applied"
    fi
}

# Android has no usable birthtime, and OpenClaw leans on it everywhere.
#
# Measured on the y6 (armv7): stat().birthtime tracks ctime/mtime and moves on
# every write, so it is not a creation time at all. On the 8x (aarch64) it is one
# degenerate constant shared by every file. OpenClaw uses birthtime as the answer
# to "has this file changed since I recorded it?" in ~137 places across ~52
# files, so on such a device those guards answer "yes" the moment anything writes
# the file. The gateway then refuses to start, with a different message in each
# subsystem:
#     Session membership store changed before publication
#     SQLite database file identity changed before existing-only open
#     Existing shared-state database generation changed
#
# These are not three bugs to patch one by one — they are one platform fact, and
# upstream has no way to be told the filesystem cannot be trusted (there is no
# birthtime capability flag; only HARDLINK_FALLBACK_CODES exists). Patching each
# guard is whack-a-mole that the next release resets, so instead we make
# birthtime behave like a real birthtime and every guard — including ones
# upstream adds later — works unmodified. No capability is disabled.
#
# Scope: this covers the gateway (PM2 and the runit script) and every OpenClaw
# process the installer itself runs, which is where the guards actually fire.
# A bare interactive `openclaw ...` keeps the platform's own birthtime.
patch_openclaw_btime_shim() {
    local silent=$1
    [ -n "$OPENCLAW_ROOT" ] && [ -d "$OPENCLAW_ROOT" ] || return 0

    if ! _oc_btime_shim_needed; then
        # Real birthtime: leave the platform alone. Replace a synthetic value
        # with the true one if an earlier run installed a shim.
        if [ -f "$OC_BTIME_SHIM" ]; then
            rm -f "$OC_BTIME_SHIM" 2>/dev/null || true
            if [[ "$silent" != "silent" ]]; then
                status_msg "This platform has a real birthtime; removed the emulation shim"
                success_msg
            fi
        fi
        return 0
    fi

    if [[ "$silent" != "silent" ]]; then
        status_msg "Emulating filesystem birthtime (Android reports ctime as birthtime)"
    fi

    mkdir -p "$(dirname "$OC_BTIME_SHIM")" 2>/dev/null || true
    cat > "$OC_BTIME_SHIM" << 'OCBTEOF'
/**
 * openclaw-btime-shim.cjs — generated by droid-ai-toolkit. Do not edit;
 * rewritten on every [R] Repair.
 *
 * Android has no usable birthtime: on the y6 it tracks ctime/mtime and moves on
 * every write; on the 8x it is one constant shared by every file. OpenClaw uses
 * birthtime to answer "has this file changed since I recorded it?" in ~137
 * places, so those guards answer "yes" whenever anything writes, and the
 * gateway refuses to start:
 *     Session membership store changed before publication
 *     SQLite database file identity changed before existing-only open
 *     Existing shared-state database generation changed
 *
 * This replaces birthtime with a synthetic value that behaves like the real
 * thing: identical for the same (dev, ino) across processes and restarts,
 * unchanged by writes or renames, different for a different file. It is a pure
 * function of (dev, ino) — no state, no sidecar files. Nothing else about a
 * stat() result is modified.
 *
 * Fail-open: if anything here throws, the process runs unshimmed.
 * Self-test: OC_BTIME_SHIM_SELFTEST=1 node --require ./openclaw-btime-shim.cjs
 */
"use strict";

const MARK = Symbol.for("openclaw.btimeShim.patched");
let warned = false;

function warn(err) {
  if (warned) return;
  warned = true;
  try {
    process.emitWarning("[btime-shim] disabled: " + ((err && err.message) || err));
  } catch (_) {}
}

// 2020-01-01T00:00:00Z in ns, plus a one-year span, so synthetic values stay in
// a plausible range for anything that formats or sorts by birthtime.
const BASE = 1577836800000000000n;
const SPAN = 31536000000000000n;
const MEMO = new Map();
const MEMO_MAX = 10000;

let hashKey;
try {
  const crypto = require("crypto");
  hashKey = (key) => crypto.createHash("sha256").update(key).digest();
} catch (_) {
  hashKey = (key) => {
    let x = 2166136261 >>> 0;
    for (let i = 0; i < key.length; i++) {
      x ^= key.charCodeAt(i);
      x = Math.imul(x, 16777619) >>> 0;
    }
    return Buffer.from([x >>> 24, (x >>> 16) & 255, (x >>> 8) & 255, x & 255]);
  };
}

function synthNs(dev, ino) {
  const key = dev + ":" + ino;
  const hit = MEMO.get(key);
  if (hit !== undefined) return hit;
  const bytes = hashKey(key);
  let v = 0n;
  for (let i = 0; i < 8 && i < bytes.length; i++) v = (v << 8n) | BigInt(bytes[i]);
  const ns = BASE + (v % SPAN);
  if (MEMO.size >= MEMO_MAX) MEMO.clear();
  MEMO.set(key, ns);
  return ns;
}

function define(obj, key, value) {
  try {
    Object.defineProperty(obj, key, {
      value,
      writable: true,
      enumerable: true,
      configurable: true,
    });
  } catch (_) {
    try {
      obj[key] = value;
    } catch (__) {}
  }
}

function patch(st) {
  try {
    if (!st || typeof st !== "object") return st;
    if (st[MARK]) return st;
    const dev = st.dev;
    const ino = st.ino;
    if (dev === undefined || ino === undefined) return st;
    const ns = synthNs(String(dev), String(ino));
    if (typeof st.birthtimeNs === "bigint") {
      define(st, "birthtimeNs", ns);
      define(st, "birthtimeMs", ns / 1000000n);
    } else {
      const ms = Number(ns / 1000000n);
      define(st, "birthtime", new Date(ms));
      define(st, "birthtimeMs", ms);
    }
    define(st, MARK, true);
  } catch (err) {
    warn(err);
  }
  return st;
}

function wrapSync(fn) {
  const wrapped = function (...args) {
    return patch(fn.apply(this, args));
  };
  wrapped.__ocBtimeWrapped = true;
  return wrapped;
}

function wrapCallback(fn) {
  const wrapped = function (...args) {
    const last = args.length - 1;
    if (last >= 0 && typeof args[last] === "function") {
      const cb = args[last];
      args[last] = function (err, st) {
        return cb.call(this, err, err ? st : patch(st));
      };
    }
    return fn.apply(this, args);
  };
  wrapped.__ocBtimeWrapped = true;
  return wrapped;
}

function wrapPromise(fn) {
  const wrapped = function (...args) {
    const result = fn.apply(this, args);
    return result && typeof result.then === "function" ? result.then((st) => patch(st)) : result;
  };
  wrapped.__ocBtimeWrapped = true;
  return wrapped;
}

function patchInto(target, names, wrap) {
  if (!target) return;
  for (const name of names) {
    try {
      const fn = target[name];
      if (typeof fn !== "function" || fn.__ocBtimeWrapped) continue;
      const wrapped = wrap(fn);
      try {
        target[name] = wrapped;
      } catch (_) {
        Object.defineProperty(target, name, {
          value: wrapped,
          writable: true,
          configurable: true,
        });
      }
    } catch (err) {
      warn(err);
    }
  }
}

function install() {
  const SYNC = ["statSync", "lstatSync", "fstatSync"];
  const CALLBACK = ["stat", "lstat", "fstat"];
  const PROMISE = ["stat", "lstat"];

  let fs;
  try {
    fs = require("fs");
  } catch (err) {
    warn(err);
    return;
  }

  patchInto(fs, SYNC, wrapSync);
  patchInto(fs, CALLBACK, wrapCallback);
  patchInto(fs.promises, PROMISE, wrapPromise);

  // node:fs/promises is its own module object, distinct from fs.promises.
  try {
    patchInto(require("node:fs/promises"), PROMISE, wrapPromise);
  } catch (_) {}

  // FileHandle.stat() bypasses the module functions entirely.
  try {
    for (const handle of [fs.promises && fs.promises.FileHandle, fs.FileHandle]) {
      if (handle && handle.prototype && typeof handle.prototype.stat === "function") {
        const original = handle.prototype.stat;
        if (!original.__ocBtimeWrapped) {
          handle.prototype.stat = function (...args) {
            return wrapPromise(original).apply(this, args);
          };
          handle.prototype.stat.__ocBtimeWrapped = true;
        }
      }
    }
  } catch (_) {}
}

try {
  install();
} catch (err) {
  warn(err);
}

function selftest() {
  const fs = require("fs");
  const dir = process.env.HOME || "/tmp";
  const base = dir + "/.bt-shim-selftest-" + Date.now();
  const other = base + ".other";
  try {
    fs.writeFileSync(base, "a");
    const before = fs.statSync(base, { bigint: true }).birthtimeNs;
    fs.appendFileSync(base, "b");
    const after = fs.statSync(base, { bigint: true }).birthtimeNs;
    fs.writeFileSync(other, "a");
    const otherNs = fs.statSync(other, { bigint: true }).birthtimeNs;

    const moved = before !== after;
    const collided = before === otherNs;
    console.log("[btime-shim] selftest");
    console.log("  birthtime stable across a write?    " + (moved ? "NO (bad)" : "yes"));
    console.log("  distinct files get distinct btime?  " + (collided ? "NO (bad)" : "yes"));
    console.log(
      "  verdict: " +
        (!moved && !collided ? "OK - birthtime now behaves like Linux" : "FAILED")
    );
  } catch (err) {
    console.log("[btime-shim] selftest error: " + err.message);
  } finally {
    for (const f of [base, other]) {
      try {
        fs.unlinkSync(f);
      } catch (_) {}
    }
  }
}

if (process.env.OC_BTIME_SHIM_SELFTEST === "1") selftest();
OCBTEOF

    # Verify by effect, not by grep: the shim has to make birthtime survive a
    # write. A shim that cannot do that is worse than none, so it is removed.
    # -e "" is load-bearing: bare `node` reads its script from stdin, so in an
    # installer it swallows the caller's input — and on a TTY it blocks until
    # EOF, which looks exactly like a hang. The shim's self-test runs at require
    # time, so the eval body can be empty.
    if ! OC_BTIME_SHIM_SELFTEST=1 NODE_OPTIONS="--require $OC_BTIME_SHIM" node -e "" 2>/dev/null | grep -q "verdict: OK"; then
        rm -f "$OC_BTIME_SHIM" 2>/dev/null || true
        warn_msg "birthtime shim failed its self-test and was removed"
        echo -e "   The gateway will still start, but may hit Android birthtime guards."
        echo -e "   Please report it: ${BLUE}${REPORT_URL}${NC}"
        return 0
    fi

    # Use it for the rest of this install too. The migrations and the first
    # start happen below, and those are exactly where the guards fire.
    case "${NODE_OPTIONS:-}" in
        *btime-shim.cjs*) : ;;
        *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--require $OC_BTIME_SHIM" ;;
    esac

    if [[ "$silent" != "silent" ]]; then
        success_msg "birthtime emulation active"
    fi
}
