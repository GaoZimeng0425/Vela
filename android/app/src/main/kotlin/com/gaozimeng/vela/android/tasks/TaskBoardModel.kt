package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.net.TaskStream
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TokenUsage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.getAndUpdate
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.round
import kotlin.math.roundToLong

/** 看板上的一句本地提示(停止没停成、读不出之类);点了那行就收 */
enum class TaskNotice(
    val text: String,
) {
    /** 没有这个任务号(no_such_task),停了个空 */
    StopNoSuchTask("没有这件任务,没停成"),

    /** 任务本来就已经结束(task_finished),不是这次按停的 */
    StopTaskFinished("任务已经结束,没停成"),

    /** 超时重试一次也没成 */
    StopFailed("没停成,再试一次"),

    /** 取整份卡没成(超时重试过) */
    DetailFailed("读不出这件任务的详情,再试一次"),

    /** 取整份卡:没有这个任务号 */
    NoSuchTask("没有这件任务"),

    /** 这一步取不到全文(step_unavailable) */
    StepUnavailable("读不出这一步的全文"),

    /** 取一步全文没成(超时重试过) */
    StepFailed("读不出这一步的全文,再试一次"),

    /** 翻更早的已结束卡没成 */
    PageFailed("更早的任务没翻出来,再试一次"),
}

/** 底部弹层里的一步全文 */
data class TaskStepDetail(
    /** 还在读 */
    val loading: Boolean,
    /** 工具结果全文 */
    val text: String,
    /** 那条回复的用量;没有 = 没报 */
    val usage: TokenUsage?,
)

/**
 * 任务看板要的东西,都在任务流([TaskStream])之上:取过的整份卡(详情页用)、底部弹层的步全文、
 * 停止与翻页的动作、本地提示。列表状态与流本身在 [tasks] 与 [health] 里,视图只读。
 */
