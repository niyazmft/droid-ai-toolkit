package dev.droidai.launcher

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Clear
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay

/**
 * Tools as tools, grouped by what the user can act on, not by our taxonomy.
 *
 * The category chips (All / Agents / Utilities / Workflows) were the wrong axis: they
 * described how the catalog is filed internally rather than answering "what do I have, and
 * what is broken". A phone screen has room for the answer, not for the filing cabinet.
 *
 * Three groups, in the order a person actually needs them:
 *
 *   Needs attention — installed but something is wrong, with the reason on the card
 *   Installed       — present and quiet
 *   Not installed   — the catalog
 *
 * A tool appears in exactly one of them. Sections collapse, and the one the user is most
 * likely to want (Installed) is open first; Not installed opens by itself on a device that
 * has nothing yet, because then the catalog *is* the screen.
 */
private enum class Group {
    ATTENTION,
    INSTALLED,
    AVAILABLE,
}

private data class ToolRow(
    val key: String,
    val title: String,
    val blurb: String,
    val version: String,
    val installed: Boolean,
    val issue: String?,
    /** What the service snapshot says, and therefore which button leads. */
    val state: ToolStatePolicy.View,
    val actions: List<Protocol.Action>,
    /** Device cpu, so an unsupported row can say which cpu it has. */
    val cpu: String = "",
    /**
     * False when the action's own `requires.arch` excludes this device.
     *
     * The engine refuses such a run at preflight with exit 3, so offering the button
     * only produces "Command failed (exit 3)" with no explanation — on y6 that was the
     * whole Hermes/Nanobot/Paperclip experience. The catalog already carries the list;
     * the app just has to read it.
     */
    val supported: Boolean = true,
    /**
     * A precondition the engine reports as unmet (PostgreSQL down, no matching wheel).
     *
     * Unlike memory, these are not advisory: the engine refuses, and `--force` does not
     * override them. Naming it on the card replaces a bare exit 3 with a reason.
     */
    val blocked: String? = null,
) {
    val group: Group
        get() =
            when {
                issue != null -> Group.ATTENTION
                installed -> Group.INSTALLED
                else -> Group.AVAILABLE
            }
}

/**
 * Where the engine says a tool lives.
 *
 * Delegates to [Protocol.Snapshot.isInstalled] so there is one rule for "installed" in the
 * app: this file used to carry its own copy, and the ViewModel carried a third, which is
 * how a `--fast` snapshot could report a tool as gone while it served traffic.
 */
private fun isInstalled(
    snapshot: Protocol.Snapshot?,
    key: String,
): Boolean = snapshot?.isInstalled(key) ?: false

private fun versionOf(
    snapshot: Protocol.Snapshot?,
    key: String,
): String = snapshot?.versionOf(key).orEmpty()

/**
 * Why this tool needs attention, or null.
 *
 * Three signals, each stated on the card so the group is never a mystery:
 *
 *   Disappeared      — we recorded it installed and the files are gone
 *   Last attempt failed — an install/repair run here ended non-zero
 *
 * A stopped service is not listed here: it is a normal state with a Start button, not a
 * mystery. The card says "Stopped" and leads with Start.
 */
private fun issueFor(
    key: String,
    installed: Boolean,
    knownInstalled: Set<String>,
    failedTools: Set<String>,
): String? {
    if (!installed && key in knownInstalled) return "Disappeared — its files are gone"
    if (key in failedTools) return "Last attempt failed"
    return null
}

