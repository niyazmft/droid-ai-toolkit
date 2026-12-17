package dev.droidai.launcher

import android.Manifest
import android.content.ComponentCallbacks2
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.filled.Home
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow

class MainActivity : ComponentActivity() {
    /**
     * The screen state holder. Survives a rotation, which is what stopped the step list,
     * the raw output and the failure banner from being dropped on every config change.
     */
    private val vm: HomeViewModel by viewModels()

    /**
     * Whether the supervisor may post its notification.
     *
     * On API 33+ this is a runtime grant, and without it a foreground-service notification is
     * invisible — the supervisor would keep working and telling nobody. Held here so the
     * permission result and `onResume` both refresh the same value the screens read.
     */
    private val notificationsGranted = MutableStateFlow(false)

    /** A stopped-tool notification asked to open this tool's card. */
    private var deepLinkTool by mutableStateOf<String?>(null)

    private val permissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) {
            Gate.refresh(this)
            Termux.probe(this)
        }

    /**
     * Read the engine's live progress file (Task 17).
     *
     * Asked the first time a run starts, not at launch: the permission buys one thing — the
     * step line inside the running banner — and a prompt on first open would ask for it before
     * the user has any idea what it is for.
     */
    private val storageLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) {
            // Nothing to do on the result: the banner reads the file on its next tick, and an
            // unchanged elapsed-time banner is a correct fallback.
        }

    private val notificationLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) {
            // Asked once: Prefs.setNotificationAsked() ran before the dialog opened, so a
            // denial is respected and the user can still turn it on from Settings → Apps.
            refreshNotifications()
            // Re-start the supervisor so it re-posts: the first post happened while the
            // permission was missing, and an unchanged status never re-notifies by itself.
            if (notificationsGranted.value) SupervisorService.start(this)
        }

    /** Set once a probe has failed, so returning from Termux re-checks by itself. */
    private var recheckOnResume = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Edge-to-edge: the design draws its own header rule against the status bar rather
        // than leaving a grey system strip above a page that is not grey.
        enableEdgeToEdge()
        Prefs.init(this)
        Runner.attach(this)
        Gate.refresh(this)
        refreshNotifications()
        deepLinkTool = intent?.getStringExtra(EXTRA_TOOL)
        Log.i(TAG, "opened with tool=${deepLinkTool ?: "-"}")
        setContent {
            val mode by Prefs.themeMode.collectAsStateWithLifecycle()
            val dark =
                when (mode) {
                    Prefs.THEME_LIGHT -> false
                    Prefs.THEME_DARK -> true
                    else -> isSystemInDarkTheme()
                }
            DroidTheme(darkTheme = dark) {
                // The bars are transparent now, so their icon colour is our decision, not
                // the system's: over a graphite page they must go light, over paper dark.
                SideEffect { applyBarAppearance(dark) }
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) { Root() }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        deepLinkTool = intent.getStringExtra(EXTRA_TOOL)
    }

    private fun applyBarAppearance(dark: Boolean) {
        WindowCompat.getInsetsController(window, window.decorView).apply {
            isAppearanceLightStatusBars = !dark
            isAppearanceLightNavigationBars = !dark
        }
    }

    override fun onResume() {
        super.onResume()
        Gate.refresh(this)
        refreshNotifications()

        // Coming back from Termux, or from the system permission dialog, is the moment the
        // user has just done what we asked. Re-check automatically instead of making them
        // find a "Retry" button and press it.
        val returningFromSetup = recheckOnResume
        if (returningFromSetup && Gate.termuxInstalled.value && Gate.permissionGranted.value) {
            recheckOnResume = false
            Termux.probe(this)
            return
        }

        // Opening the app is the one moment a check costs nothing extra. Refresh only when
        // the data is actually stale and nothing else is in flight, so this cannot quietly
        // become a timer by another name.
        if (!returningFromSetup &&
            Gate.probe.value == Probe.READY &&
            !Runner.running.value &&
            System.currentTimeMillis() - Prefs.lastStatusAt.value > RESUME_REFRESH_MS
        ) {
            Termux.probe(this)
        }
    }

    private fun markRecheck() {
        recheckOnResume = true
    }

    private fun requestPermission() = permissionLauncher.launch(Termux.PERMISSION)

    private fun requestNotifications() = notificationLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)

    private fun requestStorage() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            storageLauncher.launch(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
    }

    private fun refreshNotifications() {
        notificationsGranted.value =
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
    }

    /**
     * Android is short on memory and this process is the only thing watching Termux.
     *
     * The raw log is the one large buffer the screens keep, and it can always be re-read; the
     * process cannot be resurrected. `TRIM_MEMORY_RUNNING_LOW` is the level at which the
     * system is telling us to give something back now.
     */
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) vm.trimMemory()
    }

    private fun openUrl(url: String) {
        runCatching {
            startActivity(
                Intent(Intent.ACTION_VIEW, Uri.parse(url))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }

    @Composable
    private fun Root() {
        val termux by Gate.termuxInstalled.collectAsStateWithLifecycle()
        val permission by Gate.permissionGranted.collectAsStateWithLifecycle()
        val probe by Gate.probe.collectAsStateWithLifecycle()
        val detail by Gate.detail.collectAsStateWithLifecycle()
        val message by Gate.message.collectAsStateWithLifecycle()
        val fix by Gate.fix.collectAsStateWithLifecycle()
        val readyBefore by Prefs.termuxReady.collectAsStateWithLifecycle()
        val notifGranted by notificationsGranted.collectAsStateWithLifecycle()

        // Home() is a sibling of the gate screens in the `when` below, so a transient
        // READY -> CHECKING -> UNREACHABLE probe makes it leave composition — and its
        // rememberSaveable state (tab, raw sub-screen, search, collapse flags) went with it.
        // That is the "the tab jumps back to Overview after unlocking the phone" report from
        // both test devices. A holder keeps the state keyed by screen, not by composition.
        val screens = rememberSaveableStateHolder()

        // Retry until the probe resolves.
        //
        // One send was not enough: the supervisor polls through the same single transport
        // slot, so the startup probe could be skipped entirely and the gate would sit on
        // CHECKING forever. A skipped send used to be indistinguishable from a slow one.
        LaunchedEffect(termux, permission) {
            if (!termux || !permission) return@LaunchedEffect
            while (Gate.probe.value == Probe.CHECKING) {
                if (!Runner.running.value) Termux.probe(this@MainActivity)
                delay(1500)
            }
        }

        when {
            !termux ->
                Setup(
                    title = stringResource(R.string.home_install_termux_first),
                    body =
                        stringResource(R.string.home_droid_ai_runs_your_ai_tools),
                    note =
                        stringResource(R.string.home_install_the_f_droid_version_not),
                    primary =
                        stringResource(R.string.home_get_termux_f_droid) to
                            { openUrl("https://f-droid.org/packages/com.termux/") },
                    secondary =
                        stringResource(R.string.home_i_already_installed_it) to { Gate.refresh(this@MainActivity) },
                )

            !permission ->
                Setup(
                    title = stringResource(R.string.home_allow_droid_ai_to_control_termux),
                    body =
                        stringResource(R.string.home_android_asks_you_to_confirm_that),
                    note = stringResource(R.string.home_nothing_is_downloaded_or_changed_until),
                    primary = stringResource(R.string.home_allow) to { requestPermission() },
                    secondary = stringResource(R.string.home_check_again) to { Gate.refresh(this@MainActivity) },
                )

            probe == Probe.CHECKING ->
                // A device that has worked before goes straight to the Overview while the
                // probe runs — the gate screens are for first-time setup, not for every
                // launch. Anything that is genuinely wrong demotes the flag in
                // Runner.classify() and the gate reappears during this same run.
                if (readyBefore) {
                    screens.SaveableStateProvider(SCREEN_HOME) {
                        Home(
                            vm,
                            notifGranted,
                            ::requestNotifications,
                            ::requestStorage,
                            deepLinkTool,
                        ) { deepLinkTool = null }
                    }
                } else {
                    Checking()
                }

            probe == Probe.READY ->
                screens.SaveableStateProvider(SCREEN_HOME) {
                    Home(
                        vm,
                        notifGranted,
                        ::requestNotifications,
                        ::requestStorage,
                        deepLinkTool,
                    ) { deepLinkTool = null }
                }
            probe == Probe.DENIED ->
                Setup(
                    title = stringResource(R.string.home_one_time_setup_in_termux),
                    body =
                        stringResource(R.string.home_setup_does_the_rest_itself_it),
                    code = Termux.ALLOW_EXTERNAL_APPS,
                    note =
                        stringResource(R.string.home_then_come_back_here_the_app),
                    primary =
                        stringResource(R.string.home_copy_the_line_and_open_termux) to {
                            markRecheck()
                            Termux.openTermux(this@MainActivity)
                        },
                    secondary =
                        stringResource(R.string.home_check_again) to {
                            Gate.refresh(this@MainActivity)
                            Termux.probe(this@MainActivity)
                        },
                    detail = detail,
                )

            probe == Probe.NEEDS_PACKAGES ->
                Setup(
                    title = stringResource(R.string.home_termux_is_missing_a_tool),
                    body =
                        (message.ifBlank { "Setup could not install everything it needs." }) +
                            "\n\nSetup installs the command-line tools it needs by itself. This time Termux's package manager refused, which happens when Termux's own packages are out of step with each other. One line in Termux fixes it.",
                    code = fix.ifBlank { "apt update && apt full-upgrade && apt install -y jq" },
                    note =
                        stringResource(R.string.home_after_that_come_back_here_and),
                    primary =
                        stringResource(R.string.home_copy_the_line_and_open_termux) to {
                            markRecheck()
                            Termux.openTermux(this@MainActivity)
                        },
                    secondary =
                        stringResource(R.string.home_try_again) to {
                            Gate.refresh(this@MainActivity)
                            Termux.probe(this@MainActivity)
                        },
                    detail = detail,
                )

            probe == Probe.NO_TOOLKIT ->
                Setup(
                    title = stringResource(R.string.home_setup_did_not_finish),
                    body =
                        (if (message.isNotBlank()) "$message.\n\n" else "") +
                            "Droid AI tried to download its toolkit into Termux and could not. This needs a working internet connection the first time, and a Termux whose package manager works.",
                    note = stringResource(R.string.home_check_wi_fi_or_mobile_data),
                    primary =
                        stringResource(R.string.home_try_again) to {
                            Gate.refresh(this@MainActivity)
                            Termux.probe(this@MainActivity)
                        },
                    secondary = stringResource(R.string.home_open_termux) to { Termux.openTermux(this@MainActivity) },
                    detail = detail,
                )

            probe == Probe.UNREACHABLE ->
                Setup(
                    title = stringResource(R.string.home_termux_is_not_responding),
                    body =
                        stringResource(R.string.home_android_stopped_termux_to_free_memory),
                    note = stringResource(R.string.home_open_termux_once_then_come_back),
                    primary =
                        stringResource(R.string.home_open_termux) to {
                            markRecheck()
                            Termux.openTermux(this@MainActivity)
                        },
                    secondary =
                        stringResource(R.string.home_try_again) to {
                            Gate.refresh(this@MainActivity)
                            Termux.probe(this@MainActivity)
                        },
                    detail = detail,
                )

            else ->
                Setup(
                    title = stringResource(R.string.home_termux_refused_a_command),
                    body =
                        (if (message.isNotBlank()) "$message." else "") +
                            "\n\nThe app reached Termux, but the answer was not something it understands. The details below are Termux's own words.",
                    primary =
                        stringResource(R.string.home_try_again) to {
                            Gate.refresh(this@MainActivity)
                            Termux.probe(this@MainActivity)
                        },
                    secondary = stringResource(R.string.home_open_termux) to { Termux.openTermux(this@MainActivity) },
                    detail = detail,
                )
        }
    }

    /**
     * A neutral "we are still finding out" screen.
     *
     * The first status run takes up to ten seconds on a phone. Before this existed the
     * app rendered the *failure* screen for that whole time, so every launch opened on
     * a red-looking page telling the user to edit Termux's settings — which were
     * already correct.
     */
    @Composable
    private fun Checking() {
        Column(
            Modifier.fillMaxSize().padding(32.dp),
            verticalArrangement = Arrangement.spacedBy(20.dp, Alignment.CenterVertically),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            CircularProgressIndicator()
            Text(stringResource(R.string.home_checking_your_device), style = MaterialTheme.typography.titleMedium)
            Text(
                stringResource(R.string.home_reading_termux_and_the_tools_you),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
            )
        }
    }
}

/**
 * One onboarding screen: what is happening, why, and exactly one obvious thing to do.
 *
 * [code] exists because the single unavoidable Termux step is pasting a line, and asking
 * a non-technical user to type it by hand is where they give up. [detail] keeps the
 * engine's raw diagnosis available without putting `exit=4 err=-1` in front of someone
 * who cannot act on it.
 */
@Composable
private fun Setup(
    title: String,
    body: String,
    primary: Pair<String, () -> Unit>,
    secondary: Pair<String, () -> Unit>,
    note: String? = null,
    code: String? = null,
    detail: String = "",
) {
    val clipboard = LocalClipboardManager.current
    var showDetail by rememberSaveable { mutableStateOf(false) }
    var copied by remember { mutableStateOf(false) }

    Column(
        Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text(title, style = MaterialTheme.typography.headlineSmall)
        Text(body, style = MaterialTheme.typography.bodyMedium)

        code?.let {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                UiCodeBlock(it)
                TextButton(
                    onClick = {
                        clipboard.setText(AnnotatedString(it))
                        copied = true
                    },
                    modifier = Modifier.heightIn(min = 44.dp),
                ) {
                    Text(
                        if (copied) {
                            stringResource(
                                R.string.home_copied,
                            )
                        } else {
                            stringResource(R.string.home_copy_the_line)
                        },
                    )
                }
            }
        }

        Button(
            onClick = {
                // The label says "Copy the line and open Termux", so copy. It used to only open
                // Termux and leave the user to find the copy button.
                code?.let {
                    clipboard.setText(AnnotatedString(it))
                    copied = true
                }
                primary.second()
            },
            shape = androidx.compose.foundation.shape.CircleShape,
            modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp),
        ) { Text(primary.first, style = UiType.pill) }

        OutlinedButton(
            onClick = secondary.second,
            shape = androidx.compose.foundation.shape.CircleShape,
            modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp),
        ) { Text(secondary.first, style = UiType.pill) }

        note?.let {
            Text(
                it,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }

        if (detail.isNotBlank()) {
            TextButton(
                onClick = { showDetail = !showDetail },
                modifier = Modifier.heightIn(min = 48.dp),
            ) {
                Text(
                    if (showDetail) {
                        stringResource(
                            R.string.home_hide_technical_details,
                        )
                    } else {
                        stringResource(R.string.home_show_technical_details)
                    },
                )
            }
            if (showDetail) {
                UiCodeBlock(detail)
            }
        }
    }
}

