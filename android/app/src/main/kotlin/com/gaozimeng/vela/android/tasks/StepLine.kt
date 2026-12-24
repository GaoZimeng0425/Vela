package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskStep
import com.gaozimeng.vela.android.proto.TaskStepState

/**
 * 一步写什么:动作名、说明、状态、没成的原因(与 Mac 的步骤行同样的内容,DESIGN.md「工具行与工具组」)。
 * 动作名与说明是 Mac 算好下发的;旧的 Mac 不发,回落到工具名与那句结果,状态不知道就不画成败。
 */
data class StepLine(
    val action: String,
    val detail: String,
    val state: TaskStepState,
    val reason: String,
) {
    /** 「动作 说明」一句 */
    val text: String get() = if (detail.isEmpty()) action else "$action $detail"
}

fun stepLine(step: TaskStep): StepLine {
    if (step.action.isEmpty()) {
        return StepLine(
            action = step.tool.ifBlank { "第 ${step.seq} 步" },
            detail = step.note,
            state = step.state,
            reason = "",
        )
    }
    val failed = step.state == TaskStepState.TASK_STEP_STATE_FAILED
    return StepLine(
        action = step.action,
        detail = step.detail,
        state = step.state,
        reason = if (failed) step.note else "",
    )
}

/** 当前这一步的一句:在跑的那一步,两步之间是刚走完的那一步;任务结束了、还没有步骤就没有 */
fun currentStepText(card: TaskCard): String? {
    val unfinished =
        when (card.column) {
            TaskColumn.TASK_COLUMN_DISPATCHED,
            TaskColumn.TASK_COLUMN_RUNNING,
            TaskColumn.TASK_COLUMN_AWAITING_APPROVAL,
            -> true

            else -> false
        }
    if (!unfinished) return null
    // 接着做的一轮还在排队:卡上的步都是上一轮的(开工后到第一步之前的那一小段认不出,照旧写上一步)
    if (card.column == TaskColumn.TASK_COLUMN_DISPATCHED && card.round > 1) return null
    val running = card.stepsList.lastOrNull { it.state == TaskStepState.TASK_STEP_STATE_RUNNING }
    return (running ?: card.stepsList.lastOrNull())?.let { stepLine(it).text }
}
