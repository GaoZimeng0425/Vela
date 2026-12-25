package com.gaozimeng.vela.android.net

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/** 给人看的连接状态:一闪而过的断线不提,连不上时知道断了多久 */
@OptIn(ExperimentalCoroutinesApi::class)
class SteadyLinkTest {
    private val connected = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0)
    private val raw = MutableStateFlow<LinkState>(LinkState.Connecting("a:1", 1, 1))
    private val shown = mutableListOf<LinkState>()

    private fun TestScope.watch() {
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { raw.steady { currentTime }.collect { shown += it } }
    }

    @Test
    fun aDropThatRecoversWithinFiveSecondsIsNotShown() =
        runTest {
            watch()
            raw.value = connected
            advanceTimeBy(60_000)

            raw.value = LinkState.Connecting("a:1", 1, 1)
            advanceTimeBy(2_000)
            raw.value = LinkState.Unreachable(1)
            advanceTimeBy(2_000)
            raw.value = connected
            advanceTimeBy(60_000)

            assertEquals(setOf(connected), shown.drop(1).toSet())
        }

    @Test
    fun aLongerDropSaysWhenTheMacWasLastSeen() =
        runTest {
            watch()
            raw.value = connected
            advanceTimeBy(60_000)

            raw.value = LinkState.Connecting("a:1", 1, 1)
            advanceTimeBy(3_000)
            raw.value = LinkState.Unreachable(1)
            advanceTimeBy(1_999)
            assertEquals("五秒从断的那一刻算", connected, shown.last())

            advanceTimeBy(2)
            assertEquals(LinkState.Unreachable(1, lastOnlineAt = 60_000, asOf = 65_000), shown.last())

            advanceTimeBy(30_000)
            assertEquals("隔一阵更新一次", 95_000L, (shown.last() as LinkState.Unreachable).asOf)
        }

    /** 一打开就没连上过:没有「几分钟前还在线」,也不拖那五秒 */
    @Test
    fun neverConnectedIsShownAtOnce() =
        runTest {
            watch()

            raw.value = LinkState.Unreachable(2)

            assertEquals(LinkState.Unreachable(2), shown.last())
        }

    /** Mac 明说的拒绝要人处理,立刻说 */
    @Test
    fun aRejectionIsShownAtOnce() =
        runTest {
            watch()
            raw.value = connected

            raw.value = LinkState.TokenRejected("a:1")

            assertEquals(LinkState.TokenRejected("a:1"), shown.last())
        }

    /** 被拒过、断开过之后再连:先前连着的那一段不作数,不能又摆回「已连接」,也不说「几分钟前还在线」 */
    @Test
    fun whatCameBeforeARejectionIsForgotten() =
        runTest {
            watch()
            listOf(LinkState.TokenRejected("a:1"), LinkState.Refused("a:1", "来源不对"), LinkState.Disconnected).forEach { turnedAway ->
                raw.value = connected
                raw.value = turnedAway

                raw.value = LinkState.Connecting("a:1", 1, 1)
                assertEquals("$turnedAway 之后", LinkState.Connecting("a:1", 1, 1), shown.last())

                raw.value = LinkState.Unreachable(1)
                advanceTimeBy(10_000)
                assertEquals("$turnedAway 之后", LinkState.Unreachable(1), shown.last())
            }
        }
}