private fun rows(
    snapshot: Protocol.Snapshot?,
    actions: List<Protocol.Action>,
    knownInstalled: Set<String>,
    failedTools: Set<String>,
): List<ToolRow> =
    ToolCatalog.entries.mapNotNull { entry ->
        val key = entry.key
        val mine = actions.filter { it.id.startsWith("$key.") }.sortedBy { it.id }
        if (mine.isEmpty()) return@mapNotNull null
        val installed = isInstalled(snapshot, key)
        // The install action carries the arch restriction; its uninstall sibling is
        // deliberately unrestricted (removing something must work on any cpu).
        val install = mine.firstOrNull { it.id.endsWith(".install") }
        val archs = install?.arch.orEmpty()
        val cpu = snapshot?.device?.arch.orEmpty()
        val supported = archs.isEmpty() || cpu.isBlank() || archs.any { it.equals(cpu, ignoreCase = true) }
        // Only the engine's negative answers matter; an older engine sends no `checks`
        // at all, and then nothing is claimed about the precondition.
        val unmet =
            install
                ?.predicates
                .orEmpty()
                .filter { snapshot?.checks?.get(it) == false }
        val blocked = unmet.firstOrNull()?.let { Protocol.checkLabel(it) }
        val state =
            ToolStatePolicy.view(
                key = key,
                installed = installed,
                services = snapshot?.services.orEmpty(),
                web = snapshot?.web.orEmpty(),
                supported = supported,
                blocked = blocked != null,
            )
        ToolRow(
            key = key,
            title = entry.title,
            blurb = ToolCatalog.blurb(key) ?: mine.joinToString(" ") { it.summary },
            version = Format.toolVersion(versionOf(snapshot, key)),
            installed = installed,
            issue = issueFor(key, installed, knownInstalled, failedTools),
            state = state,
            actions = mine,
            cpu = cpu,
            supported = supported,
            blocked = blocked,
        )
    }

private fun actionLabel(
    action: Protocol.Action,
    installed: Boolean,
    running: Boolean,
): String =
    when {
        action.destructive -> "Remove…"
        action.id.endsWith(".start") -> if (running) "Restart" else "Start"
        action.id.endsWith(".stop") -> "Stop"
        action.id.endsWith(".update") -> "Update"
        action.id.endsWith(".repair") -> "Repair"
        // The primary Hermes action installs when absent and repairs when present.
        // Its update sibling must keep the normal "Update" label, so match the id.
        action.id == "hermes.install" && installed -> "Repair"
        // Paperclip is supported at one pinned release (v0.3.1, the free edition);
        // running it again is a reinstall of that release, not an update.
        action.id == "paperclip.install" && installed -> "Reinstall"
        action.id.endsWith(".install") && installed -> "Update"
        else -> "Install"
    }

@Composable
fun PackagesScreen(
    snapshot: Protocol.Snapshot?,
    actions: List<Protocol.Action>,
    running: Boolean,
    knownInstalled: Set<String> = emptySet(),
    failedTools: Set<String> = emptySet(),
    onRun: (Protocol.Action) -> Unit,
    onOpenUrl: (String) -> Unit = {},
    /** A tool Home (or a notification) asked to show; scrolled into view once. */
    focusTool: String? = null,
    onFocusConsumed: () -> Unit = {},
) {
    var query by rememberSaveable { mutableStateOf("") }

    val all =
        remember(snapshot, actions, knownInstalled, failedTools) {
            rows(snapshot, actions, knownInstalled, failedTools)
        }

    val matching =
        all.filter { row ->
            query.isBlank() ||
                row.title.contains(query, ignoreCase = true) ||
                row.blurb.contains(query, ignoreCase = true)
        }

    val attention = matching.filter { it.group == Group.ATTENTION }
    val installed = matching.filter { it.group == Group.INSTALLED }
    val available = matching.filter { it.group == Group.AVAILABLE }

    // Open the useful ones; open the catalog only when the device has nothing yet, because
    // a fresh install must not present three collapsed headers and no way forward.
    var attentionOpen by rememberSaveable { mutableStateOf<Boolean?>(null) }
    var installedOpen by rememberSaveable { mutableStateOf<Boolean?>(null) }
    var availableOpen by rememberSaveable { mutableStateOf<Boolean?>(null) }

    val attentionExpanded = attentionOpen ?: true
    val installedExpanded = installedOpen ?: true
    val availableExpanded = availableOpen ?: (installed.isEmpty() && attention.isEmpty())

    // A focused tool may be in a collapsed group. Expand every group first, so the card is
    // actually composed when ToolRow asks its parent scroll container to reveal it.
    LaunchedEffect(focusTool) {
        if (focusTool != null) {
            attentionOpen = true
            installedOpen = true
            availableOpen = true
        }
    }

    Column(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom) {
            Text(stringResource(R.string.tools_tools), style = MaterialTheme.typography.headlineMedium)
            Spacer(Modifier.weight(1f))
            Text(
                stringResource(R.string.tools_of_installed, all.count { it.installed }, all.size),
                style = UiType.meta,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                // Sits on the title's baseline rather than on the row's box.
                modifier = Modifier.padding(bottom = 4.dp),
            )
        }

        SearchField(query) { query = it }

        if (matching.isEmpty()) {
            // Only an actual search says "nothing matches". With no query and no catalog
            // yet, the honest line is that the list is still being read.
            Text(
                if (query.isBlank()) "Reading the tool list…" else "Nothing matches \"$query\"",
                style = UiType.meta,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }

        if (attention.isNotEmpty()) {
            GroupSection(
                "Needs attention",
                attention,
                attentionExpanded,
                running,
                onRun,
                onOpenUrl,
                focusTool,
                onFocusConsumed,
            ) {
                attentionOpen = !attentionExpanded
            }
        }

        if (installed.isNotEmpty()) {
            GroupSection(
                "Installed",
                installed,
                installedExpanded,
                running,
                onRun,
                onOpenUrl,
                focusTool,
                onFocusConsumed,
            ) {
                installedOpen = !installedExpanded
            }
        }

        if (available.isNotEmpty()) {
            GroupSection(
                "Not installed",
                available,
                availableExpanded,
                running,
                onRun,
                onOpenUrl,
                focusTool,
                onFocusConsumed,
            ) {
                availableOpen = !availableExpanded
            }
        }
    }
}

