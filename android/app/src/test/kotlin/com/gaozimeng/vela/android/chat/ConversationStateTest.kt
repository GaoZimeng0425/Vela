package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.proto.AssistantReply
import com.gaozimeng.vela.android.proto.ConversationEvent
import com.gaozimeng.vela.android.proto.ConversationSnapshot
import com.gaozimeng.vela.android.proto.Draft
import com.gaozimeng.vela.android.proto.DraftDelta
import com.gaozimeng.vela.android.proto.DraftReset
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.Generation
import com.gaozimeng.vela.android.proto.HistoryReply
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowAdded
import com.gaozimeng.vela.android.proto.RowGrouping
import com.gaozimeng.vela.android.proto.RowPlacement
import com.gaozimeng.vela.android.proto.ToolCall
import com.gaozimeng.vela.android.proto.UserInput
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 把流上的事件一条条应用在列表状态上的规矩(proto/vela/remote/v1/conversation.proto 的注释)。
 * 状态是纯值,归约是纯函数:每条规则一颗测试。
 */
class ConversationStateTest {
    /** 一行用户话 */
    private fun userRow(id: Long, text: String) =
        Row.newBuilder().setId(id).setUser(UserInput.newBuilder().setText(text)).build()

    /** 一行过程(工具调用) */
    private fun toolRow(id: Long, name: String) =
        Row
            .newBuilder()
            .setId(id)
            .setTool(ToolCall.newBuilder().setCallId("call-$id").setName(name))
            .build()

    /** 一行回复 */
    private fun replyRow(id: Long, markdown: String) =
        Row.newBuilder().setId(id).setAssistant(AssistantReply.newBuilder().setMarkdown(markdown)).build()

    private val gen1 = Generation.newBuilder().setConversationId("c1").setBootId("boot-1").build()
    private val gen2 = Generation.newBuilder().setConversationId("c2").setBootId("boot-1").build()

    /** 一份最小的整份:代 gen1、给定的行、more 缺省为假 */
    private fun snapshot(
        vararg rows: Row,
        generation: Generation = gen1,
        more: Boolean = false,
        draft: Draft? = null,
        running: Boolean = false,
    ): ConversationEvent {
        val builder =
            ConversationSnapshot
                .newBuilder()
                .setGeneration(generation)
                .setMore(more)
                .setRunning(running)
                .setPermissionMode(PermissionMode.PERMISSION_MODE_STANDARD)
                .setEffort(Effort.EFFORT_HIGH)
        rows.forEach { builder.addRows(it) }
        draft?.let { builder.setDraft(it) }
        return ConversationEvent.newBuilder().setSnapshot(builder).build()
    }

    private fun added(row: Row, afterId: Long? = null): ConversationEvent {
        val builder = RowAdded.newBuilder().setRow(row)
        afterId?.let { builder.setAfterId(it) }
        return ConversationEvent.newBuilder().setAdded(builder).build()
    }

    @Test
    fun aSnapshotReplacesEverything() {
        val before =
            ConversationState(
                generation = gen1,
                rows = listOf(userRow(1, "旧")),
                more = true,
                draft = Draft.newBuilder().setId(-1).setText("旧草稿").build(),
                running = true,
                effort = Effort.EFFORT_LOW,
            )

        val after = before.reduce(snapshot(userRow(9, "新")))

        assertEquals(listOf(userRow(9, "新")), after.rows)
        assertFalse(after.more)
        assertNull(after.draft)
        assertFalse(after.running)
        assertEquals(PermissionMode.PERMISSION_MODE_STANDARD, after.permissionMode)
        assertEquals(Effort.EFFORT_HIGH, after.effort)
    }

    /** 代变了整份替换:旧行连同 more、草稿一起丢掉(展开状态在界面上随代清,不在这里) */
    @Test
    fun aSnapshotWithANewGenerationDropsTheOldRows() {
        val before =
            ConversationState(generation = gen1, rows = listOf(userRow(1, "旧")), more = true, running = true)

        val after = before.reduce(snapshot(generation = gen2))

        assertEquals(gen2, after.generation)
        assertTrue(after.rows.isEmpty())
        assertFalse(after.more)
        assertFalse(after.running)
    }

