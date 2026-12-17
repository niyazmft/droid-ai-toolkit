package dev.droidai.launcher

/**
 * The one sentence and the one button on Home.
 *
 * F3's rule for the first screen: state, then *the next thing to do*. Everything else — the
 * device table, per-service pills, the `adb` remedy, raw output — moved to Settings, because a
 * first-time reader cannot act on any of it and it all competes with the button they can.
 *
 * Pure and tested because "what should Home say" was previously four separate conditions spread
 * across the screen's markup, and one of them was actively wrong: a device with nothing installed
 * was told its services were down. The second wrong case is the one this version fixes: a phone
 * with one tool running and one stopped was told "Everything you installed is up", because the
 * verdict only counted online services.
 */
internal object HomeSummary {
    enum class Verdict {
        /** No tool installed: nothing is expected to run, so nothing is wrong. */
        NOTHING_INSTALLED,

        /** Tools are installed, but only command-line ones — no background service is expected. */
        READY_TO_USE,

        /** Background tools exist, none is up. */
        NOTHING_RUNNING,

        /** Some background tools run, some are stopped. The stopped ones are actionable. */
        PARTLY_RUNNING,

        /** Something failed or a requirement is missing: point at Tools. */
        NEEDS_ATTENTION,

        /** Every background tool that should be up is up. */
        RUNNING,
    }

    /** What Home's one button does. */
    enum class Action {
        CHOOSE_TOOL,
        START_STOPPED,
        REVIEW_TOOLS,
        RESTART_EVERYTHING,
    }

    fun verdict(
        installed: Int,
        running: Int,
        stopped: Int,
        needsAttention: Boolean,
    ): Verdict =
        when {
            // A failed attempt is more urgent than a tool that is merely stopped; the user
            // needs the reason before pressing Start again. A stale failure flag on a device
            // with nothing installed must not replace the first-run message.
            needsAttention && installed > 0 -> Verdict.NEEDS_ATTENTION
            running > 0 && stopped > 0 -> Verdict.PARTLY_RUNNING
            running > 0 -> Verdict.RUNNING
            stopped > 0 -> Verdict.NOTHING_RUNNING
            installed > 0 -> Verdict.READY_TO_USE
            else -> Verdict.NOTHING_INSTALLED
        }

    /** The headline. A number is only used when it is true and useful. */
    fun headline(
        verdict: Verdict,
        running: Int,
        stopped: Int,
    ): String =
        when (verdict) {
            Verdict.NOTHING_INSTALLED -> "Nothing installed yet"
            Verdict.READY_TO_USE -> "Ready to use"
            Verdict.NOTHING_RUNNING -> "Nothing is running"
            Verdict.PARTLY_RUNNING -> "$running running, $stopped stopped"
            Verdict.NEEDS_ATTENTION -> "Something needs attention"
            Verdict.RUNNING -> if (running == 1) "1 tool running" else "$running tools running"
        }

    /**
     * The one action, or null when there is nothing to do — then Home shows no button.
     *
     * One stopped tool gets a Start button naming it; several get a way to the list, because
     * "Start everything" would hide which one the user is choosing. Restart-everything is a
     * secondary action in the running panel, never the answer to a single stopped tool.
     */
    fun action(
        verdict: Verdict,
        stopped: Int,
    ): Action? =
        when (verdict) {
            Verdict.NOTHING_INSTALLED, Verdict.READY_TO_USE, Verdict.NEEDS_ATTENTION -> Action.CHOOSE_TOOL
            Verdict.NOTHING_RUNNING, Verdict.PARTLY_RUNNING ->
                if (stopped == 1) Action.START_STOPPED else Action.REVIEW_TOOLS
            Verdict.RUNNING -> null
        }

    fun actionLabel(
        action: Action,
        toolName: String? = null,
    ): String =
        when (action) {
            Action.CHOOSE_TOOL -> "Choose a tool"
            Action.START_STOPPED -> if (toolName.isNullOrBlank()) "Start it" else "Start $toolName"
            Action.REVIEW_TOOLS -> "Review tools"
            Action.RESTART_EVERYTHING -> "Restart all tools"
        }

    /** The line under the headline: why that button is the next thing. */
    fun detail(
        verdict: Verdict,
        running: Int,
        stopped: Int,
    ): String =
        when (verdict) {
            Verdict.NOTHING_INSTALLED -> "Pick one tool and this app installs it for you."
            Verdict.READY_TO_USE -> "These run in Termux when you open them."
            Verdict.NOTHING_RUNNING ->
                if (stopped > 0) "They are installed but stopped." else "Nothing is expected to run."
            Verdict.PARTLY_RUNNING -> "The stopped tools are listed below so you can start them."
            Verdict.NEEDS_ATTENTION -> "Open Tools to see which one, and why."
            Verdict.RUNNING ->
                if (running > 0) "Everything that should be running is running." else "Ready."
        }
}
