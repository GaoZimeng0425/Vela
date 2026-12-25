package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.prioritize
import com.gaozimeng.vela.android.data.splitTarget
import io.grpc.ConnectivityState
import io.grpc.ManagedChannel
import io.grpc.Status
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.coroutineContext

/**
 * 手机到 Mac 的连接,走 gRPC(状态机按 Vela 写;最早的轮试自 herdr 的 GrpcBridgeClient 搬来)。
 *
 * 一次运行:配对里的几个地址一起试([AddressRace]),谁先对上版本就用谁;连上后每隔 [probeEveryMs] 再对一次
 * (看 Mac 还在不在、令牌还认不认),通道自己断了、手机换了网络也立刻对。断了就回去重新试一轮。
 * 一轮下来一个都没连上是 [LinkState.Unreachable],歇一阵重来,歇的时长从 [retryBackoffMs] 起翻倍、封顶 [maxBackoffMs]。
 * 手机换了网络([networkChanges])立刻重来、间隔从头算;再调一次 [start] 也是。
 *
 * Mac 的两种拒绝(proto/vela/remote/v1/common.proto 的错误表;这两个状态码在契约里各只有一种来源):
 * UNAUTHENTICATED 是令牌不对,进 [LinkState.TokenRejected] 就停下,等重新配对;
 * PERMISSION_DENIED 是来源地址不在准入网段,进 [LinkState.Refused],隔 [probeEveryMs] 再来,换网后自己恢复。
 */
