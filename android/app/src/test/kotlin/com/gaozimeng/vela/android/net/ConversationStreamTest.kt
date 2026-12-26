package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.proto.AssistantReply
import com.gaozimeng.vela.android.proto.ConversationEvent
import com.gaozimeng.vela.android.proto.ConversationSnapshot
import com.gaozimeng.vela.android.proto.DraftDelta
import com.gaozimeng.vela.android.proto.Generation
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowAdded
import io.grpc.Server
import io.grpc.Status
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import io.grpc.stub.StreamObserver
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.TimeUnit

/**
 * 对话流的走向,对着进程内的假 Mac 钉住:共用连接上的一条服务端流,断了按原因重开;
 * 翻页、发话、停止三个一元调用同一条连接。时间参数都调小(首条闸门 300 毫秒、退避 50 毫秒起),
 * 其余逻辑与真机上一样。带时序的测试连跑三遍都过才算数。
 */
class ConversationStreamTest {
    private val live = InProcessServerBuilder.generateName()

    private val mac = FakeConversationMac()
    private lateinit var server: Server
    private lateinit var scope: CoroutineScope
    private lateinit var link: GrpcRemoteLink

    @Before
    fun startTheMac() {
        server =
            InProcessServerBuilder
                .forName(live)
                .addService(mac)
                .addService(FakeMeta())
                .build()
                .start()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    }

    @After
    fun stopEverything() {
        scope.cancel()
        server.shutdownNow()
        server.awaitTermination(5, TimeUnit.SECONDS)
    }

    /** 连接换小时间参数;主机名 `live` 连到假 Mac */
    private fun startLink() {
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
        link.start(Pairing("good-token", listOf("live:7791"), "测试的 Mac"))
    }

    /** 流换小时间参数:首条闸门 300 毫秒、退避 50 毫秒起、一元调用截止 300 毫秒 */
    private fun stream(
        firstEventTimeoutMs: Long = 300,
        reopenBackoffMs: Long = 50,
        maxReopenBackoffMs: Long = 100,
        callTimeoutMs: Long = 300,
    ) = ConversationStream(
        scope = scope,
        link = link,
        firstEventTimeoutMs = firstEventTimeoutMs,
        reopenBackoffMs = reopenBackoffMs,
        maxReopenBackoffMs = maxReopenBackoffMs,
        callTimeoutMs = callTimeoutMs,
    )

    /** 连上并等到会话(对话流跟着会话走) */
    private suspend fun awaitSession(): RemoteSession =
        withTimeout(5_000) { link.session.filterNotNull().first() }

    private fun snapshotEvent(
        conversationId: String = "c1",
        vararg rows: Row,
        more: Boolean = false,
    ): ConversationEvent {
        val builder =
            ConversationSnapshot
                .newBuilder()
                .setGeneration(Generation.newBuilder().setConversationId(conversationId).setBootId("boot-1"))
                .setPermissionMode(com.gaozimeng.vela.android.proto.PermissionMode.PERMISSION_MODE_STANDARD)
                .setMore(more)
        rows.forEach { builder.addRows(it) }
        return ConversationEvent.newBuilder().setSnapshot(builder).build()
    }

    private fun replyRow(id: Long, markdown: String): Row =
        Row.newBuilder().setId(id).setAssistant(AssistantReply.newBuilder().setMarkdown(markdown)).build()

    private fun addedEvent(row: Row, afterId: Long? = null): ConversationEvent {
        val builder = RowAdded.newBuilder().setRow(row)
        afterId?.let { builder.setAfterId(it) }
        return ConversationEvent.newBuilder().setAdded(builder).build()
    }

    /** 换了一场对话:流以 UNAVAILABLE(conversation_switched)收尾,不以 OK 收尾 */
    private fun switchConversation(observer: StreamObserver<ConversationEvent>) {
        observer.onError(Status.UNAVAILABLE.withDescription("conversation_switched: 换了一场对话").asRuntimeException())
    }

    /** 客户端断开或服务端停机:UNAVAILABLE(stream_cancelled) */
    private fun cancelStream(observer: StreamObserver<ConversationEvent>) {
        observer.onError(Status.UNAVAILABLE.withDescription("stream_cancelled: 流断了").asRuntimeException())
    }

