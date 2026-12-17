package dev.droidai.launcher

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * Home is one sentence and one button (F3). Which sentence, and which button, is decided here so
 * it can be checked without a device.
 *
 * Two bugs are pinned: a phone with nothing installed was told its services were down, and a
 * phone with one tool running and one stopped was told everything was up. The second one is why
 * stopped is a parameter rather than something derived from `running > 0`.
 */
class HomeSummaryTest {
    @Test
    fun `an empty device is asked to choose a tool, not to restart anything`() {
        val v = HomeSummary.verdict(installed = 0, running = 0, stopped = 0, needsAttention = false)
        assertEquals(HomeSummary.Verdict.NOTHING_INSTALLED, v)
        assertEquals("Nothing installed yet", HomeSummary.headline(v, running = 0, stopped = 0))
        assertEquals(HomeSummary.Action.CHOOSE_TOOL, HomeSummary.action(v, stopped = 0))
        assertEquals("Choose a tool", HomeSummary.actionLabel(HomeSummary.Action.CHOOSE_TOOL))
    }

    @Test
    fun `a device with only command-line tools is ready to use, not stopped`() {
        val v = HomeSummary.verdict(installed = 2, running = 0, stopped = 0, needsAttention = false)
        assertEquals(HomeSummary.Verdict.READY_TO_USE, v)
        assertEquals("Ready to use", HomeSummary.headline(v, running = 0, stopped = 0))
        assertEquals(HomeSummary.Action.CHOOSE_TOOL, HomeSummary.action(v, stopped = 0))
    }

    @Test
    fun `one stopped tool gets a Start button that names it`() {
        val v = HomeSummary.verdict(installed = 2, running = 0, stopped = 1, needsAttention = false)
        assertEquals(HomeSummary.Verdict.NOTHING_RUNNING, v)
        assertEquals(HomeSummary.Action.START_STOPPED, HomeSummary.action(v, stopped = 1))
        assertEquals(
            "Start n8n",
            HomeSummary.actionLabel(HomeSummary.Action.START_STOPPED, "n8n"),
        )
    }

    @Test
    fun `several stopped tools get Review tools rather than an unnamed Start`() {
        val v = HomeSummary.verdict(installed = 3, running = 0, stopped = 2, needsAttention = false)
        assertEquals(HomeSummary.Action.REVIEW_TOOLS, HomeSummary.action(v, stopped = 2))
        assertEquals("Review tools", HomeSummary.actionLabel(HomeSummary.Action.REVIEW_TOOLS))
    }

    @Test
    fun `a running tool with nothing stopped needs no button`() {
        val v = HomeSummary.verdict(installed = 2, running = 1, stopped = 0, needsAttention = false)
        assertEquals("1 tool running", HomeSummary.headline(v, running = 1, stopped = 0))
        assertNull(HomeSummary.action(v, stopped = 0))
        assertEquals("Everything that should be running is running.", HomeSummary.detail(v, 1, 0))
    }

    @Test
    fun `one running and one stopped is stated as exactly that`() {
        val v = HomeSummary.verdict(installed = 3, running = 1, stopped = 1, needsAttention = false)
        assertEquals(HomeSummary.Verdict.PARTLY_RUNNING, v)
        assertEquals("1 running, 1 stopped", HomeSummary.headline(v, running = 1, stopped = 1))
        assertEquals(HomeSummary.Action.START_STOPPED, HomeSummary.action(v, stopped = 1))
    }

    @Test
    fun `the headline counts running tools in the plural`() {
        assertEquals(
            "3 tools running",
            HomeSummary.headline(HomeSummary.Verdict.RUNNING, running = 3, stopped = 0),
        )
    }

    @Test
    fun `a stale failure flag on an empty device still asks for a tool`() {
        val v = HomeSummary.verdict(installed = 0, running = 0, stopped = 0, needsAttention = true)
        assertEquals(HomeSummary.Verdict.NOTHING_INSTALLED, v)
    }

    @Test
    fun `a failed tool points at Tools rather than at a Start`() {
        val v = HomeSummary.verdict(installed = 1, running = 0, stopped = 1, needsAttention = true)
        assertEquals("Something needs attention", HomeSummary.headline(v, running = 0, stopped = 1))
        assertEquals(HomeSummary.Action.CHOOSE_TOOL, HomeSummary.action(v, stopped = 1))
    }

    @Test
    fun `restart everything is still a label for the secondary action`() {
        assertEquals(
            "Restart all tools",
            HomeSummary.actionLabel(HomeSummary.Action.RESTART_EVERYTHING),
        )
    }
}
