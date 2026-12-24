package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.ChatNotice
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.proto.InputMark
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.Source
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.ToolCategory
import com.gaozimeng.vela.android.proto.ToolStatus
import com.gaozimeng.vela.android.tasks.TaskKinship
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.markdown.MarkdownText
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/**
 * 消息列表的每一条怎么画([com.gaozimeng.vela.android.chat.buildFeed] 拼出来的 [FeedItem])。
 * 视觉概念照 Mac 对话窗口(docs/design/chat-window.md):用户的话靠右、回复靠左,对面留一截空当;
 * 过程收在组头下;工具组默认收起。数值只从 DesignTokens 取。
 */

/** 本地提示的一句话(空与错:说出了什么,DESIGN.md「Voice & Content Strategy」) */
fun noticeText(notice: ChatNotice): String =
    when (notice) {
        ChatNotice.SendFailed -> "没发出去,请再说一次"
        ChatNotice.SendRejected -> "出错:这句话没发出去,请再说一次"
        ChatNotice.StopFailed -> "没停下来,再试一次"
        is ChatNotice.Text -> notice.text
    }

/** 一条 [FeedItem]。[taskCard] 按任务号给出列表里那张任务卡的数据(任务流里的),[onOpenTask] 点卡进详情 */
@Composable
fun FeedItemView(
    item: FeedItem,
    onToggle: (Long) -> Unit,
    onResumeFollow: () -> Unit,
    onDismissNotice: () -> Unit,
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    taskCard: (String) -> TaskCard? = { null },
    onOpenTask: (String) -> Unit = {},
    taskKinship: (TaskCard) -> TaskKinship = { TaskKinship.None },
) {
    when (item) {
        is FeedItem.RowItem -> RowView(item.row, modifier, now, taskCard, onOpenTask, taskKinship)

        is FeedItem.TurnHeader -> TurnHeaderView(item, onToggle, modifier)

        is FeedItem.ToolGroup -> ToolGroupView(item, onToggle, modifier)

        // 正在流式写的草稿:过程行的轻量排版,总在列表末尾
        is FeedItem.Draft ->
            Column(modifier.fillMaxWidth().padding(vertical = DesignTokens.Spacing.xs.dp)) {
                MarkdownText(text = item.text)
            }

        // 进行中:点它滚回底,与「滚回底部恢复跟随」同一件事
        FeedItem.Running ->
            PressTarget(onClick = onResumeFollow, modifier = modifier.fillMaxWidth()) {
                Row(
                    horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(
                        imageVector = MaterialSymbols.MoreHoriz,
                        contentDescription = null,
                        tint = VelaColors.textTertiary,
                        modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
                    )
                    Text(text = "正在处理…", style = VelaType.caption, color = VelaColors.textTertiary)
                }
            }

        // 本地占位:发出去还没等到回的那句,标「待发送」
        is FeedItem.Pending ->
            UserBubble(
                text = item.send.text,
                sourceLabel = null,
                markLabel = "待发送",
                modifier = modifier,
            )

        is FeedItem.Notice ->
            PressTarget(onClick = onDismissNotice, modifier = modifier.fillMaxWidth()) {
                Text(
                    text = noticeText(item.notice),
                    style = VelaType.caption,
                    color = VelaColors.red,
                    textAlign = TextAlign.Center,
                )
            }
    }
}

