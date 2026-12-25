package com.gaozimeng.vela.android.service

import android.content.Context
import com.gaozimeng.vela.android.R
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.net.ApprovalStream.AnswerOutcome
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * 通知上点了拒绝或放行(解锁之后):核对那张卡还在等、内容没变、没过期,发出去,
 * 通知换成一句结果;没送到就把那条通知连按钮放回来、写明原因。不扣 3 秒。
 */
internal class NotificationAnswers(
    private val context: Context,
    private val center: ApprovalCenter,
    private val notifier: AndroidApprovalsNotifier,
) {
    /** [ticket] 是点那一下记下的编号([ApprovalCenter.tapped]):发之前又点过别的,这次作废 */
    suspend fun answer(
        action: ApprovalAction,
        ticket: Int,
    ) {
        val id = action.requestId
        // 进程刚被按钮叫起来时,放行流还没接上,等一会儿
        val card = center.awaitCard(id, CARD_WAIT_MS)
        if (!center.isLatestTap(id, ticket)) return
        // 占住放在等卡之后:等着的时候后点的那一下要进得来
        if (!NotificationClaims.claim(id)) return
        var keepClaim = false
        try {
            keepClaim = deliver(action, card)
        } finally {
            if (!keepClaim) NotificationClaims.release(id)
        }
    }

    /** 没发出去:在那张卡的通知上说明,按钮还在;卡已经不在的不再贴回按钮 */
    fun notSent(
        requestId: String,
        reason: Int,
    ) {
        if (requestId in NotificationClaims) return
        val card = waiting(requestId)
        if (card != null) {
            notifier.post(card, text(reason))
        } else if (notifier.isShowing(requestId)) {
            notifier.result(requestId, text(R.string.notification_approval_gone))
        }
    }

    private fun waiting(requestId: String) = center.state.value.pending.firstOrNull { it.requestId == requestId }

    /** 返回值:通知上摆着结果,卡撤下时别跟着撤 */
    private suspend fun deliver(
        action: ApprovalAction,
        card: ApprovalRequest?,
    ): Boolean {
        val id = action.requestId
        if (card == null) {
            notifier.result(id, text(R.string.notification_approval_gone))
            return false
        }
        if (fingerprintOf(card) != action.fingerprint) {
            notifier.post(card, text(R.string.notification_approval_changed))
            return false
        }
        if (action.decision == ApprovalDecision.APPROVAL_DECISION_ALLOW && center.expired(card)) {
            notifier.result(id, text(R.string.notification_approval_expired), EXPIRED_SHOWN_MS)
            return true
        }
        notifier.result(id, text(R.string.notification_approval_sending))
        when (center.sendNow(id, action.decision)) {
            AnswerOutcome.Delivered -> {
                val done =
                    if (action.decision == ApprovalDecision.APPROVAL_DECISION_DENY) {
                        R.string.notification_approval_denied
                    } else {
                        R.string.notification_approval_allowed
                    }
                notifier.result(id, text(done), RESULT_SHOWN_MS)
            }

            AnswerOutcome.Resolved -> notifier.result(id, text(R.string.notification_approval_ended), RESULT_SHOWN_MS)

            // 通知上只有拒绝与放行,给不了范围的那两种到不了这里
            AnswerOutcome.Failed, AnswerOutcome.NotOffered, AnswerOutcome.ConversationNotOffered ->
                return putBack(id, text(R.string.notification_approval_undelivered))

            // 没发:App 里正在答同一张,结局那边说
            null -> return putBack(id, reason = null)
        }
        return true
    }

    /** 把卡的通知连按钮贴回去。发的这会儿卡可能已经结束了(撤通知那次被占着跳过了):那就只说一句、到点收走 */
    private fun putBack(
        requestId: String,
        reason: String?,
    ): Boolean {
        val card = waiting(requestId)
        if (card != null) {
            notifier.post(card, reason)
            return false
        }
        notifier.result(requestId, text(R.string.notification_approval_ended), RESULT_SHOWN_MS)
        return true
    }

    private fun text(id: Int) = context.getString(id)

    private companion object {
        const val CARD_WAIT_MS = 6_000L
        const val RESULT_SHOWN_MS = 2_000L
        const val EXPIRED_SHOWN_MS = 5_000L
    }
}

private fun Context.notificationAnswers(): NotificationAnswers {
    val app = applicationContext as VelaApplication
    return NotificationAnswers(app, app.approvals, AndroidApprovalsNotifier(app))
}

/** 在应用级的作用域里发:接收器与解锁页随时会没,发送不跟着它们取消 */
internal fun Context.answerFromNotification(
    action: ApprovalAction,
    ticket: Int,
): Job {
    val answers = notificationAnswers()
    return (applicationContext as VelaApplication).appScope.launch { answers.answer(action, ticket) }
}

/** 点了通知上的按钮却没发,在通知上说一句为什么 */
internal fun Context.sayNotSent(
    requestId: String,
    reason: Int,
) = notificationAnswers().notSent(requestId, reason)
