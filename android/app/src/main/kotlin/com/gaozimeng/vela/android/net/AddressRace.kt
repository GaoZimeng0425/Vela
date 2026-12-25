package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.data.Target
import io.grpc.ManagedChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.atomic.AtomicReference

/** 一轮里要试的一个地址 */
internal class Candidate(
    val address: String,
    val target: Target,
)

/** 一轮试下来的结论 */
internal sealed interface RaceResult {
    /** 这个地址对上了版本;[channel] 交给调用方,由它关 */
    class Won(
        val address: String,
        val channel: ManagedChannel,
        val version: VersionInfo,
    ) : RaceResult

    /** 没有一个地址成了,其中有 Mac 答「令牌不对」 */
    data class TokenRejected(val address: String) : RaceResult

    /** 没有一个地址成了,其中有 Mac 答「不接受这个来源」 */
    data class Refused(
        val address: String,
        val reason: String,
    ) : RaceResult

    /** 没有一个地址答话 */
    data object NobodyAnswered : RaceResult

    /** 试到一半手机换了网络:这一轮的通道都绑在旧网络上,重来 */
    data object NetworkChanged : RaceResult
}

/**
 * 几个地址一起试:第一个(上次连上的那个)立刻起跑,之后每 [staggerMs] 加一个,谁先对上版本就用谁,
 * 其余的马上关掉通道。挨个试的话,排在前面的地址连不上就要一个个等满时限
 * (2026-12-25 真机:三个地址、前两个各等满 6 秒,打开 12 秒后才连上)。
 *
 * 一轮最多 [roundMs]。令牌被拒、来源被拒先记着:同一台 Mac 的别的地址可能就成了,或者那个地址现在是别人的机器;
 * 这一轮没有别的地址成了,才拿它当结论。
 */
internal class AddressRace(
    private val dial: (host: String, port: Int) -> ManagedChannel,
    private val roundMs: Long,
    private val staggerMs: Long,
    /** 手机换一次网络加一 */
    private val networkEpoch: StateFlow<Int>,
) {
    /** 跑一轮。[epoch]:这一轮开始时的网络;跑的中途变了就回 [RaceResult.NetworkChanged] */
    suspend fun run(
        token: String,
        candidates: List<Candidate>,
        epoch: Int,
    ): RaceResult {
        // 赢家只有一个:谁先占上算谁的,后到的自己关掉通道
        val winner = AtomicReference<RaceResult.Won?>(null)
        var verdict: RaceResult = RaceResult.NobodyAnswered
        try {
            val changed =
                withTimeoutOrNull(roundMs) {
                    coroutineScope {
                        val answers = Channel<RaceResult>(Channel.UNLIMITED)
                        val runners =
                            launch {
                                candidates.forEachIndexed { index, candidate ->
                                    launch {
                                        delay(index * staggerMs)
                                        answers.send(attempt(token, candidate, winner))
                                    }
                                }
                            }
                        val watcher =
                            launch {
                                networkEpoch.first { it != epoch }
                                answers.send(RaceResult.NetworkChanged)
                            }
                        var left = candidates.size
                        var networkChanged = false
                        while (left > 0 && !networkChanged && winner.get() == null) {
                            when (val answer = answers.receive()) {
                                RaceResult.NetworkChanged -> networkChanged = true

                                is RaceResult.Won, RaceResult.NobodyAnswered -> left -= 1

                                is RaceResult.TokenRejected -> {
                                    left -= 1
                                    verdict = answer
                                }

                                is RaceResult.Refused -> {
                                    left -= 1
                                    // 令牌被拒的那句更要紧:要人重新扫码,换网络救不回来
                                    if (verdict !is RaceResult.TokenRejected) verdict = answer
                                }
                            }
                        }
                        runners.cancel()
                        watcher.cancel()
                        networkChanged
                    }
                }
            return winner.get() ?: if (changed == true) RaceResult.NetworkChanged else verdict
        } catch (e: CancellationException) {
            // 刚有了赢家整个连接就被叫停:没有人接手这条通道了,在这里关
            winner.get()?.channel?.shutdownNow()
            throw e
        }
    }

    /** 守一个地址直到它答话:连不上就一直等(时限由整轮管),连上了调用却没成就歇一下再问 */
    private suspend fun attempt(
        token: String,
        candidate: Candidate,
        winner: AtomicReference<RaceResult.Won?>,
    ): RaceResult {
        Log.i(TAG, "试地址 ${candidate.address}")
        val channel =
            try {
                dial(candidate.target.host, candidate.target.port)
            } catch (e: IllegalArgumentException) {
                // 地址写得不成样子:当它没答话,别连累别的地址
                Log.w(TAG, "地址开不了通道:${e.message}")
                return RaceResult.NobodyAnswered
            }
        var kept = false
        try {
            while (true) {
                channel.awaitReady()
                when (val probe = probeVersion(channel, token, roundMs)) {
                    is Probe.Ok -> {
                        val won = RaceResult.Won(candidate.address, channel, probe.version)
                        kept = winner.compareAndSet(null, won)
                        return won
                    }

                    Probe.TokenRejected -> return RaceResult.TokenRejected(candidate.address)

                    is Probe.Refused -> return RaceResult.Refused(candidate.address, probe.reason)

                    is Probe.Failed -> {
                        Log.w(TAG, "对版本没成(${candidate.address}):${probe.status}")
                        delay(RETRY_PAUSE_MS)
                    }
                }
            }
        } finally {
            if (!kept) channel.shutdownNow()
        }
    }

    private companion object {
        /** 诊断日志的 tag */
        const val TAG = "VelaLink"
    }
}

/** 通道是好的、调用却成不了时,两次之间歇一下 */
internal const val RETRY_PAUSE_MS = 1_000L