@Composable
internal fun Section(title: String) {
    Text(
        title,
        style = UiType.subtle,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(top = 10.dp, bottom = 2.dp),
    )
}

/**
 * A label and its value on one line, in two fixed columns.
 *
 * Splitting the row by *weight* (0.9 / 1.7) let the label grow with its value: at font scale
 * 1.3, "Command access" and "Termux version" each wrapped into a paragraph, which reads as
 * broken rather than as compact. The label column is now a fixed [LABEL_COLUMN] and the value
 * takes what is left, so a long label cannot push a fact onto a second line.
 *
 * A version is never ellipsised: [Fact] is for values that fit, and [FactLong] is for the ones
 * that genuinely do not. A truncated "2026.9.3" would be worse than a wrapped one.
 */
@Composable
internal fun Fact(
    label: String,
    value: String,
    /**
     * What a screen reader should say instead of [value], when the visible form is shortened.
     *
     * A version is displayed as `0.119.0` because the pre-release tail is noise on a fact row,
     * but "Termux version: 0.119.0" hides which build was tested. The full string is spoken and
     * kept in Advanced → About.
     */
    spoken: String? = null,
) {
    if (value.isBlank()) return
    Row(
        Modifier
            .fillMaxWidth()
            // One semantic node: TalkBack reads "Access: Allowed", not the two halves as
            // separate stops that mean nothing apart.
            .semantics(mergeDescendants = true) { contentDescription = "$label: ${spoken ?: value}" },
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            label,
            style = MaterialTheme.typography.bodySmall,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.width(LABEL_COLUMN),
        )
        Text(
            value,
            // Tabular figures keep versions and sizes in a column, which is what
            // monospace used to be doing here.
            style =
                MaterialTheme.typography.bodySmall.copy(
                    fontWeight = FontWeight.Medium,
                    fontFeatureSettings = "tnum",
                ),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
            textAlign = TextAlign.End,
        )
    }
}

