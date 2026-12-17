package dev.droidai.launcher

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Watches the toolkit — when the phone is in your hand, not on a clock.
 *
 * ## It runs on an empty device too (Q5, decided 2026-11-26)
 *
 * The alternative was to wait until the first tool is installed. Rejected, because the app is
 * not the only way to install one: the toolkit's own Termux menu can install OpenClaw, and
 * nothing would be watching it until the user next opened this app. "Nothing installed yet" is
 * a perfectly honest notification, and the verdict for that case is healthy, so an empty phone
 * is never told its services are down.
 *
 * What the decision costs: one permanent notification on a phone with nothing installed. That
 * is the trade the owner chose — being told when something stops beats a quieter shade.
 *
 * ## Why there is no timer
 *
 * The old version polled `--api status` every 60 s. That run measured 22.6 s wall / 18.9 s
 * of user CPU on 8x, because every tool version probe starts a whole Node or Python
 * runtime — but the CPU was only half the cost. Each poll also **woke Termux**, and a
 * runtime that is woken every minute never falls into doze. On a phone whose whole problem
 * is that Android kills background processes for memory, spending the battery budget on
 * asking "are you still there?" is the wrong trade.
 *
 * So the check is now driven by the user reaching for the phone: `ACTION_USER_PRESENT`
 * (unlock) and `ACTION_SCREEN_ON`. The work happens in a moment that costs nothing extra,
 * because the screen is already awake and lit.
 *
 * What this gives up, deliberately: if the runtime dies while the phone sits untouched all
 * night, nobody is told until morning. That is the point — an idle phone should be idle.
 *
 * ## Why it is still a foreground service
 *
 * `ACTION_SCREEN_ON` and `ACTION_USER_PRESENT` cannot be delivered to a manifest-registered
 * receiver on Android 8+, so the process has to be alive to hold a runtime receiver. A
 * foreground service is the only sanctioned way to stay alive, and Android requires it to
 * show a notification. Between wake-ups the service does nothing at all: no timers, no
 * wakelocks, no polling.
 */
class SupervisorService : Service() {
    private val job = SupervisorJob()

    /**
     * Main-confined on purpose.
     *
     * The receiver callbacks arrive on the main thread and [Runner] serialises its own state
     * under a lock, so running the checks on `Dispatchers.Main.immediate` makes every field
     * below single-threaded by construction. The work that used to justify a background
     * dispatcher is a suspending command, not a blocking call: `tick()` waits on a flow, and
     * the metric write hops to IO itself.
     */
    private val scope = CoroutineScope(job + Dispatchers.Main.immediate)

    // Touched only from the main thread (see [scope]).
    private var lastCheckAt = 0L

    /**
     * Consecutive checks that found a problem (0 = the last one was fine).
     *
     * A counter rather than a boolean because the retry interval grows with it: a crash-looping
     * gateway was being re-checked every 60 s for as long as the phone was being unlocked, which
     * is real CPU and real battery for a verdict that had not changed.
     */
    private var unhealthyChecks = 0
    private var checkInFlight = false
    private var lastSampleAt = 0L

    /**
     * When each newly-stopped tool was first seen stopped, and the one-shot confirmation.
     *
     * In-memory on purpose: `seenOnline` and `alertedStops` are persisted, so a service restart
     * re-establishes the baseline and starts the grace again rather than forgetting the outage.
     */
    private var pendingStops = mutableMapOf<String, Long>()
    private var graceJob: Job? = null

    /** Last text actually posted, so an unchanged status does not touch the shade. */
    private var postedTitle: String? = null
    private var postedText: String? = null

    private val screenReceiver =
        object : BroadcastReceiver() {
            override fun onReceive(
                context: Context,
                intent: Intent,
            ) {
                when (intent.action) {
                    Intent.ACTION_USER_PRESENT, Intent.ACTION_SCREEN_ON -> maybeCheck()
                }
            }
        }

