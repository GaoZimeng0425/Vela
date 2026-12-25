package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskFailure
import com.gaozimeng.vela.android.proto.TaskStepState
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.now.NowList
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme

/** 谁派了谁的两种状态(ADR-0044),造卡的零件与尺寸同 TaskScreenshots.kt */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760
private const val NOW = 1_766_300_000_000L

/** 看板 · 一对在等的上下级:上级写在等哪几件,下级写由谁派出 */
@Preview(name = "Tasks · Now panel waiting", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun NowPanelWaitingPreview() {
    fun child(
        id: String,
        instruction: String,
        atMs: Long,
    ): TaskCard =
        card(
            id,
            TaskColumn.TASK_COLUMN_RUNNING,
            "进行中",
            instruction,
            "desktop",
            worker = "desktop",
            dispatchedAtMs = atMs,
            startedAtMs = atMs,
            stepCount = 4,
        ).toBuilder()
            .setDispatchedBy("t-parent")
            .addSteps(step(1, "open_app", "打开应用", "浏览器", TaskStepState.TASK_STEP_STATE_RUNNING))
            .build()
    val parent =
        card(
            "t-parent",
            TaskColumn.TASK_COLUMN_RUNNING,
            "进行中",
            "整理季度报告。下面的活分出去做",
            "desktop",
            worker = "desktop",
            dispatchedAtMs = NOW - 300_000,
            startedAtMs = NOW - 290_000,
            stepCount = 2,
        ).toBuilder().setWaiting(true).build()
    val state =
        TaskState(cards = listOf(parent, child("t-a", "查三家竞品的定价", NOW - 120_000), child("t-b", "整理销售表", NOW - 100_000)))
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop)) {
            NowList(
                state = state,
                now = NOW,
                onOpenTask = {},
                onStopTask = {},
                onLoadOlder = {},
                modifier = Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp),
            )
        }
    }
}

/** 卡详情 · 自己结束了、下级还在跑:「停掉这 N 件」与「它派出的 N 件」 */
@Preview(name = "Tasks · Detail leftover", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun TaskDetailLeftoverPreview() {
    fun related(
        id: String,
        column: TaskColumn,
        label: String,
        instruction: String,
        by: String,
    ): TaskCard = card(id, column, label, instruction, "desktop").toBuilder().setDispatchedBy(by).build()
    val parent =
        related("t-parent", TaskColumn.TASK_COLUMN_FAILED, "失败", "整理季度报告", "t-top")
            .toBuilder()
            .setFailure(TaskFailure.newBuilder().setText("出错:连接断了"))
            .setStepCount(1)
            .addSteps(step(1, "run_script", "终端", "翻一翻下载目录里的报表"))
            .build()
    val cards =
        listOf(
            card("t-top", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "准备周一的会", "desktop"),
            parent,
            related("t-a", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "查三家竞品的定价和套餐,连历史价格也要", "t-parent"),
            related("t-b", TaskColumn.TASK_COLUMN_AWAITING_APPROVAL, "等放行", "整理销售表", "t-parent"),
            related("t-c", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "找去年的报告", "t-parent"),
        )
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop)) {
            TaskDetailList(
                card = parent,
                now = NOW,
                loadedFull = true,
                loadFailed = false,
                pendingApproval = null,
                onAnswerApproval = null,
                onStop = {},
                onOpenStep = {},
                kinship = TaskLineage(cards).kinship(parent),
            )
        }
    }
}
