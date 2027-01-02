package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.proto.AssistantReply
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowGrouping
import com.gaozimeng.vela.android.proto.RowPlacement
import com.gaozimeng.vela.android.proto.ToolCall
import com.gaozimeng.vela.android.proto.ToolCard
import com.gaozimeng.vela.android.proto.ToolCategory
import com.gaozimeng.vela.android.proto.ToolGroup
import com.gaozimeng.vela.android.proto.TurnHeader
import com.gaozimeng.vela.android.proto.UserInput
import org.junit.Assert.assertEquals
import org.junit.Test

/** 列表怎么按轮与工具组拼:组头的位置、收起与摊开、组的合并与展开、末尾的本地几样 */
class FeedTest {
    /** 一行用户话(轮首行:分组里的组头挂在它上面) */
    private fun input(
        id: Long,
        turnId: Long,
        header: TurnHeader? = null,
    ): Row {
        val grouping =
            RowGrouping
                .newBuilder()
                .setPlacement(RowPlacement.ROW_PLACEMENT_SHOWN)
                .setTurnId(turnId)
        header?.let { grouping.setTurn(it) }
        return Row.newBuilder().setId(id).setUser(UserInput.newBuilder().setText("说 $id")).setGrouping(grouping).build()
    }

    /** 一行过程(工具调用) */
    private fun tool(
        id: Long,
        turnId: Long,
        group: ToolGroup? = null,
    ): Row {
        val grouping =
            RowGrouping
                .newBuilder()
                .setPlacement(RowPlacement.ROW_PLACEMENT_PROCESS)
                .setTurnId(turnId)
                .setSegmentId(id)
        group?.let { grouping.setToolGroup(it) }
        return Row.newBuilder().setId(id).setTool(ToolCall.newBuilder().setCallId("call-$id").setName("翻记录")).setGrouping(grouping).build()
    }

    /** 一行回复(露在外面) */
    private fun reply(id: Long, turnId: Long): Row =
        Row
            .newBuilder()
            .setId(id)
            .setAssistant(AssistantReply.newBuilder().setMarkdown("回 $id"))
            .setGrouping(
                RowGrouping
                    .newBuilder()
                    .setPlacement(RowPlacement.ROW_PLACEMENT_SHOWN)
                    .setTurnId(turnId),
            )
            .build()

