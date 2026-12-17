package dev.droidai.launcher

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle

/**
 * "1m 20s" — a phone install is measured in minutes, so seconds alone are not enough.
 *
 * Kept as arithmetic rather than a string resource: it is two numbers and a unit, and a
 * translated format would need arguments at every call site (this is called from a plain
 * function, not from a composable).
 */
private fun elapsedText(seconds: Long): String =
    if (seconds < 60) "${seconds}s" else "${seconds / 60}m ${seconds % 60}s"

@Composable
internal fun Home(
    vm: HomeViewModel,
    notificationsGranted: Boolean,
    onRequestNotifications: () -> Unit,
    onRequestStorage: () -> Unit,
) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val s by vm.state.collectAsStateWithLifecycle()
    val retainRaw by Prefs.retainRaw.collectAsStateWithLifecycle()
    val supervisorOn by Prefs.supervisorEnabled.collectAsStateWithLifecycle()
    val installedKnown by Prefs.installedTools.collectAsStateWithLifecycle()
    val failedTools by Prefs.failedTools.collectAsStateWithLifecycle()
    val notificationAsked by Prefs.notificationAsked.collectAsStateWithLifecycle()
    // Home is composed during a warm start while the probe is still running, so it needs
    // the gate's state too — to know when it is safe to start the supervisor.
    val probeState by Gate.probe.collectAsStateWithLifecycle()
    val accessAllowed by Gate.permissionGranted.collectAsStateWithLifecycle()

    // rememberSaveable: a rotation or a process death used to drop the user back on
    // Overview with the sub-screen closed and the scroll position lost.
    var showRawScreen by rememberSaveable { mutableStateOf(false) }
    var showSettings by rememberSaveable { mutableStateOf(false) }
    var showPhone by rememberSaveable { mutableStateOf(false) }
    var tabName by rememberSaveable { mutableStateOf(Tab.HOME.name) }
    var showFailureDetails by rememberSaveable { mutableStateOf(false) }
    val snackbar = remember { SnackbarHostState() }
    // A link out of the app (Termux:Boot on F-Droid). `openUrl` is MainActivity's, and this
    // composable is not inside it, so the same three lines live here.
    val openExternal: (String) -> Unit = { url ->
        runCatching {
            context.startActivity(
                Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }
    val tab = Tab.valueOf(tabName)

    // The supervisor is what puts a permanent notification in the shade, so it is the user's
    // call (Settings → Startup & Services). Off must also remove the notification, not just
    // stop polling.
    //
    // Bound to STARTED, not to composition: a Composition outlives STOP, and starting a
    // foreground service while the app is in the background is not allowed (and used to be
    // swallowed by a bare runCatching). Gated on the probe having resolved, because starting
    // it during CHECKING let its `status --fast` poll win the transport slot ahead of the
    // startup probe.
    LaunchedEffect(supervisorOn, probeState, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            try {
                when {
                    !supervisorOn -> SupervisorService.stop(context)
                    probeState != Probe.CHECKING -> SupervisorService.start(context)
                }
            } catch (e: Exception) {
                // ForegroundServiceStartNotAllowedException, chiefly. Say so instead of
                // pretending the notification is being maintained.
                Log.w(TAG, "could not start the status service", e)
                vm.say("Android would not start the status service. Try again with the app open.")
            }
        }
    }

    // Live progress needs one read permission; ask when there is finally something to show,
    // and only once per process (a denied prompt must not come back on every install).
    var storageAsked by remember { mutableStateOf(false) }
    LaunchedEffect(s.running) {
        if (s.running && !storageAsked && !Progress.canRead(context)) {
            storageAsked = true
            onRequestStorage()
        }
    }

    // On API 33+ the supervisor's notification is invisible without this grant, which
    // silently defeats the only thing it exists for. Asked in context, once.
    LaunchedEffect(supervisorOn, notificationsGranted, notificationAsked) {
        if (supervisorOn && !notificationsGranted && Build.VERSION.SDK_INT >= 33 && !notificationAsked) {
            Prefs.setNotificationAsked()
            onRequestNotifications()
        }
    }

    // One-shot messages: a completion must be shown once, not re-shown after a rotation.
    LaunchedEffect(lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            vm.notices.collect { snackbar.showSnackbar(it) }
        }
    }

    // Opening Packages is an explicit ask for the tool list: allow one more attempt if the
    // first one was lost to a busy transport (see HomeViewModel.onCatalogScreenOpened).
    //
    // It is also the one screen that shows tool versions, so it is where the slow, full read
    // belongs — app launch and resume only need `--fast` (HomeViewModel.onToolsScreenOpened).
    LaunchedEffect(tab) {
        if (tab == Tab.TOOLS) {
            vm.onCatalogScreenOpened()
            vm.onToolsScreenOpened()
        }
    }

    // Sub-screens are pushed, not tab-switched: Settings is behind the gear (and raw output
    // behind Settings → Diagnostics), the device facts behind the phone name in the header.
    // Back must pop one level, never quit the app.
    BackHandler(enabled = showRawScreen) { showRawScreen = false }
    BackHandler(enabled = !showRawScreen && showPhone) { showPhone = false }
    BackHandler(enabled = !showRawScreen && !showPhone && showSettings) { showSettings = false }

    Scaffold(
        snackbarHost = { SnackbarHost(snackbar) },
        // A sub-screen is a full-page detour, so it has no tab bar: offering one would only
        // invite leaving the page you just opened.
        // The bar is on every screen, always. It used to disappear on Settings, the device facts
        // and the raw output — so the one place a thumb goes to move between screens vanished
        // exactly on the screens that are not the tabs, and Back was the only way out.
        bottomBar = {
            SoftTabBar(
                current = tab,
                // A sub-screen owns the highlight: Raw Output is reached from Settings, so it
                // belongs to Settings rather than to the tab underneath.
                onSettings = showSettings || showRawScreen,
                onPhone = showPhone,
                onSelect = {
                    tabName = it.name
                    showSettings = false
                    showPhone = false
                    showRawScreen = false
                },
                onOpenPhone = {
                    showSettings = false
                    showRawScreen = false
                    showPhone = true
                },
                onSettingsClick = {
                    showPhone = false
                    showRawScreen = false
                    showSettings = true
                },
            )
        },
    ) { pad ->
        // One header, one place, on every screen.
        //
        // Settings and the device facts used to swap in their own: an arrow and a page name,
        // no device line, no refresh. Side by side with Home and Tools that reads as a different
        // app, and the arrow duplicated navigation the bar below already offers — with the bar
        // visible everywhere, a back arrow is a second way to do the same thing.
        Column(Modifier.padding(pad).fillMaxSize()) {
            AppHeader(
                detail =
                    s.snapshot?.let {
                        // Model only. The arch used to sit here too, which is a word a
                        // non-technical reader cannot use; it is in the device facts.
                        it.device.model
                    } ?: "Termux is ready.",
                age = if (s.snapshot != null && s.checkedAt > 0L) clockShort(s.checkedAt) else null,
                onRefresh = { vm.refresh() },
            )

            PinnedBanners(
                state = s,
                onDetails = { showFailureDetails = true },
                onDismiss = { vm.dismissFailure() },
                onDismissSetup = { vm.dismissSetup() },
            )

            Box(Modifier.weight(1f)) {
                when {
                    showRawScreen ->
                        RawOutputScreen(
                            raw = if (retainRaw) s.raw else "",
                            retained = retainRaw,
                        )

                    showPhone -> PhoneScreen(snapshot = s.snapshot)

                    showSettings ->
                        // SettingsScreen has no scroller of its own, so the page provides one.
                        Column(Modifier.verticalScroll(rememberScrollState())) {
                            SettingsScreen(
                                snapshot = s.snapshot,
                                running = s.running,
                                notificationsGranted = notificationsGranted,
                                foreign = s.foreign,
                                onRefresh = { vm.refresh() },
                                onRecheckPermission = {
                                    Gate.refresh(context)
                                    Termux.probe(context)
                                },
                                onRequestNotifications = onRequestNotifications,
                                onRunAction = { id ->
                                    val label =
                                        if (id == "service.boot") {
                                            "Setting up after reboot"
                                        } else {
                                            "Removing the old pnpm project"
                                        }
                                    vm.runConfirmed(id, label)
                                },
                                onCheckAgain = {
                                    vm.refreshForeign()
                                    Gate.refresh(context)
                                    Termux.probe(context)
                                },
                                onOpenRawOutput = { showRawScreen = true },
                                onTestBoot = { vm.testBoot() },
                                onOpenBootApp = { openExternal("https://f-droid.org/packages/com.termux.boot/") },
                            )
                        }

                    else ->
                        Column(
                            Modifier
                                .verticalScroll(rememberScrollState())
                                .padding(horizontal = 16.dp, vertical = 8.dp),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            when (tab) {
                                Tab.HOME ->
                                    HomeBody(
                                        snapshot = s.snapshot,
                                        services = s.snapshot?.services.orEmpty(),
                                        steps = s.steps,
                                        installedKnown = installedKnown,
                                        actions = s.actions,
                                        running = s.running,
                                        failedTools = failedTools,
                                        onChooseTool = { tabName = Tab.TOOLS.name },
                                        onRestartEverything = {
                                            vm.runService(
                                                "service.resurrect",
                                                null,
                                                "Restarting services",
                                            )
                                        },
                                        onRun = { action -> vm.onRun(action) },
                                    )

                                Tab.TOOLS ->
                                    PackagesScreen(
                                        snapshot = s.snapshot,
                                        actions = s.actions,
                                        running = s.running,
                                        knownInstalled = installedKnown,
                                        failedTools = failedTools,
                                        onRun = { action -> vm.onRun(action) },
                                        onOpenUrl = openExternal,
                                    )
                            }
                        }
                }
            }
        }
    }

    s.failure?.takeIf { showFailureDetails && it.details.isNotEmpty() }?.let { f ->
        AlertDialog(
            onDismissRequest = { showFailureDetails = false },
            title = { Text(f.headline) },
            text = {
                Column(
                    Modifier.verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    f.details.forEach { line ->
                        Text(
                            line,
                            style = MaterialTheme.typography.bodySmall,
                            // Monospace: these are command lines and paths, and the
                            // alignment carries information (the apt "E:" prefix, the
                            // pnpm progress columns).
                            fontFamily = FontFamily.Monospace,
                        )
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showFailureDetails = false }) { Text(stringResource(R.string.home_close)) }
            },
            // The dialog replays the last 12 lines of the failing step; the rest of the stream
            // is in Advanced → Diagnostics. Sending the reader there from the evidence is the
            // difference between "here is why" and "here is why, and here is everything".
            dismissButton = {
                TextButton(onClick = {
                    showFailureDetails = false
                    showRawScreen = true
                }) { Text(stringResource(R.string.home_open_full_output)) }
            },
        )
    }

    s.capacity?.let { a ->
        AlertDialog(
            onDismissRequest = { vm.cancelCapacity() },
            title = { Text(stringResource(R.string.home_this_device_may_not_fit, a.title)) },
            text = {
                Text(
                    (
                        if (a.minMemMb > 0) {
                            "${a.title} asks for ${a.minMemMb} MB free memory; this device has ${s.snapshot?.device?.memAvailableMb ?: 0} MB.\n\n"
                        } else {
                            ""
                        }
                    ) +
                        (
                            if (a.minDiskMb > 0) {
                                "It asks for ${a.minDiskMb} MB free storage; this device has ${s.snapshot?.device?.diskFreeMb ?: 0} MB.\n\n"
                            } else {
                                ""
                            }
                        ) +
                        "Installing anyway usually ends with Android killing it part-way. Close something and tap Refresh first, or continue at your own risk.",
                )
            },
            confirmButton = {
                TextButton(onClick = { vm.confirmCapacity() }) { Text(stringResource(R.string.home_install_anyway)) }
            },
            dismissButton = {
                TextButton(onClick = { vm.cancelCapacity() }) { Text(stringResource(R.string.home_cancel)) }
            },
        )
    }

    s.pending?.let { a ->
        AlertDialog(
            onDismissRequest = { vm.cancelPending() },
            title = { Text(a.title) },
            text = { Text(a.summary + "\n\nThis cannot be undone.") },
            confirmButton = {
                TextButton(onClick = { vm.confirmPending() }) { Text(stringResource(R.string.home_confirm)) }
            },
            dismissButton = {
                TextButton(onClick = { vm.cancelPending() }) { Text(stringResource(R.string.home_cancel)) }
            },
        )
    }
}

