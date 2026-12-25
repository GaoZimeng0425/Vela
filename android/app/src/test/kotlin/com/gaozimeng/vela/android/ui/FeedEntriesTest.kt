package com.gaozimeng.vela.android.ui

import com.gaozimeng.vela.android.chat.FeedItem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** 点开、收起一轮时列表上该摆哪几条([mergeEntries]):长开的几条从零高长,缩回去的走完才拿掉 */
@RunWith(RobolectricTestRunner::class)
class FeedEntriesTest {
    private fun header(expanded: Boolean) = FeedItem.TurnHeader(turnId = 1, label = "已工作 12 秒", expanded = expanded)

    private fun step(id: Long) = FeedItem.RowItem(stepRow(id, "第 $id 步", turnId = 1))

    private val reply = FeedItem.RowItem(replyRow(9, "好了", turnId = 1))

    private fun merge(
        shown: List<FeedEntry>,
        feed: List<FeedItem>,
        toggled: Boolean,
        onScreen: Set<Any> = feed.map { feedKey(it) }.toSet() + shown.map { it.key },
    ) = mergeEntries(shown, feed, toggled, onScreen)

    private val closed = merge(emptyList(), listOf(header(false), reply), toggled = false)

    @Test
    fun openingATurnGrowsItsStepsInPlace() {
        val opened = merge(closed, listOf(header(true), step(2), step(3), reply), toggled = true)

        assertEquals(listOf("h1", "r2", "r3", "r9"), opened.map { it.key })
        assertEquals(listOf(null, true, true, null), opened.map { it.fold?.targetState })
    }

    @Test
    fun closingKeepsTheStepsUntilTheyHaveShrunk() {
        val open = listOf(header(true), step(2), step(3), reply).map { FeedEntry(it) }

        val closing = merge(open, listOf(header(false), reply), toggled = true)

        assertEquals(listOf("h1", "r2", "r3", "r9"), closing.map { it.key })
        assertEquals(listOf(false, true, true, false), closing.map { it.leaving })
    }

    @Test
    fun stepsOffTheScreenGoAtOnceWhenClosing() {
        val open = listOf(header(true), step(2), step(3), reply).map { FeedEntry(it) }

        val closing = merge(open, listOf(header(false), reply), toggled = true, onScreen = setOf("h1", "r2"))

        assertEquals(listOf("h1", "r2", "r9"), closing.map { it.key })
    }

    @Test
    fun openingAgainHalfwayTurnsTheSameRowsAround() {
        val open = listOf(header(true), step(2), reply).map { FeedEntry(it) }
        val closing = merge(open, listOf(header(false), reply), toggled = true)
        val shrinking = closing.first { it.key == "r2" }.fold

        val again = merge(closing, listOf(header(true), step(2), reply), toggled = true)

        assertEquals(listOf("h1", "r2", "r9"), again.map { it.key })
        val row = again.first { it.key == "r2" }
        assertTrue("应当接着原来那一次折返,不另起一次", row.fold === shrinking)
        assertEquals(true, row.fold?.targetState)
    }

    @Test
    fun aVeryLongTurnIsLaidOutAtOnce() {
        val many = (100L..100L + UNFOLD_LIMIT).map { step(it) }

        val opened = merge(closed, listOf(header(true)) + many + reply, toggled = true)

        assertTrue(opened.all { it.fold == null })
    }

    @Test
    fun newMessagesDoNotUnfold() {
        val next = merge(closed, listOf(header(false), reply, FeedItem.RowItem(saidRow(20, "再来一件"))), toggled = false)

        assertNull(next.last().fold)
        assertEquals(listOf("h1", "r9", "r20"), next.map { it.key })
    }
}
