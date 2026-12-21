package com.gaozimeng.vela.android.ui

import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.ui.components.Tone
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** 连接状态翻给人听的那句话,与时间的写法 */
class LinkLabelTest {
    private val version = VersionInfo("0.9.0", "42", "vela.remote.v1", 1)
    private val since = 1_000_000L

    @Test
    fun everyStateHasItsTitleAndTone() {
        assertEquals(Tone.Idle, linkLabel(LinkState.Unpaired).tone)
        assertEquals("连接中", linkLabel(LinkState.Connecting("a:1", 1, 1)).title)
        assertEquals(Tone.Busy, linkLabel(LinkState.Connecting("a:1", 1, 1)).tone)
        assertEquals("连着", linkLabel(LinkState.Connected("a:1", version, since, since), now = since).title)
        assertEquals(Tone.Ok, linkLabel(LinkState.Connected("a:1", version, since, since), now = since).tone)
        assertEquals(Tone.Failed, linkLabel(LinkState.TokenRejected("a:1")).tone)
        assertEquals(Tone.Failed, linkLabel(LinkState.Refused("a:1", "原因")).tone)
        assertEquals(Tone.Failed, linkLabel(LinkState.Unreachable(2)).tone)
    }

    @Test
    fun connectingSaysWhichAddressAndHowManyThereAre() {
        assertEquals("正在连 a:1", linkLabel(LinkState.Connecting("a:1", 1, 1)).detail)
        assertEquals("正在连 b:1(第 2 个地址,共 3 个)", linkLabel(LinkState.Connecting("b:1", 2, 3)).detail)
    }

    @Test
    fun aRefusedSourceShowsTheReasonTheMacGave() {
        assertEquals("原因", linkLabel(LinkState.Refused("a:1", "原因")).detail)
    }

    @Test
    fun unreachableCountsTheAddressesOnlyWhenThereAreSeveral() {
        assertEquals("这个地址没连上。Mac 醒着、和手机在同一个网络里时会自动连上", linkLabel(LinkState.Unreachable(1)).detail)
        assertTrue(linkLabel(LinkState.Unreachable(3)).detail.startsWith("3 个地址都试过了"))
    }

    @Test
    fun durationsFollowTheVoiceRules() {
        assertEquals("0 秒", durationText(999))
        assertEquals("59 秒", durationText(59_999))
        assertEquals("1 分 0 秒", durationText(60_000))
        assertEquals("2 分 5 秒", durationText(125_000))
        assertEquals("1 时 0 分", durationText(3_600_000))
        assertEquals("2 时 3 分", durationText(2 * 3_600_000 + 3 * 60_000 + 30_000))
        assertEquals("0 秒", durationText(-5))
    }

    @Test
    fun connectedSaysHowLongItHasBeenConnected() {
        val label = linkLabel(LinkState.Connected("a:1", version, since, since), now = since + 125_000)

        assertEquals("已连接 2 分 5 秒", label.detail)
    }
}