/**
 * The running banner and the failure banner, pinned above whatever screen is open.
 *
 * Both used to live inside the Home tab's column, so an install started from Advanced hid the
 * "Working…" line — the only sign the tap did anything — and a failure raised there stayed
 * invisible until the user navigated back.
 */
@Composable
private fun PinnedBanners(
    state: HomeState,
    onDetails: () -> Unit,
    onDismiss: () -> Unit,
    onDismissSetup: () -> Unit,
) {
    if (state.running) {
        Box(Modifier.padding(horizontal = 16.dp)) {
            WorkingBanner(
                label = state.runLabel,
                elapsedSeconds = state.elapsedSeconds,
                step = state.progress,
            )
        }
    }

    state.failure?.let { f ->
        Box(Modifier.padding(horizontal = 16.dp)) {
            Row(
                Modifier.fillMaxWidth().padding(vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    f.headline,
                    color = MaterialTheme.colorScheme.error,
                    style = MaterialTheme.typography.bodyMedium,
                    modifier =
                        Modifier
                            .weight(1f)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                )
                if (f.details.isNotEmpty()) {
                    Text(
                        stringResource(R.string.home_details),
                        color = MaterialTheme.colorScheme.error,
                        style = MaterialTheme.typography.labelLarge,
                        modifier =
                            Modifier
                                .clickable(onClickLabel = stringResource(R.string.home_show_what_failed)) {
                                    onDetails()
                                }.padding(vertical = 4.dp, horizontal = 4.dp),
                    )
                }
                Text(
                    stringResource(R.string.home_dismiss),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    style = MaterialTheme.typography.labelLarge,
                    modifier =
                        Modifier
                            .clickable(onClickLabel = stringResource(R.string.home_dismiss_the_failure)) {
                                onDismiss()
                            }.padding(vertical = 4.dp, horizontal = 4.dp),
                )
            }
        }
    }

    state.setup?.let { setup ->
        SetupBanner(setup = setup, onDismiss = onDismissSetup)
    }
}

