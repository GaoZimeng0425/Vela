package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.proto.PushEvent
import com.gaozimeng.vela.android.proto.PushKind
import io.grpc.Server
import io.grpc.Status
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import io.grpc.stub.StreamObserver
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList

/**
 * 推送流的走向,对着进程内的假 Mac 钉住(ADR-0059):首条整份里的按先后送,之后新推的送;断了退避重开,重开后整份再来一遍
 * (弹没弹过由听的一方按编号认);Mac 太旧(UNIMPLEMENTED)不重开。时间参数都调小(首条闸门 300 毫秒、退避 50 毫秒起)。
 */
class PushStreamTest {
    private val live = InProcessServerBuilder.generateName()

    private val mac = FakePushMac()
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
        stopClientsThenServer(listOf(scope), server)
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

    private fun stream() =
        PushStream(
            scope = scope,
            link = link,
            firstEventTimeoutMs = 300,
            reopenBackoffMs = 50,
            maxReopenBackoffMs = 100,
        )

    private suspend fun awaitSession(): RemoteSession = withTimeout(5_000) { link.session.filterNotNull().first() }

    private suspend fun awaitUntil(timeoutMs: Long = 5_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) { while (!predicate()) delay(20) }
    }

    /** 开流并记下收到的每一条的编号 */
    private fun collect(stream: PushStream): CopyOnWriteArrayList<String> {
        val got = CopyOnWriteArrayList<String>()
        scope.launch { stream.pushes.collect { got += it.pushId } }
        return got
    }

    /** 客户端断开或服务端停机:UNAVAILABLE(stream_cancelled) */
    private fun cancelStream(observer: StreamObserver<PushEvent>) {
        observer.onError(Status.UNAVAILABLE.withDescription("stream_cancelled: 流断了").asRuntimeException())
    }

    @Test
    fun snapshotThenPostedArriveInOrder() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(pushSnapshotEvent(push("a"), push("b")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            val got = collect(stream)
            awaitSession()

            awaitUntil { got.size >= 2 }
            mac.held.single().onNext(postedEvent(push("c", kind = PushKind.PUSH_KIND_SCHEDULE_FAILED, title = "定时「周报」没做成")))
            awaitUntil { got.size >= 3 }

            assertEquals(listOf("a", "b", "c"), got.toList())
        }

    @Test
    fun droppedStreamReopensAndTheSnapshotComesAgain() =
        runBlocking {
            var first: StreamObserver<PushEvent>? = null
            mac.scripts += { observer ->
                // 第一次:送一条就断
                first = observer
                observer.onNext(pushSnapshotEvent(push("a")))
            }
            mac.scripts += { observer ->
                // 重开后:整份里还有 a(弹没弹过由听的一方认),之后新推的 b
                observer.onNext(pushSnapshotEvent(push("a")))
                observer.onNext(postedEvent(push("b")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            val got = collect(stream)
            awaitSession()

            awaitUntil { mac.watches.get() == 1 && got.size >= 1 }
            cancelStream(first!!)
            awaitUntil { got.size >= 3 }

            assertEquals(listOf("a", "a", "b"), got.toList())
        }

    @Test
    fun oldMacWithoutTheServiceIsNotRetried() =
        runBlocking {
            mac.watchMode = FakePushMac.WatchMode.Unimplemented
            startLink()
            val stream = stream()
            val got = collect(stream)
            awaitSession()

            awaitUntil { mac.watches.get() >= 1 }
            delay(300) // 够重开一次的工夫(退避 50 毫秒起)
            assertEquals(1, mac.watches.get())
            assertEquals(emptyList<String>(), got.toList())
        }
}