    /** 快照带的草稿与选项表收进状态 */
    @Test
    fun aSnapshotCarriesTheDraftAndTheOptionTables() {
        val event =
            snapshot(
                running = true,
                draft = Draft.newBuilder().setId(-3).setText("正在写").build(),
            )
        val builder = event.snapshot.toBuilder()
        builder.addPermissionModes(
            PermissionModeOption.newBuilder().setMode(PermissionMode.PERMISSION_MODE_AUTO_APPROVE).setLabel("自动放行"),
        )
        builder.addEfforts(EffortOption.newBuilder().setEffort(Effort.EFFORT_MAX).setLabel("最大"))
        val state = ConversationState().reduce(ConversationEvent.newBuilder().setSnapshot(builder).build())

        assertEquals("正在写", state.draft?.text)
        assertTrue(state.running)
        assertEquals("自动放行", state.permissionModes.single().label)
        assertEquals("最大", state.efforts.single().label)
    }

    /** `added`:after_id 缺省、前面没有没翻到的,插在最前 */
    @Test
    fun anAddWithoutAfterIdGoesToTheFront() {
        val state = ConversationState(rows = listOf(userRow(2, "第二"), userRow(3, "第三")), more = false)

        val after = state.reduce(added(userRow(1, "第一")))

        assertEquals(listOf(userRow(1, "第一"), userRow(2, "第二"), userRow(3, "第三")), after.rows)
    }

    /** `added`:接在 after_id 之后(多数接在末尾) */
    @Test
    fun anAddAfterIdAppendsAfterThatRow() {
        val state = ConversationState(rows = listOf(userRow(1, "一"), userRow(3, "三")))

        val after = state.reduce(added(userRow(2, "二"), afterId = 1))

        assertEquals(listOf(userRow(1, "一"), userRow(2, "二"), userRow(3, "三")), after.rows)
    }

    /** `added`:after_id 给了而手里没有那一行 → 忽略 */
    @Test
    fun anAddWhoseAfterIdIsNotInHandIsIgnored() {
        val state = ConversationState(rows = listOf(userRow(1, "一")))
        val after = state.reduce(added(userRow(9, "九"), afterId = 42))

        assertEquals(listOf(userRow(1, "一")), after.rows)
    }

    /** `added`:after_id 缺省而手里 more = true(前面还有没翻到的)→ 忽略,翻页时会带上它 */
    @Test
    fun aFrontInsertWhileMoreHistoryExistsIsIgnored() {
        val state = ConversationState(rows = listOf(userRow(5, "五")), more = true)

        val after = state.reduce(added(userRow(0, "压缩的分隔行")))

        assertEquals(listOf(userRow(5, "五")), after.rows)
        assertTrue(after.more)
    }

    /** `updated`:手里有这一行就整行替换(内容与分组),没有就忽略 */
    @Test
    fun anUpdateReplacesTheWholeRowWhenItIsInHand() {
        val original =
            Row
                .newBuilder()
                .setId(2)
                .setTool(ToolCall.newBuilder().setCallId("call-2").setName("旧名"))
                .build()
        val state = ConversationState(rows = listOf(userRow(1, "一"), original, userRow(3, "三")))
        val replacement =
            Row
                .newBuilder()
                .setId(2)
                .setTool(ToolCall.newBuilder().setCallId("call-2").setName("新名"))
                .setGrouping(RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_PROCESS))
                .build()

        val after = state.reduce(ConversationEvent.newBuilder().setUpdated(replacement).build())

