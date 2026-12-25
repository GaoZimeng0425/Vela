package com.gaozimeng.vela.android.ui.menu

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.commands.ComposerHints
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.PageHeader
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import java.time.ZoneId

/** 「会话」页接上数据:开页时读一遍旧对话(先给上次读到的);选一段就切回去,[onPicked] 回到对话页 */
@Composable
internal fun ConversationsRoute(
    commands: CommandModel,
    macName: String?,
    onBack: () -> Unit,
    onPicked: () -> Unit,
) {
    LaunchedEffect(commands) { commands.refreshCandidates() }
    val resumes by commands.resumables.collectAsStateWithLifecycle()
    val working by commands.working.collectAsStateWithLifecycle()
    ConversationsScreen(
        resumes = resumes,
        macName = macName,
        onBack = onBack,
        enabled = !working,
        onPick = {
            commands.resume(it)
            onPicked()
        },
    )
}

/**
 * 「会话」页(从对话页右上角的菜单进):以前的对话按日子排,一段一行——第一句原话,说到几点、几条。点一段就切回去。
 * 做没做成的话都在对话页上说:切回成了是对话流里的一行提示,没成是末尾那句。
 */
@Composable
internal fun ConversationsScreen(
    resumes: ResumeList,
    macName: String?,
    onBack: () -> Unit,
    onPick: (String) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    now: Long = System.currentTimeMillis(),
    zone: ZoneId = ZoneId.systemDefault(),
) {
    val days = remember(resumes.items, now / DAY_CHECK_MS, zone) { conversationDays(resumes.items, now, zone) }
    Column(modifier.fillMaxSize().statusBarsPadding()) {
        PageHeader(title = "会话", subtitle = macName, onBack = onBack)
        if (days.isEmpty()) {
            Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                Text(
                    text =
                    when {
                        resumes.loading -> ComposerHints.LOADING_RESUMES
                        resumes.failed -> ComposerHints.FAILED_RESUMES
                        else -> ComposerHints.NO_RESUMES
                    },
                    style = VelaType.body,
                    color = VelaColors.textSecondary,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.padding(DesignTokens.Spacing.xl.dp),
                )
            }
            return@Column
        }
        LazyColumn(
            modifier = Modifier.weight(1f).fillMaxWidth(),
            contentPadding =
            PaddingValues(
                start = DesignTokens.Spacing.lg.dp,
                end = DesignTokens.Spacing.lg.dp,
                top = DesignTokens.Spacing.sm.dp,
                bottom = DesignTokens.Spacing.xxl.dp,
            ),
            verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        ) {
            // 上次读到的还在,这次没读出来:说一声,不拿旧的装新的
            if (resumes.failed) {
                item(key = "failed") {
                    Text(text = ComposerHints.FAILED_RESUMES, style = VelaType.caption, color = VelaColors.textSecondary)
                }
            }
            days.forEach { day ->
                item(key = "day-${day.label}") {
                    Text(
                        text = day.label,
                        style = VelaType.label,
                        color = VelaColors.textSecondary,
                        modifier = Modifier.padding(top = DesignTokens.Spacing.md.dp),
                    )
                }
                items(day.lines, key = { it.id }) { line ->
                    ConversationRow(line = line, enabled = enabled, onClick = { onPick(line.id) })
                }
            }
        }
    }
}

@Composable
private fun ConversationRow(
    line: ConversationLine,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    PressTarget(onClick = onClick, enabled = enabled, modifier = Modifier.fillMaxWidth()) {
        GlassCard(Modifier.fillMaxWidth()) {
            Text(
                text = line.title,
                style = VelaType.body,
                color = VelaColors.primary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = line.detail,
                style = VelaType.caption,
                color = VelaColors.textSecondary,
                modifier = Modifier.padding(top = DesignTokens.Spacing.xs.dp),
            )
        }
    }
}

/** 「今天」「昨天」隔多久重算一次 */
private const val DAY_CHECK_MS = 60_000L
