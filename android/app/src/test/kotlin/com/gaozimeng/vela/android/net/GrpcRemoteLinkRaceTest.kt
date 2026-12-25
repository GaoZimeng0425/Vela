package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.proto.GetVersionRequest
import com.gaozimeng.vela.android.proto.MetaServiceGrpc
import com.gaozimeng.vela.android.proto.VersionReply
import io.grpc.ManagedChannel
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
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * 几个地址一起试:连不上的地址不拖累连得上的;只留一条会话,输的那几条通道关掉;
 * 被拒的先记着,别的地址成了就不算;手机换了网络、连接自己断了都立刻重来。
 * 一轮的时限、核对与歇的间隔故意给得很长(一分钟),能很快连上就说明没有干等
 */
class GrpcRemoteLinkRaceTest {
    /** 一个主机名后面的 Mac:收下、拒令牌、拒来源 */
    private class Mac(
        @Volatile var refusal: Status? = null,
    ) : MetaServiceGrpc.MetaServiceImplBase() {
        val asked = AtomicInteger()

        override fun getVersion(request: GetVersionRequest, responseObserver: StreamObserver<VersionReply>) {
            asked.incrementAndGet()
            val refusal = refusal
            if (refusal != null) {
                responseObserver.onError(refusal.asRuntimeException())
            } else {
                responseObserver.onNext(VersionReply.newBuilder().setAppVersion("0.9.0").setContract("vela.remote.v1").build())
                responseObserver.onCompleted()
            }
        }
    }

    private val prefix = InProcessServerBuilder.generateName()
    private val servers = ConcurrentHashMap<String, Server>()
    private val channels = CopyOnWriteArrayList<ManagedChannel>()
    private lateinit var scope: CoroutineScope

    /** 手机换网络的那一声 */
    private val networkChanges = MutableSharedFlow<Unit>(extraBufferCapacity = 8)

    @Before
    fun openTheScope() {
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    }

    @After
    fun stopEverything() {
        scope.cancel()
        servers.values.forEach { it.shutdownNow() }
    }

    /** 让这个主机名后面有一台 Mac;没叫到的主机名后面什么都没有,永远连不上 */
    private fun serve(host: String, mac: Mac = Mac()): Mac {
        servers[host] = InProcessServerBuilder.forName("$prefix-$host").addService(mac).build().start()
        return mac
    }

    private fun link(
        roundMs: Long = 60_000,
        staggerMs: Long = 20,
    ) =
        GrpcRemoteLink(
            scope = scope,
            dial = { host, _ -> InProcessChannelBuilder.forName("$prefix-$host").build().also { channels += it } },
            switchAfterMs = roundMs,
            probeEveryMs = 60_000,
            retryBackoffMs = 60_000,
            staggerMs = staggerMs,
            networkChanges = networkChanges,
        )

    @Test
    fun addressesThatDoNotAnswerDoNotHoldUpTheOneThatDoes() =
        runBlocking {
            serve("live")
            val link = link()

            link.start(Pairing("t", listOf("dead-1:1", "dead-2:1", "live:1")))

            val state = link.awaitState { it is LinkState.Connected } as LinkState.Connected
            assertEquals("live:1", state.address)
        }

    /** 几个地址都通(同一台 Mac 的 Wi-Fi 与 Tailscale):会话只发一条,其余的通道都关掉 */
    @Test
    fun onlyOneSessionSurvivesWhenSeveralAddressesAnswer() =
        runBlocking {
            listOf("a", "b", "c").forEach { serve(it) }
            val link = link(staggerMs = 0)
            val sessions = CopyOnWriteArrayList<RemoteSession>()
            val watcher = scope.launch { link.session.collect { if (it != null) sessions += it } }

            link.start(Pairing("t", listOf("a:1", "b:1", "c:1")))
            link.awaitState { it is LinkState.Connected }

            val session = link.session.value!!
            awaitUntil { channels.filter { it !== session.channel }.all { it.isShutdown } }
            assertFalse("用着的那条不能关", session.channel.isShutdown)
            // 旁边收集的那个协程可能还没记上
            awaitUntil { sessions.isNotEmpty() }
            assertEquals(listOf(session), sessions.toList())
            watcher.cancel()
        }

