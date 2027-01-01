package com.gaozimeng.vela.android.questions

import com.gaozimeng.vela.android.net.questionOf
import com.gaozimeng.vela.android.net.questionResolvedEvent
import com.gaozimeng.vela.android.net.questionSnapshotEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class QuestionStateTest {
    /** 重连后的首条整份里没有了:旧卡撤掉 */
    @Test
    fun anEmptySnapshotDropsTheOldCard() {
        val before = QuestionState().applyEvent(questionSnapshotEvent(questionOf("a")), 0)

        val after = before.applyEvent(questionSnapshotEvent(), 0)

        assertEquals("a", before.pending?.requestId)
        assertNull(after.pending)
    }

    /** resolved 按编号撤卡,留下 Mac 给的那句;别的编号不动 */
    @Test
    fun resolvedDropsTheCardAndKeepsItsEnding() {
        val asking = QuestionState().applyEvent(questionSnapshotEvent(questionOf("a")), 0)

        val other = asking.applyEvent(questionResolvedEvent("b", "已在 Mac 上回答"), 0)
        val after = asking.applyEvent(questionResolvedEvent("a", "已在 Mac 上回答"), 5)

        assertEquals("a", other.pending?.requestId)
        assertNull(after.pending)
        assertEquals("已在 Mac 上回答", after.ending?.resolved?.text)
    }
}
