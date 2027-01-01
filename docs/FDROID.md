# Publishing Droid AI on F-Droid

Status: **submission in review.** The four blockers are fixed; what remains is the
`fdroiddata` merge request review. Target build: **0.1.3 / versionCode 4**, unsigned.

Everything below was checked against the repo as of `bdc8dc1` and against
F-Droid's current [Inclusion Policy][ip], [Build Metadata Reference][bmr],
[Anti-Features][af] and [description/graphics docs][desc].

- Recipe draft: [`fdroid/dev.droidai.launcher.yml`](../fdroid/dev.droidai.launcher.yml)
- Listing text: `fastlane/metadata/android/en-US/` (title, summary, description, changelog)

---

## 1. Eligibility audit — what already passes

| F-Droid requirement | State | Evidence |
| --- | --- | --- |
| Free software licence | ✅ | MIT, `LICENSE` at repo root |
| Source available, same repo | ✅ | app + engine + actions in one repo |
| Builds from source, no prebuilt code in the APK | ✅ | no `.so`, no JNI, no JAR; only androidx/Compose (Apache-2.0) |
| Dependencies from public repos | ✅ | `google()` + `mavenCentral()` only — no JitPack, no private repo |
| No tracking, no ads, no analytics SDK | ✅ | no such dependency in `apk/app/build.gradle.kts` |
| No network access at all | ✅ | manifest declares **no `INTERNET` permission**; Termux performs every download |
| No self-updater | ✅ | app never fetches its own APK |
| Non-free dependency | ✅ (none) | Termux is GPL-3.0 and already in F-Droid |
| Toolchain | ✅ | Gradle 8.7 wrapper, AGP 8.5.2, JDK 17 — all within buildserver defaults |
| `minSdk`/`targetSdk` | ✅ | 28 / 34 |
| Gradle task | ✅ | `assembleRelease` (F-Droid re-signs; see P0-1) |

### Repo layout — decided: stay here

F-Droid builds a **subdirectory** of any repo, so the app does not need its own
repository. Everything the recipe needs already works with the monorepo:

| F-Droid feature | Use in this repo |
| --- | --- |
| `subdir: apk/app` | Gradle builds the app module in `apk/app/`, so `assembleRelease`'s output lands in `apk/app/build/outputs/apk/release/` and fdroidserver finds it without an `output:` override |
| Metadata path `fastlane/metadata/android/<locale>/` (repo root) | `fastlane/metadata/android/en-US/` — always scanned, independent of `subdir` |
| `SourceCode` / `IssueTracker` / `License` | repo root — MIT covers app and engine alike |
| `scandelete` / `scanignore` | none needed today; paths are repo-root relative, so `assets` would mean `assets/` |
| `UpdateCheckMode: Tags` with regex | `^apk-v([0-9.]+)$` ignores the `v1.x` toolkit tags |

Why not split:

- **The app is written against the engine.** `docs/CONTRACT.md` defines the event
  stream the Kotlin side parses, and the unit tests on both sides encode the same
  shapes. A second repo makes that contract something you keep in sync by hand, and
  an F-Droid build pinned to an app tag would silently run a different engine.
- **A reviewer sees the whole thing.** The app's behaviour *is* `install.sh --api`;
  in a split repo the review answer becomes "the real logic is in another project".
  Not disqualifying, but it is the question you least want to answer in an MR.
- **The build is not affected by repo size.** The buildserver clones the repo and
  builds `subdir`; 30 MB of history is nothing against a 1–2 GB VM image.
- **A split buys nothing that tags do not.** Independent release cadence is solved by
  `apk-v*` tags (P0-3), not by a second repository.

Revisit only if: the app grows its own contributors and issue tracker; the engine's
files keep needing `scandelete` exceptions; or the APK becomes a paid/commercial
product with a licence different from the engine's.

The engine fetch is pinned to the reviewed app release. `Termux.kt` derives the ref
from `BuildConfig.VERSION_NAME` (`apk-v0.1.3`), clones/downloads that tag's archive,
and writes a `.droidai-toolkit-ref` marker into the checkout. A checkout whose marker
matches the app's ref is reused without network; a stale or unmarked checkout is
replaced from the pinned tag once the download succeeds. The toolkit checkout has no
self-update of its own, so a shallow tag clone is sufficient for `--api` mode (the
piped TUI bootstrap still refreshes its own copy from `main`).

## 2. Blockers and fixes

### P0-1. Signing — fixed (option A: release unsigned)

`apk/app/build.gradle.kts` used to sign release with the **debug** key, so the recipe could
not name a stable `output:` (F-Droid builds unsigned and signs afterwards), and a
self-hosted repo would have shipped a debug-signed build.