/**
 * Label, then one card holding every row in the group.
 *
 * The group is the card, not each row: that is what keeps "Installed" and "Not installed"
 * as two objects on the page instead of a flat list, and it is where the 16 dp radius
 * does its work.
 */
@Composable
private fun GroupSection(
    title: String,
    rows: List<ToolRow>,
    expanded: Boolean,
    running: Boolean,
    onRun: (Protocol.Action) -> Unit,
    onOpenUrl: (String) -> Unit,
    focusTool: String?,
    onFocusConsumed: () -> Unit,
    onToggle: () -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        GroupHeader(title, rows.size, expanded, onToggle)
        if (expanded) {
            UiCard(contentPadding = PaddingValues(0.dp), spacing = 0.dp) {
                rows.forEachIndexed { index, row ->
                    if (index > 0) {
                        UiDivider(Modifier.padding(horizontal = 16.dp))
                    }
                    ToolRow(
                        row = row,
                        running = running,
                        onRun = onRun,
                        onOpenUrl = onOpenUrl,
                        focused = row.key == focusTool,
                        onFocusConsumed = onFocusConsumed,
                    )
                }
            }
        }
    }
}

/**
 * A collapsible group label.
 *
 * `stateDescription` is what makes this usable without sight: a screen reader announces
 * "Installed, 3 tools, collapsed, button" instead of three unlabelled words.
 */
