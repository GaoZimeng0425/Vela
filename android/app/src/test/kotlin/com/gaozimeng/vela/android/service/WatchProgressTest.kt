package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskStep
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.tasks.nowLine
import com.gaozimeng.vela.android.ui.card
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 常驻那条通知写什么:在做几件、哪一件、当前这一步;最快一秒一次,没变不发 */
@OptIn(ExperimentalCoroutinesApi::class)
class WatchProgressTest {
    private fun step(detail: String) = TaskStep.newBuilder().setSeq(1).setAction("终端").setDetail(detail).setAtMs(1).build()

    @Test
    fun nothingRunningIsQuiet() {
        val done = card("t1", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "整理", "desktop")
        assertNull(watcherProgress(TaskState(cards = listOf(done))))
    }

    @Test
    fun itCountsAndShowsTheLatestRunningOneWithItsStep() {
        val a = card("t1", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "整理下载", "desktop")
        val b =
            card("t2", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "跑一遍测试", "desktop")
                .toBuilder()
                .addSteps(step("swift test"))
                .build()

        val progress = watcherProgress(TaskState(cards = listOf(a, b)))!!

        assertEquals("在做 2 件", progress.title)
        assertEquals("跑一遍测试 · 终端 swift test", progress.text)
    }

    /** 与「现在」条同一套:名字清洗过、走得最近的那件、步骤同一句;盯住 5 秒不来回换 */
    @Test
    fun itFollowsTheSameTaskAndWordsAsTheNowBar() {
        fun running(
            id: String,
            atMs: Long,
        ) = card(id, TaskColumn.TASK_COLUMN_RUNNING, "进行中", "任务\u200B$id。细节不上通知", "desktop")
            .toBuilder()
            .addSteps(step("第 $atMs 步").toBuilder().setAtMs(atMs))
            .build()
        var clock = 100_000L
        val watcher = WatcherLine { clock }
        val first = TaskState(cards = listOf(running("a", 2), running("b", 1)))
        val line = nowLine(first.cards, emptyList())!!
        assertEquals("${line.title} · ${line.detail}", watcher.of(first)!!.text)
        assertEquals("任务a · 终端 第 2 步", watcher.of(first)!!.text)

        clock += 1_000
        val otherMoved = TaskState(cards = listOf(running("a", 2), running("b", 3)))
        assertEquals("任务a · 终端 第 2 步", watcher.of(otherMoved)!!.text)
        clock += 5_000
        assertEquals("任务b · 终端 第 3 步", watcher.of(otherMoved)!!.text)
    }

    @Test
    fun anAllowedCardNoLongerSaysItWaitsForYou() {
        val awaiting = card("a", TaskColumn.TASK_COLUMN_AWAITING_APPROVAL, "等放行", "清缓存", "desktop")
        val state = TaskState(cards = listOf(awaiting))
        val asked = ApprovalRequest.newBuilder().setRequestId("r").setTaskId("a").build()

        assertEquals("清缓存 · 等你点头", WatcherLine().of(state, listOf(asked))!!.text)
        assertEquals("清缓存 · 已允许", WatcherLine().of(state, listOf(asked), setOf("r"))!!.text)
    }

    @Test
    fun pacedKeepsTheLatestAndSkipsRepeats() =
        runTest {
            val seen = mutableListOf<Pair<Long, Int>>()
            flow {
                emit(1)
                delay(100)
                emit(2)
                delay(100)
                emit(3)
                delay(2_000)
                emit(3)
                delay(2_000)
            }.paced(1_000).toList().forEach { seen += currentTime to it }

            val values = seen.map { it.second }
            assertEquals(listOf(1, 3), values)
        }
}
