package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.PairingStore
import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.net.FakeApprovalMac
import com.gaozimeng.vela.android.net.FakeMeta
import com.gaozimeng.vela.android.net.FakePushMac
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.PushStream
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.net.pendingEvent
import com.gaozimeng.vela.android.net.postedEvent
import com.gaozimeng.vela.android.net.push
import com.gaozimeng.vela.android.net.pushSnapshotEvent
import com.gaozimeng.vela.android.net.resolvedEvent
import com.gaozimeng.vela.android.net.snapshotEvent
import com.gaozimeng.vela.android.net.stopClientsThenServer
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalEvent
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.Push
import com.gaozimeng.vela.android.proto.PushEvent
import io.grpc.Server
import io.grpc.Status
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import io.grpc.stub.StreamObserver
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList

/**
 * 放行的常驻逻辑,对着进程内的假 Mac 钉住:配对过就自己起连接、开放行流接进放行中心;
 * 解除配对收摊;通知跟着挂着的卡与前后台走——后台来卡弹一张,卡撤了撤通知,回前台全撤。
 */
class ApprovalWatchTest {
    private val live = InProcessServerBuilder.generateName()

    private val mac = FakeApprovalMac()
    private val pushMac = FakePushMac()
    private lateinit var server: Server
    private lateinit var scope: CoroutineScope
    private lateinit var store: FakeStore
    private lateinit var foreground: MutableStateFlow<Boolean>
    private lateinit var notifier: FakeNotifier
    private lateinit var pushNotifier: FakePushNotifier
    private lateinit var center: ApprovalCenter
    private lateinit var watch: ApprovalWatch

    /** 起过的连接:解除配对后看它停没停 */
    private val links = CopyOnWriteArrayList<GrpcRemoteLink>()

    /** 推送通知的替身:记下弹了哪些、全撤了几次 */
    private class FakePushNotifier : PushNotifier {
        val shown = mutableListOf<String>()
        var withdrawnAll = 0

        override fun show(push: Push) {
            shown += push.pushId
        }

        override fun withdrawAll() {
            withdrawnAll += 1
        }
    }

    @Before
    fun startTheMac() {
        server =
            InProcessServerBuilder
                .forName(live)
                .addService(mac)
                .addService(pushMac)
                .addService(FakeMeta())
                .build()
                .start()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        store = FakeStore()
        foreground = MutableStateFlow(false)
        notifier = FakeNotifier()
        pushNotifier = FakePushNotifier()
        center = ApprovalCenter(scope)
        watch =
            ApprovalWatch(
                scope = scope,
                store = store,
                center = center,
                notifier = notifier,
                foreground = foreground,
                linkFactory = { linkScope ->
                    GrpcRemoteLink(
                        scope = linkScope,
                        dial = { host, _ ->
                            InProcessChannelBuilder.forName(if (host == "live") live else "nothing-at-$host").build()
                        },
                        switchAfterMs = 300,
                        probeEveryMs = 150,
                        retryBackoffMs = 50,
                        maxBackoffMs = 100,
                    ).also { links += it }
                },
                streamFactory = { watchScope, link ->
                    ApprovalStream(
                        scope = watchScope,
                        link = link,
                        firstEventTimeoutMs = 300,
                        reopenBackoffMs = 50,
                        maxReopenBackoffMs = 100,
                        endingDisplayMs = 300,
                    )
                },
                progressFactory = { _, _ -> flowOf(WatcherProgress("在做 1 件", "整理下载")) },
                pushFactory = { pushScope, link ->
                    PushStream(pushScope, link, firstEventTimeoutMs = 300, reopenBackoffMs = 50, maxReopenBackoffMs = 100)
                },
                pushNotifier = pushNotifier,
            )
        watch.start()
    }

    /** 同一条连接上的进度交给通知 */
    @Test
    fun progressGoesToTheNotifier() =
        runBlocking {
            pairUp()

            awaitUntil { notifier.progressed.lastOrNull()?.title == "在做 1 件" }
        }

    /** 推送(ADR-0061):同一条连接上多挂一条;后台来了弹一条,回前台全撤,再回后台同一条(重连补来的)不重弹 */
    @Test
    fun pushesFollowTheForegroundToo() =
        runBlocking {
            var pushObserver: StreamObserver<PushEvent>? = null
            pushMac.scripts += { o ->
                pushObserver = o
                o.onNext(pushSnapshotEvent())
                pushMac.held += o
            }
            pairUp()
            awaitUntil { pushObserver != null }

            pushObserver!!.onNext(postedEvent(push("p-1")))
            awaitUntil { pushNotifier.shown == listOf("p-1") }

            foreground.value = true
            awaitUntil { pushNotifier.withdrawnAll >= 1 }
            foreground.value = false
            // 重连后整份里补来的同一条:不重弹
            pushObserver!!.onNext(postedEvent(push("p-1")))
            delay(200)
            assertEquals(listOf("p-1"), pushNotifier.shown)
        }

    @After
    fun stopEverything() {
        watch.stop()
        stopClientsThenServer(listOf(scope), server)
    }

    /** 配对上、流开起来、整份到了;[observer] 留着往流上推事件 */
    private suspend fun pairUp(vararg cards: ApprovalRequest): StreamObserver<ApprovalEvent> {
        var observer: StreamObserver<ApprovalEvent>? = null
        mac.scripts += { o ->
            observer = o
            o.onNext(snapshotEvent(*cards))
            mac.held += o
        }
        store.current.value = Pairing("good-token", listOf("live:7791"), "测试的 Mac")
        awaitUntil { observer != null }
        awaitUntil { center.state.value.pending.map { it.requestId } == cards.map { it.requestId } }
        return observer!!
    }