Applied, and verified on this machine with JDK 17:

- release signing is opt-in through `keystore.properties` (gitignored); absent, the release
  build has `signingConfig = null`.
- `./gradlew :app:assembleRelease` now emits
  `app/build/outputs/apk/release/app-release-unsigned.apk` (2.26 MB, `jarsigner -verify` →
  "no manifest", `aapt2 dump badging` → `versionCode='2' versionName='0.1.1'`).

```kotlin
// apk/app/build.gradle.kts — the shape that matters, not the whole file
import java.util.Properties

val releaseKeystore: Properties? =
    rootProject.file("keystore.properties")
        .takeIf { it.exists() }
        ?.let { f -> Properties().apply { f.inputStream().use { load(it) } } }

android {
    signingConfigs { if (releaseKeystore != null) create("release") { /* storeFile … */ } }
    buildTypes {
        release {
            // null = unsigned, which is what fdroidserver expects to sign itself
            signingConfig = signingConfigs.findByName("release")
        }
    }
}
```

Option **B** (a real keystore for the GitHub APK too) is still open before the first
non-beta release; it needs only a `keystore.properties` beside `apk/`.

Either way: **the F-Droid APK cannot be installed over the sideloaded one** (different
signing key). Users must uninstall first. Say so in the release notes.

### P0-2. Binary blobs in the source tree

Committed tarballs:

- `assets/cli-dist-v0.3.1.tar.gz` (568 KB)
- `assets/paperclip-ui-dist-v0.3.1.tar.gz` (2.4 MB)

They are **Paperclip build artifacts**, referenced nowhere in `install.sh` (which only
looks for `assets/paperclip_manual_install.sh`, a path that does not exist either) and
nowhere else in the repo. `paperclip_manual_install.sh` reads them from
`$HOME/assets/`, not from the checkout. So they are dead weight *and* a
binary-blob-scanner finding.

Removed with `git rm` (history untouched — the scanner reads the checkout, not the past, so
clone size is unchanged but nothing is flagged). The stale
`assets/paperclip_manual_install.sh` candidate in `install.sh` is harmless (the path never
exists) and was left alone to keep this change out of the engine.

### P0-2. Binary blobs in the source tree — fixed

### P0-3. App versioning vs repo versioning — prepared

The repo tags are **toolkit** versions (`v1.20.0`), while the app is `0.1.3`
(versionCode 4). `UpdateCheckMode: Tags` would therefore fire on toolkit releases and
try to publish an unchanged APK.

Applied: **0.1.3 / versionCode 4** (`aapt2 dump badging` confirms), with `changelogs/4.txt`,
and the recipe pinned to the tag `apk-v0.1.3`.

1. Tag app releases separately: `apk-v0.1.2`, `apk-v0.2.0`, …
2. Bump `versionCode` for **every** submitted build (it must increase even when only
   `versionName` changes).
3. Auto-update is on from the first submission: `AutoUpdateMode: Version` with
   `UpdateCheckMode: Tags ^apk-v([0-9.]+)$`. fdroiddata's template expects this ("Releases are
   tagged and auto update is enabled unless there is a special reason"), and the regex keeps the
   `v1.x` toolkit tags out of it. The default `VercodeOperation` (`%c + 1`) matches the rule that
   `versionCode` is bumped by one per app release.

### P0-4. Listing metadata — done except the feature graphic

F-Droid needs at least the summary and full description; screenshots are what make the
app appear in the *Latest* tab and what reviewers use to understand a UI they cannot
easily run (this app is useless without Termux, so reviewers rely on screenshots).

At `fastlane/metadata/android/en-US/` (repo root; fdroidserver scans root `fastlane/`
regardless of `subdir`, and `<subdir>/fastlane/` as an alternative):

- `title.txt`, `short_description.txt` (41 chars, max 80), `full_description.txt` (1.9 KB, max 4000)
- `changelogs/1.txt`, `changelogs/2.txt` (filename = versionCode)
- `images/phoneScreenshots/1.png` Home, `2.png` Tools, `3.png` Device, `4.png` Settings —
  captured from device `JSN-L22` (API 29) over adb at 720×1560. No failure-banner shot:
  inducing one means force-stopping Termux on a live device, which kills the services
  the app exists to supervise.

Optional and still missing: `images/featureGraphic.png` (1024×500 promo banner). The app
icon is taken from the APK, so `images/icon.png` is not required.

### P1. Anti-feature: `NonFreeAdd`