/** 一行(气泡、工具行、提示行、来源标签、任务卡) */
@Composable
private fun RowView(
    row: Row,
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    taskCard: (String) -> TaskCard? = { null },
    onOpenTask: (String) -> Unit = {},
    taskKinship: (TaskCard) -> TaskKinship = { TaskKinship.None },
) {
    when (row.kindCase) {
        Row.KindCase.USER ->
            UserBubble(
                text = row.user.text,
                // 来源不是「手机」「打字」才标(Mac 的做法);名字用 Mac 下发的 source_label
                sourceLabel =
                if (row.user.source == Source.SOURCE_PHONE || row.user.source == Source.SOURCE_TEXT) {
                    null
                } else {
                    row.user.sourceLabel
                },
                markLabel = markLabelOf(row),
                modifier = modifier,
            )

        Row.KindCase.ASSISTANT ->
            Row(modifier.fillMaxWidth()) {
                Bubble(fill = VelaColors.fill, modifier = Modifier.weight(4f)) {
                    MarkdownText(text = row.assistant.markdown)
                }
                Spacer(Modifier.weight(1f))
            }

        Row.KindCase.TOOL -> ToolRowView(row, modifier)

        Row.KindCase.NOTICE ->
            Text(
                text = row.notice.text,
                style = VelaType.caption,
                color = VelaColors.textTertiary,
                textAlign = TextAlign.Center,
                modifier = modifier.fillMaxWidth().padding(vertical = DesignTokens.Spacing.xs.dp),
            )

        Row.KindCase.EVENT_LABEL ->
            // 来源标签行:一行小字「来源 · 标题」
            Text(
                text = "${row.eventLabel.sourceLabel} · ${row.eventLabel.title}",
                style = VelaType.caption,
                color = VelaColors.textTertiary,
                modifier = modifier.fillMaxWidth().padding(vertical = DesignTokens.Spacing.xs.dp),
            )

        // 任务卡(docs/design/chat-window.md「消息列表」:任务以任务卡出现在列表里,与看板上同一张):
        // 数据按任务号从任务流取,点开进卡详情。任务流里还没有这件(更早的、翻出了更早的那一页)就只说出是哪一件,不像能点的
        Row.KindCase.TASK -> {
            val card = taskCard(row.task.taskId)
            if (card != null) {
                TaskCardView(
                    card = card,
                    now = now,
                    onOpen = { onOpenTask(card.taskId) },
                    // 对话里的卡只出字、不出按钮(与这里没有停止键一致)
                    kinship = taskKinship(card),
                    // 上下留一档,与它替掉的占位、列表里别的行一样;卡自己不带外边距,不留会跟相邻的行贴死
                    modifier = modifier.padding(vertical = DesignTokens.Spacing.xs.dp),
                )
            } else {
                GlassCard(modifier = modifier.fillMaxWidth().padding(vertical = DesignTokens.Spacing.xs.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            text = "任务卡",
                            style = VelaType.bodyStrong,
                            color = VelaColors.primary,
                            modifier = Modifier.weight(1f),
                        )
                        Text(text = row.task.taskId, style = VelaType.monoCaption, color = VelaColors.textTertiary)
                    }
                }
            }
        }

        else -> Unit
    }
}

/** 标记的名字(待处理 / 未处理 / 待发送),Mac 随行下发 */
private fun markLabelOf(row: Row): String? =
    if (row.mark == InputMark.INPUT_MARK_UNSPECIFIED) null else row.markLabel.ifBlank { null }

/** 用户话的气泡:靠右,底下挂来源与标记(照 Mac:ChatBubble) */
@Composable
private fun UserBubble(
    text: String,
    sourceLabel: String?,
    markLabel: String?,
    modifier: Modifier = Modifier,
) {
    Row(modifier.fillMaxWidth()) {
        Spacer(Modifier.weight(1f))
        Column(
            Modifier.weight(4f),
            horizontalAlignment = Alignment.End,
            verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
        ) {
            Bubble(fill = VelaColors.fillActive, modifier = Modifier) {
                Text(text = text, style = VelaType.body, color = VelaColors.primary)
            }
            if (!sourceLabel.isNullOrBlank()) {
                Text(text = sourceLabel, style = VelaType.caption, color = VelaColors.textTertiary)
            }
            if (!markLabel.isNullOrBlank()) {
                Text(text = markLabel, style = VelaType.caption, color = VelaColors.textTertiary)
            }
        }
    }
}

