package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.proto.GetVersionRequest
import com.gaozimeng.vela.android.proto.MetaServiceGrpc
import com.gaozimeng.vela.android.proto.VersionReply
import io.grpc.ClientCall
import io.grpc.Context
import io.grpc.Contexts
import io.grpc.Metadata
import io.grpc.Server
import io.grpc.ServerCall
import io.grpc.ServerCallHandler
import io.grpc.ServerInterceptor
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
import kotlinx.coroutines.suspendCancellableCoroutine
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
 * 连接的几种走向,对着进程内的假 Mac 钉住:不发真实网络请求,通道换成一个名字一条的进程内通道。
 * 时间参数都调小(换地址 300 毫秒、核对间隔 150 毫秒),其余逻辑与真机上一样
 */
class GrpcRemoteLinkTest {
    /** 进程内的假 Mac:只注册 MetaService,按「怎么答」决定收不收 */
    private class FakeMac : MetaServiceGrpc.MetaServiceImplBase() {
        enum class Answer {
            Accept,
            RejectToken,
            RefuseSource,

            /** 回包送出去了,流却以失败收尾 */
            MessageThenDrop,
        }

        @Volatile
        var answer = Answer.Accept

        /** 每次调用带来的令牌,按先后 */
        val tokens = CopyOnWriteArrayList<String>()

        /** 把 metadata 里的令牌放进 Context,服务方法里才读得到 */
        val interceptor =
            object : ServerInterceptor {
                override fun <ReqT : Any, RespT : Any> interceptCall(
                    call: ServerCall<ReqT, RespT>,
                    headers: Metadata,
                    next: ServerCallHandler<ReqT, RespT>,
                ): ServerCall.Listener<ReqT> =
                    Contexts.interceptCall(Context.current().withValue(TOKEN, headers[AUTH]), call, headers, next)
            }

