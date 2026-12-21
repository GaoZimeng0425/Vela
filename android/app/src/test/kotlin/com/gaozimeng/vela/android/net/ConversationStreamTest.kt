package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.proto.AssistantReply
import com.gaozimeng.vela.android.proto.ConversationEvent
import com.gaozimeng.vela.android.proto.ConversationServiceGrpc
import com.gaozimeng.vela.android.proto.ConversationSnapshot
import com.gaozimeng.vela.android.proto.DraftDelta
import com.gaozimeng.vela.android.proto.Generation
import com.gaozimeng.vela.android.proto.GetVersionRequest
import com.gaozimeng.vela.android.proto.HistoryReply
import com.gaozimeng.vela.android.proto.HistoryRequest
import com.gaozimeng.vela.android.proto.MetaServiceGrpc
import com.gaozimeng.vela.android.proto.OpenConversationRequest
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowAdded
import com.gaozimeng.vela.android.proto.SendReply
import com.gaozimeng.vela.android.proto.SendRequest
import com.gaozimeng.vela.android.proto.StopReply
import com.gaozimeng.vela.android.proto.StopRequest
import com.gaozimeng.vela.android.proto.UserInput
import com.gaozimeng.vela.android.proto.VersionReply
import io.grpc.Server
import io.grpc.ServerInterceptors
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
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * 对话流的走向,对着进程内的假 Mac 钉住:共用连接上的一条服务端流,断了按原因重开;
 * 翻页、发话、停止三个一元调用同一条连接。时间参数都调小(首条闸门 300 毫秒、退避 50 毫秒起),
 * 其余逻辑与真机上一样。带时序的测试连跑三遍都过才算数。
 */
class ConversationStreamTest {
    /**
     * 假 Mac 的对话服务:`scripts` 按 Open 的次数排每一次流要做的事;没排到的次挂着不回
     * (让首条闸门或取消来收)。`openMode` 为 Unimplemented 时整个服务当没接上数据源。
     */
    private class FakeConversationMac : ConversationServiceGrpc.ConversationServiceImplBase() {
        enum class OpenMode {
            Scripted,

            /** 服务整个没注册的等价:调用得 UNIMPLEMENTED */
            Unimplemented,
        }

        enum class SendAnswer {
            /** 收下 */
            Ok,

            /** 不回,等客户端的截止时间 */
            Hold,

            /** 拒:参数不合法 */
            BadRequest,

            /** 收不下:服务端停机 */
            Unavailable,
        }

        enum class StopAnswer {
            Ok,

            /** 只失败第一次,之后收下 */
            FailOnce,

            /** 一直失败 */
            FailAlways,
        }

        enum class HistoryAnswer {
            Ok,
            CursorExpired,
        }

        @Volatile
        var openMode = OpenMode.Scripted

        @Volatile
        var sendAnswer = SendAnswer.Ok

        @Volatile
        var stopAnswer = StopAnswer.Ok

        @Volatile
        var historyAnswer = HistoryAnswer.Ok

        val opens = AtomicInteger()
        val sendRequests = CopyOnWriteArrayList<SendRequest>()
        val stops = AtomicInteger()
        val historyRequests = CopyOnWriteArrayList<HistoryRequest>()
        val scripts = CopyOnWriteArrayList<(StreamObserver<ConversationEvent>) -> Unit>()

        /** 挂着不回的那些流,别被垃圾收走(收走会以CANCELLED收尾) */
        val held = CopyOnWriteArrayList<StreamObserver<ConversationEvent>>()

        override fun open(
            request: OpenConversationRequest,
            responseObserver: StreamObserver<ConversationEvent>,
        ) {
            opens.incrementAndGet()
            if (openMode == OpenMode.Unimplemented) {
                responseObserver.onError(
                    Status.UNIMPLEMENTED.withDescription("unimplemented: ConversationService 没注册").asRuntimeException(),
                )
                return
            }
            val script = scripts.getOrNull(opens.get() - 1)
            if (script != null) {
                script(responseObserver)
            } else {
                held += responseObserver
            }
        }

        override fun send(
            request: SendRequest,
            responseObserver: StreamObserver<SendReply>,
        ) {
            sendRequests += request
            when (sendAnswer) {
                SendAnswer.Ok -> {
                    responseObserver.onNext(SendReply.newBuilder().build())
                    responseObserver.onCompleted()
                }

                SendAnswer.BadRequest ->
                    responseObserver.onError(
                        Status.INVALID_ARGUMENT.withDescription("bad_request: 话是空的").asRuntimeException(),
                    )

                SendAnswer.Unavailable ->
                    responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没收下").asRuntimeException())

                SendAnswer.Hold -> Unit
            }
        }

        override fun stop(
            request: StopRequest,
            responseObserver: StreamObserver<StopReply>,
        ) {
            val n = stops.incrementAndGet()
            when (stopAnswer) {
                StopAnswer.Ok -> {
                    responseObserver.onNext(StopReply.newBuilder().build())
                    responseObserver.onCompleted()
                }

                StopAnswer.FailOnce ->
                    if (n == 1) {
                        responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没停成").asRuntimeException())
                    } else {
                        responseObserver.onNext(StopReply.newBuilder().build())
                        responseObserver.onCompleted()
                    }

                StopAnswer.FailAlways ->
                    responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没停成").asRuntimeException())
            }
        }

        override fun history(
            request: HistoryRequest,
            responseObserver: StreamObserver<HistoryReply>,
        ) {
            historyRequests += request
            when (historyAnswer) {
                HistoryAnswer.Ok -> {
                    responseObserver.onNext(
                        HistoryReply
                            .newBuilder()
                            .addRows(userRow(1, "更早的一行"))
                            .setMore(false)
                            .build(),
                    )
                    responseObserver.onCompleted()
                }

                HistoryAnswer.CursorExpired ->
                    responseObserver.onError(
                        Status.FAILED_PRECONDITION.withDescription("cursor_expired: 游标认不得").asRuntimeException(),
                    )
            }
        }
    }

    /** 假 Mac 的版本服务:连接靠它对上版本,会话才会发布 */
    private class FakeMeta : MetaServiceGrpc.MetaServiceImplBase() {
        override fun getVersion(
            request: GetVersionRequest,
            responseObserver: StreamObserver<VersionReply>,
        ) {
            responseObserver.onNext(
                VersionReply
                    .newBuilder()
                    .setAppVersion("0.9.0")
                    .setBuild("42")
                    .setContract("vela.remote.v1")
                    .setContractRevision(1)
                    .build(),
            )
            responseObserver.onCompleted()
        }
    }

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

            assertEquals(ConversationStream.Health.Offline, stream.awaitHealth { it == ConversationStream.Health.Offline })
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

            assertEquals(ConversationStream.SendOutcome.Rejected, outcome)
            assertEquals("拒了就不重发", 1, mac.sendRequests.size)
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

/** 一行用户话:假 Mac 与测试共用 */
private fun userRow(id: Long, text: String): Row =
    Row.newBuilder().setId(id).setUser(UserInput.newBuilder().setText(text)).build()
