package dev.droidai.launcher

/**
 * Decide when a stopped tool is news, without a device.
 *
 * The rules the owner chose: alert on any stop, after a short grace period, never for a tool
 * the user stopped on purpose, and only for a tool that had actually been seen online. The last
 * rule is what keeps a freshly installed-but-never-started tool from announcing its own absence.
 *
 * The supervisor feeds this one check at a time. `pending` starts the grace clock; the service
 * schedules one confirmation check, and this returns the alert only when the tool is still
 * stopped after the grace.
 */
internal object StopAlertPolicy {
    data class Plan(
        /** Tools newly stopped; the service schedules one confirmation check. */
        val startGrace: Set<String>,
        /** Tools to alert now. */
        val notify: Set<String>,
        /** Tools that recovered or were stopped on purpose; cancel any alert and pending state. */
        val cancel: Set<String>,
        /** The new "seen online" baseline. */
        val seen: Set<String>,
        /** The new alerted set, so one stop produces one notification. */
        val alerted: Set<String>,
        /** The pending map to carry into the next check. */
        val pending: Map<String, Long>,
    )

    fun evaluate(
        online: Set<String>,
        seen: Set<String>,
        suppressed: Set<String>,
        pending: Map<String, Long>,
        alerted: Set<String>,
        now: Long,
        graceMs: Long,
        alertsEnabled: Boolean,
    ): Plan {
        val stoppedNow = seen - online - suppressed
        val cancel = online + suppressed

        if (!alertsEnabled) {
            return Plan(
                startGrace = emptySet(),
                notify = emptySet(),
                cancel = cancel,
                seen = seen + online,
                alerted = alerted - cancel,
                pending = emptyMap(),
            )
        }

        // An already-alerted tool stays quiet for the rest of this stop. Removing it here,
        // rather than relying on the notification being present, is what survives a process
        // death: the alerted set is persisted.
        val keep = pending.filterKeys { it in stoppedNow && it !in alerted }
        val start = stoppedNow - keep.keys - alerted
        val nextPending = keep + start.associateWith { now }
        val notify = nextPending.filter { (_, at) -> now - at >= graceMs }.keys - alerted

        return Plan(
            startGrace = start,
            notify = notify,
            cancel = cancel,
            seen = seen + online,
            alerted = (alerted - cancel) + notify,
            pending = nextPending,
        )
    }
}
