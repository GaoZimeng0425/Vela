package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.FakeConversationMac
import com.gaozimeng.vela.android.net.FakeMeta
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import io.grpc.Server
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.TimeUnit

/**
 * 对话页的动作:发话的占位怎么上、怎么撤,失败的提示,停止,翻页只翻一次,展开与收起。
 * 连接与流用真的(对着进程内的假 Mac),时间参数都调小。
 */
class ChatModelTest {
    private val live = InProcessServerBuilder.generateName()
    private val mac = FakeConversationMac()
    private lateinit var server: Server
    private lateinit var scope: CoroutineScope
    private lateinit var link: GrpcRemoteLink
    private lateinit var model: ChatModel

    /** 起假 Mac、连上、开流,把对话模型接好:之后的每条测试从「能说话」的状态出发 */
    @Before
    fun start() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(
                    com.gaozimeng.vela.android.proto.ConversationEvent
                        .newBuilder()
                        .setSnapshot(
                            com.gaozimeng.vela.android.proto.ConversationSnapshot
                                .newBuilder()
                                .setGeneration(
                                    com.gaozimeng.vela.android.proto.Generation
                                        .newBuilder()
                                        .setConversationId("c1")
                                        .setBootId("boot-1"),
                                ),
                        )
                        .build(),
                )
                mac.held += observer
            }
            server =
                InProcessServerBuilder
                    .forName(live)
                    .addService(mac)
                    .addService(FakeMeta())
                    .build()
                    .start()
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
            link =
                GrpcRemoteLink(
                    scope = scope,
                    dial = { host, _ ->
                        InProcessChannelBuilder.forName(if (host == "live") live else "nothing-at-$host").build()
                    },
                    switchAfterMs = 300,
                    probeEveryMs = 150,
                    retryBackoffMs = 50,
                    maxBackoffMs = 100,
                )
            model = ChatModel(scope, ConversationStream(scope, link, callTimeoutMs = 150))
            link.start(Pairing("good-token", listOf("live:7791"), "测试的 Mac"))
            awaitUntil { model.chat.value.generation.conversationId == "c1" }
        }

    @After
    fun stopEverything() {
        scope.cancel()
        server.shutdownNow()
        server.awaitTermination(5, TimeUnit.SECONDS)
    }

    /** 发话:占位先上,Mac 收下就撤(真行随后从流上来,不按文字去对) */
    @Test
    fun sendingHoldsAPlaceholderUntilTheMacAccepts() =
        runBlocking {
            mac.sendAnswer = FakeConversationMac.SendAnswer.Hold

            model.send("你好")

            assertEquals(listOf("你好"), model.pending.value.map { it.text })
            val requestId = model.pending.value.single().requestId
            assertTrue("每句一个编号", requestId.isNotEmpty())

            // Mac 收下:占位撤掉,编号原样交上去了
            mac.sendAnswer = FakeConversationMac.SendAnswer.Ok
            awaitUntil { model.pending.value.isEmpty() }
            assertEquals(requestId, mac.sendRequests.single().clientRequestId)
        }

    /** 没等到回执:话留在列表里,用同一个编号接着试,Mac 收下就撤 */
    @Test
    fun aSendWithoutAReceiptStaysAndIsTriedAgain() =
        runBlocking {
            mac.sendAnswer = FakeConversationMac.SendAnswer.Unavailable

            model.send("你好")

            awaitUntil { mac.sendRequests.size >= 3 }
            assertEquals(listOf("你好"), model.pending.value.map { it.text })
            mac.sendAnswer = FakeConversationMac.SendAnswer.Ok
            awaitUntil { model.pending.value.isEmpty() }
            assertEquals("都是同一个编号", 1, mac.sendRequests.map { it.clientRequestId }.toSet().size)
        }

    /** 服务端拒了(bad_request):字留着,不自动再发 */
    @Test
    fun aRejectedSendKeepsItsWordsWithoutRetrying() =
        runBlocking {
            mac.sendAnswer = FakeConversationMac.SendAnswer.BadRequest

            model.send("你好")

            awaitUntil { model.pending.value.singleOrNull()?.state == SendState.Rejected }
            assertEquals("你好", model.pending.value.single().text)
            assertTrue("说了原因", model.pending.value.single().reason.isNotEmpty())
            delay(200)
            assertEquals("拒了就不重发", 1, mac.sendRequests.size)
        }

    /** 没连着时说的话:排着,连上就发 */
    @Test
    fun wordsSaidWhileOfflineGoOutOnceConnected() =
        runBlocking {
            link.stop()
            awaitUntil { link.session.value == null }
            model.send("你好")
            delay(200)
            assertEquals(SendState.Queued, model.pending.value.single().state)
            assertEquals(0, mac.sendRequests.size)

            mac.scripts += { observer ->
                observer.onNext(
                    com.gaozimeng.vela.android.proto.ConversationEvent
                        .newBuilder()
                        .setSnapshot(com.gaozimeng.vela.android.proto.ConversationSnapshot.getDefaultInstance())
                        .build(),
                )
                mac.held += observer
            }
            link.start(Pairing("good-token", listOf("live:7791"), "测试的 Mac"))

            awaitUntil { model.pending.value.isEmpty() }
            assertEquals(listOf("你好"), mac.sendRequests.map { it.text })
        }

    /** 空话不发:占位也不上 */
    @Test
    fun anEmptyTextIsNotSent() =
        runBlocking {
            model.send("   ")

            delay(200)
            assertTrue(model.pending.value.isEmpty())
            assertEquals(0, mac.sendRequests.size)
        }

    /** 没停成:给一句提示 */
    @Test
    fun aFailedStopIsReported() =
        runBlocking {
            mac.stopAnswer = FakeConversationMac.StopAnswer.FailAlways

            model.stop()

            awaitUntil { model.notice.value == ChatNotice.StopFailed }
            assertEquals("重试一次为止", 2, mac.stops.get())
        }

    /** 停成:没有提示 */
    @Test
    fun aSuccessfulStopIsQuiet() =
        runBlocking {
            model.stop()

            awaitUntil { mac.stops.get() >= 1 }
            delay(200)
            assertNull(model.notice.value)
        }

    /** 翻页:一次只翻一页;翻页期间再喊不算 */
    @Test
    fun loadingHistoryIgnoresRequestsWhileOneIsInFlight() =
        runBlocking {
            mac.historyAnswer = FakeConversationMac.HistoryAnswer.Hold
            // 快照得带 more,才翻得动;先等新整份落地
            deliverSnapshot(more = true)
            awaitUntil { model.chat.value.more }

            model.loadOlder()
            awaitUntil { mac.historyRequests.size >= 1 }
            model.loadOlder()
            model.loadOlder()
            // 第一次的那页要等截止(150 毫秒)先到、守卫放开,下面的重试才轮得到
            delay(300)
            assertEquals("翻页期间不重复触发", 1, mac.historyRequests.size)

            // 第一页已经超时算它失败:放出来之后再翻一次,这次成
            mac.historyAnswer = FakeConversationMac.HistoryAnswer.Ok
            model.loadOlder()
            awaitUntil { model.chat.value.rows.size >= 2 }
            assertEquals("更早的行插到了最前", listOf(1L, 5L), model.chat.value.rows.map { it.id })
        }

    /** 没有更早的行:翻页就是一声不响 */
    @Test
    fun loadingHistoryWithoutMoreIsQuiet() =
        runBlocking {
            model.loadOlder()
            delay(200)
            assertEquals(0, mac.historyRequests.size)
        }

    /** 点一轮的组头:展开 ↔ 收起;换了场对话,展开的全部收起 */
    @Test
    fun togglingExpandsAndANewConversationCollapsesEverything() =
        runBlocking {
            model.toggle(7)
            assertEquals(setOf(7L), model.expanded.value)
            model.toggle(7)
            assertEquals(emptySet<Long>(), model.expanded.value)

            // 换一场对话:流以 conversation_switched 收尾,重开拿新代
            model.toggle(7)
            mac.scripts += { observer ->
                observer.onNext(
                    com.gaozimeng.vela.android.proto.ConversationEvent
                        .newBuilder()
                        .setSnapshot(
                            com.gaozimeng.vela.android.proto.ConversationSnapshot
                                .newBuilder()
                                .setGeneration(
                                    com.gaozimeng.vela.android.proto.Generation
                                        .newBuilder()
                                        .setConversationId("c2")
                                        .setBootId("boot-1"),
                                ),
                        )
                        .build(),
                )
                mac.held += observer
            }
            mac.openMode = FakeConversationMac.OpenMode.Scripted
            currentStreamEndsWithSwitch()

            awaitUntil { model.chat.value.generation.conversationId == "c2" }
            assertEquals("新的一场展开全收", emptySet<Long>(), model.expanded.value)
        }

    /** 点了提示那行就收掉 */
    @Test
    fun tappingTheNoticeDismissesIt() =
        runBlocking {
            mac.stopAnswer = FakeConversationMac.StopAnswer.FailAlways
            model.stop()
            awaitUntil { model.notice.value != null }

            model.dismissNotice()

            assertNull(model.notice.value)
        }

    /** 命令的一句告知(如 /compact 做成了 Mac 回的那句):从现成的末尾提示行走 */
    @Test
    fun anAnnouncedLineShowsAsTheNotice() =
        runBlocking {
            model.announce("已压缩对话上下文")

            assertEquals(ChatNotice.Text("已压缩对话上下文"), model.notice.value)
        }

    /** 让现在这条流以 conversation_switched 收尾(重开走立即重开) */
    private fun currentStreamEndsWithSwitch() {
        mac.openMode = FakeConversationMac.OpenMode.Scripted
        // 现在挂着的流:发一条 UNAVAILABLE(conversation_switched)
        mac.held.forEach { observer ->
            observer.onError(
                io.grpc.Status.UNAVAILABLE.withDescription("conversation_switched: 换了一场对话").asRuntimeException(),
            )
        }
        mac.held.clear()
    }

    /** 重开之后发一份新的整份:带一行当翻页的起点 */
    private fun deliverSnapshot(more: Boolean) {
        mac.scripts += { observer ->
            observer.onNext(
                com.gaozimeng.vela.android.proto.ConversationEvent
                    .newBuilder()
                    .setSnapshot(
                        com.gaozimeng.vela.android.proto.ConversationSnapshot
                            .newBuilder()
                            .setGeneration(
                                com.gaozimeng.vela.android.proto.Generation
                                    .newBuilder()
                                    .setConversationId("c1")
                                    .setBootId("boot-1"),
                            )
                            .setMore(more)
                            .addRows(com.gaozimeng.vela.android.net.userRow(5, "最新")),
                    )
                    .build(),
            )
            mac.held += observer
        }
        currentStreamEndsWithSwitch()
    }

    private suspend fun awaitUntil(timeoutMs: Long = 5_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }
}
