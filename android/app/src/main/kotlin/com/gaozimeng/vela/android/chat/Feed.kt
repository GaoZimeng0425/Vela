package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowPlacement
import com.gaozimeng.vela.android.proto.ToolCategory
import com.gaozimeng.vela.android.proto.TurnHeader

/** 发出去、还没等到 `Send` 回来的那句:列表末尾的本地占位,不在 [ConversationState] 的行序列里 */
data class PendingSend(
    val requestId: String,
    val text: String,
)

/** 本地提示(列表末尾出的一行,与流上的提示行不同) */
sealed interface ChatNotice {
    /** 没发出去(超时重发一次也不成) */
    data object SendFailed : ChatNotice

    /** 服务端拒了(空话、编号对不上):原文不发 */
    data object SendRejected : ChatNotice

    /** 没停成 */
    data object StopFailed : ChatNotice

    /** 带一句现成的话:命令的结果(如 /compact 做成了 Mac 回的那句告知)或命令没做成的一句 */
    data class Text(val text: String) : ChatNotice
}

/** 消息列表上的一条:一行,或几行合出的一个组,或列表末尾的本地几样 */
sealed interface FeedItem {
    /** 一行,照它自己的画法(气泡、工具行、提示行、来源标签、任务卡占位) */
    data class RowItem(val row: Row) : FeedItem

    /** 一轮的组头:只出一次,放在这一轮第一段过程前面;点一下展开或收起这一轮的过程 */
    data class TurnHeader(
        val turnId: Long,
        val label: String,
        val expanded: Boolean,
    ) : FeedItem

    /** 一组工具(一段过程里连着的工具行,不分类别)的组头:默认收起;点开了([expanded])组头留着,底下跟着逐行 `RowItem`。[open]:还没闭合,下一次调用还会并进来 */
    data class ToolGroup(
        val groupId: Long,
        val summary: String,
        val icon: ToolCategory,
        val rows: List<Row>,
        val open: Boolean = false,
        val expanded: Boolean = false,
    ) : FeedItem

    /** 正在流式写的草稿:总在列表末尾 */
    data class Draft(val text: String) : FeedItem

    /** 有一轮正在进行 */
    data object Running : FeedItem

    /** 本地占位:发出去还没等到回的那句 */
    data class Pending(val send: PendingSend) : FeedItem

    /** 本地提示 */
    data class Notice(val notice: ChatNotice) : FeedItem
}

/**
 * 把状态拼成消息列表(旧 → 新)。规矩照 Mac 对话窗口的按轮分组(`docs/design/chat-window.md`):
 * LOOSE 行照原样排;SHOWN 行露出;PROCESS 行在跑完的轮(有最终回复且不在跑)里收进组头下,
 * 默认收起、点开展开;在还在跑的轮或没有最终回复的轮里摊开。组头只出一次,放在这一轮第一段过程
 * (段号最小的那段)前面,这一轮没有过程行就不出组头;在跑的轮不出组头。带 `tool_group` 的
 * 相邻过程行合成一组,默认收起。展开(轮与工具组)只记用户点过的,按轮首行行号与组首行行号记,
 * 由外面带进来。末尾依次是:进行中、草稿、本地占位、本地提示。
 */
fun buildFeed(
    state: ConversationState,
    pending: List<PendingSend>,
    notice: ChatNotice?,
    expanded: Set<Long>,
): List<FeedItem> {
    val items = mutableListOf<FeedItem>()

    // 轮首行带来的组头,按轮号记:同一段过程行是连续到达的,组头在它们之前
    val headers = mutableMapOf<Long, TurnHeader>()

    // 组头只出一次:这一轮的出过了,后面再冲刷到它的过程段就不重复
    val emitted = mutableSetOf<Long>()

    // 连着的过程行先攒着(一段跑完才知要不要收进组头);撞到不属这轮的行就冲出去
    var bufferedTurn = -1L
    val buffered = mutableListOf<Row>()

    fun flushBuffer() {
        if (buffered.isEmpty()) return
        emitTurnProcess(items, bufferedTurn, headers[bufferedTurn], buffered, expanded, emitted)
        buffered.clear()
    }

    for (row in state.rows) {
        val grouping = row.grouping
        if (grouping.hasTurn()) headers[grouping.turnId] = grouping.turn
        when (grouping.placement) {
            RowPlacement.ROW_PLACEMENT_LOOSE, RowPlacement.ROW_PLACEMENT_UNSPECIFIED -> {
                flushBuffer()
                items += FeedItem.RowItem(row)
            }

            RowPlacement.ROW_PLACEMENT_SHOWN -> {
                flushBuffer()
                items += FeedItem.RowItem(row)
            }

            RowPlacement.ROW_PLACEMENT_PROCESS -> {
                if (grouping.turnId != bufferedTurn) {
                    flushBuffer()
                    bufferedTurn = grouping.turnId
                }
                buffered += row
            }

            else -> Unit
        }
    }
    flushBuffer()

    // 列表末尾:进行中、草稿、本地占位、本地提示
    if (state.running) items += FeedItem.Running
    state.draft?.let { items += FeedItem.Draft(text = it.text) }
    pending.forEach { items += FeedItem.Pending(it) }
    notice?.let { items += FeedItem.Notice(it) }
    return items
}

/** 一段连着的过程行(同一轮)变成列表上的几条 */
private fun emitTurnProcess(
    items: MutableList<FeedItem>,
    turnId: Long,
    header: TurnHeader?,
    rows: List<Row>,
    expanded: Set<Long>,
    emitted: MutableSet<Long>,
) {
    val running = header?.running == true

    // 在跑的轮不出组头;没有组头信息(轮首行不在手里)就当摊开,不藏内容;出过的不重复
    if (header != null && !running && turnId !in emitted) {
        items += FeedItem.TurnHeader(turnId = turnId, label = header.label, expanded = turnId in expanded)
        emitted += turnId
    }

    val spread = running || header == null || !header.hasFinalReply || turnId in expanded
    if (!spread) return

    // 过程行里带 tool_group 的相邻行合成一组
    var group: MutableList<Row>? = null
    var groupId = -1L
    for (row in rows) {
        val toolGroup = row.grouping.takeIf { it.hasToolGroup() }?.toolGroup
        if (toolGroup == null) {
            flushGroup(items, group, groupId, expanded)
            group = null
            items += FeedItem.RowItem(row)
        } else if (group != null && toolGroup.groupId == groupId) {
            group += row
        } else {
            flushGroup(items, group, groupId, expanded)
            groupId = toolGroup.groupId
            group = mutableListOf(row)
        }
    }
    flushGroup(items, group, groupId, expanded)
}

/** 一组工具拼完:一条组头,点开了底下再跟着每一行(组头不走,原地再点就收起,同 Mac) */
private fun flushGroup(
    items: MutableList<FeedItem>,
    group: List<Row>?,
    groupId: Long,
    expanded: Set<Long>,
) {
    if (group.isNullOrEmpty()) return
    val info = group.first().grouping.toolGroup
    items +=
        FeedItem.ToolGroup(
            groupId = groupId,
            summary = info.summary,
            icon = info.icon,
            rows = group.toList(),
            open = info.open,
            expanded = groupId in expanded,
        )
    if (groupId in expanded) group.forEach { items += FeedItem.RowItem(it) }
}