/**
 * n8n's LAN address and one-time setup password, pinned after the LAN step succeeds.
 *
 * The password exists only until the owner account is created, and the engine can print it
 * only to a log file the app cannot read — this banner is the app's copy. Copy puts the
 * URL and password on the clipboard together, because the first visit asks for both.
 */
@Composable
private fun SetupBanner(
    setup: Protocol.SetupInfo,
    onDismiss: () -> Unit,
) {
    val clipboard = LocalClipboardManager.current
    var copied by remember { mutableStateOf(false) }
    Box(Modifier.padding(horizontal = 16.dp)) {
        Column(
            Modifier.fillMaxWidth().padding(vertical = 4.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    stringResource(R.string.home_n8n_ready),
                    style = MaterialTheme.typography.titleSmall,
                    modifier = Modifier.weight(1f),
                )
                Text(
                    stringResource(if (copied) R.string.home_copied else R.string.home_copy),
                    style = MaterialTheme.typography.labelLarge,
                    modifier =
                        Modifier
                            .clickable {
                                clipboard.setText(
                                    AnnotatedString(
                                        buildString {
                                            append(setup.url)
                                            setup.password?.let {
                                                append('\n')
                                                append(it)
                                            }
                                        },
                                    ),
                                )
                                copied = true
                            }.padding(vertical = 4.dp, horizontal = 4.dp),
                )
                Text(
                    stringResource(R.string.home_dismiss),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier =
                        Modifier
                            .clickable(onClick = onDismiss)
                            .padding(vertical = 4.dp, horizontal = 4.dp),
                )
            }
            Text(setup.url, style = UiType.meta, color = MaterialTheme.colorScheme.onSurfaceVariant)
            setup.password?.let {
                Text(
                    stringResource(R.string.home_setup_password, it),
                    style = MaterialTheme.typography.bodySmall,
                    fontFamily = FontFamily.Monospace,
                )
            }
        }
    }
}