class GrpcRemoteLink(
    private val scope: CoroutineScope,
    /** 某个地址对上了版本:记下来,下次排最前 */
    private val onAddressProven: suspend (address: String) -> Unit = {},
    /** 开一条到这个地址的通道;测试换成进程内的 */
    private val dial: (host: String, port: Int) -> ManagedChannel = ::openChannel,
    /** 一轮最多试多久;连着时调用一直不成,也是过了这么久才换 */
    private val switchAfterMs: Long = SWITCH_AFTER_MS,
    private val probeEveryMs: Long = PROBE_EVERY_MS,
    private val retryBackoffMs: Long = RETRY_BACKOFF_MS,
    private val maxBackoffMs: Long = MAX_BACKOFF_MS,
    /** 几个地址错开多久起跑 */
    staggerMs: Long = STAGGER_MS,
    /** 手机的默认网络换了(Wi-Fi 与流量之间、VPN 开关);见 [defaultNetworkChanges] */
    private val networkChanges: Flow<Unit> = emptyFlow(),
    private val now: () -> Long = System::currentTimeMillis,
) : RemoteLink {
    /** 守一条连着的通道的结局:回去重新试一轮,还是到此为止 */
    private enum class HoldOutcome {
        Rotate,
        Terminal,
    }

    private val _state = MutableStateFlow<LinkState>(LinkState.Unpaired)
    override val state: StateFlow<LinkState> = _state.asStateFlow()

    private val _session = MutableStateFlow<RemoteSession?>(null)
    override val session: StateFlow<RemoteSession?> = _session.asStateFlow()

    /** 手机换一次网络加一:在歇的、在试的、在守的都看它 */
    private val networkEpoch = MutableStateFlow(0)

    private val race = AddressRace(dial, switchAfterMs, staggerMs, networkEpoch)

    /** 在跑的那一轮;停的时候取消 */
    private var run: Job? = null

    override fun start(pairing: Pairing) {
        stopRun()
        run =
            scope.launch {
                val listening =
                    launch {
                        networkChanges.collect {
                            Log.i(TAG, "手机换了网络")
                            networkEpoch.update { it + 1 }
                        }
                    }
                serve(pairing)
                listening.cancel()
            }
    }

    override fun stop() {
        Log.i(TAG, "停:不再连 Mac")
        stopRun()
        _state.value = LinkState.Unpaired
    }

    private fun stopRun() {
        run?.cancel()
        run = null
    }

    private suspend fun serve(pairing: Pairing) {
        var hosts = pairing.hosts
        var backoff = retryBackoffMs
        // 第一轮、断了重来的那一轮报「正在连」;没连成之后保持那时的说法,直到真的连上
        var settled = false
        while (coroutineContext.isActive) {
            val epoch = networkEpoch.value
            val candidates = hosts.mapNotNull { address -> splitTarget(address)?.let { Candidate(address, it) } }
            if (!settled) _state.value = LinkState.Connecting(hosts.first(), 1, hosts.size)
            when (val result = race.run(pairing.token, candidates, epoch)) {
                is RaceResult.Won -> {
                    settled = false
                    backoff = retryBackoffMs
                    hosts = prioritize(hosts, result.address)
                    if (hold(result, pairing.token, hosts.size, epoch) == HoldOutcome.Terminal) return
                }

                is RaceResult.TokenRejected -> {
                    Log.w(TAG, "令牌被拒(${result.address}):Mac 不认这枚配对令牌,停下等重新配对")
                    _state.value = LinkState.TokenRejected(result.address)
                    return
                }

                is RaceResult.Refused -> {
                    Log.w(TAG, "来源被拒(${result.address}):${result.reason}")
                    settled = true
                    _state.value = LinkState.Refused(result.address, result.reason)
                    rest(probeEveryMs, epoch)
                }

                RaceResult.NetworkChanged -> backoff = retryBackoffMs

                RaceResult.NobodyAnswered -> {
                    settled = true
                    _state.value = LinkState.Unreachable(hosts.size)
                    Log.i(TAG, "${hosts.size} 个地址都没连上,歇 $backoff 毫秒再来")
                    val changed = rest(backoff, epoch)
                    backoff = if (changed) retryBackoffMs else (backoff * 2).coerceAtMost(maxBackoffMs)
                }
            }
        }
    }

    /** 歇一阵;歇到一半手机换了网络就不歇了,回 true */
    private suspend fun rest(
        ms: Long,
        epoch: Int,
    ): Boolean = withTimeoutOrNull(ms) { networkEpoch.first { it != epoch } } != null

    /** 守着连上的这条通道:发布会话,隔一阵对一次版本,断了就回去重新试一轮 */
    private suspend fun hold(
        won: RaceResult.Won,
        token: String,
        total: Int,
        epochAtRace: Int,
    ): HoldOutcome {
        val channel = won.channel
        val address = won.address
        var epoch = epochAtRace
        try {
            // 对上版本才算连上:对话流从这一刻起共用这条通道与令牌
            _session.value = RemoteSession(channel, token)
            Log.i(
                TAG,
                "会话发布($address):对上版本 ${won.version.appVersion}(构建 ${won.version.build}," +
                    "契约 ${won.version.contract} 第 ${won.version.contractRevision} 版)",
            )
            val since = now()
            onAddressProven(address)
            _state.value = LinkState.Connected(address, won.version, since, now())
            var failingSince = -1L
            while (true) {
                // 调用没成、正在缓一缓的时候不等满一轮核对间隔
                if (failingSince < 0) awaitProbeTime(channel, epoch) else delay(RETRY_PAUSE_MS)
                val networkChanged = networkEpoch.value != epoch
                epoch = networkEpoch.value
                when (val probe = probeVersion(channel, token, if (networkChanged) NUDGED_DEADLINE_MS else PROBE_DEADLINE_MS)) {
                    is Probe.Ok -> {
                        failingSince = -1
                        _state.value = LinkState.Connected(address, probe.version, since, now())
                    }

                    Probe.TokenRejected -> {
                        Log.w(TAG, "令牌被拒($address):Mac 不认这枚配对令牌,停下等重新配对")
                        _state.value = LinkState.TokenRejected(address)
                        return HoldOutcome.Terminal
                    }

                    is Probe.Refused -> {
                        Log.w(TAG, "来源被拒($address):${probe.reason}")
                        failingSince = -1
                        _state.value = LinkState.Refused(address, probe.reason)
                    }

                    is Probe.Failed -> {
                        Log.w(TAG, "对版本没成($address):${probe.status}")
                        _state.value = LinkState.Connecting(address, 1, total)
                        // 连接已经断了、到点也没有回音、或者刚换过网络:在这条通道上等没有意义,回去重新试一轮
                        // (这个地址照样排在最前)。通道好好的、只是调用没成,留在这里缓一缓,久了才换
                        val broken = channel.getState(false) != ConnectivityState.READY
                        if (broken || networkChanged || probe.status == Status.Code.DEADLINE_EXCEEDED) return HoldOutcome.Rotate
                        if (failingSince < 0) failingSince = now()
                        if (now() - failingSince >= switchAfterMs) return HoldOutcome.Rotate
                    }
                }
            }
        } finally {
            // 离开这个地址:先停通道(在途调用一并取消),再撤会话
            channel.shutdownNow()
            _session.value = null
            Log.i(TAG, "会话撤销($address)")
        }
    }

    /** 等到该对下一次版本:到点了、通道自己断了、或者手机换了网络 */
    private suspend fun awaitProbeTime(
        channel: ManagedChannel,
        epoch: Int,
    ) {
        withTimeoutOrNull(probeEveryMs) {
            coroutineScope {
                val broken = launch { channel.awaitChangeFrom(ConnectivityState.READY) }
                val moved = launch { networkEpoch.first { it != epoch } }
                select {
                    broken.onJoin {}
                    moved.onJoin {}
                }
                broken.cancel()
                moved.cancel()
            }
        }
    }

    private companion object {
        /** 一轮最多试这么久;一个地址这么久还没连上,多半就是连不上(herdr 的取值) */
        const val SWITCH_AFTER_MS = 6_000L

        /** 几个地址错开这么久起跑:上次连上的那个先跑一步,多半它就赢了,不必每次都把所有地址都连一遍 */
        const val STAGGER_MS = 250L

        /** 连上之后多久再对一次版本 */
        const val PROBE_EVERY_MS = 20_000L

        /** 连着时对一次版本最多等这么久 */
        const val PROBE_DEADLINE_MS = 8_000L

        /** 刚换过网络时只等这么久:旧连接多半已经死了,早点回去重连 */
        const val NUDGED_DEADLINE_MS = 2_000L

        /** 一轮都没连上之后第一次歇多久,之后翻倍 */
        const val RETRY_BACKOFF_MS = 5_000L

        const val MAX_BACKOFF_MS = 30_000L

        /** 诊断日志的 tag */
        const val TAG = "VelaLink"
    }
}