    /** 一行散行(不折叠) */
    private fun loose(id: Long): Row =
        Row
            .newBuilder()
            .setId(id)
            .setNotice(com.gaozimeng.vela.android.proto.Notice.newBuilder().setText("提示 $id"))
            .setGrouping(RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_LOOSE))
            .build()

    private fun turnHeader(
        running: Boolean,
        hasFinalReply: Boolean,
        label: String = "已处理",
    ) = TurnHeader.newBuilder().setRunning(running).setHasFinalReply(hasFinalReply).setLabel(label).build()

    private fun toolGroup(groupId: Long, summary: String = "已查阅 2 项") =
        ToolGroup.newBuilder().setGroupId(groupId).setSummary(summary).setIcon(ToolCategory.TOOL_CATEGORY_LOOK_UP).build()

    private fun feed(
        vararg rows: Row,
        running: Boolean = false,
        draft: String? = null,
        pending: List<PendingSend> = emptyList(),
        notice: ChatNotice? = null,
        expanded: Set<Long> = emptySet(),
    ): List<FeedItem> =
        buildFeed(
            ConversationState(rows = rows.toList(), running = running, draft = draft?.let { com.gaozimeng.vela.android.proto.Draft.newBuilder().setId(-1).setText(it).build() }),
            pending,
            notice,
            expanded,
        )

    @Test
    fun looseRowsRenderAsIs() {
        val items = feed(loose(1), loose(2))

        assertEquals(listOf<FeedItem>(FeedItem.RowItem(loose(1)), FeedItem.RowItem(loose(2))), items)
    }

    /** 几次调用合成一张工具卡:只有挂着卡的那一行出现,合进去的不再各占一行 */
    @Test
    fun rowsDrawnInACardAreNotRepeated() {
        val holder = tool(2, turnId = 1).toBuilder().apply { toolBuilder.setCard(ToolCard.newBuilder().setTitle("已记下待办")) }.build()
        val merged = tool(3, turnId = 1).toBuilder().apply { toolBuilder.setDrawnIn(2) }.build()

        val items = feed(holder, merged, reply(4, turnId = 1), running = true)

        assertEquals(listOf<FeedItem>(FeedItem.RowItem(holder), FeedItem.RowItem(reply(4, turnId = 1)), FeedItem.Running), items)
    }

    /** 还在跑的轮:过程摊开,不出组头 */
    @Test
    fun aRunningTurnSpreadsItsProcessWithoutAHeader() {
        val items =
            feed(
                input(1, turnId = 1, header = turnHeader(running = true, hasFinalReply = false)),
                tool(2, turnId = 1),
                running = true,
            )

        assertEquals(
            listOf(FeedItem.RowItem(input(1, turnId = 1, header = turnHeader(running = true, hasFinalReply = false))), FeedItem.RowItem(tool(2, turnId = 1)), FeedItem.Running),
            items,
        )
    }

    /** 跑完的轮(有最终回复):默认只露输入、组头与回复,过程收着 */
    @Test
    fun aFinishedTurnCollapsesItsProcessUnderTheHeader() {
        val rows =
            arrayOf(
                input(1, turnId = 1, header = turnHeader(running = false, hasFinalReply = true, label = "已工作 12 秒")),
                tool(2, turnId = 1),
                reply(3, turnId = 1),
            )

        assertEquals(
            listOf(
                FeedItem.RowItem(rows[0]),
                FeedItem.TurnHeader(turnId = 1, label = "已工作 12 秒", expanded = false),
                FeedItem.RowItem(rows[2]),
            ),
            feed(*rows),
        )

        // 点开组头:过程出现在组头下面,回复还在最后
        assertEquals(
            listOf(
                FeedItem.RowItem(rows[0]),
                FeedItem.TurnHeader(turnId = 1, label = "已工作 12 秒", expanded = true),
                FeedItem.RowItem(rows[1]),
                FeedItem.RowItem(rows[2]),
            ),
            feed(*rows, expanded = setOf(1)),
        )
    }

    /** 没有最终回复的轮(出错、被打断):组头出,过程摊开 */
    @Test
    fun aTurnWithoutAFinalReplySpreadsItsProcessUnderTheHeader() {
        val rows =
            arrayOf(
                input(1, turnId = 1, header = turnHeader(running = false, hasFinalReply = false)),
                tool(2, turnId = 1),
            )

        assertEquals(
            listOf(
                FeedItem.RowItem(rows[0]),
                FeedItem.TurnHeader(turnId = 1, label = "已处理", expanded = false),
                FeedItem.RowItem(rows[1]),
            ),
            feed(*rows),
        )
    }

    /** 这一轮没有过程行就不出组头 */
    @Test
    fun aTurnWithoutProcessRowsHasNoHeader() {
        val rows = arrayOf(input(1, turnId = 1, header = turnHeader(running = false, hasFinalReply = true)), reply(2, turnId = 1))

        assertEquals(listOf(FeedItem.RowItem(rows[0]), FeedItem.RowItem(rows[1])), feed(*rows))
    }

    /** 组头出在第一段过程前面:被露出来的行隔开的两段也只出一次、在最前 */
    @Test
    fun theHeaderSitsBeforeTheFirstSegmentOnly() {
        // loose(3) 是一条露在外面的行,把两段过程隔开
        val rows =
            arrayOf(
                input(1, turnId = 1, header = turnHeader(running = false, hasFinalReply = false)),
                tool(2, turnId = 1),
                loose(3),
                tool(4, turnId = 1),
            )

        assertEquals(
            listOf(
                FeedItem.RowItem(rows[0]),
                FeedItem.TurnHeader(turnId = 1, label = "已处理", expanded = false),
                FeedItem.RowItem(rows[1]),
                FeedItem.RowItem(rows[2]),
                FeedItem.RowItem(rows[3]),
            ),
            feed(*rows),
        )
    }

    /** 带工具组的相邻过程行合成一组,默认收起;点开见每一行 */
    @Test
    fun adjacentGroupedToolsMergeAndExpand() {
        val group = toolGroup(groupId = 2)
        // tool(4) 不在组里
        val rows =
            arrayOf(
                input(1, turnId = 1, header = turnHeader(running = false, hasFinalReply = false)),
                tool(2, turnId = 1, group = group),
                tool(3, turnId = 1, group = group),
                tool(4, turnId = 1, group = null),
            )

        assertEquals(
            listOf(
                FeedItem.RowItem(rows[0]),
                FeedItem.TurnHeader(turnId = 1, label = "已处理", expanded = false),
                FeedItem.ToolGroup(groupId = 2, summary = "已查阅 2 项", icon = ToolCategory.TOOL_CATEGORY_LOOK_UP, rows = listOf(rows[1], rows[2])),
                FeedItem.RowItem(rows[3]),
            ),
            feed(*rows),
        )

        // 点开工具组:组头留着(原地再点就收起),每一行跟在它底下
        assertEquals(
            listOf(
                FeedItem.RowItem(rows[0]),
                FeedItem.TurnHeader(turnId = 1, label = "已处理", expanded = false),
                FeedItem.ToolGroup(groupId = 2, summary = "已查阅 2 项", icon = ToolCategory.TOOL_CATEGORY_LOOK_UP, rows = listOf(rows[1], rows[2]), expanded = true),
                FeedItem.RowItem(rows[1]),
                FeedItem.RowItem(rows[2]),
                FeedItem.RowItem(rows[3]),
            ),
            feed(*rows, expanded = setOf(2)),
        )
    }

    /** 末尾的顺序:进行中、草稿、本地占位、本地提示 */
    @Test
    fun theTailOrderIsRunningDraftPendingNotice() {
        val items =
            feed(
                input(1, turnId = 1),
                running = true,
                draft = "正在写",
                pending = listOf(PendingSend("req-1", "插队的话")),
                notice = ChatNotice.StopFailed,
                expanded = emptySet(),
            )

        assertEquals(
            listOf(
                FeedItem.RowItem(input(1, turnId = 1)),
                FeedItem.Running,
                FeedItem.Draft("正在写"),
                FeedItem.Pending(PendingSend("req-1", "插队的话")),
                FeedItem.Notice(ChatNotice.StopFailed),
            ),
            items,
        )
    }

    /** 不在跑:末尾没有「进行中」,也不出草稿就没有草稿那条 */
    @Test
    fun anIdleTurnHasNoTailRunner() {
        val items = feed(input(1, turnId = 1))

        assertEquals(listOf<FeedItem>(FeedItem.RowItem(input(1, turnId = 1))), items)
    }

    /** 还没闭合的组:组头文字与「没闭合」都照 Mac 下发的 */
    @Test
    fun anOpenToolGroupCarriesTheLatestStepAsItsHeader() {
        val live = toolGroup(2, summary = "调用工具 周报").toBuilder().setOpen(true).build()
        val items =
            feed(
                input(1, turnId = 1, header = turnHeader(running = true, hasFinalReply = false)),
                tool(2, turnId = 1, group = live),
                tool(3, turnId = 1, group = live),
                running = true,
            )

        val group = items.filterIsInstance<FeedItem.ToolGroup>().single()
        assertEquals("调用工具 周报", group.summary)
        assertEquals(true, group.open)
        assertEquals(2, group.rows.size)
    }
}
