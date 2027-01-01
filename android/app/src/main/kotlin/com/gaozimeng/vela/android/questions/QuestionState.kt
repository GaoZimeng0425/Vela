package com.gaozimeng.vela.android.questions

import com.gaozimeng.vela.android.proto.Question
import com.gaozimeng.vela.android.proto.QuestionEvent
import com.gaozimeng.vela.android.proto.QuestionResolved

/** 提问流归约出的状态:同一时刻最多一张在等。改动只经 [applyEvent](纯函数),规矩照 questions.proto 的注释 */
data class QuestionState(
    val pending: Question? = null,
    /** 刚结束、还在展示结局的那一句;到点由流撤掉 */
    val ending: QuestionEnding? = null,
    /** 本机时刻 − Mac 时刻(毫秒),算剩余时间用 */
    val serverOffsetMs: Long = 0L,
    /** 收到过整份没有:没收到之前「没有在等的」不作数 */
    val synced: Boolean = false,
)

data class QuestionEnding(
    val resolved: QuestionResolved,
    val shownAtMs: Long,
)

/** 把提问流上的一条事件应用在状态上;[receivedAtMs] 是收到这条的本机时刻 */
fun QuestionState.applyEvent(
    event: QuestionEvent,
    receivedAtMs: Long,
): QuestionState {
    val timed = copy(serverOffsetMs = receivedAtMs - event.serverTimeMs)
    return when (event.kindCase) {
        // 整份替换
        QuestionEvent.KindCase.SNAPSHOT ->
            timed.copy(pending = if (event.snapshot.hasPending()) event.snapshot.pending else null, synced = true)

        QuestionEvent.KindCase.PENDING -> timed.copy(pending = event.pending)

        // 按编号撤卡;不是手里这张就忽略
        QuestionEvent.KindCase.RESOLVED ->
            if (pending?.requestId != event.resolved.requestId) {
                timed
            } else {
                timed.copy(pending = null, ending = QuestionEnding(event.resolved, receivedAtMs))
            }

        QuestionEvent.KindCase.KIND_NOT_SET -> timed
    }
}

/** 到点撤结局的展示;撤的还是原来那条才撤 */
fun QuestionState.expireEnding(expired: QuestionEnding): QuestionState = if (ending == expired) copy(ending = null) else this