/**
 * Home: one sentence of state and one button.
 *
 * Everything the old Overview put here — the eleven-row device table, per-service Stop/Restart,
 * the Security panel, raw output — is in Advanced (Settings → Advanced). What is left is what a
 * person can act on before knowing what `aarch64` means: whether it is running, and what to do
 * next.
 *
 * "Last run" stays because it is the only confirmation that an install or restart finished, and
 * a completion message that scrolled away is not a record.
 */
@Composable
private fun HomeBody(
    snapshot: Protocol.Snapshot?,
    services: List<Protocol.Service>,
    steps: List<Protocol.Step>,
    installedKnown: Set<String>,
    actions: List<Protocol.Action>,
    running: Boolean,
    failedTools: Set<String>,
    onChooseTool: () -> Unit,
    onRestartEverything: () -> Unit,
    onRun: (Protocol.Action) -> Unit,
) {
    val servicesUp = snapshot?.services?.count { it.status == "online" } ?: 0
    val installed =
        maxOf(
            snapshot?.installedKeys()?.size ?: 0,
            installedKnown.size,
        )
    val verdict =
        HomeSummary.verdict(
            installed = installed,
            running = servicesUp,
            needsAttention = failedTools.isNotEmpty(),
        )
    val action = HomeSummary.action(verdict)

    Text(
        HomeSummary.headline(verdict, servicesUp),
        style = MaterialTheme.typography.headlineSmall,
    )
    Text(
        HomeSummary.detail(verdict),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    action?.let {
        Button(
            onClick = {
                when (it) {
                    HomeSummary.Action.CHOOSE_TOOL -> onChooseTool()
                    HomeSummary.Action.RESTART_EVERYTHING -> onRestartEverything()
                }
            },
            shape = CircleShape,
            enabled = !running,
            modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(top = 8.dp),
        ) { Text(HomeSummary.actionLabel(it), style = UiType.pill) }
    }

    // F28: on a device with nothing installed, one recommended tool with a one-line "what
    // this gives you". A wall of eight cards is a decision; one card is a next step. It is
    // deliberately absent once anything is installed — the Tools tab is the list.
    if (verdict == HomeSummary.Verdict.NOTHING_INSTALLED) {
        val recommended =
            actions.firstOrNull { it.id == RECOMMENDED_TOOL } ?: actions.firstOrNull { !it.destructive }
        recommended?.let { action ->
            Section(stringResource(R.string.home_recommended))
            Panel {
                Text(action.title, style = MaterialTheme.typography.titleMedium)
                Text(
                    action.summary.ifBlank { "The one most people start with." },
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                UiPill(
                    label = stringResource(R.string.home_install),
                    enabled = !running,
                    onClick = { onRun(action) },
                )
            }
        }
    }

    // Home used to end here, on every device with everything running: a headline, a sentence
    // and empty space. "1 tool running" is a verdict, not information — a reader could not tell
    // *which* tool, or how much of the phone it was using, without going to another screen.
    // These two panels are painted from the snapshot the app already holds, so they are as
    // fresh as the last read and cost nothing extra: they simply do not update every second,
    // which was never the point.
    if (services.isNotEmpty()) {
        Section(stringResource(R.string.home_running_now))
        Panel {
            services.forEach { sv ->
                RunningRow(sv)
            }
            UiPill(
                label = HomeSummary.actionLabel(HomeSummary.Action.RESTART_EVERYTHING),
                enabled = !running,
                ghost = true,
                onClick = onRestartEverything,
            )
        }
    } else if (verdict != HomeSummary.Verdict.NOTHING_INSTALLED) {
        Section(stringResource(R.string.home_running_now))
        Panel {
            Text(
                stringResource(R.string.home_nothing_running_yet),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }

    val installedTools = snapshot?.tools
    if (installedTools != null && installed > 0) {
        Section(stringResource(R.string.home_installed))
        Panel {
            ToolLine("OpenClaw", installedTools.openclaw, services, running = "openclaw")
            ToolLine("Hermes", installedTools.hermes, services, running = "hermes")
            ToolLine("n8n", installedTools.n8n, services, running = "n8n")
        }
    }

    // The last run's steps are gone from Home: a finished run's step list is a receipt, and
    // reading it here competed with what is happening *now*. The failure banner still replays
    // the failing step's own output, and the whole stream is in Settings → Diagnostics.
    if (steps.isNotEmpty() && running) {
        Section(stringResource(R.string.home_last_run))
        Panel {
            steps.forEach { step -> StepRow(step) }
        }
    }
}

/**
 * One running service: name, what it is costing, and whether it is actually up.
 *
 * The memory figure is the reason this row exists — "running" can mean 40 MB or 600 MB, and on
 * a phone that kills background apps the second number is the one that explains tomorrow.
 */
@Composable
private fun RunningRow(sv: Protocol.Service) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(sv.name, style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
        Text(
            stringResource(R.string.home_mb_restarts, sv.memMb, sv.restarts),
            style = UiType.meta,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Spacer(Modifier.width(8.dp))
        StatusChip(sv.status == "online")
    }
}

/**
 * One installed tool on Home: what version, and whether it is among the running services.
 *
 * `version` is blank when the tool did not answer or the last read was `--fast`; the row then
 * says only what it knows rather than inventing a version or claiming the tool is missing.
 */
@Composable
private fun ToolLine(
    name: String,
    version: String,
    services: List<Protocol.Service>,
    running: String,
) {
    val short = Format.toolVersion(version)
    val up = services.any { it.name == running && it.status == "online" }
    if (short.isBlank() && version.isBlank() && !up) return
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(name, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
        if (short.isNotBlank()) {
            Text(
                short,
                style = UiType.meta,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Spacer(Modifier.width(8.dp))
        }
        UiState(
            text = stringResource(if (up) R.string.home_running else R.string.home_stopped),
            tone = if (up) StateTone.OK else StateTone.PLAIN,
        )
    }
}

/**
 * The one tool offered on an empty device.
 *
 * OpenClaw because it is what this toolkit is built around: a gateway that answers in a chat
 * app, which is the shortest path from "I installed this app" to "something works".
 */
private const val RECOMMENDED_TOOL = "openclaw.install"

/**
 * What is happening, and for how long.
 *
 * A background RUN_COMMAND only reports at the end, so the engine cannot stream step
 * names to the UI. Silence for forty minutes reads as "frozen", so the banner states
 * the work and the elapsed time. The long-run advice appears only after 20 s: a status
 * refresh takes eight seconds, and explaining "this can take 40 minutes" to someone
 * who is waiting eight would be its own kind of wrong.
 */
@Composable
private fun WorkingBanner(
    label: String,
    elapsedSeconds: Long,
    step: Progress.Step? = null,
) {
    val accent = Skin.palette.accent
    Surface(
        color = MaterialTheme.colorScheme.surface,
        contentColor = MaterialTheme.colorScheme.onSurface,
        shape = MaterialTheme.shapes.medium,
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
        modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
    ) {
        Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = accent)
                Text(
                    if (label.isBlank()) "Working…" else label,
                    style = MaterialTheme.typography.titleSmall,
                    modifier = Modifier.padding(start = 10.dp).weight(1f),
                )
                Text(
                    elapsedText(elapsedSeconds),
                    style = UiType.meta,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            LinearProgressIndicator(Modifier.fillMaxWidth(), color = accent)
            // The live step, when the engine can publish one (Task 17). Absent is normal: it
            // needs shared storage, and the elapsed time above already answers "is it alive".
            if (step != null) {
                Text(
                    Progress.label(step),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurface,
                )
            }
            if (elapsedSeconds >= 20) {
                Text(
                    stringResource(R.string.home_still_working_this_is_normal_for),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

/**
 * A step's outcome, spelled out rather than spelled with a glyph.
 *
 * `✔ Collect device status` was read by TalkBack as "heavy check mark Collect device
 * status" — and a reader who cannot see the colour had no other cue for "failed".
 */
@Composable
private fun StepRow(s: Protocol.Step) {
    val word =
        when (s.state) {
            "ok" -> "Done"
            "failed" -> "Failed"
            "skipped" -> "Skipped"
            else -> "Running"
        }
    val took = if (s.ms >= 1000) "  (${s.ms / 1000}s)" else ""
    Text(
        stringResource(R.string.home_text, word, s.title, took),
        style = MaterialTheme.typography.bodySmall,
        color =
            if (s.state == "failed") {
                MaterialTheme.colorScheme.error
            } else {
                MaterialTheme.colorScheme.onSurface
            },
        modifier = Modifier.fillMaxWidth().semantics { stateDescription = word },
    )
}
