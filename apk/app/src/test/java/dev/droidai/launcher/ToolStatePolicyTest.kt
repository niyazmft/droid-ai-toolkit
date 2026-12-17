package dev.droidai.launcher

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * The card's state and primary button, decided without a device.
 *
 * The bug this exists for: an installed gateway whose PM2 entry was stopped offered "Update"
 * as its only button, because the catalog's first action won. A non-technical user could see
 * the tool was installed and had no way to start it.
 */
class ToolStatePolicyTest {
    private fun service(
        name: String,
        status: String = "online",
        tool: String? = name,
        internal: Boolean = false,
        mem: Int = 40,
        restarts: Int = 0,
    ) = Protocol.Service(
        name = name,
        status = status,
        restarts = restarts,
        memMb = mem,
        tool = tool,
        internalService = internal,
    )

    private fun view(
        key: String,
        installed: Boolean = true,
        services: List<Protocol.Service> = emptyList(),
        web: Map<String, Protocol.Web> = emptyMap(),
        supported: Boolean = true,
        blocked: Boolean = false,
    ) = ToolStatePolicy.view(key, installed, services, web, supported, blocked)

    @Test
    fun `an installed service with no PM2 entry is stopped and leads with Start`() {
        val v = view("openclaw", services = emptyList())
        assertEquals(ToolStatePolicy.State.STOPPED, v.state)
        assertEquals(ToolStatePolicy.Primary.START, v.primary)
        assertEquals("openclaw", v.serviceName)
    }

    @Test
    fun `a stopped PM2 entry is stopped and leads with Start`() {
        val v = view("hermes", services = listOf(service("hermes", status = "stopped")))
        assertEquals(ToolStatePolicy.State.STOPPED, v.state)
        assertEquals(ToolStatePolicy.Primary.START, v.primary)
    }

    @Test
    fun `a running agent leads with Restart, because it has no web page`() {
        val v = view("openclaw", services = listOf(service("openclaw", mem = 120, restarts = 2)))
        assertEquals(ToolStatePolicy.State.RUNNING, v.state)
        assertEquals(ToolStatePolicy.Primary.RESTART, v.primary)
        assertEquals(120, v.memMb)
        assertEquals(2, v.restarts)
        assertNull(v.url)
    }

    @Test
    fun `a running web tool leads with Open and carries its address`() {
        val v =
            view(
                "n8n",
                services = listOf(service("n8n")),
                web = mapOf("n8n" to Protocol.Web("https://192.0.2.1:8443", "abc")),
            )
        assertEquals(ToolStatePolicy.State.RUNNING, v.state)
        assertEquals(ToolStatePolicy.Primary.OPEN, v.primary)
        assertEquals("https://192.0.2.1:8443", v.url)
        assertEquals("abc", v.setupPassword)
    }

    @Test
    fun `n8n is not running when its TLS proxy is down`() {
        val v =
            view(
                "n8n",
                services =
                    listOf(
                        service("n8n"),
                        service("n8n-proxy", status = "stopped", tool = "n8n", internal = true),
                    ),
                web = mapOf("n8n" to Protocol.Web("https://192.0.2.1:8443")),
            )
        assertEquals(ToolStatePolicy.State.STOPPED, v.state)
        assertEquals(ToolStatePolicy.Primary.START, v.primary)
    }

    @Test
    fun `a blocked Paperclip install can still be started, because Start brings PostgreSQL up`() {
        val v = view("paperclip", services = emptyList(), blocked = true)
        assertEquals(ToolStatePolicy.State.STOPPED, v.state)
        assertEquals(ToolStatePolicy.Primary.START, v.primary)
    }

    @Test
    fun `an installed CLI is ready in Termux and leads with Update`() {
        val v = view("pi", services = emptyList())
        assertEquals(ToolStatePolicy.State.READY, v.state)
        assertEquals(ToolStatePolicy.Primary.UPDATE, v.primary)
    }

    @Test
    fun `a tool that is not installed leads with Install`() {
        val v = view("n8n", installed = false)
        assertEquals(ToolStatePolicy.State.NOT_INSTALLED, v.state)
        assertEquals(ToolStatePolicy.Primary.INSTALL, v.primary)
    }

    @Test
    fun `a blocked tool that is not installed is blocked, not offered Start`() {
        val v = view("paperclip", installed = false, blocked = true)
        assertEquals(ToolStatePolicy.State.BLOCKED, v.state)
        assertEquals(ToolStatePolicy.Primary.INSTALL, v.primary)
    }

    @Test
    fun `an older engine without tool fields is mapped by process name`() {
        val v = view("n8n", services = listOf(service("n8n", tool = null)))
        assertEquals(ToolStatePolicy.State.RUNNING, v.state)
        assertEquals(ToolStatePolicy.Primary.RESTART, v.primary)
    }

    @Test
    fun `online tools require every process in the group, including the n8n proxy`() {
        val both =
            listOf(
                service("n8n"),
                service("n8n-proxy", tool = "n8n", internal = true),
            )
        assertEquals(setOf("n8n"), ToolStatePolicy.onlineTools(both))

        val proxyDown =
            listOf(
                service("n8n"),
                service("n8n-proxy", status = "stopped", tool = "n8n", internal = true),
            )
        assertEquals(emptySet<String>(), ToolStatePolicy.onlineTools(proxyDown))
    }

    @Test
    fun `unknown PM2 processes do not become alertable tools`() {
        assertEquals(
            emptySet<String>(),
            ToolStatePolicy.onlineTools(listOf(service("some-other-service"))),
        )
    }
}