The catalogue can install **n8n**, whose Sustainable Use License is not OSI-approved
(see `ATTRIBUTIONS.md`). F-Droid's definition: *"applied to apps that, although Free
Software themselves, promote other Non-Free applications or plugins."* Declaring it
proactively in the recipe is better than being told to add it. The recipe gives the
reason in F-Droid's per-locale form:

```yml
AntiFeatures:
  NonFreeAdd:
    en-US: Can install n8n, which is under the Sustainable Use License.
```

Note what does **not** apply: `NonFreeNet`, `Tracking`, `Ads`, `NonFreeDep` — the app
has no network permission, no analytics, and Termux is free software in F-Droid.

### P1. `assembleRelease` is never built in CI — fixed

`.github/workflows/lint.yml` built `assembleDebug` only, so R8/minification failures would
surface first on F-Droid's buildserver. It now also runs `assembleRelease` and asserts that
`app-release-unsigned.apk` exists — i.e. that nobody has wired the debug key back in.

### P1. `READ_EXTERNAL_STORAGE` without `maxSdkVersion`

A reviewer may ask. It is used to read `~/storage/shared/droid-ai/progress.ndjson` for
live step progress. Honest answer for the MR: it is optional (the app works without
the grant, showing elapsed time only). Two caveats to state rather than hide: the
permission has no effect from API 33, and `requestLegacyExternalStorage` is a no-op
above API 29 — so the feature is Android 9–12 only today. Add
`android:maxSdkVersion="32"` and mention it in the MR if asked.

### Not a blocker, but expect the question

*"The app does nothing until the user pastes a line into another app."* It is real:
Termux gates `RUN_COMMAND` behind `allow-external-apps`, and one app cannot flip
another app's setting. The app shows the exact line, offers a copy button, and
re-checks automatically. This was in `MaintainerNotes`, which the reviewer asked to
remove, so the constraint is stated in the MR description and here instead.

## 3. What is needed — checklist

### Repo (before submitting)

1. [x] Signing decided: **A**, release is unsigned unless `keystore.properties` exists.
       Verified: `assembleRelease` → `app-release-unsigned.apk`, `versionCode 2`.
2. [x] `git rm` the two Paperclip tarballs (history left alone). The dead
       `assets/paperclip_manual_install.sh` candidate stays in `install.sh` — harmless,
       and removing it would drag the engine into this change.
3. [x] CI now builds `assembleRelease` and asserts the APK is unsigned.
4. [ ] `README.md`: **after** the app is accepted, replace "sideloaded only / debug key"
       with the F-Droid line. Not before — it would be a false claim today.
5. [ ] `AGENTS.md` (release section): record the versionCode rule, the `apk-v*` tag
       scheme, and the signing decision.
6. [x] Screenshots: `fastlane/.../images/phoneScreenshots/{1..4}.png`. Optional
       feature graphic still missing.
7. [x] Tag app releases, e.g. `git tag -a apk-v0.1.2 -m "Droid AI 0.1.2"` and push both — the
       recipe points at that tag.

### Observed while taking screenshots

On `JSN-L22`, Home showed `Hermes 2026.9.24` in one snapshot and a bare `Hermes` (no
version) a minute later, after a refresh. The installed-tool *set* is supposed to survive
a `--fast` poll and the version evidently does not. Not an F-Droid issue, and not fixed
here — worth a look in `HomeViewModel`/`Protocol` before the listing screenshot is
regenerated.

### Submission

1. [ ] Validate the recipe:

    ```bash
    pipx install fdroidserver
    git clone --depth 1 https://gitlab.com/fdroid/fdroiddata.git
    cd fdroiddata
    cp ../droid-ai-toolkit/fdroid/dev.droidai.launcher.yml metadata/
    fdroid readmeta
    fdroid rewritemeta dev.droidai.launcher
    fdroid lint dev.droidai.launcher
    fdroid build -v -l dev.droidai.launcher     # needs ANDROID_HOME + JDK 17
    ```

2. [x] Fork `fdroiddata` on GitLab, add the metadata file, push a branch, open an MR
       titled `New app: Droid AI (dev.droidai.launcher)` — see the submission record below.
3. [ ] Answer the review: attach screenshots and state the Termux/manual-setting
       constraint up front.

Expect days-to-weeks for review, then the APK appears in the main repo signed with
F-Droid's key. Nothing else about the engine changes — `install.sh --api` is untouched
by any of this.

## 4. Submission record

Submitted **2026-11-30**, opened 17:47 UTC, closed at 18:37 UTC by `@linsui` — *"Merge Request
template is not followed"* — and reopened the same day once the template was filled in.

