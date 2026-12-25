package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.proto.GetTaskRequest
import com.gaozimeng.vela.android.proto.ListFinishedTasksRequest
import com.gaozimeng.vela.android.proto.StepDetailRequest
import com.gaozimeng.vela.android.proto.StopTaskRequest
import com.gaozimeng.vela.android.proto.TaskEvent
import com.gaozimeng.vela.android.proto.TaskServiceGrpc
import com.gaozimeng.vela.android.proto.WatchTasksRequest
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.tasks.applyFinishedPage
import com.gaozimeng.vela.android.tasks.reduce
import com.google.rpc.ErrorInfo
import io.grpc.CallOptions
import io.grpc.ClientCall
import io.grpc.Metadata
import io.grpc.MethodDescriptor
import io.grpc.Status
import io.grpc.protobuf.StatusProto
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.coroutineContext

/**
 * 任务流:在连接的会话([RemoteSession],同一条通道与令牌)上开一条 `TaskService.Watch` 的服务端流。
 *
 * 首条必为整份(snapshot:全部没结束的卡 + 最近的已结束卡,带翻页的游标),整份替换手里的、不与旧的合并;
 * 之后一张卡有变就推那张卡的整份(updated),收进 [tasks](纯函数归约):按 task_id 覆盖、没见过的加上,
 * 只收 version 比手里那份大的。流式调用不设截止时间,自己加「首个事件 [firstEventTimeoutMs]」闸门,
 * 到点没等到就取消并按断开处理。收尾的读法照 `common.proto` 的错误表:断开(UNAVAILABLE、闸门超时)按退避重开,
 * 重开 = 重新拿首条整份;UNIMPLEMENTED(Mac 上的 Vela 太旧)不重开,报给界面;OK 当终态,不再重开。
 * 任意时刻只开一条流:会话换了先取消旧的;会话没了([RemoteLink.session] 回 null)流收尾。
 *
 * 四个一元调用(翻已结束卡、取整份卡、停止、取一步全文)共用这条会话,设截止时间快败,读类与停止按
 * 契约的重试规矩重试一次。翻页的游标认不得(`cursor_expired`,Vela 重启后)重开任务流、用新首条的
 * next_cursor 接着翻。
 */