    /** 排在前面的地址拒了令牌(那个地址现在是别的机器):后面的成了就用后面的 */
    @Test
    fun aRejectionFromOneAddressDoesNotBeatAnotherThatAccepts() =
        runBlocking {
            serve("wrong", Mac(Status.UNAUTHENTICATED.withDescription("unauthorized: 令牌不对")))
            serve("outside", Mac(Status.PERMISSION_DENIED.withDescription("not_admitted: 不在准入网段")))
            serve("right")
            val link = link()

            link.start(Pairing("t", listOf("wrong:1", "outside:1", "right:1")))

            val state = link.awaitState { it !is LinkState.Connecting && it != LinkState.Unpaired } as LinkState.Connected
            assertEquals("right:1", state.address)
        }

    /** 没有别的地址成了,才拿被拒当结论;两种拒都有时说令牌的那句:要人重新扫码 */
    @Test
    fun aRejectionIsTheVerdictOnlyWhenNobodyElseAccepts() =
        runBlocking {
            serve("outside", Mac(Status.PERMISSION_DENIED.withDescription("not_admitted: 不在准入网段")))
            serve("wrong", Mac(Status.UNAUTHENTICATED.withDescription("unauthorized: 令牌不对")))
            val link = link(roundMs = 600)

            link.start(Pairing("t", listOf("outside:1", "wrong:1", "dead:1")))

            val state = link.awaitState { it !is LinkState.Connecting && it != LinkState.Unpaired }
            assertEquals(LinkState.TokenRejected("wrong:1"), state)
            awaitUntil { channels.all { it.isShutdown } }
        }

    /** 歇着的时候手机换了网络:不等歇完,马上再试一轮 */
    @Test
    fun aNetworkChangeWhileRestingTriesAgainAtOnce() =
        runBlocking {
            val link = link(roundMs = 300)
            link.start(Pairing("t", listOf("mac:1")))
            link.awaitState { it is LinkState.Unreachable }

            serve("mac")
            networkChanges.emit(Unit)

            link.awaitState { it is LinkState.Connected }
            Unit
        }

    /** 正试着手机换了网络:这一轮作废重来,不拿旧网络上的通道等到时限 */
    @Test
    fun aNetworkChangeMidRoundStartsTheRoundOver() =
        runBlocking {
            val link = link()
            link.start(Pairing("t", listOf("mac:1")))
            awaitUntil { channels.size == 1 }

            networkChanges.emit(Unit)

            awaitUntil { channels.size == 2 && channels[0].isShutdown }
        }

    /** 连着时手机换了网络:立刻对一次版本,连接还好就留着用 */
    @Test
    fun aNetworkChangeWhileConnectedChecksTheMacAtOnce() =
        runBlocking {
            val mac = serve("mac")
            val link = link()
            link.start(Pairing("t", listOf("mac:1")))
            link.awaitState { it is LinkState.Connected }
            val session = link.session.value
            val asked = mac.asked.get()

            networkChanges.emit(Unit)

            awaitUntil { mac.asked.get() > asked }
            assertSame(session, link.session.value)
        }

    /** 连接自己断了:不等下一次核对的点(这里要一分钟),马上回去重连 */
    @Test
    fun aBrokenConnectionIsNoticedBeforeTheNextCheck() =
        runBlocking {
            serve("mac")
            val link = link()
            link.start(Pairing("t", listOf("mac:1", "other:1")))
            link.awaitState { it is LinkState.Connected }

            serve("other")
            servers.getValue("mac").shutdownNow()

            val state = link.awaitState { it is LinkState.Connected && it.address == "other:1" }
            assertTrue(state is LinkState.Connected)
        }

    /** 叫停的时候不留下没人管的通道 */
    @Test
    fun stoppingMidRoundClosesEveryChannel() =
        runBlocking {
            val link = link(staggerMs = 0)
            link.start(Pairing("t", listOf("dead-1:1", "dead-2:1")))
            awaitUntil { channels.size == 2 }

            link.stop()

            awaitUntil { channels.all { it.isShutdown } }
        }

    private suspend fun RemoteLink.awaitState(timeoutMs: Long = 10_000, predicate: (LinkState) -> Boolean): LinkState =
        withTimeout(timeoutMs) { state.first { predicate(it) } }

    private suspend fun awaitUntil(timeoutMs: Long = 10_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }
}
