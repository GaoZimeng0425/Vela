package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.ui.card
import com.gaozimeng.vela.android.ui.step
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 「现在」条写什么、面板怎么分三节:纯函数 */
class NowStateTest {
    private fun running(
        id: String,
        atMs: Long,
        note: String = "导出事项 $id",
    ) = card(id, TaskColumn.TASK_COLUMN_RUNNING, "进行中", "任务 $id", "desktop")
        .toBuilder()
        .addSteps(step(1, "run_script", action = "终端", detail = note, atMs = atMs))
        .build()

    private val done = card("d", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "订会议室", "desktop", conclusion = "订到了 14:00\n3 楼小间", endedAtMs = 5)

    private fun ask(task: String) =
        ApprovalRequest.newBuilder().setRequestId("r-$task").setTaskId(task).setQuestion("要删掉 3 个旧目录,可以吗?").build()

    @Test
    fun nothingToShowWithoutUnfinishedOrWaiting() {
        assertNull(nowLine(listOf(done), emptyList()))
    }

    @Test
    fun theLatestSteppingTaskAndHowManyAreRunning() {
        val line = nowLine(listOf(running("a", atMs = 20), running("b", atMs = 10), done), emptyList())!!
        assertEquals("任务 a", line.title)
        assertEquals("终端 导出事项 a", line.detail)
        assertEquals("2 件", line.badge)
        assertEquals(NowTone.Working, line.tone)
    }

    @Test
    fun waitingTakesOverAndCountsWhatWaits() {
        val cards = listOf(running("a", atMs = 20), running("b", atMs = 10))
        val line = nowLine(cards, listOf(ask("b"), ask("")))!!
        assertEquals("任务 b", line.title)
        assertEquals("要删掉 3 个旧目录,可以吗?", line.detail)
        assertEquals("等你 2", line.badge)
        assertEquals(NowTone.Waiting, line.tone)
    }

    @Test
    fun theMainAgentAskingWithoutAnyTaskStillShows() {
        val line = nowLine(emptyList(), listOf(ask("")))!!
        assertEquals("Vela", line.title)
        assertEquals("等你 1", line.badge)
    }

    @Test
    fun offlineSaysWhereProgressStopped() {
        val line = nowLine(listOf(running("a", atMs = 20)), emptyList(), offline = true)!!
        assertEquals(NowTone.Stalled, line.tone)
        assertEquals("停在 ${clockText(20)} · 终端 导出事项 a", line.detail)
    }

    @Test
    fun aJustFinishedTaskShowsItsConclusionInOneLine() {
        val line = nowLine(listOf(done), emptyList(), finished = done)!!
        assertEquals("订会议室", line.title)
        assertEquals("订到了 14:00", line.detail)
        assertEquals("", line.badge)
        assertEquals(NowTone.Done, line.tone)
    }

    @Test
    fun onlyATaskThatWasUnfinishedCountsAsJustFinished() {
        assertNull(justFinished(emptySet(), listOf(done)))
        assertEquals("d", justFinished(setOf("d"), listOf(done))?.taskId)
    }

    @Test
    fun thePanelHasThreeSections() {
        val older = card("e", TaskColumn.TASK_COLUMN_FAILED, "失败", "更晚做完的", "desktop", endedAtMs = 9)
        val sections = nowSections(listOf(done, running("a", 1), running("b", 2), older), setOf("b"))
        assertEquals(listOf("b"), sections.waiting.map { it.taskId })
        assertEquals(listOf("a"), sections.working.map { it.taskId })
        assertEquals(listOf("e", "d"), sections.done.map { it.taskId })
    }

    @Test
    fun aCardInAnUnknownColumnIsNotDropped() {
        val odd = card("odd", TaskColumn.TASK_COLUMN_UNSPECIFIED, "未知", "认不得的列", "desktop")
        assertEquals(listOf("odd"), nowSections(listOf(odd), emptySet()).working.map { it.taskId })
    }
}
