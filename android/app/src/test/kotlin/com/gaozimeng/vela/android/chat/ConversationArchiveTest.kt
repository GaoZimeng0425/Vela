package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.net.userRow
import com.gaozimeng.vela.android.proto.Draft
import com.gaozimeng.vela.android.proto.Generation
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowGrouping
import com.gaozimeng.vela.android.proto.RowPlacement
import com.gaozimeng.vela.android.proto.ToolCall
import com.gaozimeng.vela.android.proto.ToolGroup
import com.gaozimeng.vela.android.proto.ToolStatus
import com.gaozimeng.vela.android.proto.TurnHeader
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** 存进手机的那一份对话:只留末尾一页、按整轮切,不留「还在跑」的样子 */
class ConversationArchiveTest {
    private val generation = Generation.newBuilder().setConversationId("c1").setBootId("boot-1").build()

    /** 一轮:轮首的话,加 [steps] 步工具 */
    private fun turn(
        id: Long,
        steps: Int,
        running: Boolean = false,
    ): List<Row> {
        val header = TurnHeader.newBuilder().setRunning(running).setHasFinalReply(!running)
        val first =
            userRow(id, "话 $id")
                .toBuilder()
                .setGrouping(RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_SHOWN).setTurnId(id).setTurn(header))
                .build()
        val status = if (running) ToolStatus.TOOL_STATUS_RUNNING else ToolStatus.TOOL_STATUS_OK
        val tools =
            (1..steps).map { step ->
                Row
                    .newBuilder()
                    .setId(id + step)
                    .setTool(ToolCall.newBuilder().setName("search").setStatus(status))
                    .setGrouping(
                        RowGrouping
                            .newBuilder()
                            .setPlacement(RowPlacement.ROW_PLACEMENT_PROCESS)
                            .setTurnId(id)
                            .setToolGroup(ToolGroup.newBuilder().setGroupId(id + 1).setOpen(running)),
                    ).build()
            }
        return listOf(first) + tools
    }

    @Test
    fun aShortConversationComesBackTheSame() {
        val state = ConversationState(generation = generation, rows = turn(10, 2) + turn(20, 1))

        assertEquals(state, conversationFromArchive(state.toArchive()))
        assertTrue(conversationFromArchive(state.toArchive()).known)
    }

    /** 只留末尾一页;切点落在一轮中间就往前挪到轮首,并说前面还有 */
    @Test
    fun onlyTheLastPageIsKeptCutAtAWholeTurn() {
        val state = ConversationState(generation = generation, rows = turn(10, 3) + turn(20, 5) + turn(30, 1))

        val saved = conversationFromArchive(state.toArchive(limit = 4))

        assertEquals(20L, saved.rows.first().id)
        assertEquals(31L, saved.rows.last().id)
        assertTrue(saved.more)
    }

    /** 存的时候还在跑的,再打开不能像是还在跑 */
    @Test
    fun nothingLooksLikeItIsStillRunning() {
        val state =
            ConversationState(
                generation = generation,
                rows = turn(10, 2) + turn(20, 2, running = true),
                running = true,
                draft = Draft.newBuilder().setId(-1).setText("写到一半").build(),
            )

        val saved = conversationFromArchive(state.toArchive())

        assertFalse(saved.running)
        assertNull(saved.draft)
        assertFalse(saved.rows.any { it.grouping.turn.running || it.grouping.toolGroup.open })
        assertFalse(saved.rows.any { it.tool.status == ToolStatus.TOOL_STATUS_RUNNING })
        assertEquals("跑完的与说的话都还在", listOf(10L, 11L, 12L, 20L), saved.rows.map { it.id })
    }
}
