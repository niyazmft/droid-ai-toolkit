package dev.droidai.launcher

/**
 * The tool names and one-line purposes the screens share.
 *
 * These used to be private to PackagesScreen, which is why Home could only list the three tools
 * whose names were typed into it by hand. The catalog is presentation data, not engine data:
 * the engine's action list remains the source of what can be run, and a tool with no actions is
 * still absent from Tools.
 */
internal data class CatalogEntry(
    val key: String,
    val title: String,
    val category: String,
)

internal object ToolCatalog {
    val entries =
        listOf(
            CatalogEntry("openclaw", "OpenClaw gateway", "agents"),
            CatalogEntry("hermes", "Hermes Agent", "agents"),
            CatalogEntry("pi", "Pi coding agent", "agents"),
            CatalogEntry("nanobot", "Nanobot", "agents"),
            CatalogEntry("ollama", "Ollama", "utilities"),
            CatalogEntry("gemini", "Gemini CLI", "utilities"),
            CatalogEntry("n8n", "n8n", "workflows"),
            CatalogEntry("paperclip", "Paperclip v0.3.1", "workflows"),
        )

    private val blurbs =
        mapOf(
            "openclaw" to "A personal agent gateway that connects your agents to chat apps.",
            "hermes" to "Nous Research's agent, with tools and memory.",
            "pi" to "A lightweight coding agent you can run from the terminal.",
            "nanobot" to "A small agent runtime for scripts and tasks.",
            "ollama" to "Runs AI models locally on this device.",
            "gemini" to "Google's Gemini command-line assistant.",
            "n8n" to "Automate things with workflows, like a self-hosted Zapier.",
            "paperclip" to "A free, self-hosted multi-agent workspace with a web interface (v0.3.1).",
        )

    /** The full name used on the Tools card. */
    fun title(key: String): String = entries.firstOrNull { it.key == key }?.title ?: key

    /**
     * A name that fits a Home row next to memory and a status word.
     *
     * "OpenClaw gateway" wrapped onto two lines and pushed the figures away; the card still
     * uses the full name, where there is room for it.
     */
    fun shortTitle(key: String): String =
        when (key) {
            "openclaw" -> "OpenClaw"
            "hermes" -> "Hermes"
            "pi" -> "Pi"
            "gemini" -> "Gemini"
            "paperclip" -> "Paperclip"
            else -> title(key)
        }

    fun blurb(key: String): String? = blurbs[key]
}