class TaskBoardModel(
    private val scope: CoroutineScope,
    private val stream: TaskStream,
) {
    /** 看板的列表状态(手里的一批卡 + 翻出来的更早已结束卡) */
    val tasks: StateFlow<TaskState> get() = stream.tasks

    /** 任务流的健康度 */
    val health: StateFlow<TaskStream.Health> get() = stream.health

    private val _notice = MutableStateFlow<TaskNotice?>(null)

    /** 现在的本地提示;下一次动作或点了它就收 */
    val notice: StateFlow<TaskNotice?> = _notice.asStateFlow()

    private val _details = MutableStateFlow<Map<String, TaskCard>>(emptyMap())

    /** 取过的整份卡,按任务号;详情页先拿它,没有就先用流上的卡(步进与「走了一步」只带最近 20 个)垫着 */
    val details: StateFlow<Map<String, TaskCard>> = _details.asStateFlow()

    private val _stepDetail = MutableStateFlow<TaskStepDetail?>(null)

    /** 底部弹层:点开的那一步全文;null = 收着 */
    val stepDetail: StateFlow<TaskStepDetail?> = _stepDetail.asStateFlow()

    /** 翻页一次只翻一页 */
    private val loadingOlder = AtomicBoolean(false)

    /** details 与 stepDetail 的改动都在这把锁里做(init 的协程在 Main.immediate 下会随构造当场跑起来,锁要在 init 之前就绪) */
    private val detailsLock = Any()

    init {
        // 流上的卡比手里整份新的话,把详情页那份也跟上:其余字段以流上的为准,
        // 步进与经手两边并起来(流上只带最近的一截,详情页要保全的)
        scope.launch {
            stream.tasks.collect { state -> refreshDetails(state) }
        }
    }

    private val _detailMisses = MutableStateFlow<Set<String>>(emptySet())

    /** 整份没取到的任务号(详情页用它把「正在取全部」那句换成如实的话);取到了就摘掉 */
    val detailMisses: StateFlow<Set<String>> = _detailMisses.asStateFlow()

    /** 点开一张卡:取整份(全部步进);详情页开着时也会因流上的更新被 [refreshDetails] 跟上 */
    fun openTask(taskId: String) {
        _notice.value = null
        scope.launch {
            when (val outcome = stream.getTask(taskId)) {
                is TaskStream.TaskOutcome.Loaded ->
                    synchronized(detailsLock) {
                        _details.value = _details.value + (taskId to outcome.card)
                        _detailMisses.value = _detailMisses.value - taskId
                    }

                TaskStream.TaskOutcome.NoSuchTask -> {
                    synchronized(detailsLock) { _detailMisses.value = _detailMisses.value + taskId }
                    _notice.value = TaskNotice.NoSuchTask
                }

                TaskStream.TaskOutcome.Failed -> {
                    synchronized(detailsLock) { _detailMisses.value = _detailMisses.value + taskId }
                    _notice.value = TaskNotice.DetailFailed
                }
            }
        }
    }

    /** 点一步(带 call_id 的才能点):取全文,底部弹层显示;再点别的步换内容,收掉置 null */
    fun openStep(
        taskId: String,
        callId: String,
    ) {
        if (callId.isEmpty()) return
        _notice.value = null
        scope.launch {
            synchronized(detailsLock) { _stepDetail.value = TaskStepDetail(loading = true, text = "", usage = null) }
            when (val outcome = stream.getStepDetail(taskId, callId)) {
                is TaskStream.StepOutcome.Loaded ->
                    synchronized(detailsLock) {
                        _stepDetail.value = TaskStepDetail(loading = false, text = outcome.text, usage = outcome.usage)
                    }

                TaskStream.StepOutcome.Unavailable -> {
                    closeStep()
                    _notice.value = TaskNotice.StepUnavailable
                }

                TaskStream.StepOutcome.NoSuchTask -> {
                    closeStep()
                    _notice.value = TaskNotice.NoSuchTask
                }

                TaskStream.StepOutcome.Failed -> {
                    closeStep()
                    _notice.value = TaskNotice.StepFailed
                }
            }
        }
    }

    /** 收掉步全文的弹层 */
    fun closeStep() {
        synchronized(detailsLock) { _stepDetail.value = null }
    }

    private val _stopping = MutableStateFlow<Set<String>>(emptySet())

    /** 停止发出去了、回应还没回来的任务号;这期间它的停止键点不了 */
    val stopping: StateFlow<Set<String>> = _stopping.asStateFlow()

    /** 卡上的停止:停成了没有提示(卡自己经流进「已停止」),没停成给一句 */
    fun stop(taskId: String) {
        if (taskId in _stopping.getAndUpdate { it + taskId }) return
        _notice.value = null
        scope.launch {
            try {
                when (stream.stopTask(taskId)) {
                    TaskStream.StopOutcome.Stopped -> Unit

                    TaskStream.StopOutcome.NoSuchTask -> _notice.value = TaskNotice.StopNoSuchTask

                    TaskStream.StopOutcome.TaskFinished -> _notice.value = TaskNotice.StopTaskFinished

                    TaskStream.StopOutcome.Failed -> _notice.value = TaskNotice.StopFailed
                }
            } finally {
                _stopping.update { it - taskId }
            }
        }
    }

    /** 「更早的已结束任务」翻一页;没有可翻的就一声不响,翻页期间不重复触发,游标过期由 [TaskStream.listFinished] 自己接 */
    fun loadOlderFinished() {
        if (!stream.tasks.value.canPageFinished) return
        if (!loadingOlder.compareAndSet(false, true)) return
        scope.launch {
            try {
                _notice.value = null
                if (stream.listFinished() is TaskStream.PageOutcome.Failed) {
                    _notice.value = TaskNotice.PageFailed
                }
            } finally {
                loadingOlder.set(false)
            }
        }
    }

    /** 点了提示那行:收掉 */
    fun dismissNotice() {
        _notice.value = null
    }

    /** 不再是原来那台 Mac 了:取过的详情、开着的弹层、提示都收掉 */
    fun forget() {
        synchronized(detailsLock) {
            _details.value = emptyMap()
            _detailMisses.value = emptySet()
            _stepDetail.value = null
        }
        _notice.value = null
    }

    /** 流上的卡有比详情新的:并进去(步进与经手取两份的并集,其余字段以流上的为准) */
    private fun refreshDetails(state: TaskState) {
        synchronized(detailsLock) {
            var details = _details.value
            for ((taskId, detail) in details) {
                val fresh =
                    state.cards.firstOrNull { it.taskId == taskId }
                        ?: state.olderFinished.firstOrNull { it.taskId == taskId }
                if (fresh != null && fresh.version > detail.version) {
                    details = details + (taskId to mergeTask(detail, fresh))
                }
            }
            _details.value = details
        }
    }
}

/**
 * 流上的一份(updated,步进与「走了一步」的经手只带最近 20 个)并到详情那份上:其余字段以流上的为准,
 * 步进与经手各取两份按 seq 的并集(旧 → 新)——详情里更早的留着,流上新增的接上。
 */
fun mergeTask(
    detail: TaskCard,
    update: TaskCard,
): TaskCard =
    update
        .toBuilder()
        .clearSteps()
        .addAllSteps(unionBySeq(detail.stepsList, update.stepsList) { it.seq })
        .clearHandlings()
        .addAllHandlings(unionBySeq(detail.handlingsList, update.handlingsList) { it.seq })
        .build()