        override fun getVersion(request: GetVersionRequest, responseObserver: StreamObserver<VersionReply>) {
            tokens += TOKEN.get()
            when (answer) {
                Answer.RejectToken ->
                    responseObserver.onError(
                        Status.UNAUTHENTICATED.withDescription("unauthorized: 令牌缺失或不对").asRuntimeException(),
                    )

                Answer.RefuseSource ->
                    responseObserver.onError(
                        Status.PERMISSION_DENIED
                            .withDescription("not_admitted: 只接受来自 Tailscale 网络的连接")
                            .asRuntimeException(),
                    )

                Answer.MessageThenDrop -> {
                    responseObserver.onNext(VersionReply.newBuilder().setAppVersion("半截").build())
                    responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 流断在半路").asRuntimeException())
                }

                Answer.Accept -> {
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
        }

        companion object {
            val TOKEN = Context.key<String>("token")
            val AUTH = Metadata.Key.of(AUTH_METADATA_KEY, Metadata.ASCII_STRING_MARSHALLER)
        }
    }

    private val live = InProcessServerBuilder.generateName()
    private val mac = FakeMac()
    private lateinit var server: Server
    private lateinit var scope: CoroutineScope

    /** 对上了版本的地址 */
    private val proven = CopyOnWriteArrayList<String>()

    /** 开过几条通道 */
    private val dials = AtomicInteger()

    @Before
    fun startTheMac() {
        server =
            InProcessServerBuilder
                .forName(live)
                .addService(ServerInterceptors.interceptForward(mac, mac.interceptor))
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

    /** 主机名是 `live` 的地址连到假 Mac;别的主机名后面没有服务,永远连不上 */
    private fun link() =
        GrpcRemoteLink(
            scope = scope,
            onAddressProven = { proven += it },
            dial = { host, _ ->
                dials.incrementAndGet()
                InProcessChannelBuilder.forName(if (host == "live") live else "nothing-at-$host").build()
            },
            switchAfterMs = 300,
            probeEveryMs = 150,
            retryBackoffMs = 50,
            maxBackoffMs = 100,
        )

    @Test
    fun connectsAndReportsTheMacVersion() {
        runBlocking {
            val link = link()

            link.start(Pairing("good-token", listOf("live:7791"), "测试的 Mac"))

            val state = link.awaitState { it is LinkState.Connected } as LinkState.Connected
            assertEquals("live:7791", state.address)
            assertEquals(VersionInfo("0.9.0", "42", "vela.remote.v1", 1), state.version)
            assertEquals(listOf("live:7791"), proven.toList())
            assertTrue("每次调用都带令牌", mac.tokens.isNotEmpty() && mac.tokens.all { it == "good-token" })
        }
    }

    @Test
    fun stoppingReturnsToUnpairedAndStaysThere() {
        runBlocking {
            val link = link()
            link.start(Pairing("good-token", listOf("live:7791")))
            link.awaitState { it is LinkState.Connected }

            link.stop()

            assertEquals(LinkState.Unpaired, link.state.value)
            val callsAtStop = mac.tokens.size
            delay(400)
            assertEquals(LinkState.Unpaired, link.state.value)
            assertEquals("停了之后不再调用", callsAtStop, mac.tokens.size)
        }
    }

    @Test
    fun aRejectedTokenStopsTheLinkUntilItIsPairedAgain() {
        runBlocking {
            mac.answer = FakeMac.Answer.RejectToken
            val link = link()

            link.start(Pairing("old-token", listOf("live:7791")))

            assertEquals(
                LinkState.TokenRejected("live:7791"),
                link.awaitState { it is LinkState.TokenRejected },
            )
            val callsAtRejection = mac.tokens.size
            delay(400)
            assertEquals("被拒之后不再重试", callsAtRejection, mac.tokens.size)
            assertEquals(emptyList<String>(), proven.toList())
        }
    }

    @Test
    fun aRefusedSourceStaysAndRecoversWhenTheNetworkChanges() {
        runBlocking {
            mac.answer = FakeMac.Answer.RefuseSource
            val link = link()

            link.start(Pairing("good-token", listOf("live:7791")))

            assertEquals(
                LinkState.Refused("live:7791", "只接受来自 Tailscale 网络的连接"),
                link.awaitState { it is LinkState.Refused },
            )

            mac.answer = FakeMac.Answer.Accept

            assertTrue(link.awaitState { it is LinkState.Connected } is LinkState.Connected)
        }
    }

    @Test
    fun movesOnToTheNextAddressWhenTheFirstOneIsNotReachable() {
        runBlocking {
            val link = link()

            link.start(Pairing("good-token", listOf("dead:7791", "live:7791")))

            val state = link.awaitState { it is LinkState.Connected } as LinkState.Connected
            assertEquals("live:7791", state.address)
            assertEquals(listOf("live:7791"), proven.toList())
        }
    }

    @Test
    fun anUnreachableMacIsReportedAndTriedAgain() {
        runBlocking {
            val link = link()

            link.start(Pairing("good-token", listOf("dead:7791")))

            assertEquals(LinkState.Unreachable(1), link.awaitState { it is LinkState.Unreachable })
            assertEquals(emptyList<String>(), proven.toList())

            // 歇完还会再来:此后每个地址都重新开一条通道
            awaitUntil { dials.get() >= 3 }
        }
    }

    @Test
    fun noticesWhenTheTokenStopsWorkingWhileConnected() {
        runBlocking {
            val link = link()
            link.start(Pairing("good-token", listOf("live:7791")))
            link.awaitState { it is LinkState.Connected }

            mac.answer = FakeMac.Answer.RejectToken

            assertEquals(
                LinkState.TokenRejected("live:7791"),
                link.awaitState { it is LinkState.TokenRejected },
            )
        }
    }

    /** 回包到了、流却以失败收尾:不算连上(恢复协程只在一处,不会因为消息到了又来个失败而恢复两次),之后照常重试 */
    @Test
    fun aReplyFollowedByAFailedCloseDoesNotCountAsConnected() {
        runBlocking {
            mac.answer = FakeMac.Answer.MessageThenDrop
            val link = link()
            val seen = java.util.concurrent.CopyOnWriteArrayList<LinkState>()

            val watcher = scope.launch { link.state.collect { seen += it } }
            link.start(Pairing("good-token", listOf("live:7791")))

            // 等它对着这个半截的回包试过几轮
            link.awaitState { mac.tokens.size >= 3 && seen.none { it is LinkState.Connected } }
            assertEquals("半截的回包不算连上", emptyList<LinkState.Connected>(), seen.filterIsInstance<LinkState.Connected>())

            mac.answer = FakeMac.Answer.Accept
            assertTrue(link.awaitState { it is LinkState.Connected } is LinkState.Connected)
            watcher.cancel()
        }
    }

    @Test
    fun anOldMacWithoutTheServiceIsRefused() {
        val bare = InProcessServerBuilder.generateName()
        val bareServer = InProcessServerBuilder.forName(bare).build().start()
        try {
            runBlocking {
                val link =
                    GrpcRemoteLink(
                        scope = scope,
                        dial = { _, _ -> InProcessChannelBuilder.forName(bare).build() },
                        switchAfterMs = 300,
                        probeEveryMs = 150,
                        retryBackoffMs = 50,
                    )

                link.start(Pairing("good-token", listOf("old:7791")))

                val state = link.awaitState { it is LinkState.Refused } as LinkState.Refused
                assertEquals("old:7791", state.address)
                assertTrue(state.reason.isNotBlank())
            }
        } finally {
            bareServer.shutdownNow()
        }
    }

    /** 对上版本发布会话:同一枚令牌,经它建的调用能到假 Mac(对话流从这里共用连接) */
    @Test
    fun aSessionIsPublishedWhenConnectedAndItsCallsReachTheMac() {
        runBlocking {
            val link = link()

            link.start(Pairing("good-token", listOf("live:7791")))
            link.awaitState { it is LinkState.Connected }

            val session = link.session.value
            assertTrue("连上之后要有会话", session != null)
            assertEquals("good-token", session?.token)

            // 经会话调一次版本:令牌要带到服务端
            val reply =
                suspendCancellableCoroutine<VersionReply?> { cont ->
                    val call = session!!.newCall(MetaServiceGrpc.getGetVersionMethod())
                    call.start(
                        object : ClientCall.Listener<VersionReply>() {
                            private var message: VersionReply? = null

                            override fun onMessage(message: VersionReply) {
                                this.message = message
                            }

                            override fun onClose(status: Status, trailers: Metadata) {
                                // 只在收尾时恢复一次(与 getVersion 同一处恢复的规矩)
                                cont.resume(if (status.isOk) message else null) { }
                            }
                        },
                        session.metadata(),
                    )
                    call.request(1)
                    call.sendMessage(GetVersionRequest.getDefaultInstance())
                    call.halfClose()
                    cont.invokeOnCancellation { call.cancel("测试结束", null) }
                }
            assertEquals("0.9.0", reply?.appVersion)
            assertTrue("经会话的调用也带令牌", mac.tokens.contains("good-token"))
        }
    }

    /** 换地址(轮换、重连)时旧会话先撤:通道已停、会话回 null,连上下一个地址再发新的 */
    @Test
    fun rotatingAwayWithdrawsTheOldSessionBeforeTheNextOne() {
        runBlocking {
            val link = link()
            link.start(Pairing("good-token", listOf("live:7791")))
            val first = link.awaitSession()
            link.awaitState { it is LinkState.Connected }

            // 对版本改成半截的答法:连续失败超过 switchAfterMs 就轮换;没有第二个地址,歇完再连回来
            mac.answer = FakeMac.Answer.MessageThenDrop
            assertTrue("旧会话要撤掉", link.awaitSessionGone(first))

            mac.answer = FakeMac.Answer.Accept
            val second = link.awaitSession()
            link.awaitState { it is LinkState.Connected }
            assertTrue("重连之后是新的会话", second !== first)
            assertTrue("旧通道已停", first.channel.isShutdown)
        }
    }

    /** 令牌被拒(Mac 换了令牌):终端态,会话一并撤掉 */
    @Test
    fun aRejectedTokenWithdrawsTheSession() {
        runBlocking {
            val link = link()
            link.start(Pairing("good-token", listOf("live:7791")))
            val session = link.awaitSession()

            mac.answer = FakeMac.Answer.RejectToken
            link.awaitState { it is LinkState.TokenRejected }

            assertTrue(link.awaitSessionGone(session))
        }
    }

    // 等待都带上限:全量重编 + Robolectric 同 JVM 抢线程时调度可能饿上十几秒,平时毫秒级就回;
    // 超时 withTimeout 照常抛,判失败并停掉那一轮,不无限等
    private suspend fun RemoteLink.awaitState(timeoutMs: Long = 30_000, predicate: (LinkState) -> Boolean): LinkState =
        withTimeout(timeoutMs) { state.first { predicate(it) } }

    private suspend fun RemoteLink.awaitSession(timeoutMs: Long = 30_000): RemoteSession =
        withTimeout(timeoutMs) { session.filterNotNull().first() }

    /** 等当前这个会话撤掉(换成 null 或别的会话) */
    private suspend fun RemoteLink.awaitSessionGone(older: RemoteSession, timeoutMs: Long = 30_000): Boolean =
        withTimeout(timeoutMs) {
            session.first { it == null || it !== older }
            true
        }

    private suspend fun awaitUntil(timeoutMs: Long = 30_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }
}
