package dev.droidai.launcher

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/**
 * The two things a person does: see whether it is running, and add or update a tool.
 *
 * Settings is behind the gear in the header, not a tab, and everything technical is one tap
 * further inside it (Advanced). The old bar had four tabs whose first one was a developer
 * console — a device table with `aarch64` and `API 29`, a per-service Stop/Restart list and an
 * `adb` command — which is the wrong first screen for someone who wants their agent to work.
 */
internal enum class Tab(
    val label: String,
) {
    HOME("Home"),
    TOOLS("Tools"),
}

/**
 * When the visible answer was read, as a clock time.
 *
 * It shares the header line with the model and arch — "TEST-DEVICE · aarch64 · 14:32" — so it
 * has to be a couple of tokens. A *relative* age ("2m ago") cannot be rendered once and
 * left alone: it needs a timer to stay honest, and that timer recomposed the whole Home
 * screen every 30 s, in the background, to change one word. A fixed time never goes stale.
 */
internal fun clockShort(epochMs: Long): String =
    Instant.ofEpochMilli(epochMs).atZone(ZoneId.systemDefault()).format(CLOCK_FMT)

/** Immutable and thread-safe; a fresh `SimpleDateFormat` per call is neither cheap nor needed. */
private val CLOCK_FMT: DateTimeFormatter = DateTimeFormatter.ofPattern("HH:mm", Locale.US)

/**
 * The wordmark and the one always-available action.
 *
 * Fixed above the scroller rather than inside it: Refresh used to scroll away, which on a
 * phone with nothing installed meant the only control you wanted was off-screen. The
 * amber block is the identity mark — the same amber that means "this is the action"
 * everywhere else, so nothing here is decoration for its own sake.
 */