/**
 * [Fact] for a value that is genuinely too long for one line (a Hermes release string, a
 * command line). Two lines, still with the fixed label column.
 */
@Composable
internal fun FactLong(
    label: String,
    value: String,
) {
    if (value.isBlank()) return
    Row(
        Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) { contentDescription = "$label: $value" },
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            label,
            style = MaterialTheme.typography.bodySmall,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.width(LABEL_COLUMN),
        )
        Text(
            value,
            style =
                MaterialTheme.typography.bodySmall.copy(
                    fontWeight = FontWeight.Medium,
                    fontFeatureSettings = "tnum",
                ),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
            textAlign = TextAlign.End,
        )
    }
}

/**
 * The label column.
 *
 * 104 dp fits the longest short label used today ("Memory", "Android", "Boot restore") at
 * font scale 1.3 on a 360 dp-wide phone with the value column still ~200 dp — enough for
 * "0.119.0-beta.3" and "1794 MB". Labels that do not fit are shortened at the call site
 * ("Command access" → "Access"), never wrapped.
 */
private val LABEL_COLUMN = 104.dp

/** A bordered group of related rows. */
@Composable
internal fun Panel(content: @Composable ColumnScope.() -> Unit) {
    UiCard(spacing = 6.dp, content = content)
}

/**
 * A state chip that reads the same whether or not you can see colour: the label
 * carries the meaning, and "not installed" is neutral rather than an error.
 */
@Composable
internal fun StatusChip(
    online: Boolean,
    label: String? = null,
    neutral: Boolean = false,
) {
    UiState(
        text = label ?: if (online) stringResource(R.string.home_running) else stringResource(R.string.home_stopped),
        tone =
            when {
                neutral -> StateTone.PLAIN
                online -> StateTone.OK
                else -> StateTone.ATTENTION
            },
    )
}

/** Don't re-read on every resume; a minute is enough to be useful without becoming a timer. */
private const val RESUME_REFRESH_MS = 60_000L

/** Log tags are cheap; a swallowed exception with no trace is what cost us the API 34 bug. */
internal const val TAG = "DroidAI"

/** Key for the screens' saved state; one screen owns it today, and the name says which. */
private const val SCREEN_HOME = "home"

/** Extra on a stop-alert tap: the catalog tool whose card should open. */
internal const val EXTRA_TOOL = "dev.droidai.launcher.TOOL"
