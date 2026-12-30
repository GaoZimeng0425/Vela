package com.gaozimeng.vela.android

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.PairingStore
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.RemoteSession
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 页面怎么翻(对话页是主页,「连接设备」页从顶栏进)、扫到的码怎么处置、前后台怎么开关连接。存储与连接都换成记下每次调用的替身 */
@OptIn(ExperimentalCoroutinesApi::class)
class AppViewModelTest {
    private class FakeStore(initial: Pairing?) : PairingStore {
        val saved = mutableListOf<Pairing>()
        val current = MutableStateFlow(initial)
        var cleared = 0

        /** 盘写不进去 */
        var failWrites = false

        override val pairing: Flow<Pairing?> = current

        override suspend fun save(pairing: Pairing): Boolean {
            if (failWrites) return false
            saved += pairing
            current.value = pairing
            return true
        }

        override suspend fun clear(): Boolean {
            if (failWrites) return false
            cleared += 1
            current.value = null
            return true
        }

        override suspend fun setPaused(paused: Boolean): Boolean {
            if (failWrites) return false
            current.value = current.value?.copy(paused = paused)
            return true
        }

        override suspend fun rememberHost(address: String) = Unit
    }

    private class FakeLink : RemoteLink {
        val started = mutableListOf<Pairing>()
        var stopped = 0

        override val state = MutableStateFlow<LinkState>(LinkState.Unpaired)
        override val session = MutableStateFlow<RemoteSession?>(null)

        override fun start(pairing: Pairing) {
            started += pairing
        }

        override fun stop() {
            stopped += 1
        }
    }

    private val token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    /** 与 Mac 端 PairPayloadTests.swift 同一份字面量 */
    private val golden =
        """{"host":"100.119.43.15","name":"测试的 Mac","port":7791,"token":"$token","v":1}"""

    private val pairing = Pairing(token, listOf("100.119.43.15:7791"), "测试的 Mac")

    @After
    fun resetTheMainDispatcher() {
        Dispatchers.resetMain()
    }

    /** 视图模型的工作跑在主线程调度器上:换成测试调度器,协程当场执行,时间由测试推进 */
    private fun kotlinx.coroutines.test.TestScope.useTestMain() {
        Dispatchers.setMain(UnconfinedTestDispatcher(testScheduler))
    }