/** 一个气泡:一层白阶、圆角 lg(DESIGN.md「消息气泡」) */
@Composable
private fun Bubble(
    fill: Color,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    Box(
        modifier
            .background(fill, RoundedCornerShape(DesignTokens.Radius.lg.dp))
            .padding(
                horizontal = DesignTokens.Spacing.md.dp,
                vertical = DesignTokens.Spacing.sm.dp,
            ),
    ) {
        content()
    }
}

/** 一行工具调用:状态图标、动作名、说明,没成的写原因(DESIGN.md「工具行与工具组」)。旧的 Mac 不发动作名,回落到工具名 */
@Composable
private fun ToolRowView(
    row: Row,
    modifier: Modifier = Modifier,
) {
    val tool = row.tool
    Row(
        modifier.fillMaxWidth().padding(vertical = DesignTokens.Spacing.xs.dp),
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        ActivityIcon(activityState(tool.status))
        Column {
            Text(text = tool.action.ifBlank { tool.name }, style = VelaType.monoCaption, color = VelaColors.primary)
            if (tool.summary.isNotBlank()) {
                Text(text = tool.summary, style = VelaType.caption, color = VelaColors.textSecondary)
            }
            if (tool.status == ToolStatus.TOOL_STATUS_FAILED && tool.result.isNotBlank()) {
                Text(text = tool.result, style = VelaType.caption, color = VelaColors.primary)
            }
        }
    }
}

/** 一轮的组头:一行说明文字加箭头,下面一道细线(照 Mac 的轮组头) */
@Composable
private fun TurnHeaderView(
    item: FeedItem.TurnHeader,
    onToggle: (Long) -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(modifier.fillMaxWidth()) {
        PressTarget(onClick = { onToggle(item.turnId) }, modifier = Modifier.fillMaxWidth()) {
            Row(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                // 量不到时长的时候 Mac 写「已处理」;label 缺省按它算(CONTEXT.md「时间」)
                Text(
                    text = item.label.ifBlank { "已处理" },
                    style = VelaType.body,
                    color = VelaColors.textSecondary,
                    modifier = Modifier.weight(1f),
                )
                Icon(
                    imageVector = if (item.expanded) MaterialSymbols.ExpandMore else MaterialSymbols.ChevronRight,
                    contentDescription = if (item.expanded) "收起这一轮的过程" else "展开这一轮的过程",
                    tint = VelaColors.textTertiary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
                )
            }
        }
        HorizontalDivider(thickness = Hairline, color = VelaColors.glassEdge)
    }
}

/** 一个工具组:默认收起,组头是图标加组头文字(照 Mac 的工具组)。还没闭合时文字是最近一步的说明、图标是进行中 */
@Composable
private fun ToolGroupView(
    item: FeedItem.ToolGroup,
    onToggle: (Long) -> Unit,
    modifier: Modifier = Modifier,
) {
    PressTarget(onClick = { onToggle(item.groupId) }, modifier = modifier.fillMaxWidth()) {
        Row(
            Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (item.open) {
                ActivityIcon(ActivityState.Running)
            } else {
                Icon(
                    imageVector = categoryIcon(item.icon),
                    contentDescription = null,
                    tint = VelaColors.textSecondary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
                )
            }
            Text(
                text = item.summary,
                style = VelaType.body,
                color = VelaColors.textSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            Icon(
                imageVector = MaterialSymbols.ChevronRight,
                contentDescription = "展开这一组",
                tint = VelaColors.textTertiary,
                modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
            )
        }
    }
}

/** 工具组头按类别选图标:翻记录 / 派活与停任务 / 记下来 / 别的工具(Mac 用放大镜 / 清单 / 铅笔 / 扳手) */
private fun categoryIcon(category: ToolCategory): ImageVector =
    when (category) {
        ToolCategory.TOOL_CATEGORY_TASK -> MaterialSymbols.Checklist
        ToolCategory.TOOL_CATEGORY_NOTE -> MaterialSymbols.EditNote
        ToolCategory.TOOL_CATEGORY_OTHER -> MaterialSymbols.Settings
        else -> MaterialSymbols.Search
    }
