package dev.droidai.launcher

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The three-button card layout, pinned without a device.
 *
 * The card shows at most three direct actions and keeps the rest in More. The mapping differs
 * by state because the useful actions differ: a stopped tool leads with Start, a running agent
 * with Restart, a web tool with Open, and a command-line tool with Update.
 */
class ToolActionLayoutTest {
    private fun action(
        id: String,
        destructive: Boolean = false,
    ) = Protocol.Action(
        id = id,
        title = id,
        summary = "",
        category = "test",
        destructive = destructive,
        minMemMb = 0,
        minDiskMb = 0,
        arch = emptyList(),
    )

    private fun ids(actions: List<Protocol.Action>): List<String> = actions.map { it.id }

    private val openclaw =
        listOf(
            action("openclaw.install"),
            action("openclaw.repair"),
            action("openclaw.start"),
            action("openclaw.stop"),
            action("openclaw.uninstall", destructive = true),
        )

    private val n8n =
        listOf(
            action("n8n.install"),
            action("n8n.repair"),
            action("n8n.start"),
            action("n8n.stop"),
            action("n8n.uninstall", destructive = true),
        )

    private val hermes =
        listOf(
            action("hermes.install"),
            action("hermes.update"),
            action("hermes.start"),
            action("hermes.stop"),
            action("hermes.uninstall", destructive = true),
        )

    private val ollama =
        listOf(
            action("ollama.install"),
            action("ollama.start"),
            action("ollama.stop"),
            action("ollama.uninstall", destructive = true),
        )

    @Test
    fun `a running agent gets Restart, Stop and Update, with repair and remove in More`() {
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.RESTART, openclaw, hasUrl = false)
        assertFalse(layout.openPrimary)
        assertEquals(listOf("openclaw.start", "openclaw.stop", "openclaw.install"), ids(layout.direct))
        assertEquals(listOf("openclaw.repair", "openclaw.uninstall"), ids(layout.menu))
    }

    @Test
    fun `a running web tool gets Open, Stop and Restart, with update in More`() {
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.OPEN, n8n, hasUrl = true)
        assertTrue(layout.openPrimary)
        assertEquals(listOf("n8n.stop", "n8n.start"), ids(layout.direct))
        assertEquals(listOf("n8n.install", "n8n.repair", "n8n.uninstall"), ids(layout.menu))
    }

    @Test
    fun `a stopped tool gets Start, Update and Repair, with only Remove in More`() {
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.START, openclaw, hasUrl = false)
        assertEquals(listOf("openclaw.start", "openclaw.install", "openclaw.repair"), ids(layout.direct))
        assertEquals(listOf("openclaw.uninstall"), ids(layout.menu))
    }

    @Test
    fun `a CLI gets Update and Repair, with Remove in More`() {
        val pi =
            listOf(
                action("pi.install"),
                action("pi.repair"),
                action("pi.uninstall", destructive = true),
            )
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.UPDATE, pi, hasUrl = false)
        assertEquals(listOf("pi.install", "pi.repair"), ids(layout.direct))
        assertEquals(listOf("pi.uninstall"), ids(layout.menu))
    }

    @Test
    fun `Hermes uses its explicit update action and keeps install as Repair in More`() {
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.RESTART, hermes, hasUrl = false)
        assertEquals(listOf("hermes.start", "hermes.stop", "hermes.update"), ids(layout.direct))
        assertEquals(listOf("hermes.install", "hermes.uninstall"), ids(layout.menu))
    }

    @Test
    fun `a tool without a repair action simply shows two direct actions`() {
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.RESTART, ollama, hasUrl = false)
        assertEquals(listOf("ollama.start", "ollama.stop", "ollama.install"), ids(layout.direct))
        assertEquals(listOf("ollama.uninstall"), ids(layout.menu))
    }

    @Test
    fun `a not-installed tool keeps Install as its one primary action`() {
        val actions =
            listOf(
                action("n8n.install"),
                action("n8n.uninstall", destructive = true),
            )
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.INSTALL, actions, hasUrl = false)
        assertEquals(listOf("n8n.install"), ids(layout.direct))
        assertEquals(listOf("n8n.uninstall"), ids(layout.menu))
    }

    @Test
    fun `an Open primary is only marked when an address exists`() {
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.OPEN, n8n, hasUrl = false)
        assertFalse(layout.openPrimary)
    }

    @Test
    fun `fitting fewer buttons moves the tail of the row into More`() {
        val full = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.RESTART, openclaw, hasUrl = false)
        val fitted = full.withDirectCount(2)
        assertEquals(listOf("openclaw.start", "openclaw.stop"), ids(fitted.direct))
        assertEquals(
            listOf("openclaw.install", "openclaw.repair", "openclaw.uninstall"),
            ids(fitted.menu),
        )
    }

    @Test
    fun `a web tool keeps Open plus Stop when Restart moves to More`() {
        val full = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.OPEN, n8n, hasUrl = true)
        val fitted = full.withDirectCount(1)
        assertTrue(fitted.openPrimary)
        assertEquals(listOf("n8n.stop"), ids(fitted.direct))
        assertEquals(
            listOf("n8n.start", "n8n.install", "n8n.repair", "n8n.uninstall"),
            ids(fitted.menu),
        )
    }

    @Test
    fun `the direct row never exceeds three actions`() {
        val many =
            openclaw +
                listOf(
                    action("openclaw.update"),
                    action("openclaw.restart"),
                )
        val layout = ToolActionLayoutPolicy.layout(ToolStatePolicy.Primary.RESTART, many, hasUrl = false)
        assertTrue(layout.direct.size <= 3)
        assertEquals(listOf("openclaw.start", "openclaw.stop", "openclaw.update"), ids(layout.direct))
    }
}
