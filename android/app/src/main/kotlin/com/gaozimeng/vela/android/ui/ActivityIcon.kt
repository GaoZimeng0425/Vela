package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import com.gaozimeng.vela.android.proto.TaskStepState
import com.gaozimeng.vela.android.proto.ToolStatus
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 一步工具的状态:任务卡的步骤行与对话里的工具行同一套图标;读屏念得出成败,不只靠颜色 */
enum class ActivityState { Running, Ok, Failed }

/** 旧的 Mac 没报状态的步为 null:不画成败 */
fun activityState(state: TaskStepState): ActivityState? =
    when (state) {
        TaskStepState.TASK_STEP_STATE_RUNNING -> ActivityState.Running
        TaskStepState.TASK_STEP_STATE_OK -> ActivityState.Ok
        TaskStepState.TASK_STEP_STATE_FAILED -> ActivityState.Failed
        TaskStepState.TASK_STEP_STATE_UNSPECIFIED, TaskStepState.UNRECOGNIZED -> null
    }

fun activityState(status: ToolStatus): ActivityState =
    when (status) {
        ToolStatus.TOOL_STATUS_OK -> ActivityState.Ok
        ToolStatus.TOOL_STATUS_FAILED -> ActivityState.Failed
        else -> ActivityState.Running
    }

@Composable
fun ActivityIcon(
    state: ActivityState,
    modifier: Modifier = Modifier,
) {
    val (icon, tint) =
        when (state) {
            ActivityState.Running -> MaterialSymbols.MoreHoriz to VelaColors.textSecondary
            ActivityState.Ok -> MaterialSymbols.Check to VelaColors.green
            ActivityState.Failed -> MaterialSymbols.Close to VelaColors.red
        }
    Icon(
        imageVector = icon,
        contentDescription =
        when (state) {
            ActivityState.Running -> "进行中"
            ActivityState.Ok -> "成功"
            ActivityState.Failed -> "失败"
        },
        tint = tint,
        modifier = modifier.size(iconSize(DesignTokens.Typography.iconSm)),
    )
}
