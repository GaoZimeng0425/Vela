package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalEvent
import com.gaozimeng.vela.android.proto.ApprovalOutcome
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
 * 放行流的走向,对着进程内的假 Mac 钉住:一条服务端流,首条整份替换、pending 加卡、resolved 按编号撤卡;
 * 断了退避重开,重开后的整份把手里不再挂着的卡撤掉;回答是一元调用,按错误表分结局。
 * 时间参数都调小(首条闸门 300 毫秒、退避 50 毫秒起、结局展示 300 毫秒),其余逻辑与真机上一样。
 * 带时序的测试连跑三遍都过才算数。
 */
class ApprovalStreamTest {
    private val live = InProcessServerBuilder.generateName()

    private val mac = FakeApprovalMac()
    private lateinit var server: Server
    private lateinit var scope: CoroutineScope
    private lateinit var link: GrpcRemoteLink

    /** 本机的「现在」:比假 Mac 的时刻快 120 毫秒,校正后 serverOffsetMs 恒为 120 */
    private val localNow = SERVER_NOW_MS + 120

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

    /** 流换小时间参数:首条闸门 300 毫秒、退避 50 毫秒起、结局展示 300 毫秒、一元调用截止 300 毫秒 */
    private fun stream() =
        ApprovalStream(
            scope = scope,
            link = link,
            firstEventTimeoutMs = 300,
            reopenBackoffMs = 50,
            maxReopenBackoffMs = 100,
            callTimeoutMs = 300,
            endingDisplayMs = 300,
            now = { localNow },
        )

    /** 连上并等到会话(放行流跟着服务自己的连接走) */
    private suspend fun awaitSession(): RemoteSession =
        withTimeout(5_000) { link.session.filterNotNull().first() }

    /** 客户端断开或服务端停机:UNAVAILABLE(stream_cancelled) */
    private fun cancelStream(observer: StreamObserver<ApprovalEvent>) {
        observer.onError(Status.UNAVAILABLE.withDescription("stream_cancelled: 流断了").asRuntimeException())
    }

    /** 首条整份,之后 pending 加卡;卡片顺序与时刻校正都照契约 */
    @Test
    fun snapshotThenPendingArriveInOrder() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                observer.onNext(pendingEvent(approvalRequest("b", alwaysScope = "这条规则")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()

            awaitUntil { stream.state.value.pending.map { it.requestId } == listOf("a", "b") }

            // 时限 = 挂出时刻(1_000)+ 30 分钟
            assertEquals(1_000L + 30 * 60_000L, stream.state.value.pending[0].deadlineMs)
            assertEquals(120L, stream.state.value.serverOffsetMs)
            assertEquals("这条规则", stream.state.value.pending[1].alwaysScope)
        }

    /** resolved 按编号撤卡,撤下的展示结局,到点(300 毫秒)撤掉展示 */
    @Test
    fun aResolvedCardShowsItsEndingThenDrops() =
        runBlocking {
            var observer: StreamObserver<ApprovalEvent>? = null
            mac.scripts += { o ->
                observer = o
                o.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += o
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.state.value.pending.map { it.requestId } == listOf("a") }

            observer!!.onNext(resolvedEvent("a", text = "超时按拒绝"))

            awaitUntil { stream.state.value.endings.size == 1 }
            assertEquals("超时按拒绝", stream.state.value.endings[0].resolved.text)
            assertEquals(0, stream.state.value.pending.size)

            // 结局停 300 毫秒(测试把 4 秒调小),到点撤掉展示
            awaitUntil { stream.state.value.endings.isEmpty() }
        }

    /** 流断了:退避重开,重开后的整份把手里不再挂着的卡撤掉 */
    @Test
    fun aDroppedStreamReopensAndTheSnapshotReplacesTheHand() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                cancelStream(observer)
            }
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("b")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()

            awaitUntil { stream.state.value.pending.map { it.requestId } == listOf("b") }

