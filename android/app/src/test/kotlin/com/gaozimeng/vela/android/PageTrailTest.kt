package com.gaozimeng.vela.android

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.ui.nav.PageMotion
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 走过来的路:对话页垫底、退回已经在路上的页、任务详情一件一件退 */
class PageTrailTest {
    private val pairing = Pairing("0123456789abcdef", listOf("100.119.43.15:7791"), "测试的 Mac")

    private fun walk(vararg pages: Page): List<String> = pages.fold(emptyList()) { trail, page -> nextTrail(trail, page, paired = true) }

    @Test
    fun theChatPageIsAlwaysUnderneath() {
        assertEquals(listOf("chat", "board"), walk(Page.Board(pairing)))
        assertEquals(listOf("chat", "status", "scan"), walk(Page.Chat(pairing), Page.Status(pairing), Page.Scan))
        assertEquals(listOf("chat"), walk(Page.Status(pairing), Page.Scan, Page.Chat(pairing)))
    }

    @Test
    fun withoutAPairingTheStartPageIsUnderneath() {
        assertEquals(listOf("start", "scan"), nextTrail(listOf("start"), Page.Scan, paired = false))
        assertEquals(listOf("start"), nextTrail(listOf("chat", "status"), Page.Start, paired = false))
    }

    @Test
    fun relatedTasksStackUpAndComeBackOneByOne() {
        val a = Page.TaskDetail(pairing, "a")
        val b = Page.TaskDetail(pairing, "b")
        val deep = walk(Page.Board(pairing), a, b)
        assertEquals(listOf("chat", "board", "task:a", "task:b"), deep)
        assertEquals("a", taskBeneath(deep))
        val back = nextTrail(deep, a, paired = true)
        assertEquals(listOf("chat", "board", "task:a"), back)
        assertNull(taskBeneath(back))
    }

    @Test
    fun eachPageKnowsHowItComesIn() {
        val status = Page.Status(pairing)
        val stack = stackOf(listOf("chat", "status", "scan"), Page.Scan, pairing)
        assertEquals(listOf(Page.Chat(pairing), status, Page.Scan), stack.map { it.page })
        assertEquals(listOf(PageMotion.Base, PageMotion.Slide, PageMotion.Fade), stack.map { it.motion })
    }
}