@Composable
internal fun AppHeader(
    detail: String,
    age: String?,
    onRefresh: () -> Unit,
) {
    Row(
        Modifier.fillMaxWidth().padding(start = 16.dp, end = 6.dp, top = 12.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(stringResource(R.string.home_droid_ai), style = MaterialTheme.typography.headlineSmall)
            Spacer(Modifier.height(2.dp))
            // Plain text again: the device facts open from the bar below, with Settings. Two
            // navigation doors in two different places — one in the header, one in the footer —
            // is the cognitive load this review asked us to remove.
            Text(
                listOfNotNull(detail, age).joinToString(" · "),
                style = UiType.meta,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        IconButton(onClick = onRefresh, modifier = Modifier.size(44.dp)) {
            Icon(
                Icons.Filled.Refresh,
                contentDescription = stringResource(R.string.home_refresh),
                modifier = Modifier.size(20.dp),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

/**
 * The tab bar.
 *
 * A hand-drawn bar instead of Material's NavigationBar, because NavigationBar's identity
 * *is* the pill indicator — the one shape that made this app look like every other
 * Android app. Here the selected tab gets a 2 dp amber rule above the icon, which is how
 * a terminal marks the current tab, and the label is uppercase mono so the bar reads as a
 * row of commands rather than a row of app sections.
 */
@Composable
internal fun SoftTabBar(
    current: Tab,
    onSelect: (Tab) -> Unit,
    onOpenPhone: () -> Unit,
    onSettingsClick: () -> Unit,
    onSettings: Boolean,
    onPhone: Boolean,
) {
    val p = Skin.palette
    val dim = MaterialTheme.colorScheme.onSurfaceVariant
    Column(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.background).navigationBarsPadding()) {
        Row(
            // heightIn, not a fixed height: a fixed 62 dp cannot grow, so at a large font scale
            // the label had nowhere to go. The children below use `weight`, not `fillMaxHeight`,
            // for the same reason — a Scaffold bottomBar is measured with an unbounded max
            // height, and `fillMaxHeight` against an infinite constraint collapses the whole
            // Scaffold (the content went blank and the bar floated mid-screen when tried).
            Modifier.fillMaxWidth().heightIn(min = 62.dp).padding(horizontal = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Tab.values().forEach { t ->
                // selectable, not clickable: TalkBack needs role=Tab and the selected state,
                // which a bare clickable does not report. weight lives inside BarItem.
                TabItem(
                    tab = t,
                    selected = t == current && !onSettings && !onPhone,
                    onSelect = onSelect,
                )
            }

            // Both "go somewhere else" doors live here, next to one another, in the bar the
            // thumb is already at. They used to be split: Settings in the header, the device
            // facts behind the phone name *also* in the header — two navigation targets above
            // the content and none below, which is the opposite of where a phone user looks.
            //
            // All four get the same width and the same shape (icon over label), so the bar has
            // one rhythm: two of them happen to mark a tab you are on and two do not. Clustering
            // the doors at the right edge instead left an empty gutter in the middle and made
            // the bar read as two bars.
            BarItem(
                icon = Icons.Filled.Info,
                label = stringResource(R.string.home_device),
                description = stringResource(R.string.home_about_phone),
                selected = onPhone,
                tint = dim,
                onClick = onOpenPhone,
            )
            BarItem(
                icon = Icons.Filled.Settings,
                label = stringResource(R.string.home_settings),
                description = stringResource(R.string.home_settings),
                selected = onSettings,
                tint = dim,
                onClick = onSettingsClick,
            )
        }
    }
}

/**
 * A tab: the same look as a door, with the semantics of a tab.
 *
 * `selectable` cannot be folded into [BarItem] without giving the doors a role they do not have,
 * so the tab wraps the shared shape in its own selector.
 */
@Composable
private fun RowScope.TabItem(
    tab: Tab,
    selected: Boolean,
    onSelect: (Tab) -> Unit,
) {
    val p = Skin.palette
    Column(
        Modifier
            .weight(1f)
            // weight, not fillMaxHeight: the bar is measured with an unbounded max height (it is
            // a Scaffold bottomBar), and fillMaxHeight against an infinite constraint collapses
            // the whole Scaffold — the content went blank and the bar floated mid-screen when
            // this was tried.
            .fillMaxWidth()
            .selectable(selected = selected, role = Role.Tab) { onSelect(tab) }
            .padding(vertical = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        // The pill behind the icon is the only place the accent is used in chrome. It says
        // "you are here" without a border under the bar.
        Box(
            Modifier
                .size(width = 54.dp, height = 30.dp)
                .background(if (selected) p.accentSoft else Color.Transparent, CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                when (tab) {
                    Tab.HOME -> Icons.Filled.Home
                    Tab.TOOLS -> PackageIcon
                },
                // The label names the tab; a description here made TalkBack say
                // "Overview, Overview".
                contentDescription = null,
                modifier = Modifier.size(19.dp),
                tint = if (selected) p.accent else MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Spacer(Modifier.height(3.dp))
        Text(
            tab.label,
            style = UiType.tab,
            color = if (selected) p.accent else MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
        )
    }
}

/**
 * One segment of the bottom bar: an icon in a pill, a label under it, equal width.
 *
 * Shared by the two tabs and the two doors on purpose — the bar has one rhythm, and a door that
 * is drawn differently from its neighbours reads as a different kind of thing. The pill only
 * appears for the segment you are *on*; a door has no "here" state, so it never shows one.
 */
@Composable
private fun RowScope.BarItem(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    label: String,
    description: String,
    selected: Boolean,
    tint: Color,
    onClick: () -> Unit,
) {
    val p = Skin.palette
    Column(
        Modifier
            .weight(1f)
            .fillMaxWidth()
            .clickable(role = Role.Button, onClick = onClick)
            .semantics(mergeDescendants = true) { contentDescription = description }
            .padding(vertical = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Box(
            Modifier
                .size(width = 54.dp, height = 30.dp)
                .background(if (selected) p.accentSoft else Color.Transparent, CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                icon,
                // The label under it names the segment; a description here makes TalkBack say
                // the name twice.
                contentDescription = null,
                modifier = Modifier.size(19.dp),
                tint = if (selected) p.accent else tint,
            )
        }
        Spacer(Modifier.height(3.dp))
        Text(
            label,
            style = UiType.tab,
            color = if (selected) p.accent else tint,
            maxLines = 1,
        )
    }
}
