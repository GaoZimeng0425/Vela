package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.TaskStep
import com.gaozimeng.vela.android.proto.TaskStepState

/**
 * 几十步收成几句话(docs/design/task-card.md「手机上的任务」):同一种动作一句,按第一次出现的先后,
 * 「跑了 4 条命令 · 1 条没成,换了办法」。还在做的那一步写在页头的「现在」里,「在等」不是做了什么,都不计。
 * 旧的 Mac 不发动作名,只说走了几步——工具的内部名不上界面。
 */
fun stepSummary(steps: List<TaskStep>): List<String> =
    steps
        .filter { it.state != TaskStepState.TASK_STEP_STATE_RUNNING && it.action != WAITING_ACTION }
        .groupBy { it.action }
        .map { (action, group) -> sentence(action, group, steps) }

private fun sentence(
    action: String,
    group: List<TaskStep>,
    all: List<TaskStep>,
): String {
    val commands = action == COMMAND_ACTION
    val done =
        when {
            commands -> "跑了 ${group.size} 条命令"
            action.isEmpty() -> "走了 ${group.size} 步"
            else -> "$action ${group.size} 次"
        }
    val failed = group.filter { it.state == TaskStepState.TASK_STEP_STATE_FAILED }
    if (failed.isEmpty()) return done
    // 最后一次没成之后还有做成的,才说换了办法
    val wentOn = all.any { it.seq > failed.last().seq && it.state == TaskStepState.TASK_STEP_STATE_OK }
    return "$done · ${failed.size} ${if (commands) "条" else "次"}没成" + if (wentOn) ",换了办法" else ""
}

/** Mac 下发的动作名(Sources/AgentCore/ToolActivity.swift) */
private const val COMMAND_ACTION = "终端"
private const val WAITING_ACTION = "在等"