    @Test
    fun withoutAPairingItOpensOnTheStartPage() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(null), FakeLink())

            assertEquals(Page.Start, model.page.value)
            assertNull(model.notice.value)
        }

    @Test
    fun aSavedPairingOpensOnTheChatPage() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())

            assertEquals(Page.Chat(pairing), model.page.value)
            assertEquals(pairing, model.pairing.value)
        }

    @Test
    fun theScannerOpensAndClosesOverWhateverPageIsUnderneath() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())

            model.openScanner()
            assertEquals(Page.Scan, model.page.value)

            model.closeScanner()
            assertEquals(Page.Chat(pairing), model.page.value)
        }

    @Test
    fun aPairCodeIsSavedAndConnectedAndLeavesTheScanner() =
        runTest {
            useTestMain()
            val store = FakeStore(null)
            val link = FakeLink()
            val model = AppViewModel(store, link)
            model.onForeground()
            model.openScanner()

            model.onPairCode(golden)

            assertEquals(listOf(pairing), store.saved)
            assertEquals(listOf(pairing), link.started)
            assertEquals(Page.Chat(pairing), model.page.value)
            assertNull(model.notice.value)
        }

    /** 「连接设备」页:从对话页顶栏进,返回回对话页 */
    @Test
    fun theStatusPageOpensFromTheChatTopBarAndClosesBack() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())

            model.openStatus()
            assertEquals(Page.Status(pairing), model.page.value)

            model.closeStatus()
            assertEquals(Page.Chat(pairing), model.page.value)
        }

    @Test
    fun anotherCodeIsReportedForAWhileAndTheScannerStays() =
        runTest {
            useTestMain()
            val store = FakeStore(null)
            val model = AppViewModel(store, FakeLink())
            model.openScanner()

            model.onPairCode("https://example.com/a/poster")

            assertEquals(ScanNotice.NotPairCode, model.notice.value)
            assertEquals(Page.Scan, model.page.value)

            // 相机连着几帧读到的是同一个码:一句话只说一次
            model.onPairCode("https://example.com/a/poster")
            advanceTimeBy(2_999)
            assertEquals(ScanNotice.NotPairCode, model.notice.value)

            advanceTimeBy(1)
            advanceUntilIdle()
            assertNull(model.notice.value)
            assertEquals(emptyList<Pairing>(), store.saved)
        }

    @Test
    fun aPairCodeFromANewerVersionAsksForAnUpgradeAndStays() =
        runTest {
            useTestMain()
            val store = FakeStore(null)
            val model = AppViewModel(store, FakeLink())
            model.openScanner()

            model.onPairCode("""{"v":2,"host":"192.168.1.5","port":7791,"token":"ab"}""")

            assertEquals(ScanNotice.NewerVersion, model.notice.value)
            advanceTimeBy(60_000)
            advanceUntilIdle()
            assertEquals(ScanNotice.NewerVersion, model.notice.value)
            assertEquals(Page.Scan, model.page.value)
            assertEquals(emptyList<Pairing>(), store.saved)
        }

    @Test
    fun comingToTheForegroundConnectsAndGoingToTheBackgroundStops() =
        runTest {
            useTestMain()
            val link = FakeLink()
            val model = AppViewModel(FakeStore(pairing), link)

            model.onForeground()
            assertEquals(listOf(pairing), link.started)

            model.onBackground()
            assertEquals(1, link.stopped)

            model.retry()
            assertEquals(2, link.started.size)
        }

    /** 冷启动:「回到前台」先到,配对晚一步才从盘上读出来。这一次也要连上 */
    @Test
    fun aPairingThatLoadsAfterTheAppIsAlreadyInFrontStillConnects() =
        runTest {
            useTestMain()
            val store = FakeStore(null)
            val link = FakeLink()
            val model = AppViewModel(store, link)

            model.onForeground()
            assertEquals(emptyList<Pairing>(), link.started)

            store.current.value = pairing

            assertEquals(listOf(pairing), link.started)
            assertEquals(Page.Chat(pairing), model.page.value)
        }

    /** 连上之后地址的先后变了(记住连上的那个地址):不算换配对,不重连 */
    @Test
    fun aReorderedAddressListDoesNotReconnect() =
        runTest {
            useTestMain()
            val twoAddresses = pairing.copy(hosts = listOf("100.119.43.15:7791", "192.168.1.5:7791"))
            val store = FakeStore(twoAddresses)
            val link = FakeLink()
            val model = AppViewModel(store, link)
            model.onForeground()
            assertEquals(1, link.started.size)

            store.current.value = twoAddresses.copy(hosts = twoAddresses.hosts.reversed())

            assertEquals(1, link.started.size)
        }

    /** 换了另一份配对(重新扫了别的 Mac):按新的连 */
    @Test
    fun aDifferentPairingReconnectsWithIt() =
        runTest {
            useTestMain()
            val store = FakeStore(pairing)
            val link = FakeLink()
            val model = AppViewModel(store, link)
            model.onForeground()
            assertEquals(1, link.started.size)

            val other =
                Pairing(
                    "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
                    listOf("10.0.0.2:7791"),
                    "别的 Mac",
                )
            store.current.value = other

            assertEquals(listOf(pairing, other), link.started)
        }

    /** 配对读出来的时候人已经在后台:不连,等回前台 */
    @Test
    fun aPairingThatLoadsWhileInTheBackgroundWaitsForTheForeground() =
        runTest {
            useTestMain()
            val store = FakeStore(null)
            val link = FakeLink()
            val model = AppViewModel(store, link)

            store.current.value = pairing

            assertEquals(emptyList<Pairing>(), link.started)

            model.onForeground()
            assertEquals(listOf(pairing), link.started)
        }

    /** 解除配对之后再扫同一台 Mac 的码(令牌、地址都没变):也要连上 */
    @Test
    fun scanningTheSameMacAgainAfterUnpairingConnects() =
        runTest {
            useTestMain()
            val store = FakeStore(pairing)
            val link = FakeLink()
            val model = AppViewModel(store, link)
            model.onForeground()
            assertEquals(1, link.started.size)

            model.unpair()
            advanceUntilIdle()
            assertEquals(1, link.stopped)
            assertEquals(Page.Start, model.page.value)

            model.openScanner()
            model.onPairCode(golden)
            advanceUntilIdle()

            assertEquals(listOf(pairing, pairing), link.started)
            assertEquals(Page.Chat(pairing), model.page.value)
        }

    /** 配对没存进手机的存储(空间满了之类):说一声,留在扫码页,不崩也不去连 */
    @Test
    fun aPairingThatCannotBeSavedIsReportedAndTheScannerStays() =
        runTest {
            useTestMain()
            val store =
                FakeStore(null).apply { failWrites = true }
            val link = FakeLink()
            val model = AppViewModel(store, link)
            model.onForeground()
            model.openScanner()

            model.onPairCode(golden)
            advanceUntilIdle()

            assertEquals(ScanNotice.NotSaved, model.notice.value)
            assertEquals(Page.Scan, model.page.value)
            assertEquals(emptyList<Pairing>(), link.started)
        }

    /** 解除配对没删掉(存储写不进去):配对还在,就照旧连上,别停在一次也不会发的「连接中」 */
    @Test
    fun whenUnpairingCannotBeWrittenDownTheLinkComesBack() =
        runTest {
            useTestMain()
            val store =
                FakeStore(pairing).apply { failWrites = true }
            val link = FakeLink()
            val model = AppViewModel(store, link)
            model.onForeground()
            assertEquals(1, link.started.size)

            model.unpair()
            advanceUntilIdle()

            assertEquals(1, link.stopped)
            assertEquals(listOf(pairing, pairing), link.started)
            assertEquals(Page.Chat(pairing), model.page.value)
        }

    @Test
    fun unpairingStopsTheLinkClearsTheStoreAndGoesBackToTheStart() =
        runTest {
            useTestMain()
            val store = FakeStore(pairing)
            val link = FakeLink()
            val model = AppViewModel(store, link)

            model.unpair()
            advanceUntilIdle()

            assertEquals(1, link.stopped)
            assertEquals(1, store.cleared)
            assertEquals(Page.Start, model.page.value)
        }

    @Test
    fun aStoreThatCannotBeReadCountsAsNotPaired() =
        runTest {
            useTestMain()
            val broken =
                object : PairingStore {
                    override val pairing: Flow<Pairing?> = kotlinx.coroutines.flow.flow { throw java.io.IOException("读不出来") }

                    override suspend fun save(pairing: Pairing): Boolean = true

                    override suspend fun clear(): Boolean = true

                    override suspend fun setPaused(paused: Boolean): Boolean = true

                    override suspend fun rememberHost(address: String) = Unit
                }

            val model = AppViewModel(broken, FakeLink())

            assertEquals(Page.Start, model.page.value)
        }

    /** 断开:停掉连接、说「已断开」,回到前台、点重试都不会自己连回去;点「连上」才连 */
    @Test
    fun disconnectingStaysDisconnectedUntilConnectIsTapped() =
        runTest {
            useTestMain()
            val store = FakeStore(pairing)
            val link = FakeLink()
            val model = AppViewModel(store, link)
            model.onForeground()

            model.disconnect()
            assertEquals(1, link.stopped)
            assertEquals(LinkState.Disconnected, model.linkState.value)

            model.onBackground()
            model.onForeground()
            model.retry()
            assertEquals("没有再连", 1, link.started.size)

            model.connect()
            assertEquals(2, link.started.size)
            assertEquals(link.state.value, model.linkState.value)
        }

    /** 断开着关掉应用,再打开还断着 */
    @Test
    fun aPausedPairingOpensDisconnected() =
        runTest {
            useTestMain()
            val link = FakeLink()
            val model = AppViewModel(FakeStore(pairing.copy(paused = true)), link)

            model.onForeground()

            assertEquals(emptyList<Pairing>(), link.started)
            assertEquals(LinkState.Disconnected, model.linkState.value)
        }

    /** 断开没存进盘:照旧连着,不假装断了 */
    @Test
    fun aDisconnectThatCannotBeSavedLeavesTheLinkAlone() =
        runTest {
            useTestMain()
            val link = FakeLink()
            val model = AppViewModel(FakeStore(pairing).apply { failWrites = true }, link)
            model.onForeground()

            model.disconnect()

            assertEquals(0, link.stopped)
            assertEquals(LinkState.Unpaired, model.linkState.value)
        }

    /** 从「连接设备」页扫码换一台:换成了回到对话页 */
    @Test
    fun scanningAnotherMacFromTheDevicePageLandsOnTheChat() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing.copy(token = "another")), FakeLink())
            model.openStatus()
            model.openScanner()

            model.onPairCode(golden)

            assertEquals(Page.Chat(pairing), model.page.value)
        }

    /** 点开放行通知:不管停在哪一页,都回到对话页亮那张卡 */
    @Test
    fun aTappedApprovalComesBackToTheChatFromEveryPage() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())
            val places =
                mapOf<String, () -> Unit>(
                    "看板" to { model.openBoard() },
                    "任务页" to {
                        model.openBoard()
                        model.openTask("t-1")
                    },
                    "连接设备页" to { model.openStatus() },
                    "扫码页" to { model.openScanner() },
                )

            for ((place, open) in places) {
                open()
                model.onApprovalTapped("req-1")

                assertEquals(place, Page.Chat(pairing), model.page.value)
                assertEquals(place, "req-1", model.highlight.value)
            }
        }

    /** 点开了放行通知:那张卡亮出来,亮几秒没人理就收 */
    @Test
    fun aTappedApprovalIsHighlightedForAWhileThenForgotten() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())

            model.onApprovalTapped("req-1")
            assertEquals("req-1", model.highlight.value)

            // 没到点还在
            advanceTimeBy(6_000 - 1)
            assertEquals("req-1", model.highlight.value)

            // 到点收掉
            advanceTimeBy(1)
            advanceUntilIdle()
            assertNull(model.highlight.value)
        }

    /** 又点了一张通知:亮新的那张 */
    @Test
    fun anotherTappedApprovalReplacesTheHighlight() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())

            model.onApprovalTapped("req-1")
            advanceTimeBy(6_000 - 1)
            model.onApprovalTapped("req-2")

            assertEquals("req-2", model.highlight.value)

            // 新的那张按它自己的时刻收
            advanceTimeBy(1)
            advanceUntilIdle()
            assertNull(model.highlight.value)
        }

    /** 点开了「做完了」的推送通知(ADR-0061):不管停在哪页都回对话页,记下要滚到的那一轮;过一会儿就清 */
    @Test
    fun aTappedPushReturnsToChatAndLocatesTheTurnForAWhile() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())

            model.openBoard()
            model.onPushTapped(42)
            assertEquals(Page.Chat(pairing), model.page.value)
            assertEquals(42L, model.locate.value)

            // 15 秒内还在(刚打开时要先连上、等列表画出来)
            advanceTimeBy(15_000 - 1)
            assertEquals(42L, model.locate.value)

            advanceTimeBy(1)
            advanceUntilIdle()
            assertNull(model.locate.value)
        }

    /** 任务看板:从对话页顶栏进,返回回对话页 */
    @Test
    fun theBoardOpensFromTheChatTopBarAndClosesBack() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())

            model.openBoard()
            assertEquals(Page.Board(pairing), model.page.value)

            model.closeBoard()
            assertEquals(Page.Chat(pairing), model.page.value)
        }

    /** 看板里点开一张卡:进卡详情;返回回看板,再返回回对话页 */
    @Test
    fun aTaskDetailOpensOverTheBoardAndStepsBackThroughIt() =
        runTest {
            useTestMain()
            val model = AppViewModel(FakeStore(pairing), FakeLink())

            model.openBoard()
            model.openTask("t-1")
            assertEquals(Page.TaskDetail(pairing, "t-1"), model.page.value)

            model.closeTask()
            assertEquals(Page.Board(pairing), model.page.value)

            model.closeBoard()
            assertEquals(Page.Chat(pairing), model.page.value)
        }

    /** 解除配对:看板与详情都收掉,页面回到开始 */
    @Test
    fun unpairingClosesTheBoardAndTheTaskDetail() =
        runTest {
            useTestMain()
            val store = FakeStore(pairing)
            val model = AppViewModel(store, FakeLink())

            model.openBoard()
            model.openTask("t-1")
            model.unpair()
            advanceUntilIdle()

            assertEquals(Page.Start, model.page.value)

            // 重扫连上后直接回对话页,不再落在看板上
            model.openScanner()
            model.onPairCode(golden)
            advanceUntilIdle()
            assertEquals(Page.Chat(pairing), model.page.value)
        }
}
