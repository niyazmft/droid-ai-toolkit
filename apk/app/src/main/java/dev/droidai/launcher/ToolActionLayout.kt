package dev.droidai.launcher

/**
 * The three-button card layout: up to three direct actions, everything else in More.
 *
 * The layout is a presentation decision, so it is pure and tested. The engine still owns the
 * actions; this only chooses which ones are one tap away for a given card state.
 *
 *   running agent   Restart, Stop, Update   | More: Repair, Remove
 *   running web     Open, Stop, Restart     | More: Update, Repair, Remove
 *   stopped         Start, Update, Repair   | More: Remove
 *   command line    Update, Repair          | More: Remove
 *
 * Open is not a [Protocol.Action] because the app opens a URL in the browser; it is represented
 * by [openPrimary].
 */
internal data class ToolActionLayout(
    val openPrimary: Boolean,
    val direct: List<Protocol.Action>,
    val menu: List<Protocol.Action>,
) {
    /**
     * Fit fewer direct actions by moving the tail of the row into More.
     *
     * The UI measures the rendered labels and picks the largest prefix that fits beside the
     * overflow icon. The first action is always kept when it can be: it carries the primary
     * styling.
     */
    fun withDirectCount(count: Int): ToolActionLayout {
        val keep = count.coerceIn(0, direct.size)
        if (keep == direct.size) return this
        val dropped = direct.drop(keep)
        return copy(
            direct = direct.take(keep),
            menu = (menu + dropped).sortedBy(::actionRank),
        )
    }
}

internal object ToolActionLayoutPolicy {
    fun layout(
        primary: ToolStatePolicy.Primary,
        actions: List<Protocol.Action>,
        hasUrl: Boolean,
    ): ToolActionLayout {
        val start = find(actions) { it.id.endsWith(".start") }
        val stop = find(actions) { it.id.endsWith(".stop") }
        // Hermes has a separate update action; every other tool's install action is its
        // update path. Prefer the explicit one when both exist.
        val update = find(actions) { it.id.endsWith(".update") } ?: find(actions) { it.id.endsWith(".install") }
        // Hermes has no repair action; its install action is the repair-or-install path when
        // the tool is already present. The label on that row already says Repair.
        val repair =
            find(actions) { it.id.endsWith(".repair") }
                ?: find(actions) { it.id == "hermes.install" }
        // An older catalog might name the install differently; still give a not-installed
        // tool one primary button rather than an empty action row.
        val install =
            find(actions) { it.id.endsWith(".install") }
                ?: actions.firstOrNull { !it.destructive }

        val direct =
            when (primary) {
                ToolStatePolicy.Primary.OPEN ->
                    listOfNotNull(stop, start)
                ToolStatePolicy.Primary.RESTART ->
                    listOfNotNull(start, stop, update)
                ToolStatePolicy.Primary.START ->
                    listOfNotNull(start, update, repair)
                ToolStatePolicy.Primary.UPDATE ->
                    listOfNotNull(update, repair)
                ToolStatePolicy.Primary.INSTALL ->
                    listOfNotNull(install)
            }.distinctBy { it.id }.take(3)

        val directIds = direct.map { it.id }.toSet()
        val menu =
            actions
                .filter { it.id !in directIds }
                // A lifecycle action that did not make the direct row is not useful in More:
                // Start on a tool that is already installed, or Stop on a tool that is not
                // running, is noise.
                .filterNot { it.id.endsWith(".start") || it.id.endsWith(".stop") }
                .sortedBy(::actionRank)

        return ToolActionLayout(
            openPrimary = primary == ToolStatePolicy.Primary.OPEN && hasUrl,
            direct = direct,
            menu = menu,
        )
    }

    private fun find(
        actions: List<Protocol.Action>,
        predicate: (Protocol.Action) -> Boolean,
    ): Protocol.Action? = actions.firstOrNull(predicate)
}

/** Service controls first, catalog maintenance after, removal last. */
private fun actionRank(action: Protocol.Action): Int =
    when {
        action.destructive -> 6
        action.id.endsWith(".stop") -> 0
        action.id.endsWith(".start") -> 1
        action.id.endsWith(".restart") -> 2
        action.id.endsWith(".install") -> 3
        action.id.endsWith(".repair") -> 4
        else -> 5
    }
