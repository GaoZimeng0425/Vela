package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.net.taskCard
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 手机按手里的卡现算家谱,文案与名字的规矩照 Mac */
class TaskKinshipTest {
    private fun card(
        id: String,
        column: TaskColumn = TaskColumn.TASK_COLUMN_RUNNING,
        by: String? = null,
        instruction: String = "做 $id",
        waiting: Boolean = false,
        at: Long = 0,
    ): TaskCard {
        val builder = taskCard(id, column = column, instruction = instruction).toBuilder().setDispatchedAtMs(at)
        by?.let { builder.setDispatchedBy(it) }
        if (waiting) builder.setWaiting(true)
        return builder.build()
    }

    private fun done(id: String, by: String? = null) = card(id, TaskColumn.TASK_COLUMN_COMPLETED, by)

    @Test
    fun aWaitingParentNamesWhatItIsStillWaitingFor() {
        val parent = card("p", instruction = "整理季度报告。再发出去", waiting = true)
        val lineage =
            TaskLineage(listOf(parent, card("b", by = "p", at = 2), card("a", by = "p", at = 1), card("c", by = "p", at = 3), done("d", "p")))

        val kinship = lineage.kinship(parent)

        assertEquals("在等 3 件:做 a、做 b…", kinship.waitingLine)
        assertEquals("它派出的 4 件", kinship.sectionTitle)
        assertNull("自己没结束不出停掉那一行", kinship.leftoverLine)
        assertEquals("由「整理季度报告」派出", lineage.kinship(card("a", by = "p")).dispatcherLine)
    }

    @Test
    fun whenEveryoneIsBackItSaysSo() {
        val parent = card("p", waiting = true)
        assertEquals("等的都回来了,接着做", TaskLineage(listOf(parent, done("a", "p"))).kinship(parent).waitingLine)
    }

    @Test
    fun aFinishedParentCountsTheWholeUnfinishedTree() {
        val parent = done("p")
        val lineage = TaskLineage(listOf(parent, done("a", "p"), card("g", by = "a"), card("b", by = "p")))

        val kinship = lineage.kinship(parent)

        assertEquals("它派出的还有 2 件没做完:做 b、做 g", kinship.leftoverLine)
        assertEquals("停止这 2 件…", kinship.stopLeftoverTitle)
    }

    @Test
    fun aParentNotInHandIsStillMentionedAndOldMacsSayNothing() {
        val orphan = card("a", by = "gone")
        val kinship = TaskLineage(listOf(orphan)).kinship(orphan)

        assertEquals("由另一件任务派出", kinship.dispatcherLine)
        assertNull(kinship.dispatcherId)
        assertEquals(TaskKinship.None, TaskLineage(listOf(card("x"))).kinship(card("x")))
    }

    @Test
    fun loopsEndAndOnlyEightAreListed() {
        val self = done("s", by = "s")
        assertNull(TaskLineage(listOf(self)).kinship(self).dispatcherLine)
        val a = done("a", by = "b")
        assertEquals(0, TaskLineage(listOf(a, done("b", "a"))).kinship(a).unfinishedCount)
        val parent = card("p")
        val many = TaskLineage(listOf(parent) + (1..10).map { done("c$it", "p") }).kinship(parent)
        assertEquals(8, many.listed.size)
        assertEquals("还有 2 件", many.moreLine)
    }

    /** 与 Mac 的 TaskKinshipTests 同一批例子 */
    @Test
    fun namesAreCleanedLikeOnTheMac() {
        fun name(instruction: String) = taskName(card("a", instruction = instruction))
        assertEquals("查定价", name("查\u200B定\uDB40\uDC41价\uE000\u3164\u202E"))
        assertEquals("给👨\u200D👩\u200D👧订票", name("给👨\u200D👩\u200D👧订票"))
        assertEquals(6, name("a" + "\u200D\u200C".repeat(200) + "b").length)
        // 手机上认不得的种类不写内部名
        assertEquals("任务", name("\u200D\u200D"))
        assertEquals("打开 a.txt 看看", name("打开  a.txt\t看看. 然后删掉"))
        assertEquals("能行吗?", name("能行吗? 不行就算了"))
        assertEquals("长".repeat(23) + "…", name("长".repeat(100_000)))
        assertEquals("😀".repeat(23) + "…", name("😀".repeat(30)))
    }
}
