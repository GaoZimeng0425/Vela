package com.gaozimeng.vela.android.ui

import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.chat.SendState
import com.gaozimeng.vela.android.net.ConversationStream.Health
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.ui.components.Tone
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** 连接状态翻给人听的那几句话:「连接设备」页的、顶栏的、列表空着时的 */
class LinkLabelTest {
    private val version = VersionInfo("0.9.0", "42", "vela.remote.v1", 1)
    private val at = 1_000_000L
    private val connected = LinkState.Connected("a:1", version, at, at)

    private fun topBar(state: LinkState, now: Long = at) = chatStatusLabel(state, Health.Live, now).detail

    @Test
    fun everyStateHasItsTitleAndTone() {
        assertEquals("正在连接" to Tone.Busy, linkLabel(LinkState.Unpaired).let { it.title to it.tone })
        assertEquals("正在连接" to Tone.Busy, linkLabel(LinkState.Connecting("a:1", 1, 3)).let { it.title to it.tone })
        assertEquals("已连接" to Tone.Ok, linkLabel(connected).let { it.title to it.tone })
        assertEquals("已断开" to Tone.Idle, linkLabel(LinkState.Disconnected).let { it.title to it.tone })
        assertEquals("连不上" to Tone.Failed, linkLabel(LinkState.Unreachable(2)).let { it.title to it.tone })
        assertEquals(Tone.Failed, linkLabel(LinkState.TokenRejected("a:1")).tone)
        assertEquals(Tone.Failed, linkLabel(LinkState.Refused("a:1", "原因")).tone)
    }

    @Test
    fun aRefusedSourceShowsTheReasonTheMacGave() {
        assertEquals("原因", linkLabel(LinkState.Refused("a:1", "原因")).detail)
    }

    /** 顶栏只说「已连接」,过多久都不变 */
    @Test
    fun theTopBarDoesNotCountHowLongItHasBeenConnected() {
        assertEquals("已连接", topBar(connected))
        assertEquals("已连接", topBar(connected, now = at + 582_000))
    }

    @Test
    fun theTopBarSaysWhenTheMacWasLastSeen() {
        assertEquals("连不上", topBar(LinkState.Unreachable(2)))
        assertEquals("连不上 · 刚刚还在线", topBar(LinkState.Unreachable(2, lastOnlineAt = at), now = at + 20_000))
        assertEquals("连不上 · 3 分钟前还在线", topBar(LinkState.Unreachable(2, lastOnlineAt = at), now = at + 200_000))
    }

    @Test
    fun theTopBarTellsDisconnectedFromUnreachable() {
        assertEquals("已断开", topBar(LinkState.Disconnected))
        assertEquals("正在连接…", topBar(LinkState.Connecting("a:1", 1, 1)))
        assertEquals("配对已失效,要重新扫码", topBar(LinkState.TokenRejected("a:1")))
        assertTrue(chatStatusLabel(connected, Health.MacTooOld).detail.startsWith("Mac 上的 Vela 太旧"))
    }

    @Test
    fun howLongAgoIsRoundedToMinutesHoursAndDays() {
        assertEquals("刚刚", agoText(-5))
        assertEquals("刚刚", agoText(59_999))
        assertEquals("1 分钟前", agoText(60_000))
        assertEquals("59 分钟前", agoText(3_599_999))
        assertEquals("1 小时前", agoText(3_600_000))
        assertEquals("2 天前", agoText(2 * 24 * 3_600_000L + 5))
    }

    /** 还不知道有没有消息的时候,不说「还没有消息」 */
    @Test
    fun anEmptyListOnlySaysThereAreNoMessagesWhenItKnows() {
        assertTrue(emptyChatText(known = true, state = connected)!!.startsWith("还没有消息"))
        assertNull("还在连就是还在取,出骨架屏", emptyChatText(known = false, state = LinkState.Connecting("a:1", 1, 1)))
        assertNull(emptyChatText(known = false, state = connected))
        assertTrue(emptyChatText(known = false, state = LinkState.Unreachable(1))!!.startsWith("连不上"))
        assertTrue(emptyChatText(known = false, state = LinkState.Disconnected)!!.startsWith("已断开"))
    }

    /** 没送到的话底下写的:走到哪一步、要不要点 */
    @Test
    fun unsentWordsSayWhereTheyAre() {
        val send = PendingSend("1", "你好")
        assertEquals("连上就发", pendingNote(send))
        assertEquals("没等到回音,会自动再发", pendingNote(send.copy(firstSentAt = at)))
        assertEquals("发送中", pendingNote(send.copy(state = SendState.Sending)))
        assertEquals("排了太久没自动发,点一下发出", pendingNote(send.copy(state = SendState.Stale)))
        assertEquals("重新配对过,没自动发,点一下发出", pendingNote(send.copy(state = SendState.Repaired)))
        assertEquals("不确定送到没有,点一下再发一次", pendingNote(send.copy(state = SendState.Unsure)))
        assertEquals("点了再发的只发这一回", "连上就发", pendingNote(send.copy(firstSentAt = at, onlyOnce = true)))
        assertEquals("Mac 没收下:话太长。点一下重发", pendingNote(send.copy(state = SendState.Rejected, reason = "话太长")))
    }
}
