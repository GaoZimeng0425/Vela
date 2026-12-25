package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.proto.ConversationSnapshot
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowPlacement
import com.gaozimeng.vela.android.proto.ToolStatus

/** 存档里至少留最近这么多行(与首条整份要的一页同量) */
private const val ARCHIVED_ROWS = 50

/**
 * 存进手机的那一份:末尾一页,按整轮切。存的时候还在跑的那些,再打开时早就不算数了——
 * 写到一半的草稿、「进行中」、还没跑完的步骤都不存,在跑的轮去掉组头,免得打开时像是还在跑。
 */
fun ConversationState.toArchive(limit: Int = ARCHIVED_ROWS): ConversationSnapshot {
    val finished = rows.filterNot { it.hasTool() && it.tool.status == ToolStatus.TOOL_STATUS_RUNNING }
    var start = (finished.size - limit).coerceAtLeast(0)
    while (start > 0 && !finished[start].startsATurn()) start -= 1
    return ConversationSnapshot
        .newBuilder()
        .setGeneration(generation)
        .addAllRows(finished.drop(start).map { it.atRest() })
        .setMore(more || start > 0)
        .setPermissionMode(permissionMode)
        .addAllPermissionModes(permissionModes)
        .setEffort(effort)
        .addAllEfforts(efforts)
        .build()
}

/** 存着的那一份摆回列表状态 */
fun conversationFromArchive(saved: ConversationSnapshot): ConversationState =
    ConversationState(
        generation = saved.generation,
        rows = saved.rowsList,
        more = saved.more,
        permissionMode = saved.permissionMode,
        permissionModes = saved.permissionModesList,
        effort = saved.effort,
        efforts = saved.effortsList,
    )

/** 从这一行切开不会把一轮切成两半:轮首行,或不属于任何一轮的散行 */
private fun Row.startsATurn(): Boolean =
    grouping.hasTurn() ||
        grouping.placement == RowPlacement.ROW_PLACEMENT_LOOSE ||
        grouping.placement == RowPlacement.ROW_PLACEMENT_UNSPECIFIED

private fun Row.atRest(): Row {
    val runningTurn = grouping.hasTurn() && grouping.turn.running
    val openGroup = grouping.hasToolGroup() && grouping.toolGroup.open
    if (!runningTurn && !openGroup) return this
    val row = toBuilder()
    // 在跑的轮没有组头文字:去掉它,过程照样摊开,只是不说在跑
    if (runningTurn) row.groupingBuilder.clearTurn()
    if (openGroup) row.groupingBuilder.toolGroupBuilder.setOpen(false)
    return row.build()
}