        assertEquals(replacement, after.rows[1])
        assertEquals(3, after.rows.size)
    }

    @Test
    fun anUpdateForARowNotInHandIsIgnored() {
        val state = ConversationState(rows = listOf(userRow(1, "一")))

        val after = state.reduce(ConversationEvent.newBuilder().setUpdated(replyRow(7, "不在")).build())

        assertEquals(listOf(userRow(1, "一")), after.rows)
    }

    /** `removed`:手里有就删,没有就忽略 */
    @Test
    fun aRemovalDeletesOnlyRowsInHand() {
        val state = ConversationState(rows = listOf(userRow(1, "一"), userRow(2, "二")))

        val afterOne = state.reduce(ConversationEvent.newBuilder().setRemoved(1).build())
        assertEquals(listOf(userRow(2, "二")), afterOne.rows)

        val afterMissing = afterOne.reduce(ConversationEvent.newBuilder().setRemoved(9).build())
        assertEquals(listOf(userRow(2, "二")), afterMissing.rows)
    }

    /** `draft_delta`:编号对得上手里草稿才追加,对不上(没有草稿、编号不同)忽略 */
    @Test
    fun aDraftDeltaAppendsOnlyWhenTheIdMatches() {
        val withDraft =
            ConversationState(draft = Draft.newBuilder().setId(-4).setText("你好").build())

        val appended = withDraft.reduce(
            ConversationEvent
                .newBuilder()
                .setDraftDelta(DraftDelta.newBuilder().setId(-4).setText(",世界"))
                .build(),
        )
        assertEquals("你好,世界", appended.draft?.text)

        val wrongId = withDraft.reduce(
            ConversationEvent
                .newBuilder()
                .setDraftDelta(DraftDelta.newBuilder().setId(-5).setText("别的"))
                .build(),
        )
        assertEquals("你好", wrongId.draft?.text)

        val noDraft = ConversationState().reduce(
            ConversationEvent
                .newBuilder()
                .setDraftDelta(DraftDelta.newBuilder().setId(-4).setText("别的"))
                .build(),
        )
        assertNull(noDraft.draft)
    }

    /** `draft_reset`:带草稿就设(新起一段),缺省就撤 */
    @Test
    fun aDraftResetSetsOrWithdrawsTheDraft() {
        val state = ConversationState(draft = Draft.newBuilder().setId(-4).setText("旧的").build())

        val replaced =
            state.reduce(
                ConversationEvent
                    .newBuilder()
                    .setDraftReset(DraftReset.newBuilder().setDraft(Draft.newBuilder().setId(-5).setText("新的")))
                    .build(),
            )
        assertEquals("新的", replaced.draft?.text)
        assertEquals(-5L, replaced.draft?.id)

        val withdrawn =
            replaced.reduce(ConversationEvent.newBuilder().setDraftReset(DraftReset.newBuilder()).build())
        assertNull(withdrawn.draft)
    }

    @Test
    fun runningAndTheTwoModesUpdateInPlace() {
        val state =
            ConversationState(
                rows = listOf(userRow(1, "一")),
                running = false,
                permissionMode = PermissionMode.PERMISSION_MODE_STANDARD,
                effort = Effort.EFFORT_LOW,
            )

        val after =
            state
                .reduce(ConversationEvent.newBuilder().setRunning(true).build())
                .reduce(ConversationEvent.newBuilder().setPermissionMode(PermissionMode.PERMISSION_MODE_READ_ONLY).build())
                .reduce(ConversationEvent.newBuilder().setEffort(Effort.EFFORT_MAX).build())

        assertTrue(after.running)
        assertEquals(PermissionMode.PERMISSION_MODE_READ_ONLY, after.permissionMode)
        assertEquals(Effort.EFFORT_MAX, after.effort)
        assertEquals("别的字段不动", listOf(userRow(1, "一")), after.rows)
    }

    /** 翻页的结果:旧行(旧 → 新)插到最前,more 换成回复里的 */
    @Test
    fun historyPrependsOlderRowsAndReplacesMore() {
        val state = ConversationState(rows = listOf(userRow(3, "三"), userRow(4, "四")), more = true)

        val after =
            state.applyHistory(
                HistoryReply
                    .newBuilder()
                    .addRows(userRow(1, "一"))
                    .addRows(userRow(2, "二"))
                    .setMore(false)
                    .build(),
            )

        assertEquals(
            listOf(userRow(1, "一"), userRow(2, "二"), userRow(3, "三"), userRow(4, "四")),
            after.rows,
        )
        assertFalse(after.more)
    }
}