/** 两份按 seq 的并集,按 seq 升序;同一个 seq 以 [newer] 的为准 */
private fun <T> unionBySeq(
    older: List<T>,
    newer: List<T>,
    seq: (T) -> Long,
): List<T> {
    val have = newer.map(seq).toHashSet()
    return (older.filterNot { seq(it) in have } + newer).sortedBy(seq)
}

// ── 卡上的几处显示,与 Mac 同一口径(TaskFeedBridge 的 TaskUsageLine、TokenCount) ──

/** token 数的短写:K / M,两位有效数字(全应用只留这一种写法,与模型窗口的 128K、1M 一致) */
fun tokenCountShort(tokens: Long): String {
    if (tokens < 1_000) return tokens.toString()
    val millions = round(tokens / 100_000.0) / 10
    if (millions >= 1) return trimmed(millions, "M")
    val thousands = round(tokens / 100.0) / 10
    return trimmed(thousands, "K")
}

private fun trimmed(
    value: Double,
    unit: String,
): String = if (value == value.roundToLong().toDouble()) "${value.toLong()}$unit" else "$value$unit"

/** 卡上的用量一行:「token 输入 28K(缓存 72%)· 输出 3K」;没报不出 */
fun taskUsageLine(usage: TokenUsage): String {
    val cached =
        if (usage.hasCachedInput() && usage.input > 0) {
            val percent = kotlin.math.round(usage.cachedInput * 100.0 / usage.input).toLong()
            "(缓存 $percent%)"
        } else {
            ""
        }
    return "token 输入 ${tokenCountShort(usage.input)}$cached· 输出 ${tokenCountShort(usage.output)}"
}

/** 弹层里一步的用量一行;口径同卡上,只是没有任务的总量 */
fun stepUsageLine(usage: TokenUsage): String = "token 输入 ${tokenCountShort(usage.input)}· 输出 ${tokenCountShort(usage.output)}"

/** 一段时长的人话:秒、分秒、时分,「3 分 12 秒」这样 */
fun durationText(milliseconds: Long): String {
    val totalSeconds = milliseconds / 1_000
    val hours = totalSeconds / 3_600
    val minutes = (totalSeconds % 3_600) / 60
    val seconds = totalSeconds % 60
    return when {
        hours > 0 -> "$hours 时 $minutes 分"
        minutes > 0 -> "$minutes 分 $seconds 秒"
        else -> "$seconds 秒"
    }
}

private val timeFormat = DateTimeFormatter.ofPattern("MM-dd HH:mm")

/** 一个时刻的人话:「12-21 14:05」(本机时区) */
fun instantText(epochMs: Long): String =
    if (epochMs <= 0) "" else timeFormat.format(Instant.ofEpochMilli(epochMs).atZone(ZoneId.systemDefault()))

/**
 * 卡上的那行时间:在跑的报已跑多久,跑完的报用时;没有起止时刻的(刚派出去、还没开工)报派的时刻。
 * `now` 是本机此刻(epoch 毫秒)。
 */
fun cardTimeLine(card: TaskCard, now: Long): String =
    when {
        card.startedAtMs > 0 && card.endedAtMs > 0 -> "用时 ${durationText(card.endedAtMs - card.startedAtMs)}"
        card.startedAtMs > 0 -> "已跑 ${durationText((now - card.startedAtMs).coerceAtLeast(0))}"
        card.dispatchedAtMs > 0 -> "派于 ${instantText(card.dispatchedAtMs)}"
        else -> ""
    }

/**
 * 任务种类的叫法,用出厂身份说明里的话(Sources/Session/AgentProfile.swift);
 * rewrite 是老安装升级后留下的身份,也认。认不得的种类不写:种类 id 是内部名。
 */
fun taskKindLabel(kind: String): String =
    when (kind) {
        "desktop" -> "操作电脑"
        "rewrite" -> "改写"
        else -> ""
    }

/**
 * 经手那一笔的「谁」:卡上给的是事件来源的节点名。主 Agent 写「Vela」,干活的沿用种类的叫法,
 * 几个入口照 Mac 的来源标签;认不得的不写。
 */
fun actorLabel(actor: String): String =
    when (actor) {
        "main" -> "Vela"
        "voice" -> "语音"
        "keyboard" -> "打字"
        "schedule" -> "定时"
        "webhook" -> "Webhook"
        else -> taskKindLabel(actor)
    }

/** 卡的元信息一行:第几轮(接着做过的)· 类型 · 步数 · 用时(空的字段略去) */
fun taskMetaLine(
    card: TaskCard,
    now: Long,
): String =
    listOf(
        if (card.round > 1) "第 ${card.round} 轮" else "",
        taskKindLabel(card.kind),
        if (card.stepCount > 0) "${card.stepCount} 步" else "",
        cardTimeLine(card, now),
    ).filter { it.isNotEmpty() }.joinToString(" · ")