| | |
| --- | --- |
| Merge request | <https://gitlab.com/fdroid/fdroiddata/-/merge_requests/59911> |
| Target | `fdroid/fdroiddata` `master` |
| Source | `niyazmft/fdroiddata`, branch `add-dev.droidai.launcher` |
| App commit | `0c29042f94369017e94becde71ceb6f137478f64` (tag `apk-v0.1.2`), versionCode 3; recipe `commit` is `d2b04a9c645ba71986701f7f2b3dfc6f42f81048` (same source + `fastlane/` moved to the repo root) |
| Title | `New app: Droid AI` |
| Files | `metadata/dev.droidai.launcher.yml` only |

### The first submission was rejected in 50 minutes, for the description

The metadata was fine; the **MR template** was not used. `.gitlab/merge_request_templates/
Default.md` is mandatory, and it encodes three rules the first draft broke:

- `commit:` must be the **full 40-character hash** — a tag is explicitly disallowed.
- The metadata must not carry `Name`/`Summary`/description/images; those belong in the upstream
  repo's `fastlane/` folder. `Name` and `Summary` were removed. `AutoName` **is** required: it is
  what `fdroid checkupdates --auto` derives from the manifest, and the CI job fails on the diff if
  the metadata does not already contain it. It is not a substitute for fastlane's `title.txt` /
  `short_description.txt`, which remain the source of the display text.
- Auto-update is expected to be enabled. `UpdateCheckMode: None` became
  `AutoUpdateMode: Version` + `UpdateCheckMode: Tags ^apk-v([0-9.]+)$`.

The description is now the template verbatim, with the checklists ticked, the two exceptions
spelled out (reproducible builds not possible on an unsigned release; the fork pipeline needs
GitLab identity verification before it will create jobs), and the four screenshots embedded.

Validation, in a real `--depth 1` checkout of `fdroiddata` (9,986 metadata files, so
`config/categories.yml`, `config/antifeatures.yml` and the category icons are all present) with
`fdroidserver` 2.4.6:

- `fdroid lint dev.droidai.launcher` → **exit 0, no findings**.
- `fdroid rewritemeta` → **byte-identical**, i.e. the committed file is already in canonical
  form (which is why it has no comments: `rewritemeta` strips them).

Two traps that cost time:

- A bare directory is not enough to lint: the category and anti-feature lists come from the
  checkout, so `fdroid lint` outside one reports `Development`, `System` and `NonFreeAdd` as
  invalid. False alarm — do not "fix" the recipe for it.
- Our fork's MR pipeline used to report **failed with zero jobs** (no stages, empty test report).
  The cause was GitLab's anti-abuse gate, not `app_verification_rules`: the CI lint API returns
  `Identity verification is required in order to run CI jobs`. After verifying the account at
  <https://gitlab.com/-/identity_verification> the same pipeline created all nine jobs and ran
  them in a fork. So a zero-job pipeline is an account problem first — check
  `POST /projects/:id/ci/lint` before blaming the config.
- Once the jobs ran, two recipe errors surfaced that no local lint catches: a missing
  `AutoName` (`fdroid checkupdates --auto` rewrites the metadata and the job fails on the diff)
  and a stale `scandelete: [assets]` (`ERROR: Unused scandelete path` — the entry only suppresses
  a file that trips the scanner, and `assets/Cover.png` never does).

### Review round: 0.1.2, the old build, and `fdroid rewritemeta` (2026-12-18)

`@linsui` reviewed the 0.1.2 update and asked for three things: remove the old version, add
the reasons for the AntiFeatures (in the per-locale mapping shown above), and fix the
pipeline. The pipeline failure was the `fdroid rewritemeta` job: canonical output puts a
blank line between two `Builds` entries, and the file lacked it before `- versionName: 0.1.2`.
Removing the 0.1.1 entry left one build, so the file is now byte-identical after
`fdroid rewritemeta` and `fdroid lint` exits 0 against master with fdroidserver 2.4.6.
The metadata keeps only version 0.1.2 / versionCode 3 (commit
`0c29042f94369017e94becde71ceb6f137478f64`).

Still open: their review, and the README flip that happens only once the package appears in the
repo (README currently says to sideload the release APK, which stays true until then).

### Review round: MaintainerNotes, subdir/output, and the GitHub APK (2026-12-18/19)

`@linsui` asked for three more things after the 0.1.2 metadata update:

1. **Remove `MaintainerNotes`.** Removed from the recipe; the notes about Termux, the
   manual `allow-external-apps` setting and the unsigned release now live in the MR
   description and this document.