@Composable
private fun GroupHeader(
    title: String,
    count: Int,
    expanded: Boolean,
    onToggle: () -> Unit,
) {
    // Resolved here, not inside the modifiers: `semantics { }` is a receiver lambda, not a
    // composable scope, so stringResource cannot be called from inside it.
    val actionLabel = if (expanded) stringResource(R.string.tools_collapse) else stringResource(R.string.tools_expand)
    val stateText = if (expanded) stringResource(R.string.tools_expanded) else stringResource(R.string.tools_collapsed)

    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 40.dp)
            .clickable(
                onClickLabel = actionLabel,
                role = Role.Button,
                onClick = onToggle,
            ).semantics { stateDescription = stateText },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            title,
            style = UiType.subtle,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Spacer(Modifier.width(8.dp))
        Text(
            stringResource(R.string.tools_text, count),
            style = UiType.meta,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Spacer(Modifier.weight(1f))
        val rotation by animateFloatAsState(if (expanded) 0f else -90f, label = stringResource(R.string.tools_chevron))
        Icon(
            Icons.Filled.KeyboardArrowDown,
            contentDescription = null,
            modifier = Modifier.size(18.dp).rotate(rotation),
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

/**
 * Search.
 *
 * A pill, because that is the shape this vocabulary uses for anything you touch. The
 * placeholder and the field share one fixed-height box, so the two lines cannot drift
 * apart — the previous design's prompt sat high because only the field was padded.
 */
@Composable
private fun SearchField(
    query: String,
    onChange: (String) -> Unit,
) {
    Surface(
        modifier = Modifier.fillMaxWidth().height(52.dp),
        color = MaterialTheme.colorScheme.surface,
        shape = CircleShape,
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
    ) {
        Row(
            Modifier.fillMaxWidth().height(52.dp).padding(start = 16.dp, end = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(
                Icons.Filled.Search,
                contentDescription = null,
                modifier = Modifier.size(18.dp),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Box(
                Modifier.weight(1f).height(52.dp).padding(start = 10.dp, end = 8.dp),
                contentAlignment = Alignment.CenterStart,
            ) {
                if (query.isEmpty()) {
                    Text(
                        stringResource(R.string.tools_search_tools),
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                    )
                }
                BasicTextField(
                    value = query,
                    onValueChange = onChange,
                    singleLine = true,
                    textStyle =
                        MaterialTheme.typography.bodyMedium.copy(
                            color = MaterialTheme.colorScheme.onSurface,
                        ),
                    // The one place the accent appears in an input: the caret.
                    cursorBrush = SolidColor(Skin.palette.accent),
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                    modifier =
                        Modifier
                            .fillMaxWidth()
                            .semantics { stateDescription = "Search tools" },
                )
            }
            if (query.isNotEmpty()) {
                Box(
                    Modifier
                        .size(40.dp)
                        .clickable(onClickLabel = stringResource(R.string.tools_clear_search)) { onChange("") }
                        .semantics { role = Role.Button },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        Icons.Filled.Clear,
                        contentDescription = stringResource(R.string.tools_clear_search),
                        modifier = Modifier.size(18.dp),
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

/**
 * One tool inside the group card.
 *
 * Order is what a person scanning the list needs: name, then state on the line beneath it
 * ("Installed · v2026.9.8", or the reason it needs attention), then what the tool is, then
 * the direct actions. The first one is filled; the others are outlines. State is a dot and a
 * word, not a chip, so a list of six installed tools stays quiet.
 */
@OptIn(ExperimentalFoundationApi::class, ExperimentalLayoutApi::class)
@Composable
private fun ToolRow(
    row: ToolRow,
    running: Boolean,
    onRun: (Protocol.Action) -> Unit,
    onOpenUrl: (String) -> Unit,
    focused: Boolean,
    onFocusConsumed: () -> Unit,
) {
    val state = row.state
    val isRunning = state.state == ToolStatePolicy.State.RUNNING
    val layout = ToolActionLayoutPolicy.layout(state.primary, row.actions, state.url != null)
    var menuOpen by remember { mutableStateOf(false) }

    fun usable(action: Protocol.Action): Boolean =
        when {
            // Removing something must work on any CPU, even when the install spec has no
            // build for this device.
            action.destructive -> true
            !row.supported -> false
            action.id.endsWith(".start") || action.id.endsWith(".stop") -> true
            else -> row.blocked == null
        }
    val requester = remember { BringIntoViewRequester() }

    // Home and stop notifications send the user here. Scroll once, then clear the request so
    // a later visit is not dragged back to the same card.
    LaunchedEffect(focused) {
        if (focused) {
            delay(120)
            runCatching { requester.bringIntoView() }
            onFocusConsumed()
        }
    }

    Column(
        Modifier
            .fillMaxWidth()
            .bringIntoViewRequester(requester)
            .background(if (focused) MaterialTheme.colorScheme.primary.copy(alpha = 0.08f) else Color.Transparent)
            .padding(horizontal = 16.dp, vertical = 14.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Text(row.title, style = MaterialTheme.typography.titleMedium)

        when {
            row.issue != null -> UiState(row.issue, StateTone.ATTENTION)
            state.state == ToolStatePolicy.State.RUNNING ->
                UiState(
                    if (state.restarts > 0) {
                        stringResource(R.string.tools_running_restarts, state.memMb, state.restarts)
                    } else {
                        stringResource(R.string.tools_running_mb, state.memMb)
                    },
                    StateTone.OK,
                )
            state.state == ToolStatePolicy.State.STOPPED ->
                UiState(stringResource(R.string.home_stopped), StateTone.ATTENTION)
            state.state == ToolStatePolicy.State.READY ->
                UiState(
                    if (row.version.isNotBlank()) "Ready · v${row.version}" else stringResource(R.string.tools_ready),
                    StateTone.OK,
                )
            state.state == ToolStatePolicy.State.BLOCKED ->
                UiState(row.blocked ?: stringResource(R.string.tools_cant_run), StateTone.PLAIN)
            !row.supported ->
                // Said plainly, and before the user taps: this is not a device fault,
                // the tool has no build for this cpu.
                UiState(
                    if (row.cpu.isBlank()) "Not available for this device" else "No build for ${row.cpu}",
                    StateTone.PLAIN,
                )
            row.blocked != null -> UiState(row.blocked, StateTone.PLAIN)
            else -> UiState(stringResource(R.string.tools_not_installed), StateTone.PLAIN)
        }

        Text(
            row.blurb,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 3,
            overflow = TextOverflow.Ellipsis,
        )

        state.setupPassword?.let { password ->
            Text(
                stringResource(R.string.tools_setup_password, password),
                style = MaterialTheme.typography.bodySmall,
                fontFamily = FontFamily.Monospace,
            )
        }

        // Up to three direct actions, then More for the rest. The first is the filled
        // primary: Open for a web tool, Restart for an agent, Start when stopped, Update
        // for a CLI, Install when absent. The engine still owns every action.
        //
        // The third button is conditional: measure the labels at the current font scale and
        // keep the largest prefix that fits beside More. On a large-text phone the third
        // action moves into More instead of wrapping the row or clipping the menu.
        BoxWithConstraints(Modifier.fillMaxWidth().padding(top = 2.dp)) {
            val density = LocalDensity.current
            val textMeasurer = rememberTextMeasurer()
            val openLabel = stringResource(R.string.tools_open)
            val compactPadding = 16.dp
            val gap = 3.dp
            val moreWidth = 40.dp

            fun labelWidth(label: String) =
                with(density) {
                    textMeasurer
                        .measure(
                            AnnotatedString(label),
                            style = UiType.pill,
                            maxLines = 1,
                            softWrap = false,
                        ).size.width
                        .toDp()
                } + compactPadding

            val openWidth = if (layout.openPrimary) labelWidth(openLabel) else 0.dp
            val directWidths =
                layout.direct.map { labelWidth(actionLabel(it, row.installed, isRunning)) }
            val minimum = if (layout.openPrimary) 0 else minOf(1, layout.direct.size)

            fun fits(count: Int): Boolean {
                val shown = layout.withDirectCount(count)
                val more = if (shown.menu.isNotEmpty()) moreWidth else 0.dp
                val items = (if (layout.openPrimary) 1 else 0) + count + if (more > 0.dp) 1 else 0
                val total =
                    openWidth +
                        directWidths.take(count).fold(0.dp) { sum, width -> sum + width } +
                        more +
                        gap * (items - 1).coerceAtLeast(0)
                return total <= maxWidth
            }

            var directCount = layout.direct.size
            while (directCount > minimum && !fits(directCount)) directCount--
            val shown = layout.withDirectCount(directCount)

            FlowRow(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(gap, Alignment.End),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                if (shown.openPrimary) {
                    UiPill(
                        label = openLabel,
                        onClick = { state.url?.let(onOpenUrl) },
                        enabled = !running && row.supported && state.url != null,
                        compact = true,
                    )
                }
                shown.direct.forEachIndexed { index, action ->
                    val isPrimary = !shown.openPrimary && index == 0
                    UiPill(
                        label = actionLabel(action, row.installed, isRunning),
                        onClick = { onRun(action) },
                        enabled = !running && usable(action),
                        ghost = !isPrimary,
                        compact = true,
                    )
                }
                if (shown.menu.isNotEmpty()) {
                    Box {
                        IconButton(
                            onClick = { menuOpen = true },
                            modifier = Modifier.size(40.dp),
                            enabled = !running,
                        ) {
                            Icon(
                                Icons.Filled.MoreVert,
                                contentDescription = stringResource(R.string.tools_more_actions_for, row.title),
                                modifier = Modifier.size(20.dp),
                                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                            shown.menu.forEach { action ->
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            actionLabel(action, row.installed, isRunning),
                                            color =
                                                if (action.destructive) {
                                                    MaterialTheme.colorScheme.error
                                                } else {
                                                    MaterialTheme.colorScheme.onSurface
                                                },
                                        )
                                    },
                                    enabled = usable(action),
                                    onClick = {
                                        menuOpen = false
                                        onRun(action)
                                    },
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}
