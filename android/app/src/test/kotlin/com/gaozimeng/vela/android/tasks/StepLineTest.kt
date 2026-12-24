package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskStep
import com.gaozimeng.vela.android.proto.TaskStepState
import com.gaozimeng.vela.android.ui.ActivityState
import com.gaozimeng.vela.android.ui.activityState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 步骤行写什么:动作名与说明照 Mac 下发的,没成的带原因;旧的 Mac 没发这几样时回落到工具名与那句结果 */
class StepLineTest {
    private fun step(
        action: String,
        detail: String,
        state: TaskStepState,
        note: String = "",
    ): TaskStep =
        TaskStep
            .newBuilder()
            .setSeq(3)
            .setTool("run_script")
            .setAction(action)
            .setDetail(detail)
            .setState(state)
            .setNote(note)
            .build()

    @Test
    fun aStepShowsItsActionAndDetailAndOnlyAFailureShowsItsResult() {
        val ok = stepLine(step("终端", "列出桌面", TaskStepState.TASK_STEP_STATE_OK, note = "退出码 0"))
        assertEquals(StepLine("终端", "列出桌面", TaskStepState.TASK_STEP_STATE_OK, reason = ""), ok)
        assertEquals("终端 列出桌面", ok.text)

        val failed = stepLine(step("终端", "ls /nope", TaskStepState.TASK_STEP_STATE_FAILED, note = "退出码 2:没有这个目录"))
        assertEquals("退出码 2:没有这个目录", failed.reason)
        assertEquals(ActivityState.Failed, activityState(failed.state))
    }

    @Test
    fun aStepFromAnOlderMacFallsBackToToolAndNoteWithoutClaimingAnOutcome() {
        val old = stepLine(TaskStep.newBuilder().setSeq(3).setTool("look_up").setNote("查好了").build())
        assertEquals("look_up", old.action)
        assertEquals("查好了", old.detail)
        assertNull(activityState(old.state))
        assertEquals("第 4 步", stepLine(TaskStep.newBuilder().setSeq(4).build()).action)
    }

    @Test
    fun theCurrentStepIsTheRunningOneThenTheLastOneAndGoesAwayWhenTheTaskEnds() {
        val done = step("打开应用", "备忘录", TaskStepState.TASK_STEP_STATE_OK)
        val live = step("打字", "周报", TaskStepState.TASK_STEP_STATE_RUNNING)
        fun card(column: TaskColumn, vararg steps: TaskStep): TaskCard =
            TaskCard.newBuilder().setTaskId("t1").setColumn(column).addAllSteps(steps.toList()).build()
        assertEquals("打字 周报", currentStepText(card(TaskColumn.TASK_COLUMN_RUNNING, done, live)))
        assertEquals("打开应用 备忘录", currentStepText(card(TaskColumn.TASK_COLUMN_AWAITING_APPROVAL, done)))
        assertNull(currentStepText(card(TaskColumn.TASK_COLUMN_RUNNING)))
        // 接着做的一轮还在排队:卡上的步都是上一轮的
        assertNull(currentStepText(card(TaskColumn.TASK_COLUMN_DISPATCHED, done).toBuilder().setRound(2).build()))
        assertNull(currentStepText(card(TaskColumn.TASK_COLUMN_COMPLETED, done, live)))
    }
}