class TaskStream(
    private val scope: CoroutineScope,
    private val link: RemoteLink,
    /** 多久没等到首个事件就当这条流断了 */
    private val firstEventTimeoutMs: Long = FIRST_EVENT_TIMEOUT_MS,
    /** 断开之后第一次歇多久,之后翻倍 */
    private val reopenBackoffMs: Long = REOPEN_BACKOFF_MS,
    private val maxReopenBackoffMs: Long = MAX_REOPEN_BACKOFF_MS,
    /** 一元调用的截止时间 */
    private val callTimeoutMs: Long = CALL_TIMEOUT_MS,
    /** 起点的状态:测试与截图预览用,种子一份假的列表;正式跑从空开始 */
    initialState: TaskState = TaskState(),
) {
    /** 任务流此刻的健康度,给界面用 */
    enum class Health {
        /** 没有会话(退到后台、没配对、还没连上) */
        Offline,

        /** 流开着或正在重开 */
        Live,

        /** 流断在半路,退避之后重开 */
        Reconnecting,

        /** Mac 上的 Vela 太旧,任务服务整个没注册;不重开 */
        MacTooOld,
    }

    /** 翻一页已结束卡的结局 */
    sealed interface PageOutcome {
        /** 一页已收进状态 */
        data object Loaded : PageOutcome

        /** 游标重开也没接上(等新首条超时),这一页没翻成 */
        data object Failed : PageOutcome
    }

    /** 停止一件任务的结局 */
    enum class StopOutcome {
        /** 已发出;卡随后经流进「已停止」 */
        Stopped,

        /** 没有这个任务号(no_such_task):要让用户知道没停成 */
        NoSuchTask,

        /** 任务本来就已经结束(task_finished),不是这次按的:要让用户知道没停成 */
        TaskFinished,

        /** 超时重试一次也没成 */
        Failed,
    }

    /** 取一件任务整份的结局 */
    sealed interface TaskOutcome {
        data class Loaded(val card: com.gaozimeng.vela.android.proto.TaskCard) : TaskOutcome

        /** 没有这个任务号(no_such_task) */
        data object NoSuchTask : TaskOutcome

        /** 超时重试一次也没成 */
        data object Failed : TaskOutcome
    }

    /** 取一步全文的结局 */
    sealed interface StepOutcome {
        data class Loaded(
            val text: String,
            val usage: com.gaozimeng.vela.android.proto.TokenUsage?,
        ) : StepOutcome

        /** 这一步取不到全文(step_unavailable):没有调用号、会话记录读不出 */
        data object Unavailable : StepOutcome

        /** 没有这个任务号(no_such_task) */
        data object NoSuchTask : StepOutcome

        /** 超时重试一次也没成 */
        data object Failed : StepOutcome
    }

    private val _tasks = MutableStateFlow(initialState)
    val tasks: StateFlow<TaskState> = _tasks.asStateFlow()

    private val _health = MutableStateFlow(Health.Offline)
    val health: StateFlow<Health> = _health.asStateFlow()

    /** 收到过几份快照:翻页的游标过期后,等重开后的新首条(新游标)用 */
    private val _snapshots = MutableStateFlow(0)
    val snapshots: StateFlow<Int> = _snapshots.asStateFlow()

    /** tasks 的改动(流上的归约、翻页的插入)都在这把锁里做,免得两处交错丢事件(流上的回调不在协程里) */
    private val tasksLock = Any()

    /** 现在开着的流;翻页游标过期时取消它好立刻重开 */
    @Volatile
    private var currentCall: ClientCall<*, *>? = null

    /** 手里这份是哪台 Mac 的(配对令牌);改动与 [tasks] 同一把锁 */
    private var owner: String? = null

    /** 手里这份是连着时收到的,不是上次存的;同一把锁 */
    private var fresh = false

    /** 翻页一次只翻一页 */
    private val pageInFlight = AtomicBoolean(false)

    init {
        // 会话来了开流,会话没了收尾(前后台的规矩由连接管:回到前台才连、退到后台就断)
        scope.launch { watch() }
    }

    /** 手里的不是 [token] 这台 Mac 的就清掉(换了一台、解除了配对) */
    fun forgetOthers(token: String?) {
        synchronized(tasksLock) {
            if (token != null && owner == token) return
            owner = null
            fresh = false
            _tasks.value = TaskState()
        }
    }

    /** 先摆上 [token] 这台 Mac 上次存的那份;它已经给了新的就不动,别拿旧的盖新的 */
    fun stage(
        token: String,
        saved: TaskState?,
    ) {
        synchronized(tasksLock) {
            if (owner == token && fresh) return
            owner = token
            fresh = false
            if (saved != null) _tasks.value = saved
        }
    }

    /** 手里这份,是连着 [token] 这台 Mac 时收到的才给(存盘用) */
    fun contentOf(token: String): TaskState? = synchronized(tasksLock) { _tasks.value.takeIf { fresh && owner == token } }

    private suspend fun watch() {
        coroutineScope {
            var current: Job? = null
            link.session.collect { session ->
                // 新的开之前先取消旧的,并等它真的停下再动状态:取消是合作的,它可能正要把自己那一档状态写回去,
                // 不等的话会话没了之后 Offline 会被盖成 Reconnecting,界面一直显示在重连
                current?.cancelAndJoin()
                if (session == null) {
                    _health.value = Health.Offline
                    current = null
                } else {
                    current = launch { runSession(session) }
                }
            }
        }
    }

    /** 守一个会话:开流,断了退避重开,直到会话没了 */
    private suspend fun runSession(session: RemoteSession) {
        var backoff = reopenBackoffMs
        while (coroutineContext.isActive && link.session.value === session) {
            if (link.session.value === session) _health.value = Health.Reconnecting
            when (val outcome = openStream(session)) {
                // 自己取消的(闸门、翻页游标过期)或别的没认出的收尾里,活过的这条立即重开:
                // 任务流没有「换了一场」的概念,重开都是重新拿首条整份
                StreamOutcome.Reopen -> {
                    // 活过的那条被取消后重开,间隔不涨;只垫一个最小间隔,服务端反复取消时才不会紧循环
                    delay(REOPEN_GAP_MS)
                    Log.i(TAG, "任务流重开")
                }

                is StreamOutcome.Dropped -> {
                    // 流活过又断的,退避从头算
                    if (outcome.gotFirst) backoff = reopenBackoffMs
                    if (link.session.value === session) _health.value = Health.Reconnecting
                    Log.i(TAG, "任务流断了,$backoff 毫秒后重开")
                    delay(backoff)
                    backoff = (backoff * 2).coerceAtMost(maxReopenBackoffMs)
                }

                StreamOutcome.MacTooOld -> {
                    Log.w(TAG, "Mac 上的 Vela 太旧(任务服务没注册),不重开")
                    if (link.session.value === session) _health.value = Health.MacTooOld
                    return
                }

                StreamOutcome.Terminal -> {
                    Log.w(TAG, "任务流以 OK 收尾(契约说不该有),不再重开")
                    return
                }
            }
        }
    }

    /** 一条流收尾的读法(任务流没有「换了一场对话」,UNAVAILABLE 一律按断开) */
    private sealed interface StreamOutcome {
        /** 立即重开,退避不涨(闸门超时、翻页游标过期取消的) */
        data object Reopen : StreamOutcome

        /** 断开:退避重开;`gotFirst` 说这条流活过没有(活过的,退避从头算) */
        data class Dropped(val gotFirst: Boolean) : StreamOutcome

        /** UNIMPLEMENTED:Mac 太旧,不重开 */
        data object MacTooOld : StreamOutcome

        /** OK 收尾(契约说不会有)等终态:不再重开 */
        data object Terminal : StreamOutcome
    }

    /**
     * 开一条流,挂起等它收尾。协程只在 `onClose` 一处恢复:消息到了之后流再断的窄窗口里,
     * 收两次会抛异常(第 4 步在对话流上抓过的坑)。
     */
    private suspend fun openStream(session: RemoteSession): StreamOutcome {
        val call = session.newCall(TaskServiceGrpc.getWatchMethod())
        currentCall = call
        val gotFirst = AtomicBoolean(false)
        val startedAtNanos = System.nanoTime()
        Log.i(TAG, "开任务流")
        // 首个事件的闸门:到点没等到就取消,按断开处理
        val gate =
            scope.launch {
                delay(firstEventTimeoutMs)
                if (!gotFirst.get()) {
                    Log.w(TAG, "$firstEventTimeoutMs 毫秒没等到首个事件,取消这条流")
                    call.cancel("首个事件超时", null)
                }
            }
        try {
            return suspendCancellableCoroutine { cont ->
                call.start(
                    object : ClientCall.Listener<TaskEvent>() {
                        override fun onMessage(message: TaskEvent) {
                            if (gotFirst.compareAndSet(false, true)) {
                                Log.i(TAG, "首条事件到达,距开流 ${(System.nanoTime() - startedAtNanos) / 1_000_000} 毫秒")
                                if (link.session.value === session) _health.value = Health.Live
                            }
                            receive(session, message)
                            // 底层接口要自己要消息:不 request 的话只送来第一条
                            call.request(1)
                        }

                        override fun onClose(status: Status, trailers: Metadata) {
                            Log.i(TAG, "任务流收尾:${status.code}${status.description.orEmpty().ifBlank { "" }}")
                            cont.resume(outcomeFrom(status, gotFirst.get())) {}
                        }
                    },
                    session.metadata(),
                )
                call.request(1)
                // finished_limit 缺省 0:服务端按默认(50)给首条里已结束的卡
                call.sendMessage(WatchTasksRequest.newBuilder().build())
                call.halfClose()
                cont.invokeOnCancellation { call.cancel("会话已换", null) }
            }
        } finally {
            gate.cancel()
            if (currentCall === call) currentCall = null
        }
    }

    /** 流上来的一条。会话已经换掉的(晚到的)不收:别把上一台 Mac 的写进来 */
    private fun receive(
        session: RemoteSession,
        event: TaskEvent,
    ) {
        synchronized(tasksLock) {
            if (link.session.value !== session) return
            val snapshot = event.kindCase == TaskEvent.KindCase.SNAPSHOT
            // 手里刚换成别的 Mac 的(或清空了):零碎的改动没有可接的底,只认整份
            if (owner != session.token && !snapshot) return
            _tasks.value = _tasks.value.reduce(event)
            if (snapshot) {
                owner = session.token
                fresh = true
                _snapshots.value += 1
            }
        }
    }

    /** tasks 的一处改动(翻页的插入) */
    private fun updateTasks(change: (TaskState) -> TaskState) {
        synchronized(tasksLock) { _tasks.value = change(_tasks.value) }
    }

    private fun outcomeFrom(
        status: Status,
        gotFirst: Boolean,
    ): StreamOutcome =
        when (status.code) {
            // 契约:流不以 OK 收尾,客户端把 OK 当终态
            Status.Code.OK -> StreamOutcome.Terminal

            Status.Code.UNIMPLEMENTED -> StreamOutcome.MacTooOld

            // CANCELLED 是自己取消的(闸门、翻页游标过期、会话换了):活过的立即重开
            // (会话换了的话外层循环自己会退出),没活过的按断开
            Status.Code.CANCELLED ->
                if (gotFirst) {
                    StreamOutcome.Reopen
                } else {
                    StreamOutcome.Dropped(gotFirst)
                }

            else -> StreamOutcome.Dropped(gotFirst)
        }

    /**
     * 往下翻一页已结束的卡:带手里那份的游标,回更早的一批(旧 → 新)与 more,收进状态。
     * 翻页期间不重复触发。游标认不得(`cursor_expired`,Vela 重启后)取消任务流重开、
     * 等新首条的新游标接着翻一次;超时或断开重试一次。
     */
    suspend fun listFinished(limit: Int = FINISHED_PAGE_LIMIT): PageOutcome {
        if (!pageInFlight.compareAndSet(false, true)) return PageOutcome.Failed
        try {
            val session = link.session.value ?: return PageOutcome.Failed
            // 没有可翻的了(没翻过且快照说没有了,或已翻到头):不动
            if (!tasks.value.canPageFinished) return PageOutcome.Failed
            var cursor = tasks.value.finishedCursor
            var transientRetries = 0
            var expiryRetried = false
            while (true) {
                val request =
                    ListFinishedTasksRequest
                        .newBuilder()
                        .setCursor(cursor)
                        .setLimit(limit)
                        .build()
                val result = unaryCall(session, TaskServiceGrpc.getListFinishedMethod(), request)
                val reply = result.message
                when {
                    result.status.isOk && reply != null -> {
                        Log.i(TAG, "翻已结束卡:${reply.cardsList.size} 张,more=${reply.more}")
                        updateTasks { it.applyFinishedPage(reply) }
                        return PageOutcome.Loaded
                    }

                    reasonFrom(result.status, result.trailers) == "cursor_expired" && !expiryRetried -> {
                        // 重开任务流,等新首条带新游标,接着翻
                        Log.w(TAG, "翻页的游标过期,重开任务流再翻")
                        expiryRetried = true
                        currentCall?.cancel("翻页的游标过期", null)
                        val before = _snapshots.value
                        val fresh =
                            withTimeoutOrNull(SNAPSHOT_WAIT_MS) { _snapshots.first { it > before } }
                        if (fresh == null) {
                            Log.w(TAG, "重开之后没等到新首条,这一页没翻成")
                            return PageOutcome.Failed
                        }
                        cursor = tasks.value.finishedCursor
                    }

                    // 超时或断开:重试一次(读类可自动重试,common.proto 的重试规矩)
                    (result.status.code == Status.Code.UNAVAILABLE || result.status.code == Status.Code.DEADLINE_EXCEEDED) &&
                        transientRetries < 1 -> transientRetries += 1

                    else -> {
                        Log.w(TAG, "翻已结束卡失败:${result.status.code}")
                        return PageOutcome.Failed
                    }
                }
            }
        } finally {
            pageInFlight.set(false)
        }
    }

    /** 取一件任务的整份(全部步进;流上只有最近 20 步),没有这个任务号如实报回去 */
    suspend fun getTask(taskId: String): TaskOutcome {
        val session = link.session.value ?: return TaskOutcome.Failed
        val request = GetTaskRequest.newBuilder().setTaskId(taskId).build()
        repeat(2) {
            val result = unaryCall(session, TaskServiceGrpc.getGetTaskMethod(), request)
            val reply = result.message
            when {
                result.status.isOk && reply != null -> return TaskOutcome.Loaded(reply.card)

                result.status.code == Status.Code.NOT_FOUND -> {
                    Log.w(TAG, "取整份:没有这件任务")
                    return TaskOutcome.NoSuchTask
                }

                // 超时或断开:读类可自动重试一次
                result.status.code == Status.Code.UNAVAILABLE || result.status.code == Status.Code.DEADLINE_EXCEEDED -> Unit

                else -> {
                    Log.w(TAG, "取整份失败:${result.status.code}")
                    return TaskOutcome.Failed
                }
            }
        }
        Log.w(TAG, "取整份没成(重试过一次)")
        return TaskOutcome.Failed
    }

    /**
     * 停止一件任务:返回 = 已发出,卡随后经流进「已停止」。没有这个任务号、任务本来就已结束,
     * 都要让用户知道没停成(契约与 Mac 的静默不同)。重试遇 `task_finished` 当已停
     *(第一次可能已经送到了,common.proto 的重试规矩)。
     */
    suspend fun stopTask(taskId: String): StopOutcome {
        val session = link.session.value ?: return StopOutcome.Failed
        val request = StopTaskRequest.newBuilder().setTaskId(taskId).build()
        repeat(2) { attempt ->
            val result = unaryCall(session, TaskServiceGrpc.getStopTaskMethod(), request)
            when {
                result.status.isOk -> {
                    Log.i(TAG, "停止已发出")
                    return StopOutcome.Stopped
                }

                result.status.code == Status.Code.NOT_FOUND -> {
                    Log.w(TAG, "停止:没有这件任务")
                    return StopOutcome.NoSuchTask
                }

                reasonFrom(result.status, result.trailers) == "task_finished" ->
                    if (attempt == 0) {
                        // 第一回就知道已结束:不是这次按停的,要让用户知道
                        Log.i(TAG, "停止:任务本来就结束了")
                        return StopOutcome.TaskFinished
                    } else {
                        // 重试才遇上的:第一次可能已经送到了,当已停
                        Log.i(TAG, "停止:重试时任务已结束,当已停")
                        return StopOutcome.Stopped
                    }

                // 超时或断开:停止可自动重试一次
                result.status.code == Status.Code.UNAVAILABLE || result.status.code == Status.Code.DEADLINE_EXCEEDED -> Unit

                else -> {
                    Log.w(TAG, "停止失败:${result.status.code}")
                    return StopOutcome.Failed
                }
            }
        }
        Log.w(TAG, "没停成(重试过一次)")
        return StopOutcome.Failed
    }

    /** 取一步的全文(工具结果全文 + 那条回复的用量);`callId` 为空不发出(界面上这样的步不可点) */
    suspend fun getStepDetail(
        taskId: String,
        callId: String,
    ): StepOutcome {
        if (callId.isEmpty()) return StepOutcome.Unavailable
        val session = link.session.value ?: return StepOutcome.Failed
        val request =
            StepDetailRequest
                .newBuilder()
                .setTaskId(taskId)
                .setCallId(callId)
                .build()
        repeat(2) {
            val result = unaryCall(session, TaskServiceGrpc.getGetStepDetailMethod(), request)
            val reply = result.message
            when {
                result.status.isOk && reply != null -> return StepOutcome.Loaded(reply.text, if (reply.hasUsage()) reply.usage else null)

                result.status.code == Status.Code.NOT_FOUND -> {
                    Log.w(TAG, "取一步全文:没有这件任务")
                    return StepOutcome.NoSuchTask
                }

                reasonFrom(result.status, result.trailers) == "step_unavailable" -> {
                    Log.w(TAG, "取一步全文:这一步取不到")
                    return StepOutcome.Unavailable
                }

                // 超时或断开:读类可自动重试一次
                result.status.code == Status.Code.UNAVAILABLE || result.status.code == Status.Code.DEADLINE_EXCEEDED -> Unit

                else -> {
                    Log.w(TAG, "取一步全文失败:${result.status.code}")
                    return StepOutcome.Failed
                }
            }
        }
        Log.w(TAG, "取一步全文没成(重试过一次)")
        return StepOutcome.Failed
    }

    /**
     * 错误原因:先读 `grpc-status-details-bin` 里的 `google.rpc.ErrorInfo.reason`,
     * 读不到再认 status message 的前缀(冒号前)。`common.proto` 的错误表。
     */
    private fun reasonFrom(
        status: Status,
        trailers: Metadata?,
    ): String {
        if (trailers != null) {
            val rpc =
                try {
                    StatusProto.fromStatusAndTrailers(status, trailers)
                } catch (e: Exception) {
                    null
                }
            val info = rpc?.detailsList?.filterIsInstance<ErrorInfo>()?.firstOrNull()
            if (info != null) return info.reason
        }
        return status.description?.substringBefore(':')?.trim().orEmpty()
    }

    /** 一元调用:带截止时间快败;只在 `onClose` 一处恢复(回包先存着) */
    private class UnaryResult<RespT>(
        val status: Status,
        val trailers: Metadata?,
        val message: RespT?,
    )

    private suspend fun <ReqT, RespT> unaryCall(
        session: RemoteSession,
        method: MethodDescriptor<ReqT, RespT>,
        request: ReqT,
    ): UnaryResult<RespT> =
        suspendCancellableCoroutine { cont ->
            val call =
                session.newCall(method, CallOptions.DEFAULT.withDeadlineAfter(callTimeoutMs, TimeUnit.MILLISECONDS))
            call.start(
                object : ClientCall.Listener<RespT>() {
                    private var message: RespT? = null

                    override fun onMessage(message: RespT) {
                        this.message = message
                    }

                    override fun onClose(status: Status, trailers: Metadata) {
                        // 只在流收尾时恢复,回包先存着:消息到了之后流再断不会恢复两次
                        cont.resume(UnaryResult(status, trailers, message)) {}
                    }
                },
                session.metadata(),
            )
            call.request(1)
            call.sendMessage(request)
            call.halfClose()
            cont.invokeOnCancellation { call.cancel("已取消", null) }
        }

    private companion object {
        /** 首条整份里已结束的卡至多几张(0 = 服务端默认 50);翻一页也取这个数 */
        const val FINISHED_PAGE_LIMIT = 50

        /** 流式调用不设截止时间,自己加「首个事件 15 秒」闸门(common.proto 文件头) */
        const val FIRST_EVENT_TIMEOUT_MS = 15_000L

        /** 断开之后第一次歇多久,之后翻倍封顶(与对话流同量级) */
        const val REOPEN_BACKOFF_MS = 1_000L

        const val MAX_REOPEN_BACKOFF_MS = 15_000L

        /** 被取消的那条流重开之前至少歇这么久 */
        const val REOPEN_GAP_MS = 250L

        /** 一元调用的截止时间(与对话流的 8 秒同量级) */
        const val CALL_TIMEOUT_MS = 8_000L

        /** 游标过期重开之后,等新首条的游标至多等这么久 */
        const val SNAPSHOT_WAIT_MS = 10_000L

        /** 诊断日志的 tag */
        const val TAG = "VelaTasks"
    }
}
