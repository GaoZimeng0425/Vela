package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/**
 * 「现在」条写什么、「现在」面板怎么分节(docs/design/task-card.md「手机上的任务」)。纯函数:
 * 都从任务流手里的卡与挂着的放行现算,不另存。
 */
enum class NowTone {
    Working,

    /** 有事等放行 */
    Waiting,

    /** 连不上:停在那一刻的进度 */
    Stalled,
    Done,
    Failed,
}

/** 条上的那一行。[taskId] 为空是主 Agent 自己在问;[badge] 是右边那几个字,没有就是空的 */
data class NowLine(
    val taskId: String,
    val title: String,
    val detail: String,
    val tone: NowTone,
    val badge: String,
)

/** 面板的三节 */
data class NowSections(
    val waiting: List<TaskCard>,
    val working: List<TaskCard>,
    val done: List<TaskCard>,
)

/**
 * 条上写哪一行;没有在做的、没有等的、也没有刚做完的就是 null。先后:等你 > 刚做完([finished]) > 连不上 > 在做。
 * 在做的几件里写 [keep](条上正盯着的那件,还没结束才算),没有就写最近走过一步的那件。
 */
fun nowLine(
    cards: List<TaskCard>,
    pending: List<ApprovalRequest>,
    offline: Boolean = false,
    finished: TaskCard? = null,
    keep: String? = null,
    /** 点过放行、卡还写着等放行的那些([answeredTasks]):不算在等 */
    answered: Set<String> = emptySet(),
): NowLine? {
    val unfinished = cards.filterNot { it.column.isFinished() }
    val awaiting = unfinished.filter { it.column == TaskColumn.TASK_COLUMN_AWAITING_APPROVAL && it.taskId !in answered }
    val waiting = waitingCount(cards, pending, answered)
    if (waiting > 0 && !offline) return waitingLine(cards, pending, awaiting, "等你 $waiting")
    if (finished != null) return finishedLine(finished)
    val latest = unfinished.firstOrNull { it.taskId == keep } ?: unfinished.maxByOrNull(::progressAtMs) ?: return null
    val step =
        TaskLineage(cards).kinship(latest).waitingLine
            ?: currentStepText(latest)
            ?: if (latest.taskId in answered) "已放行" else latest.columnLabel
    val atMs = progressAtMs(latest)
    return NowLine(
        taskId = latest.taskId,
        title = taskName(latest),
        detail = if (offline && atMs > 0) "停在 ${clockText(atMs)} · $step" else step,
        tone = if (offline) NowTone.Stalled else NowTone.Working,
        badge = "${unfinished.size} 件",
    )
}

/** 在等用户点头的有几件,条与面板同一个数:挂着的按请求编号算,加上卡写着等放行、却还没有请求到手的任务 */
fun waitingCount(
    cards: List<TaskCard>,
    pending: List<ApprovalRequest>,
    answered: Set<String>,
): Int {
    val asked = pending.mapTo(HashSet()) { it.taskId }
    val unasked =
        cards.count {
            it.column == TaskColumn.TASK_COLUMN_AWAITING_APPROVAL && it.taskId !in answered && it.taskId !in asked
        }
    return pending.distinctBy { it.requestId }.size + unasked
}

private fun waitingLine(
    cards: List<TaskCard>,
    pending: List<ApprovalRequest>,
    awaiting: List<TaskCard>,
    badge: String,
): NowLine {
    val request = pending.firstOrNull()
    val taskId = request?.taskId ?: awaiting.first().taskId
    val card = cards.firstOrNull { it.taskId == taskId }
    val title = card?.let(::taskName) ?: request?.taskInstruction?.ifBlank { null } ?: "Vela"
    val question = request?.question?.lineSequence()?.firstOrNull()
    return NowLine(taskId, title, question ?: "等你点头", NowTone.Waiting, badge)
}

/** 做完时的那一句:结论或失败那句的第一行 */
private fun finishedLine(card: TaskCard): NowLine {
    val failed = card.column == TaskColumn.TASK_COLUMN_FAILED
    val said = if (card.hasFailure()) card.failure.text else card.conclusion
    val detail = said.lineSequence().firstOrNull { it.isNotBlank() } ?: card.columnLabel
    return NowLine(card.taskId, taskName(card), detail, if (failed) NowTone.Failed else NowTone.Done, "")
}

/** [wasUnfinished] 里有哪一件现在结束了;打开时本来就结束着的不算 */
fun justFinished(
    wasUnfinished: Set<String>,
    cards: List<TaskCard>,
): TaskCard? = cards.filter { it.taskId in wasUnfinished && it.column.isFinished() }.maxByOrNull { it.endedAtMs }

/**
 * 答过了、卡还没从「等放行」挪走的任务号:扣着撤回的那几秒([held])、发出去或别处先答以后结局与卡各走各的流
 * ([ended] 是刚结束那几张的任务号),这期间都不再算「等你」,卡上也不写「等放行」。
 * 撤回了(又挂回 [pending])、卡挪走了就不在里头。[previous] 是上一次算的。
 */
fun answeredTasks(
    previous: Set<String>,
    cards: List<TaskCard>,
    pending: List<ApprovalRequest>,
    held: List<ApprovalRequest>,
    ended: List<String> = emptyList(),
): Set<String> {
    val awaiting = cards.filter { it.column == TaskColumn.TASK_COLUMN_AWAITING_APPROVAL }.mapTo(HashSet()) { it.taskId }
    val kept = previous.filter { it in awaiting } + held.map { it.taskId } + ended.filter { it in awaiting }
    return kept.toSet() - pending.mapTo(HashSet()) { it.taskId }
}

/** 面板分节:等你(挂着放行或在等放行)、在做、刚做完(最近结束的在前)。[asked] 是挂着放行的任务号 */
fun nowSections(
    cards: List<TaskCard>,
    asked: Set<String>,
): NowSections {
    val (done, unfinished) = cards.partition { it.column.isFinished() }
    val (waiting, working) =
        unfinished.partition { it.taskId in asked || it.column == TaskColumn.TASK_COLUMN_AWAITING_APPROVAL }
    return NowSections(waiting, working, done.sortedByDescending { it.endedAtMs })
}

/** 这件任务的进度停在哪一刻:最后一步,没有步就是开工、派出的时刻 */
private fun progressAtMs(card: TaskCard): Long =
    card.stepsList.lastOrNull()?.atMs ?: maxOf(card.startedAtMs, card.dispatchedAtMs)

private val clockFormat = DateTimeFormatter.ofPattern("HH:mm")

/** 「14:05」(本机时区) */
fun clockText(epochMs: Long): String = clockFormat.format(Instant.ofEpochMilli(epochMs).atZone(ZoneId.systemDefault()))
