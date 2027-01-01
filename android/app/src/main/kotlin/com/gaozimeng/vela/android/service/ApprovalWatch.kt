package com.gaozimeng.vela.android.service

import android.util.Log
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.PairingStore
import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.net.PushStream
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.proto.ApprovalRequest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

/** 放行通知的出口:弹一张、撤一张、全撤;Android 的实现是系统通知,测试换记下每次调用的替身 */
interface ApprovalsNotifier {
    /** 来了一张卡、App 又不在前台:弹一张通知(点开直达那张卡) */
    fun show(request: ApprovalRequest)

    /** 在 App 里点过、没送到的那张:通知写明没送到 */
    fun showUndelivered(request: ApprovalRequest) = show(request)

    /** 一张卡结束了:撤掉它的通知 */
    fun withdraw(requestId: String)

    /** 回前台(卡在眼前)或收摊:全撤 */
    fun withdrawAll()

    /** 常驻那条换成现在的进度;null = 没任务在跑 */
    fun progress(progress: WatcherProgress?) = Unit
}

/**
 * 放行的常驻逻辑(前台服务 [ApprovalWatchService] 的芯,不依赖 Android 框架):
 * 配对过就自己持一条到 Mac 的连接(不与界面那条共用——界面那条退到后台照旧停),只挂放行流,
 * 接进进程级的 [ApprovalCenter](放行流只有这一条,前台界面读同一份、经同一个入口回答,
 * ADR-0036 第 3.8 节);解除配对或用户点了「断开」才收摊。
 *
 * 通知跟着 [ApprovalCenter.state] 走:来一张卡且 [foreground] 为假时弹一张;卡撤了撤通知;
 * 回前台把已弹的全撤(卡已经在眼前)。App 里点过放行(含还能撤回的)的那张不弹。
 * 常驻那条跟着任务流写进度([progress])。
 * 同一条连接上还挂着一条推送流(ADR-0061):Mac 推来「定时的事做完了」,App 在后台就弹通知,回前台也全撤([PushWatch])。
 */
class ApprovalWatch(
    private val scope: CoroutineScope,
    private val store: PairingStore,
    private val center: ApprovalCenter,
    private val notifier: ApprovalsNotifier,
    /** App 在不在前台:前台不弹通知 */
    private val foreground: StateFlow<Boolean>,
    /** 起一条到 Mac 的连接;测试换进程内的 */
    private val linkFactory: (CoroutineScope) -> RemoteLink,
    /** 在连接上开放行流;测试换小时间参数 */
    private val streamFactory: (CoroutineScope, RemoteLink) -> ApprovalStream,
    /** 同一条连接上的任务进度(已经限过频) */
    private val progressFactory: (CoroutineScope, RemoteLink) -> Flow<WatcherProgress?> = { _, _ -> emptyFlow() },
    /** 同一条连接上的推送流(ADR-0061);null = 不挂(测试、没接) */
    private val pushFactory: ((CoroutineScope, RemoteLink) -> PushStream)? = null,
    /** 推送弹的通知;[pushFactory] 为 null 时不用 */
    private val pushNotifier: PushNotifier? = null,
    /** 提问(ADR-0070):同一条连接上的提问流与它的通知;null = 不挂(测试、没接) */
    private val questionWatch: QuestionWatch? = null,
) {
    private class Current(
        val link: RemoteLink,
        val cardsJob: Job,
        /** 任务流与进度的作用域:换连接时一起收 */
        val progressScope: CoroutineScope,
        /** 这条连接上挂着的推送(ADR-0061);没接是 null */
        val pushWatch: PushWatch? = null,
    )

    private var mainJob: Job? = null
    private var current: Current? = null

    /** 弹着通知的那些卡;通知只在这一处增删,collect 单线走,加锁防换流时的窄窗口 */
    private val shownLock = Any()
    private val shown = HashSet<String>()

    /** 开始守:配对来了连、走了收 */
    fun start() {
        mainJob =
            scope.launch {
                // 地址的先后变了不算换配对(连上之后记住的排序),不重连
                store.pairing
                    .distinctUntilChangedBy { Triple(it?.token, it?.hosts?.toSet(), it?.paused) }
                    .collect { pairing ->
                        if (pairing == null || pairing.paused) {
                            Log.i(TAG, if (pairing == null) "解除配对,收摊" else "断开着,收摊")
                            stopCurrent()
                        } else {
                            startCurrent(pairing)
                        }
                    }
            }
    }

    /** 服务停了(解除配对、进程收尾):接进中心的流撤下、通知全撤 */
    fun stop() {
        mainJob?.cancel()
        stopCurrent()
    }

    private fun startCurrent(pairing: Pairing) {
        stopCurrent()
        val link = linkFactory(scope)
        link.start(pairing)
        center.attach(streamFactory(scope, link))
        Log.i(TAG, "配对着${pairing.macName?.let { " $it" } ?: " Mac"},放行流接进了放行中心")
        val progressScope = CoroutineScope(scope.coroutineContext + Job(scope.coroutineContext[Job]))
        progressScope.launch { progressFactory(progressScope, link).collect(notifier::progress) }
        // 推送(ADR-0061):同一条连接上多挂一条推送流,来了且 App 在后台就弹系统通知
        var pushWatch: PushWatch? = null
        if (pushFactory != null && pushNotifier != null) {
            pushWatch =
                PushWatch(foreground, pushNotifier).also { watch ->
                    watch.start(progressScope, pushFactory(progressScope, link).pushes)
                }
        }
        questionWatch?.start(progressScope, link)
        current = Current(link, scope.launch { watchCards() }, progressScope, pushWatch)
    }

    private fun stopCurrent() {
        val old = current ?: return
        current = null
        old.cardsJob.cancel()
        old.progressScope.cancel()
        old.pushWatch?.forget()
        center.detach()
        questionWatch?.stop()
        synchronized(shownLock) { shown.clear() }
        notifier.withdrawAll()
        pushNotifier?.withdrawAll()
        old.link.stop()
    }

    /** 通知跟着挂着的卡走(前台不弹、回前台全撤的规矩见类注释);推送的通知回前台也全撤 */
    private suspend fun watchCards() {
        combine(
            center.state.map { state -> state.pending.map { it.requestId } },
            foreground,
            center.committed,
        ) { ids, fg, committed -> (ids - committed) to fg }
            .distinctUntilChanged()
            .collect { (ids, fg) ->
                synchronized(shownLock) {
                    if (fg) {
                        if (shown.isNotEmpty()) Log.i(TAG, "回到前台,撤 ${shown.size} 张通知(卡在眼前)")
                        // 没记着弹过也撤一遍:通知上答到一半打开 App、又没送到的,是别处贴回去的
                        notifier.withdrawAll()
                        pushNotifier?.withdrawAll()
                        shown.clear()
                    } else {
                        ids.filter { it !in shown }.forEach { id ->
                            center.state.value.pending.firstOrNull { it.requestId == id }?.let { card ->
                                if (id in center.undelivered.value) notifier.showUndelivered(card) else notifier.show(card)
                            }
                            shown += id
                        }
                        shown.filter { it !in ids }.forEach { id ->
                            notifier.withdraw(id)
                            shown -= id
                        }
                    }
                }
            }
    }

    private companion object {
        /** 诊断日志的 tag */
        const val TAG = "VelaApproval"
    }
}
