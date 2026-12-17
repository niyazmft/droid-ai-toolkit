package dev.droidai.launcher

/**
 * What a Tools card should say and do, from the last snapshot.
 *
 * This used to be implicit in the markup: the first non-destructive catalog action became the
 * primary button, which is why an installed but stopped tool offered "Update" and nothing else.
 * A person who has just installed a gateway needs "Start" — the state, not the catalog order,
 * decides the button.
 *
 * Pure and tested. The service mapping is the engine's (`service.tool`); the name fallback keeps
 * an older engine working, where every PM2 process was listed without its tool.
 */
internal object ToolStatePolicy {
    /** Tools whose installed form keeps a process running. Pi and Gemini are terminals. */
    val SERVICE_TOOLS = setOf("openclaw", "hermes", "n8n", "paperclip", "ollama", "nanobot")

    enum class State {
        NOT_INSTALLED,

        /** Installed, service tool, nothing running. The Start case. */
        STOPPED,
        RUNNING,

        /** Installed CLI; "running" does not apply. */
        READY,

        /** A hard precondition is unmet (PostgreSQL down and not startable by the action). */
        BLOCKED,
    }

    enum class Primary { INSTALL, START, OPEN, RESTART, UPDATE }

    data class View(
        val state: State,
        val primary: Primary,
        val serviceName: String,
        val url: String?,
        val setupPassword: String?,
        val memMb: Int,
        val restarts: Int,
    )

    /** The catalog tool a PM2 process belongs to, with the pre-`tool` field fallback. */
    fun toolOf(service: Protocol.Service): String =
        service.tool ?: if (service.name.startsWith("n8n")) "n8n" else service.name

    /**
     * Tools whose process group is entirely online.
     *
     * A tool is not "up" while the n8n proxy is stopped, because Open would land on a 502.
     * Unknown PM2 processes are ignored: this set drives alerts, and there is no card to
     * send the user to for them.
     */
    fun onlineTools(services: List<Protocol.Service>): Set<String> =
        services
            .groupBy(::toolOf)
            .filter { (tool, group) ->
                tool in SERVICE_TOOLS && group.isNotEmpty() && group.all { it.status == "online" }
            }.keys

    fun view(
        key: String,
        installed: Boolean,
        services: List<Protocol.Service>,
        web: Map<String, Protocol.Web>,
        supported: Boolean,
        blocked: Boolean,
    ): View {
        val mine = services.filter { toolOf(it) == key }
        val external = mine.filter { !it.internalService }
        // n8n-proxy is part of n8n: if it is down, Open would land on a 502, so the tool
        // is not "running" even when the editor process itself is online.
        val running = mine.isNotEmpty() && mine.all { it.status == "online" }
        val serviceTool = key in SERVICE_TOOLS || mine.isNotEmpty()
        val address = web[key]

        val state =
            when {
                !installed -> if (blocked) State.BLOCKED else State.NOT_INSTALLED
                !supported -> State.NOT_INSTALLED
                // A blocked install predicate is not a blocked Start: Paperclip's start
                // brings PostgreSQL up itself, so an installed service may still start.
                blocked && !serviceTool -> State.BLOCKED
                !serviceTool -> State.READY
                running -> State.RUNNING
                else -> State.STOPPED
            }

        val primary =
            when (state) {
                State.NOT_INSTALLED, State.BLOCKED -> Primary.INSTALL
                State.STOPPED -> Primary.START
                State.RUNNING -> if (address != null) Primary.OPEN else Primary.RESTART
                State.READY -> Primary.UPDATE
            }

        val online = external.filter { it.status == "online" }
        return View(
            state = state,
            primary = primary,
            serviceName = external.firstOrNull()?.name ?: key,
            url = address?.url,
            setupPassword = address?.setupPassword,
            memMb = online.sumOf { it.memMb },
            restarts = online.maxOfOrNull { it.restarts } ?: 0,
        )
    }
}
