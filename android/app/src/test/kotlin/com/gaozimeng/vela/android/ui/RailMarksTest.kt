package com.gaozimeng.vela.android.ui

import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.proto.Attachment
import com.gaozimeng.vela.android.proto.EventLabel
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.Source
import com.gaozimeng.vela.android.proto.UserInput
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 指示条的两样纯计算:哪几条是用户说的话;有限的高度里怎么摆 */
class RailMarksTest {
    private fun said(
        id: Long,
        text: String,
        source: Source = Source.SOURCE_PHONE,
    ) = FeedItem.RowItem(Row.newBuilder().setId(id).setUser(UserInput.newBuilder().setText(text).setSource(source)).build())

    private fun reply(id: Long) = FeedItem.RowItem(replyRow(id, "回复 $id"))

    @Test
    fun onlyWhatYouSaidYourselfIsListed() {
        val feed =
            listOf(
                said(1, "打字说的", Source.SOURCE_TEXT),
                reply(2),
                FeedItem.RowItem(Row.newBuilder().setId(3).setEventLabel(EventLabel.newBuilder().setTitle("早报").setSource(Source.SOURCE_SCHEDULE)).build()),
                said(4, "语音说的", Source.SOURCE_VOICE),
                said(5, "任务回来了", Source.SOURCE_TASK),
                said(6, "钩子来的", Source.SOURCE_WEBHOOK),
                said(7, "定时来的", Source.SOURCE_SCHEDULE),
                said(8, "插件来的", Source.SOURCE_PLUGIN),
                said(9, "旧的没带来源", Source.SOURCE_UNSPECIFIED),
                FeedItem.Running,
                FeedItem.Pending(PendingSend(requestId = "q", text = "还没送到的")),
            )

        assertEquals(listOf("打字说的", "语音说的", "旧的没带来源", "还没送到的"), railMarks(feed).marks.map { it.label })
    }

    @Test
    fun everyLineBelongsToTheThingYouSaidAboveIt() {
        val rail = railMarks(listOf(reply(1), said(2, "甲"), reply(3), said(4, "乙"), reply(5)))

        // 翻页只载到半轮的开头,算给第一条
        assertEquals(0, rail.owner("r1"))
        assertEquals(0, rail.owner("r3"))
        assertEquals(1, rail.owner("r4"))
        assertEquals(1, rail.owner("r5"))
        assertNull(rail.owner("不在列表上的"))
    }

    @Test
    fun theLabelIsTheOpeningOfWhatYouSaid() {
        val files =
            Row
                .newBuilder()
                .setId(2)
                .setUser(UserInput.newBuilder().setText("附件:周报.pdf").addAttachments(Attachment.newBuilder().setName("周报.pdf")))
                .build()
        val rail = railMarks(listOf(said(1, "  第一行\n\n第二行  " + "长".repeat(100)), FeedItem.RowItem(files)))

        assertEquals("第一行 第二行 " + "长".repeat(RAIL_LABEL_LIMIT - 8), rail.marks[0].label)
        assertEquals("周报.pdf", rail.marks[1].label)
    }

    @Test
    fun aFewSitAtTheComfortablePitch() {
        assertEquals(RailFit(pitch = 12f, shown = 5), railFit(count = 5, height = 600f, comfortable = 12f, tightest = 6f))
    }

    @Test
    fun manySqueezeTogetherBeforeAnyAreLeftOut() {
        // 可视区 600 的六成是 360:40 条每条 9
        assertEquals(RailFit(pitch = 9f, shown = 40), railFit(count = 40, height = 600f, comfortable = 12f, tightest = 6f))
        assertEquals(RailFit(pitch = 6f, shown = 60), railFit(count = 200, height = 600f, comfortable = 12f, tightest = 6f))
    }

    @Test
    fun thereIsNothingToShowForOneOrWhenThereIsNoRoom() {
        assertNull(railFit(count = 1, height = 600f, comfortable = 12f, tightest = 6f))
        assertNull(railFit(count = 9, height = 15f, comfortable = 12f, tightest = 6f))
    }

    @Test
    fun theShownStretchFollowsTheCurrentOne() {
        assertEquals(0, railStart(current = 0, count = 100, shown = 10))
        assertEquals(45, railStart(current = 50, count = 100, shown = 10))
        assertEquals(90, railStart(current = 99, count = 100, shown = 10))
    }

    @Test
    fun theEndsFadeOnlyWhereThereIsMore() {
        assertEquals(1f, railFade(position = 0, start = 0, shown = 10, count = 100))
        assertEquals(0.25f, railFade(position = 9, start = 0, shown = 10, count = 100))
        assertEquals(0.25f, railFade(position = 0, start = 45, shown = 10, count = 100))
        assertEquals(1f, railFade(position = 5, start = 45, shown = 10, count = 100))
        assertEquals(1f, railFade(position = 9, start = 90, shown = 10, count = 100))
    }
}
