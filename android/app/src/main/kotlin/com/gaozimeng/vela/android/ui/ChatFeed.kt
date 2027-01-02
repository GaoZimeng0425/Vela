package com.gaozimeng.vela.android.ui

import androidx.compose.animation.core.animateFloatAsState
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
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.semantics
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
import com.gaozimeng.vela.android.ui.markdown.stableDraft
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.PRESSED_ALPHA
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import com.gaozimeng.vela.android.ui.theme.velaSpatialFast

/**
 * 消息列表的每一条怎么画([com.gaozimeng.vela.android.chat.buildFeed] 拼出来的 [FeedItem])。
 * 视觉概念照 Mac 对话窗口(docs/design/chat-window.md):用户的话靠右、对面留一截空当,回复占满宽度;
 * 过程收在组头下;工具组默认收起。数值只从 DesignTokens 取。
 */

/** 本地提示的一句话(空与错:说出了什么,DESIGN.md「Voice & Content Strategy」) */
fun noticeText(notice: ChatNotice): String =
    when (notice) {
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
    /** 上面紧挨着的也是话或来源标签([continuesTurn]):不另让两轮之间的空 */
    continuing: Boolean = false,
    now: Long = System.currentTimeMillis(),
    taskCard: (String) -> TaskCard? = { null },
    onOpenTask: (String) -> Unit = {},
    taskKinship: (TaskCard) -> TaskKinship = { TaskKinship.None },
    onResend: (String) -> Unit = {},
    onDiscard: (String) -> Unit = {},
    /** 点消息下面那枚「复制」:整条消息的文字交给上面(对话页写进剪贴板、报一声「已复制」) */
    onCopy: (String) -> Unit = {},
    /** 点工具卡上的按钮:替用户说那句话;null = 现在说不了 */
    onSay: ((String) -> Unit)? = null,
) {
    when (item) {
        is FeedItem.RowItem -> RowView(item.row, modifier, continuing, now, taskCard, onOpenTask, taskKinship, onCopy, onSay)

        is FeedItem.TurnHeader -> TurnHeaderView(item, onToggle, modifier)

        is FeedItem.ToolGroup -> ToolGroupView(item, onToggle, modifier)

        // 正在流式写的草稿:与写完之后同一个气泡,写完换成真行时字不挪位
        is FeedItem.Draft ->
            // 还在写不给复制(与「还在写的不给选」一致):按钮摆着但禁用,写完当场能用
            ReplyBubble(text = stableDraft(item.text), selectable = false, footnote = if (item.timed) "" else null, copy = null, modifier = modifier)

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

        // 说了、还没送到的那句
        is FeedItem.Pending -> PendingBubble(item.send, onResend, onDiscard, modifier.padding(top = gapAbove(continuing)))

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
    continuing: Boolean = false,
    now: Long = System.currentTimeMillis(),
    taskCard: (String) -> TaskCard? = { null },
    onOpenTask: (String) -> Unit = {},
    taskKinship: (TaskCard) -> TaskKinship = { TaskKinship.None },
    onCopy: (String) -> Unit = {},
    onSay: ((String) -> Unit)? = null,
) {
    when (row.kindCase) {
        Row.KindCase.USER ->
            UserBubble(
                // 带附件的话读 plain_text:text 末尾夹着给旧手机看的附件名
                text = if (row.user.attachmentsCount > 0) row.user.plainText else row.user.text,
                attachments = { if (row.user.attachmentsCount > 0) MessageAttachments(row.user.attachmentsList) },
                // 来源不是「手机」「打字」才标(Mac 的做法);名字用 Mac 下发的 source_label
                sourceLabel =
                if (row.user.source == Source.SOURCE_PHONE || row.user.source == Source.SOURCE_TEXT) {
                    null
                } else {
                    row.user.sourceLabel
                },
                markLabel = markLabelOf(row),
                time = timeOf(row),
                modifier = modifier.padding(top = gapAbove(continuing), bottom = DesignTokens.Spacing.xs.dp),
                selectable = true,
                onCopy = onCopy,
            )

        // 回复占满宽度:手机本来就窄,再空出一截,一行放不下几个字
        Row.KindCase.ASSISTANT ->
            ReplyBubble(
                text = row.assistant.markdown,
                selectable = true,
                // 跑完的那一轮、最后那条回复的时间后面接这一轮的用量(ADR-0059 第五批)
                footnote = footnoteLine(timeOf(row), usageOf(row)),
                copy = row.assistant.markdown,
                onCopy = onCopy,
                modifier = modifier,
            )

        Row.KindCase.TOOL ->
            if (row.tool.hasCard()) {
                ToolCardView(row.tool.card, onSay, modifier.padding(vertical = DesignTokens.Spacing.xs.dp))
            } else {
                ToolRowView(row, modifier)
            }

        Row.KindCase.NOTICE ->
            Text(
                text = row.notice.text,
                style = VelaType.caption,
                color = VelaColors.textTertiary,
                textAlign = TextAlign.Center,
                modifier = modifier.fillMaxWidth().padding(vertical = DesignTokens.Spacing.xs.dp),
            )

        Row.KindCase.EVENT_LABEL ->
            // 来源标签行:一行小字「来源 · 标题」,时间接在标题后面
            Text(
                text = footnoteLine(row.eventLabel.sourceLabel, row.eventLabel.title, timeOf(row)),
                style = VelaType.caption,
                color = VelaColors.textTertiary,
                modifier = modifier.fillMaxWidth().padding(top = TurnGap, bottom = DesignTokens.Spacing.xs.dp),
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
internal fun UserBubble(
    text: String,
    sourceLabel: String?,
    markLabel: String?,
    modifier: Modifier = Modifier,
    selectable: Boolean = false,
    time: String? = null,
    /** 气泡上方那一叠附件;没带的什么都不画 */
    attachments: @Composable () -> Unit = {},
    /** 点「复制」交给上面的话 */
    onCopy: (String) -> Unit = {},
    /**
     * 「复制」按钮要复制的全文;上面没人接的(还没送到的那句)传 null:不出按钮,免得点了没反应。
     * 不传照默认——有话就能复制
     */
    copy: String? = text.takeIf { it.isNotBlank() },
) {
    val footnote = footnoteLine(markLabel, sourceLabel, time)
    Row(modifier.fillMaxWidth()) {
        Spacer(Modifier.weight(1f))
        Column(
            Modifier.weight(4f),
            horizontalAlignment = Alignment.End,
            verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
        ) {
            // 附件各是一项(图点得开),不并进下面那一项里
            attachments()
            // 话与下面那一行念成一项
            Column(
                if (time == null) Modifier else Modifier.semantics(mergeDescendants = true) {},
                horizontalAlignment = Alignment.End,
                verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
            ) {
                // 只附了文件没打字:不画空气泡
                if (text.isNotBlank()) {
                    Bubble(fill = VelaColors.fillActive, modifier = Modifier) {
                        Selectable(selectable) { Text(text = text, style = VelaType.body, color = VelaColors.primary) }
                    }
                }
                // 只附了文件没打字的不出「复制」;这行(标记·来源·时间加「复制」)跟着有话才摆
                if (footnote.isNotEmpty() || copy != null) {
                    Footnote(text = footnote, copy = copy, onCopy = onCopy)
                }
            }
        }
    }
}

/** 回复的气泡:占满宽度,上下留一档(与任务卡一样),连着两段或挨着组头的细线时不贴死。写着的草稿也用它 */
@Composable
private fun ReplyBubble(
    text: String,
    selectable: Boolean,
    footnote: String?,
    modifier: Modifier = Modifier,
    /** 「复制」按钮要复制的全文;还在写(草稿)时给 null:按钮摆着但禁用、变淡,写完当场能用 */
    copy: String? = null,
    onCopy: (String) -> Unit = {},
) {
    // 有时间的回复与时间念成一项;没有的不并,长回复里的段落照旧一段段念
    val merged = if (footnote.isNullOrEmpty()) Modifier else Modifier.semantics(mergeDescendants = true) {}
    Column(
        modifier.fillMaxWidth().padding(vertical = DesignTokens.Spacing.xs.dp).then(merged),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
    ) {
        Bubble(fill = VelaColors.fill, modifier = Modifier.fillMaxWidth()) {
            Selectable(selectable) { MarkdownText(text = text) }
        }
        // 脚注行(时间加「复制」)永远摆着:写着的草稿与写完的真行一样高,草稿换成真行那一刻字不挪位
        Footnote(text = footnote.orEmpty(), copy = copy, onCopy = onCopy)
    }
}

/**
 * 消息的操作行(DESIGN.md `components.input-mark`):左边写时间,右边一枚「复制」。
 * 行高照按钮的 48dp 触控区(DESIGN.md「Mobile (Android)」的「触控」),整行高度恒定、不参与任何动效:
 * 流式回复一段段长高时它不动,不添乱。
 */
@Composable
private fun Footnote(
    text: String,
    /** 点「复制」交给上面的那段话;还在写(草稿)时是 null:按钮禁用、变淡,点了没反应 */
    copy: String?,
    onCopy: (String) -> Unit,
) {
    Row(
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        // 字多了(时间接用量)折行也让出「复制」的位置,不把它挤出屏外
        if (text.isNotEmpty()) {
            Text(
                text = text,
                style = VelaType.caption,
                color = VelaColors.textSecondary,
                modifier = Modifier.weight(1f, fill = false),
            )
        }
        PressTarget(
            onClick = { copy?.let(onCopy) },
            enabled = copy != null,
            // 禁用的照圆按钮的惯例整枚变淡(ComposerCircleButton)
            modifier =
            Modifier
                .alpha(if (copy != null) 1f else PRESSED_ALPHA / 2)
                .testTag("feed-copy"),
            onClickLabel = "复制这条消息",
        ) {
            Icon(
                imageVector = MaterialSymbols.ContentCopy,
                contentDescription = "复制",
                tint = VelaColors.textSecondary,
                modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
            )
        }
    }
}

/** 标记、来源、时间这几样接成一行,用「·」隔开,没有的不占位 */
private fun footnoteLine(vararg parts: String?): String = parts.filterNot { it.isNullOrBlank() }.joinToString(" · ")

/** 这一行下面写的时间;Mac 没给(0)就不写 */
@Composable
private fun timeOf(row: Row): String? = if (row.timeMs > 0) messageTimeLabel(row.timeMs, LocalToday.current) else null

/** 跑完的一轮,最后那条回复写这一轮的用量「输入 86K · 输出 3K」,与 Mac 那一粒同一种写法;没带用量的回复不写 */
private fun usageOf(row: Row): String? {
    if (!row.assistant.hasUsage()) return null
    val usage = row.assistant.usage
    return "输入 ${tokenShort(usage.input)} · 输出 ${tokenShort(usage.output)}"
}

/** 写完的话长按能选、能复制(系统的选择菜单里「全选」再「复制」就是整条);还在写的不给选 */
@Composable
private fun Selectable(
    enabled: Boolean,
    content: @Composable () -> Unit,
) {
    if (enabled) SelectionContainer { content() } else content()
}

/** 一问一答算一轮:问话上面多让这么多,两轮之间比一轮里面远 */
private val TurnGap = DesignTokens.Spacing.xl.dp

/** 问话上面让多少:连着说的几句、来源标签开的那一轮挨在一起 */
private fun gapAbove(continuing: Boolean) = if (continuing) DesignTokens.Spacing.xs.dp else TurnGap

/** [above](上面紧挨着的那一条)是话或来源标签:下面这句接着它,不是新开一轮 */
internal fun continuesTurn(above: FeedItem?): Boolean {
    if (above is FeedItem.Pending) return true
    val kind = (above as? FeedItem.RowItem)?.row?.kindCase
    return kind == Row.KindCase.USER || kind == Row.KindCase.EVENT_LABEL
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
                FoldChevron(expanded = item.expanded, contentDescription = if (item.expanded) "收起这一轮的过程" else "展开这一轮的过程")
            }
        }
        HorizontalDivider(thickness = Hairline, color = VelaColors.glassEdge)
    }
}

/** 开合的箭头:同一枚图标,展开时原地转 90 度(DESIGN.md「开合只有一种做法」) */
@Composable
private fun FoldChevron(
    expanded: Boolean,
    contentDescription: String,
) {
    val turn by animateFloatAsState(if (expanded) CHEVRON_TURN else 0f, velaSpatialFast(), label = "chevron")
    Icon(
        imageVector = MaterialSymbols.ChevronRight,
        contentDescription = contentDescription,
        tint = VelaColors.textTertiary,
        modifier =
        Modifier
            .size(iconSize(DesignTokens.Typography.iconSm))
            .graphicsLayer { rotationZ = turn },
    )
}

private const val CHEVRON_TURN = 90f

/** 一个工具组的组头:图标加组头文字(照 Mac 的工具组),默认收起,点开后留着、底下跟着每一步。还没闭合时文字是最近一步的说明、图标是进行中 */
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
            FoldChevron(expanded = item.expanded, contentDescription = if (item.expanded) "收起这一组" else "展开这一组")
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