2. **“Set the subdir and remove the output. The subdir should be set to the path where
   the build directory will be generated in.”** The recipe now has `subdir: apk/app` and
   no `output:`. `apk/app` is the Gradle app module — the directory containing
   `build/outputs/apk/release/app-release-unsigned.apk` — which is exactly where
   fdroidserver's Gradle auto-detection looks (`<subdir>/build/outputs/apk/release/`).
3. **“The github apk is unsigned?”** No: the GitHub release asset `droid-ai-0.1.2.apk`
   is a **debug-signed** `assembleDebug` build for sideloading (verified with
   `apksigner`: APK Signature Scheme v2, certificate `CN=Android Debug`, and
   `application-debuggable=true`). What is unsigned is the F-Droid `assembleRelease`
   output (`app-release-unsigned.apk`), which F-Droid signs with its own key. The two
   APKs use different signing keys, so switching between them needs an uninstall. The
   MR description and README now say this explicitly.

**Fastlane move (commit `d2b04a9c645ba71986701f7f2b3dfc6f42f81048`).** Changing `subdir`
from `apk` to `apk/app` would make fdroidserver skip `apk/fastlane/metadata/android/en-US/`:
`update.py` only accepts fastlane metadata at the repo root or under `<subdir>/fastlane/`.
The listing metadata was therefore moved to the repo root `fastlane/metadata/android/en-US/`
(the location it scans regardless of `subdir`), and the recipe `commit:` was pinned to that
commit. Only the fastlane folder moved; the app source at that commit is otherwise identical
to `apk-v0.1.2`.

### Review round: 0.1.3 and the fresh-Termux test report (2026-12-26)

`@zengtao227` tested the 0.1.2 APK from the MR's `fdroid build` job on a clean Android 15
emulator and reported three classes of defect; these are fixed in 0.1.3:

1. **Release build crash.** Lifecycle 2.8.2 + Compose BOM 2024.06.00 + R8 threw
   `CompositionLocal LocalLifecycleOwner not present` on every start. Both lifecycle
   artifacts are now 2.8.3 (the version whose release notes fix Compose ≤1.6 under code
   shrinking). A minified release build was installed and launched on device to verify.
2. **Setup copy and unpinned engine.** Setup does download `jq`, `git`/`curl`/`tar` and
   the toolkit before any tool is chosen; the permission-screen string, Fastlane
   `full_description.txt` and README now say so. `Termux.kt` now pins the toolkit fetch
   to `apk-v<versionName>` and refreshes a checkout whose marker does not match.
3. **Fresh Termux could not install/start tools.**
   - `requires.tools` named `node`/`pnpm` but nothing provisioned them. New
     `step_ensure_node` / `step_ensure_pm2` steps now install Node.js, pnpm (9.15.4) and
     PM2 on demand; they are wired into the pnpm install specs and every start/PM2 spec.
   - PM2 was only installable from the TUI menu. The start actions and service actions
     now ensure it first.
   - Nanobot's hard `has_matching_jiter_wheel` preflight dead-locked a fresh device before
     its deps step could install Python. It is replaced by an installable path: the deps
     step installs Python, Rust and build tools, pip reuses `~/.hermes/wheel-cache` when a
     matching wheel exists, and otherwise builds from source.
   - Package steps use `droidai_pkg_install` (pkg → apt fallback, refreshed index,
     `--force-confold`), the app bootstrap validates commands by running them and can
     run `apt full-upgrade` when an installed command still fails, and the README no
     longer claims `nodejs` is preinstalled in Termux.

The 0.1.3 release commit is `93baa0ca4b3bd20a963b3a698babaee331dd823c` (tags `v1.20.0` and
`apk-v0.1.3`); the recipe points at that full hash with `versionCode: 4`.

## 5. Faster alternatives while the MR is in review

- **Self-hosted F-Droid repo** (`fdroidserver` + a GitHub Pages `fdroid/repo`): you
  control signing and timing, and the F-Droid client can subscribe to it. ~1 hour of
  setup; the metadata file and fastlane text above are reused unchanged.
- **IzzyOnDroid** (`gitlab.com/IzzyOnDroid/repo`): third-party repo with a short
  review, accepts apps built from source. Good bridge for a beta; the main-repo MR can
  proceed in parallel.

[ip]: https://f-droid.org/docs/Inclusion_Policy/
[bmr]: https://f-droid.org/docs/Build_Metadata_Reference/
[af]: https://f-droid.org/docs/Anti-Features/
[desc]: https://f-droid.org/docs/All_About_Descriptions_Graphics_and_Screenshots/
