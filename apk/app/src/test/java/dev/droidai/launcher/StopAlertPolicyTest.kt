package dev.droidai.launcher

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The stop-alert rules: any stop, after grace, not for an intentional stop, and never twice for
 * the same outage.
 */
class StopAlertPolicyTest {
    private val grace = 2_000L
    private val now = 10_000L

    @Test
    fun `a tool that was online and is now stopped starts the grace clock`() {
        val plan =
            StopAlertPolicy.evaluate(
                online = emptySet(),
                seen = setOf("n8n"),
                suppressed = emptySet(),
                pending = emptyMap(),
                alerted = emptySet(),
                now = now,
                graceMs = grace,
                alertsEnabled = true,
            )
        assertEquals(setOf("n8n"), plan.startGrace)
        assertTrue(plan.notify.isEmpty())
        assertEquals(setOf("n8n"), plan.pending.keys)
    }

    @Test
    fun `still stopped after the grace produces one alert`() {
        val plan =
            StopAlertPolicy.evaluate(
                online = emptySet(),
                seen = setOf("n8n"),
                suppressed = emptySet(),
                pending = mapOf("n8n" to now - grace),
                alerted = emptySet(),
                now = now,
                graceMs = grace,
                alertsEnabled = true,
            )
        assertEquals(setOf("n8n"), plan.notify)
        assertEquals(setOf("n8n"), plan.alerted)
        assertTrue(plan.startGrace.isEmpty())
    }

    @Test
    fun `a tool that comes back cancels any alert and clears its state`() {
        val plan =
            StopAlertPolicy.evaluate(
                online = setOf("n8n"),
                seen = setOf("n8n"),
                suppressed = emptySet(),
                pending = mapOf("n8n" to now - grace),
                alerted = setOf("n8n"),
                now = now,
                graceMs = grace,
                alertsEnabled = true,
            )
        assertEquals(setOf("n8n"), plan.cancel)
        assertTrue(plan.notify.isEmpty())
        assertTrue(plan.alerted.isEmpty())
    }

    @Test
    fun `an intentional stop never alerts`() {
        val plan =
            StopAlertPolicy.evaluate(
                online = emptySet(),
                seen = setOf("n8n"),
                suppressed = setOf("n8n"),
                pending = mapOf("n8n" to now - grace),
                alerted = emptySet(),
                now = now,
                graceMs = grace,
                alertsEnabled = true,
            )
        assertEquals(setOf("n8n"), plan.cancel)
        assertTrue(plan.startGrace.isEmpty())
        assertTrue(plan.notify.isEmpty())
    }

    @Test
    fun `a tool never seen online is not announced as stopped`() {
        val plan =
            StopAlertPolicy.evaluate(
                online = emptySet(),
                seen = emptySet(),
                suppressed = emptySet(),
                pending = emptyMap(),
                alerted = emptySet(),
                now = now,
                graceMs = grace,
                alertsEnabled = true,
            )
        assertTrue(plan.startGrace.isEmpty())
        assertTrue(plan.notify.isEmpty())
    }

    @Test
    fun `one outage is one notification even after a supervisor restart`() {
        val plan =
            StopAlertPolicy.evaluate(
                online = emptySet(),
                seen = setOf("n8n"),
                suppressed = emptySet(),
                pending = emptyMap(),
                alerted = setOf("n8n"),
                now = now,
                graceMs = grace,
                alertsEnabled = true,
            )
        assertTrue(plan.startGrace.isEmpty())
        assertTrue(plan.notify.isEmpty())
    }

    @Test
    fun `alerts turned off stay silent and start no grace clock`() {
        val plan =
            StopAlertPolicy.evaluate(
                online = emptySet(),
                seen = setOf("n8n"),
                suppressed = emptySet(),
                pending = mapOf("n8n" to now - grace),
                alerted = emptySet(),
                now = now,
                graceMs = grace,
                alertsEnabled = false,
            )
        assertTrue(plan.startGrace.isEmpty())
        assertTrue(plan.notify.isEmpty())
        assertTrue(plan.pending.isEmpty())
    }
}