    override fun onCreate() {
        super.onCreate()
        Prefs.init(this)
        createChannel()
        // The type is passed explicitly on API 34+: the platform verifies it against the
        // manifest declaration *and* the FOREGROUND_SERVICE_SPECIAL_USE grant, which is the
        // check that a `dataSync` declaration without FOREGROUND_SERVICE_DATA_SYNC was failing.
        post(notification("Starting…", "watching the toolkit"))
        postedTitle = "Starting…"
        postedText = "watching the toolkit"

        val filter =
            IntentFilter().apply {
                addAction(Intent.ACTION_USER_PRESENT)
                addAction(Intent.ACTION_SCREEN_ON)
            }
        ContextCompat.registerReceiver(
            this,
            screenReceiver,
            filter,
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )

        // One check now, so the notification says something true from the first moment
        // rather than "Starting…" until the user happens to unlock. Skipped when the app's
        // own startup probe is in flight or just finished (see [maybeCheck]): that check would
        // either contend for the single command slot or duplicate work already done.
        maybeCheck(force = true)

        // The app's startup probe and this service start in the same second, so the check
        // above is often skipped for the probe. Without a retry the notification stayed on
        // "Starting…" until the next unlock, which also delayed the first stop-alert baseline.
        // One delayed attempt is enough; after this the unlock receiver drives the cadence.
        scope.launch {
            // A full status read on the 1.8 GB test device takes 14-22 s, which is longer than
            // SETTLE_MS; retrying too early skipped again and left the notification on
            // "Starting…" until the next unlock.
            delay(STARTUP_CHECK_DELAY_MS)
            if (postedTitle == "Starting…") maybeCheck(force = true)
        }
    }

