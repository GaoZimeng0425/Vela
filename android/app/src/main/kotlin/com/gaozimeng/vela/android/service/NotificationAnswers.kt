package com.gaozimeng.vela.android.service

import android.content.Context
import com.gaozimeng.vela.android.R
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.net.ApprovalStream.AnswerOutcome
import com.gaozimeng.vela.android.proto.ApprovalDecision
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
    suspend fun answer(action: ApprovalAction) {
        val id = action.requestId
        if (!NotificationClaims.claim(id)) return
        var keepClaim = false
        try {
            keepClaim = deliver(action)
        } finally {
            if (!keepClaim) NotificationClaims.release(id)
        }
    }

    /** 返回值:通知上摆着结果,卡撤下时别跟着撤 */
    private suspend fun deliver(action: ApprovalAction): Boolean {
        val id = action.requestId
        // 进程刚被按钮叫起来时,放行流还没接上,等一会儿
        val card = center.awaitCard(id, CARD_WAIT_MS)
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

            AnswerOutcome.Failed, AnswerOutcome.NotOffered -> {
                notifier.post(card, text(R.string.notification_approval_undelivered))
                return false
            }

            // 没发:App 里正在答同一张,结局那边说
            null -> {
                notifier.post(card, reason = null)
                return false
            }
        }
        return true
    }

    private fun text(id: Int) = context.getString(id)

    private companion object {
        const val CARD_WAIT_MS = 6_000L
        const val RESULT_SHOWN_MS = 2_000L
        const val EXPIRED_SHOWN_MS = 5_000L
    }
}

/** 在应用级的作用域里发:接收器与解锁页随时会没,发送不跟着它们取消 */
internal fun Context.answerFromNotification(action: ApprovalAction): Job {
    val app = applicationContext as VelaApplication
    val answers = NotificationAnswers(app, app.approvals, AndroidApprovalsNotifier(app))
    return app.appScope.launch { answers.answer(action) }
}