            assertTrue("重开要走退避,不是立刻", mac.watches.get() >= 2)
            assertEquals(0, stream.state.value.endings.size)
        }

    /** 15 秒(测试里 300 毫秒)没等到首条:取消这条流,退避重开 */
    @Test
    fun aStreamWithoutAFirstEventTimesOutAndRetries() =
        runBlocking {
            mac.scripts += { observer -> mac.held += observer }
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()

            awaitUntil { stream.state.value.pending.isNotEmpty() }

            assertTrue("闸门超时之后重开过", mac.watches.get() >= 2)
        }

    /** 会话没了(服务停、解除配对):流收尾,不重开 */
    @Test
    fun losingTheSessionEndsTheStreamWithoutReopening() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.state.value.pending.isNotEmpty() }

            link.stop()

            // 收尾链路是异步的;全量重编加 Robolectric 同 JVM 抢线程时,调度可能饿上十几秒,给到 30 秒
            awaitUntil(timeoutMs = 30_000) { link.session.value == null }
            val watchesAtLoss = mac.watches.get()
            delay(400)
            assertEquals("会话没了不再开流", watchesAtLoss, mac.watches.get())
        }

    /** 放行服务整个没注册(Mac 太旧):不重开 */
    @Test
    fun anOldMacStopsTheStreamWithoutReopening() =
        runBlocking {
            mac.watchMode = FakeApprovalMac.WatchMode.Unimplemented
            startLink()
            val stream = stream()

            awaitUntil { mac.watches.get() >= 1 }

            // UNIMPLEMENTED 之后不再有第二次 Watch;状态保持空
            delay(500)
            assertEquals(1, mac.watches.get())
            assertEquals(0, stream.state.value.pending.size)
        }

    /** 回答已收下 */
    @Test
    fun anAnswerThatIsTakenDelivers() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()

            val outcome = stream.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)

            assertEquals(ApprovalStream.AnswerOutcome.Delivered, outcome)
            assertEquals(1, mac.answerRequests.size)
            assertEquals("a", mac.answerRequests[0].requestId)
            assertEquals(ApprovalDecision.APPROVAL_DECISION_ALLOW, mac.answerRequests[0].decision)
        }

    /** `approval_resolved` 不算失败:结局以流为准,也不重发 */
    @Test
    fun aResolvedElsewhereAnswerIsNotAFailure() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.answerMode = FakeApprovalMac.AnswerMode.ResolvedElsewhere

            val outcome = stream.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)

            assertEquals(ApprovalStream.AnswerOutcome.Resolved, outcome)
            assertEquals("不算失败就不重发", 1, mac.answerRequests.size)
        }

    /** `always_not_offered`:给用户一句提示,不重发 */
    @Test
    fun anAlwaysAnswerWithoutAScopeIsReported() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.answerMode = FakeApprovalMac.AnswerMode.AlwaysNotOffered

            val outcome = stream.answer("a", ApprovalDecision.APPROVAL_DECISION_ALWAYS)

            assertEquals(ApprovalStream.AnswerOutcome.NotOffered, outcome)
            assertEquals(1, mac.answerRequests.size)
        }

    /** `conversation_not_offered`:决定原样发出去,报回给界面,不重发 */
    @Test
    fun aConversationAnswerWithoutAScopeIsReported() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.answerMode = FakeApprovalMac.AnswerMode.ConversationNotOffered

            val outcome = stream.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW_CONVERSATION)

            assertEquals(ApprovalStream.AnswerOutcome.ConversationNotOffered, outcome)
            assertEquals(ApprovalDecision.APPROVAL_DECISION_ALLOW_CONVERSATION, mac.answerRequests.single().decision)
        }

    /** 回答超时:重发一次,第二次成 */
    @Test
    fun aTimedOutAnswerRetriesOnce() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.answerMode = FakeApprovalMac.AnswerMode.Hold
            var outcome: ApprovalStream.AnswerOutcome? = null
            val job =
                scope.launch {
                    outcome = stream.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)
                }

            // 第一次的请求已经到、在等截止:让它第二次成
            awaitUntil { mac.answerRequests.size >= 1 }
            mac.answerMode = FakeApprovalMac.AnswerMode.Ok

            withTimeout(5_000) { job.join() }
            assertEquals(ApprovalStream.AnswerOutcome.Delivered, outcome)
            assertEquals(2, mac.answerRequests.size)
            assertEquals("两次同一个请求", mac.answerRequests[0], mac.answerRequests[1])
        }

    /** 一直收不下(超时重发一次也不成):报失败 */
    @Test
    fun anAnswerThatKeepsFailingIsReported() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.answerMode = FakeApprovalMac.AnswerMode.Unavailable

            val outcome = stream.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)

            assertEquals(ApprovalStream.AnswerOutcome.Failed, outcome)
            assertEquals("最多重发一次", 2, mac.answerRequests.size)
        }

    /** 被拒(`bad_request`)不重发:报失败 */
    @Test
    fun aRejectedAnswerIsNotRetried() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.answerMode = FakeApprovalMac.AnswerMode.BadRequest

            val outcome = stream.answer("", ApprovalDecision.APPROVAL_DECISION_UNSPECIFIED)

            assertEquals(ApprovalStream.AnswerOutcome.Failed, outcome)
            assertEquals("拒了就不重发", 1, mac.answerRequests.size)
        }

    /** 同一张卡撤下后又来一条同编号的 resolved(理论上没有):忽略,不出第二条结局 */
    @Test
    fun aSecondResolvedForTheSameCardIsIgnored() =
        runBlocking {
            var observer: StreamObserver<ApprovalEvent>? = null
            mac.scripts += { o ->
                observer = o
                o.onNext(snapshotEvent(approvalRequest("a")))
                mac.held += o
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.state.value.pending.isNotEmpty() }

            observer!!.onNext(resolvedEvent("a", text = "第一句", outcome = ApprovalOutcome.APPROVAL_OUTCOME_TIMED_OUT))
            awaitUntil { stream.state.value.endings.size == 1 }

            // 结局还在展示(300 毫秒内),又来一条同编号的 resolved:手里已经没有这张卡,忽略
            observer!!.onNext(resolvedEvent("a", text = "第二句"))
            delay(150)
            assertEquals(1, stream.state.value.endings.size)

            // 到点(300 毫秒)撤掉展示
            awaitUntil { stream.state.value.endings.isEmpty() }
        }

    private suspend fun awaitUntil(
        timeoutMs: Long = 5_000,
        predicate: () -> Boolean,
    ) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }
}