    /** 首条整份,之后的增量按产出先后到达、逐条收进状态 */
    @Test
    fun snapshotThenIncrementsArriveInOrder() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "你好")))
                observer.onNext(addedEvent(replyRow(2, "回你"), afterId = 1))
                // 落定前:先整段重设起一段草稿,再接字
                observer.onNext(
                    ConversationEvent
                        .newBuilder()
                        .setDraftReset(
                            com.gaozimeng.vela.android.proto.DraftReset
                                .newBuilder()
                                .setDraft(com.gaozimeng.vela.android.proto.Draft.newBuilder().setId(-1).setText("正在")),
                        )
                        .build(),
                )
                observer.onNext(
                    ConversationEvent
                        .newBuilder()
                        .setDraftDelta(DraftDelta.newBuilder().setId(-1).setText("写"))
                        .build(),
                )
                observer.onNext(ConversationEvent.newBuilder().setRunning(true).build())
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()

            awaitUntil { stream.chat.value.rows.size == 2 && stream.chat.value.running }

            assertEquals("c1", stream.chat.value.generation.conversationId)
            assertEquals(listOf(1L, 2L), stream.chat.value.rows.map { it.id })
            assertEquals("正在写", stream.chat.value.draft?.text)
            assertEquals(ConversationStream.Health.Live, stream.health.value)
        }

    /** 换了一场对话:立即重开(不退避),重新拿首条整份 */
    @Test
    fun aSwitchedConversationRestartsTheStreamAtOnce() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "旧的一场")))
                switchConversation(observer)
            }
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c2", userRow(9, "新的一场")))
                mac.held += observer
            }
            startLink()
            // 退避给 60 秒:立即重开的话第二次流马上到,走了退避这条测试就等不到
            val stream = stream(reopenBackoffMs = 60_000, maxReopenBackoffMs = 60_000)
            awaitSession()

            awaitUntil { stream.chat.value.generation.conversationId == "c2" }

            assertEquals(2, mac.opens.get())
            assertEquals(listOf(9L), stream.chat.value.rows.map { it.id })
        }

    /** 客户端断开或服务端停机:退避之后重开,重新拿首条整份 */
    @Test
    fun aDroppedStreamReopensAfterBackingOff() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一段")))
                cancelStream(observer)
            }
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一段"), userRow(2, "两段")))
                mac.held += observer
            }
            startLink()
            val stream = stream(reopenBackoffMs = 50, maxReopenBackoffMs = 100)
            awaitSession()

            awaitUntil { stream.chat.value.rows.size == 2 }

            assertTrue("重开要走退避,不是立刻", mac.opens.get() >= 2)
        }

    /** 退避在等的时候不开第二条流 */
    @Test
    fun aDroppedStreamWaitsTheBackoffBeforeReopening() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一段")))
                cancelStream(observer)
            }
            startLink()
            // 退避 10 秒、封顶 20 秒:测试窗口里不该有第二条流
            val stream = stream(reopenBackoffMs = 10_000, maxReopenBackoffMs = 20_000)
            awaitSession()
            awaitUntil { stream.chat.value.rows.isNotEmpty() }

            delay(800)

            assertEquals("退避之中不开流", 1, mac.opens.get())
        }

    /** 15 秒(测试里 300 毫秒)没等到首条:取消这条流,按 UNAVAILABLE 退避重开 */
    @Test
    fun aStreamWithoutAFirstEventTimesOutAndRetries() =
        runBlocking {
            mac.scripts += { observer -> mac.held += observer }
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "这次到了")))
                mac.held += observer
            }
            startLink()
            val stream = stream(firstEventTimeoutMs = 300)
            awaitSession()

            awaitUntil { stream.chat.value.rows.size == 1 }

            assertTrue("闸门超时之后重开过", mac.opens.get() >= 2)
            assertEquals(ConversationStream.Health.Live, stream.health.value)
        }

    /** 会话没了(退到后台、换地址):流收尾,不重开 */
    @Test
    fun losingTheSessionEndsTheStreamWithoutReopening() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一段")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.chat.value.rows.size == 1 }

            link.stop()

            // 收尾链路是异步的(通道停掉、会话撤下、观察者醒过来);全量重编加 Robolectric 同 JVM 抢线程时,
            // 调度可能饿上十几秒,给到 30 秒
            assertEquals(
                ConversationStream.Health.Offline,
                stream.awaitHealth(timeoutMs = 30_000) { it == ConversationStream.Health.Offline },
            )
            val opensAtLoss = mac.opens.get()
            delay(400)
            assertEquals("会话没了不再开流", opensAtLoss, mac.opens.get())
        }

    /** ConversationService 整个没注册(Mac 太旧):不重开,报给界面 */
    @Test
    fun anOldMacStopsTheStreamWithoutReopening() =
        runBlocking {
            mac.openMode = FakeConversationMac.OpenMode.Unimplemented
            startLink()
            val stream = stream(reopenBackoffMs = 50)

            assertEquals(
                ConversationStream.Health.MacTooOld,
                stream.awaitHealth { it == ConversationStream.Health.MacTooOld },
            )

            val opensAtOld = mac.opens.get()
            delay(400)
            assertEquals("Mac 太旧不再重开", opensAtOld, mac.opens.get())
        }

    /** 翻页的游标认不得:重开对话流,翻页这一次不算 */
    @Test
    fun anExpiredHistoryCursorReopensTheStream() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(5, "最新"), more = true))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.chat.value.rows.size == 1 }
            mac.historyAnswer = FakeConversationMac.HistoryAnswer.CursorExpired

            val loaded = stream.loadOlder()

            assertEquals(false, loaded)
            awaitUntil { mac.opens.get() >= 2 }
            assertEquals("翻页的请求带代与最上面一行的行号", 5L, mac.historyRequests.single().beforeId)
            assertEquals("c1", mac.historyRequests.single().generation.conversationId)
        }

    /** 翻页成功:更早的行插到最前,more 更新 */
    @Test
    fun aHistoryPagePrependsOlderRows() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(5, "最新"), more = true))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.chat.value.rows.size == 1 }

            val loaded = stream.loadOlder()

            assertEquals(true, loaded)
            assertEquals(listOf(1L, 5L), stream.chat.value.rows.map { it.id })
            assertEquals(false, stream.chat.value.more)
        }

    /** 发话超时:用同一个 client_request_id 重发一次 */
    @Test
    fun aTimedOutSendRetriesWithTheSameRequestId() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一场")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.chat.value.rows.size == 1 }
            mac.sendAnswer = FakeConversationMac.SendAnswer.Hold
            var outcome: ConversationStream.SendOutcome? = null
            val job =
                scope.launch {
                    outcome = stream.send("你好", "req-1")
                }

            // 第一次的请求已经到、在等截止:让它第二次成
            awaitUntil { mac.sendRequests.size >= 1 }
            mac.sendAnswer = FakeConversationMac.SendAnswer.Ok

            withTimeout(5_000) { job.join() }
            assertEquals(ConversationStream.SendOutcome.Delivered, outcome)
            assertEquals(2, mac.sendRequests.size)
            assertEquals("两次同一个编号", mac.sendRequests[0].clientRequestId, mac.sendRequests[1].clientRequestId)
        }

    /** 拒(`bad_request`)不重发:如实报回去 */
    @Test
    fun aRejectedSendIsNotRetried() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一场")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.sendAnswer = FakeConversationMac.SendAnswer.BadRequest

            val outcome = stream.send("", "req-1")

            assertTrue(outcome is ConversationStream.SendOutcome.Rejected)
            assertEquals("拒了就不重发", 1, mac.sendRequests.size)
        }

    /** 附件编号用不了:点出是哪几个,不在流里重发 */
    @Test
    fun unusableAttachmentsAreNamed() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一场")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.sendAnswer = FakeConversationMac.SendAnswer.AttachmentGone

            val outcome = stream.send("", "req-1", attachmentIds = listOf("att-1", "att-2"))

            assertEquals(ConversationStream.SendOutcome.AttachmentsGone(setOf("att-2")), outcome)
            // 机器忙时第一回可能超时再发一回,带的编号还得是这两个
            assertEquals(setOf(listOf("att-1", "att-2")), mac.sendRequests.map { it.attachmentIdsList.toList() }.toSet())
        }

    /** 一直收不下(超时重发一次也不成):报失败 */
    @Test
    fun aSendThatKeepsFailingIsReported() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一场")))
                mac.held += observer
            }
            startLink()
            val stream = stream(callTimeoutMs = 200)
            awaitSession()
            mac.sendAnswer = FakeConversationMac.SendAnswer.Unavailable

            val outcome = stream.send("你好", "req-1")

            assertEquals(ConversationStream.SendOutcome.Failed, outcome)
            assertEquals("最多重发一次", 2, mac.sendRequests.size)

            assertEquals(ConversationStream.SendOutcome.Failed, stream.send("你好", "req-1", once = true))
            assertEquals("说了只发一回就不重发", 3, mac.sendRequests.size)
        }

    /** 停止失败:用同一个调用重试一次 */
    @Test
    fun aFailedStopIsRetriedOnce() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一场")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.stopAnswer = FakeConversationMac.StopAnswer.FailOnce

            val stopped = stream.stop()

            assertEquals(true, stopped)
            assertEquals(2, mac.stops.get())
        }

    /** 一直停不成:报失败 */
    @Test
    fun aStopThatKeepsFailingIsReported() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent("c1", userRow(1, "一场")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.stopAnswer = FakeConversationMac.StopAnswer.FailAlways

            val stopped = stream.stop()

            assertEquals(false, stopped)
            assertEquals("重试一次为止", 2, mac.stops.get())
        }

    private suspend fun awaitUntil(timeoutMs: Long = 5_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }

    private suspend fun ConversationStream.awaitHealth(
        timeoutMs: Long = 5_000,
        predicate: (ConversationStream.Health) -> Boolean,
    ): ConversationStream.Health =
        withTimeout(timeoutMs) { health.first { predicate(it) } }
}