    /** 后台来一张卡:弹一张通知 */
    @Test
    fun aCardInBackgroundRaisesANotification() =
        runBlocking {
            pairUp(approvalRequest("a"))

            awaitUntil { notifier.shown.map { it.requestId } == listOf("a") }
        }

    /** 前台来一张卡:不弹通知(卡已经在眼前);回前台把已弹的全撤 */
    @Test
    fun foregroundCardsRaiseNothingAndEnteringForegroundWithdrawsAll() =
        runBlocking {
            val observer = pairUp(approvalRequest("a"))

            // 后台那张弹了;回前台,通知全撤
            awaitUntil { notifier.shown.size == 1 }
            foreground.value = true
            awaitUntil { notifier.withdrawnAll > 0 && notifier.shown.isEmpty() }

            // 前台再来的卡不弹
            observer.onNext(pendingEvent(approvalRequest("b")))
            awaitUntil { center.state.value.pending.map { it.requestId } == listOf("a", "b") }
            delay(200)
            assertEquals("前台不弹通知", 1, notifier.shownTotal)
        }

    /** 一张卡结束了:撤掉它的通知 */
    @Test
    fun aResolvedCardWithdrawsItsNotification() =
        runBlocking {
            val observer = pairUp(approvalRequest("a"))
            awaitUntil { notifier.shown.size == 1 }

            observer.onNext(resolvedEvent("a"))

            awaitUntil { notifier.withdrawn == listOf("a") }
        }

    /** 流断了退避重开,重开后的整份把不再挂着的卡撤掉:通知跟着撤 */
    @Test
    fun aSnapshotWithoutACardWithdrawsItsNotification() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("a")))
                observer.onError(Status.UNAVAILABLE.withDescription("stream_cancelled: 流断了").asRuntimeException())
            }
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("b")))
                mac.held += observer
            }
            store.current.value = Pairing("good-token", listOf("live:7791"), "测试的 Mac")

            awaitUntil { center.state.value.pending.map { it.requestId } == listOf("b") }

            awaitUntil { notifier.withdrawn == listOf("a") }
            assertEquals(listOf("b"), notifier.shown.map { it.requestId })
        }

    /** App 里点了放行、还在撤回时限里就退到后台:不为它弹通知 */
    @Test
    fun aCardAlreadyAnsweredInTheAppRaisesNothing() =
        runBlocking {
            foreground.value = true
            pairUp(approvalRequest("a"))
            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)

            foreground.value = false

            delay(200)
            assertEquals(0, notifier.shownTotal)
        }

    /** 在前台时卡结束了:发送途中贴回来的通知也要撤掉,哪怕这边没记着弹过 */
    @Test
    fun aCardEndingInForegroundStillWithdraws() =
        runBlocking {
            foreground.value = true
            val observer = pairUp(approvalRequest("a"))
            delay(200)
            val before = notifier.withdrawnAll

            observer.onNext(resolvedEvent("a"))

            awaitUntil { notifier.withdrawnAll > before }
        }

    /** 解除配对:收摊——状态回空、通知全撤、自己那条连接停 */
    @Test
    fun unpairingDetachesAndWithdrawsEverything() =
        runBlocking {
            pairUp(approvalRequest("a"))
            awaitUntil { notifier.shown.size == 1 }

            store.current.value = null

            awaitUntil { notifier.withdrawnAll > 0 }
            assertEquals(ApprovalState(), center.state.value)
            awaitUntil { links.all { it.state.value is LinkState.Unpaired } }
        }

    /** 点了「断开」:与解除配对一样收摊;连上再接着守 */
    @Test
    fun pausingDetachesAndResumingWatchesAgain() =
        runBlocking {
            pairUp(approvalRequest("a"))
            awaitUntil { notifier.shown.size == 1 }

            store.setPaused(true)

            awaitUntil { notifier.withdrawnAll > 0 }
            assertEquals(ApprovalState(), center.state.value)
            awaitUntil { links.all { it.state.value is LinkState.Unpaired } }

            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(approvalRequest("b")))
                mac.held += observer
            }
            store.setPaused(false)
            awaitUntil { center.state.value.pending.map { it.requestId } == listOf("b") }
        }

    private suspend fun awaitUntil(
        timeoutMs: Long = 5_000,
        predicate: () -> Boolean,
    ) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }

    /** 记下每次调用的通知替身 */
    private class FakeNotifier : ApprovalsNotifier {
        val shown = CopyOnWriteArrayList<ApprovalRequest>()
        val withdrawn = CopyOnWriteArrayList<String>()
        var withdrawnAll = 0

        val progressed = CopyOnWriteArrayList<WatcherProgress?>()

        override fun progress(progress: WatcherProgress?) {
            progressed += progress
        }

        /** 累计弹过几张(撤掉的也数在内) */
        var shownTotal = 0

        override fun show(request: ApprovalRequest) {
            shown += request
            shownTotal += 1
        }

        override fun withdraw(requestId: String) {
            withdrawn += requestId
            shown.removeAll { it.requestId == requestId }
        }

        override fun withdrawAll() {
            withdrawnAll += 1
            shown.clear()
        }
    }

    /** 配对存储的替身:一份可以换的配对 */
    private class FakeStore(initial: Pairing? = null) : PairingStore {
        val current = MutableStateFlow(initial)

        override val pairing: Flow<Pairing?> = current

        override suspend fun save(pairing: Pairing): Boolean {
            current.value = pairing
            return true
        }

        override suspend fun clear(): Boolean {
            current.value = null
            return true
        }

        override suspend fun setPaused(paused: Boolean): Boolean {
            current.value = current.value?.copy(paused = paused)
            return true
        }

        override suspend fun rememberHost(address: String) = Unit
    }
}