    override fun onStartCommand(
        intent: Intent?,
        flags: Int,
        startId: Int,
    ): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        // From the notification, without opening the app: the same command the supervisor
        // would run on its own after finding nothing online.
        if (intent?.action == ACTION_RESTART) {
            if (!Runner.running.value) {
                Runner.send(this, listOf("--api", "run", "service.resurrect"), Origin.SYSTEM)
            }
            return START_STICKY
        }
        // Re-post on every start. On API 33+ the first post can happen before the user grants
        // POST_NOTIFICATIONS, and the notification is then invisible while the service runs;
        // an unchanged status never calls update(), so it would stay invisible until the next
        // unlock. Starting the service again after the grant is what makes "Allow" take effect.
        post(notification(postedTitle ?: "Starting…", postedText ?: "watching the toolkit"))
        return START_STICKY
    }

    /**
     * Run a check, but not more often than the situation deserves.
     *
     * Healthy results are re-checked at most every five minutes; a problem backs off from one
     * minute to thirty (see [SupervisorPolicy.gapMs]), so unlocking your phone four times in a
     * row never means four full status runs, and a crash-looping service is not re-measured
     * every minute for as long as the phone is in use.
     *
     * A **busy** transport is not a fault. The app's launch probe and the supervisor's first
     * check used to race for the single command slot; the loser returned `false`, which marked a
     * healthy device unhealthy and dropped it into the fast retry cadence. Busy now leaves the
     * verdict alone and starts nothing.
     */
    private fun maybeCheck(force: Boolean = false) {
        val now = System.currentTimeMillis()
        val minGap = SupervisorPolicy.gapMs(unhealthyChecks)
        if (!force && now - lastCheckAt < minGap) return
        // Nothing to learn, and something to lose: a check that shares the transport with a
        // user's install either loses the race or delays it.
        if (checkInFlight || Runner.running.value) return
        // Just finished: a forced check at startup would re-read what the probe just answered.
        if (now - Runner.lastFinishedAt.value < SETTLE_MS) return
        checkInFlight = true
        lastCheckAt = now
        scope.launch {
            try {
                val result = tick()
                unhealthyChecks = SupervisorPolicy.nextUnhealthyCount(unhealthyChecks, result)
                // The verdict and the backoff are the two things this service exists to decide,
                // and neither is visible from the notification when the answer is "fine". One
                // line per check makes a field report ("it re-checks constantly") answerable.
                val next = SupervisorPolicy.gapMs(unhealthyChecks) / 1000
                Log.i(TAG, "check $result (consecutive problems: $unhealthyChecks, next in ${next}s)")
            } finally {
                checkInFlight = false
            }
        }
    }

    /** @return how this check ended; [CheckResult.BUSY] changes nothing. */
    private suspend fun tick(): CheckResult {
        if (!Gate.termuxInstalled.value) {
            update("Termux is not installed", "install it from F-Droid")
            return CheckResult.UNHEALTHY
        }

        // Do not send RUN_COMMAND while the gate is closed for policy reasons: Termux
        // replies by posting its own sticky "Plugin Execution Command Error" notification
        // (FLAG_ONGOING_EVENT, never cancelled). A 60 s poll once produced 939 of them in a
        // day on 8x.
        if (Gate.probe.value == Probe.DENIED || Gate.probe.value == Probe.NO_TOOLKIT) {
            update("Setup is not finished", "open the app to complete the one-time step")
            return CheckResult.UNHEALTHY
        }

        if (Runner.running.value) return CheckResult.BUSY

        Runner.send(this, listOf("--api", "status", "--fast"), Origin.SYSTEM, "Read device status")
        val result = withTimeoutOrNull(TIMEOUT_MS) { Runner.result.filterNotNull().first() }
        if (result == null || !result.ok) {
            update("Termux is not responding", "tap to open Termux")
            return CheckResult.UNHEALTHY
        }
        val snapshot = Protocol.snapshot(result.stdout)
        if (snapshot == null) {
            update("Toolkit returned no status", "tap to open the app")
            return CheckResult.UNHEALTHY
        }

        val onlineTools = ToolStatePolicy.onlineTools(snapshot.services)
        val installedServiceTools =
            ToolStatePolicy.SERVICE_TOOLS
                .filter { snapshot.isInstalled(it) }
                .toSet()
        val suppressed = Prefs.stoppedOnPurpose.value intersect installedServiceTools
        val running = onlineTools.size
        val stopped = installedServiceTools - onlineTools - suppressed
        val mem = snapshot.services.sumOf { it.memMb }
        val anyToolInstalled =
            snapshot.tools.installed.values
                .any { it } ||
                snapshot.installedKeys().isNotEmpty()

        if (installedServiceTools.isEmpty() && !anyToolInstalled) {
            Prefs.setRestartAttempts(0)
            Prefs.setSeenOnline(emptySet())
            Prefs.setAlertedStops(emptySet())
            update("Nothing installed yet", "pick a tool in Tools when you are ready")
            return CheckResult.HEALTHY
        }

        // Alerts are evaluated before recovery: a tool that is still down after the grace period
        // is news even if the supervisor is also trying to bring it back. A successful restart
        // arrives before the alert and cancels it.
        processStopAlerts(onlineTools, suppressed, installedServiceTools)

        val verdict =
            SupervisorPolicy.classify(
                running = running,
                installedTools = installedServiceTools.size,
                autoStart = Prefs.autoStartGateway.value,
                stoppedOnPurpose = suppressed.isNotEmpty(),
            )

        // Nothing installed means nothing is supposed to run. Counting that as "0 services
        // online" made a fresh phone announce its services were down, try to resurrect them,
        // and claim after three attempts that restarting had not helped — about tools that
        // were never installed. Nothing to watch is healthy, and it needs no polling.
        if (verdict == SupervisorPolicy.Verdict.NOTHING_TO_RUN) {
            Prefs.setRestartAttempts(0)
            update("No background tools", "Pi and Gemini run in Termux when you open them")
            return CheckResult.HEALTHY
        }

        if (verdict == SupervisorPolicy.Verdict.NO_SERVICES_INTENTIONAL) {
            Prefs.setRestartAttempts(0)
            update(
                "Stopped by you",
                "start it from Tools when you want it back",
            )
            return CheckResult.HEALTHY
        }

        if (verdict == SupervisorPolicy.Verdict.NO_SERVICES_AUTOSTART_OFF) {
            update(
                "No services online (auto-restart is off)",
                "turn it on in Settings to let the app restart them",
            )
            return CheckResult.UNHEALTHY
        }

        if (verdict == SupervisorPolicy.Verdict.NO_SERVICES) {
            // Observe-only is not enough: Termux is alive (it answered) but nothing is
            // serving. Try to bring it back, a bounded number of times — a broken install
            // must not be restarted forever.
            val attempts = (Prefs.restartAttempts.value + 1).coerceAtMost(MAX_ATTEMPTS)
            Prefs.setRestartAttempts(attempts)
            // Name what is being restored. "Restarting (attempt 1/3)" left the user to guess
            // which apps were affected, and on a phone with several tools the answer matters.
            val names =
                installedServiceTools
                    .map { ToolCatalog.title(it) }
                    .sorted()
            update(
                "Nothing running — restarting ${if (names.isEmpty()) "services" else names.joinToString(", ")} " +
                    "($attempts/$MAX_ATTEMPTS)",
                "${snapshot.device.model} · ${snapshot.device.memAvailableMb} MB free",
            )
            if (!Runner.running.value) {
                Runner.send(this, listOf("--api", "run", "service.resurrect"), Origin.SYSTEM)
                withTimeoutOrNull(RESTART_TIMEOUT_MS) { Runner.result.filterNotNull().first() }
            }
            if (attempts >= MAX_ATTEMPTS) {
                update(
                    "Services stayed down after $MAX_ATTEMPTS restarts",
                    "tap to open the app for details",
                )
            }
            return CheckResult.UNHEALTHY
        }

        Prefs.setRestartAttempts(0)

        // One point per five minutes at most: the check itself is now event-driven, so two
        // unlocks in a row must not become two samples.
        val now = System.currentTimeMillis()
        if (now - lastSampleAt >= Metrics.SAMPLE_INTERVAL_MS) {
            lastSampleAt = now
            Metrics.record(
                this,
                Metrics.Sample(
                    ts = now,
                    memMb = snapshot.device.memAvailableMb,
                    swapMb = snapshot.device.swapFreeMb,
                    services = running,
                    rssMb = mem,
                ),
            )
        }

        update(
            if (stopped.isEmpty()) {
                "$running service(s) online · $mem MB"
            } else {
                "$running online · ${stopped.size} stopped"
            },
            "${snapshot.device.model} · ${snapshot.device.memAvailableMb} MB free",
        )
        return CheckResult.HEALTHY
    }

    /**
     * One alert per stop, after the grace period, and never for a deliberate stop.
     *
     * [StopAlertPolicy] owns the rules; this method owns the side effects: persist the new
     * baseline, cancel alerts for recovered tools, post the ready ones, and schedule exactly
     * one confirmation check when a new stop starts the clock.
     */
    private fun processStopAlerts(
        online: Set<String>,
        suppressed: Set<String>,
        installed: Set<String>,
    ) {
        // A tool removed outside the app must not leave a baseline that makes a later
        // reinstall look like it crashed. Prune both records to what is installed now.
        val seen = Prefs.seenOnline.value intersect installed
        val alerted = Prefs.alertedStops.value intersect installed
        val plan =
            StopAlertPolicy.evaluate(
                online = online,
                seen = seen,
                suppressed = suppressed,
                pending = pendingStops,
                alerted = alerted,
                now = System.currentTimeMillis(),
                graceMs = STOP_GRACE_MS,
                alertsEnabled = Prefs.stopAlerts.value,
            )

        pendingStops = plan.pending.toMutableMap()
        Prefs.setSeenOnline(plan.seen)
        Prefs.setAlertedStops(plan.alerted)

        plan.cancel.forEach { tool ->
            StopAlerts.cancel(this, tool)
            // A tool that is online again is no longer "stopped on purpose"; if it stops
            // later, that is a new event worth an alert.
            if (tool in online) Prefs.markStoppedOnPurpose(tool, false)
        }
        plan.notify.forEach { tool ->
            StopAlerts.notify(this, tool)
            Log.i(TAG, "alerted: $tool stopped")
        }

        if (plan.startGrace.isNotEmpty()) {
            graceJob?.cancel()
            graceJob =
                scope.launch {
                    delay(STOP_GRACE_MS)
                    maybeCheck(force = true)
                }
        } else if (plan.pending.isEmpty()) {
            graceJob?.cancel()
            graceJob = null
        }
    }

    /**
     * Post only when the text changed.
     *
     * `notify()` on every tick was 163 posts in a day, which Android reads as a noisy app
     * and demotes (`post_frequency … demoted=163`). An unchanged status is not news.
     */
    private fun update(
        title: String,
        text: String,
    ) {
        if (title == postedTitle && text == postedText) return
        postedTitle = title
        postedText = text
        getSystemService(NotificationManager::class.java)?.notify(NOTIFICATION_ID, notification(title, text))
    }

    private fun notification(
        title: String,
        text: String,
    ): Notification {
        val open =
            PendingIntent.getActivity(
                this,
                0,
                Intent(this, MainActivity::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        val stop =
            PendingIntent.getService(
                this,
                1,
                Intent(this, SupervisorService::class.java).setAction(ACTION_STOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        val restart =
            PendingIntent.getService(
                this,
                2,
                Intent(this, SupervisorService::class.java).setAction(ACTION_RESTART),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        return NotificationCompat
            .Builder(this, CHANNEL)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setContentIntent(open)
            // Three actions, each a verb a person can act on from the shade: read it (Open),
            // repair it (Restart now), or stop watching (Stop). Before this the only action was
            // Stop — the one thing that does not fix anything.
            .addAction(0, "Open", open)
            .addAction(0, "Restart now", restart)
            .addAction(0, "Stop", stop)
            .build()
    }

    /** `startForeground` with the declared type, which is mandatory from API 34. */
    private fun post(n: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, n)
        }
    }

    private fun createChannel() {
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(CHANNEL) == null) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, "Toolkit supervisor", NotificationManager.IMPORTANCE_LOW),
            )
        }
    }

    override fun onDestroy() {
        runCatching { unregisterReceiver(screenReceiver) }
        scope.cancel()
        runCatching {
            getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        private const val TAG = "DroidAI"

        private const val CHANNEL = "supervisor"
        private const val NOTIFICATION_ID = 42

        /**
         * Leave a run that just finished alone.
         *
         * The startup probe and the supervisor start in the same second; a check that follows the
         * probe by less than this would either contend for the transport or repeat its answer.
         */
        private const val SETTLE_MS = 10_000L

        /** Long enough for the app's startup probe to finish on the slowest test device. */
        private const val STARTUP_CHECK_DELAY_MS = 30_000L

        /** A status run measured 22.6 s; the fast form 7.2 s. 45 s leaves room for both. */
        private const val TIMEOUT_MS = 45_000L
        private const val RESTART_TIMEOUT_MS = 90_000L
        private const val MAX_ATTEMPTS = 3

        /** A stop is worth a fresh check before it becomes a notification. */
        private const val STOP_GRACE_MS = 2 * 60_000L
        const val ACTION_STOP = "dev.droidai.launcher.SUPERVISOR_STOP"
        const val ACTION_RESTART = "dev.droidai.launcher.SUPERVISOR_RESTART"

        fun start(context: Context) {
            val intent = Intent(context, SupervisorService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        /**
         * Turn the supervisor off.
         *
         * stopService rather than the STOP action: sending the action to a stopped service
         * would start it first, post a "Starting…" notification, then stop — a visible
         * flicker for a user who just asked for less of it.
         */
        fun stop(context: Context) {
            runCatching { context.stopService(Intent(context, SupervisorService::class.java)) }
            runCatching {
                context.getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
            }
        }
    }
}

/**
 * How a supervisor check ended.
 *
 * Three states, not two, because "I could not look" is not "it is broken". The launch probe and
 * the supervisor's first check compete for one command slot; when a check lost that race it used
 * to return `false` and mark a working device unhealthy, dropping it into the retry cadence.
 */
internal enum class CheckResult {
    HEALTHY,

    /** Something is genuinely wrong: the phone answered, and the answer was bad. */
    UNHEALTHY,

    /** The transport was busy or a run had just finished. Learns nothing, changes nothing. */
    BUSY,
}

/**
 * What the supervisor should say, given what the phone is actually running.
 *
 * Extracted, and tested, because the empty-device case was wrong in a way that only a phone
 * with nothing installed could show: the app reported "Services are down and restarting did
 * not help" — twice over — to a device that had never installed a tool. The supervisor runs
 * from first launch, so "0 online" is the *normal* state until the user installs something.
 */
internal object SupervisorPolicy {
    enum class Verdict {
        /** No background tool installed: nothing is expected to run, so nothing is wrong. */
        NOTHING_TO_RUN,

        /** A background tool exists, none is online, and auto-start is off — say so, do not restart. */
        NO_SERVICES_AUTOSTART_OFF,

        /** A background tool exists and none is online: worth a bounded number of restarts. */
        NO_SERVICES,

        /** Every installed background tool was stopped by the user; do not undo that. */
        NO_SERVICES_INTENTIONAL,

        HEALTHY,
    }

    /**
     * Consecutive unhealthy checks → the interval to wait before asking again.
     *
     * 1 → 5 → 15 → 30 minutes, then 30 forever. One minute is right for the first retry (a
     * service that died because the phone was asleep comes back quickly), but a gateway in a
     * restart loop stays broken for hours, and re-measuring it every minute costs a full status
     * run — the most expensive thing this app does — on every unlock.
     *
     * A healthy check resets [unhealthyChecks] to 0, which returns [HEALTHY_GAP_MS].
     */
    fun gapMs(unhealthyChecks: Int): Long =
        if (unhealthyChecks <= 0) {
            HEALTHY_GAP_MS
        } else {
            RETRY_STEPS_MS[(unhealthyChecks - 1).coerceAtMost(RETRY_STEPS_MS.lastIndex)]
        }

    /**
     * The next consecutive-unhealthy count.
     *
     * [CheckResult.BUSY] deliberately leaves it untouched: a busy slot is an absence of
     * information, and treating it as a failure was the bug (and, worse, the counter drives the
     * backoff — so a handful of unlucky races would have stretched the retry interval to 30
     * minutes and hidden a real problem).
     */
    fun nextUnhealthyCount(
        current: Int,
        result: CheckResult,
    ): Int =
        when (result) {
            CheckResult.HEALTHY -> 0
            CheckResult.UNHEALTHY -> current + 1
            CheckResult.BUSY -> current
        }

    /** Re-check at most this often when everything is fine. */
    const val HEALTHY_GAP_MS = 5 * 60_000L

    /** Retry intervals while something is wrong, in order. */
    private val RETRY_STEPS_MS =
        longArrayOf(
            1 * 60_000L,
            5 * 60_000L,
            15 * 60_000L,
            30 * 60_000L,
        )

    fun classify(
        running: Int,
        /** Installed *background* tools, not CLI tools such as Pi and Gemini. */
        installedTools: Int,
        autoStart: Boolean,
        /** The user stopped every installed background tool from the app. */
        stoppedOnPurpose: Boolean = false,
    ): Verdict =
        when {
            // Online services decide first: a device can be serving from a package this
            // build does not recognise as installed, and reporting "nothing installed"
            // over a live gateway would be the same mistake in the other direction.
            running > 0 -> Verdict.HEALTHY
            installedTools == 0 -> Verdict.NOTHING_TO_RUN
            // Do not resurrect what the user deliberately stopped. Start is on the card.
            stoppedOnPurpose -> Verdict.NO_SERVICES_INTENTIONAL
            !autoStart -> Verdict.NO_SERVICES_AUTOSTART_OFF
            else -> Verdict.NO_SERVICES
        }
}
