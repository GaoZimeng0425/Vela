package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.TaskStepState
import com.gaozimeng.vela.android.ui.step
import org.junit.Assert.assertEquals
import org.junit.Test

/** 几十步收成几句话 */
class StepSummaryTest {
    private fun run(
        seq: Long,
        state: TaskStepState = TaskStepState.TASK_STEP_STATE_OK,
    ) = step(seq, "run_script", "终端", "命令 $seq", state).build()

    private val failed = TaskStepState.TASK_STEP_STATE_FAILED

    @Test
    fun commandsAndOtherActionsEachGetASentenceInOrderOfFirstAppearance() {
        val steps = listOf(run(1), step(2, "look", "看屏幕", "表头").build(), run(3), run(4))
        assertEquals(listOf("跑了 3 条命令", "看屏幕 1 次"), stepSummary(steps))
    }

    @Test
    fun aFailureFollowedBySuccessSaysAnotherWayWasFound() {
        assertEquals(listOf("跑了 4 条命令 · 1 条没成,换了办法"), stepSummary(listOf(run(1), run(2, failed), run(3), run(4))))
    }

    @Test
    fun aTrailingFailureClaimsNothing() {
        assertEquals(listOf("跑了 2 条命令 · 1 条没成"), stepSummary(listOf(run(1), run(2, failed))))
    }

    @Test
    fun theRunningStepAndWaitingAreNotCounted() {
        val steps =
            listOf(
                run(1),
                step(2, "dispatch_task", "在等", "").build(),
                run(3, TaskStepState.TASK_STEP_STATE_RUNNING),
            )
        assertEquals(listOf("跑了 1 条命令"), stepSummary(steps))
    }

    @Test
    fun anOlderMacWithoutActionNamesNeverShowsToolNames() {
        val steps = listOf(step(1, "run_script", "", "").build(), step(2, "look", "", "").build())
        assertEquals(listOf("走了 2 步"), stepSummary(steps))
    }
}
