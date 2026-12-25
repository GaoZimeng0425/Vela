package com.gaozimeng.vela.android.service

import android.content.Intent
import android.net.Uri
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import java.security.MessageDigest

/**
 * 通知上的一粒按钮答的是什么:决定、请求编号、按钮做出来时卡上内容的指纹。
 * 三样都写在 intent 的 data 里——系统按 data 区分 PendingIntent,两张卡的按钮不会互相覆盖。
 */
data class ApprovalAction(
    val decision: ApprovalDecision,
    val requestId: String,
    val fingerprint: String,
) {
    fun toUri(): Uri =
        Uri
            .Builder()
            .scheme(SCHEME)
            .authority(if (decision == ApprovalDecision.APPROVAL_DECISION_ALLOW) ALLOW else DENY)
            .appendPath(requestId)
            .appendPath(fingerprint)
            .build()

    companion object {
        private const val SCHEME = "vela-approval"
        private const val ALLOW = "allow"
        private const val DENY = "deny"

        /** 通知上只有拒绝与放行两种;认不出的一律 null */
        fun from(intent: Intent?): ApprovalAction? {
            val uri = intent?.data?.takeIf { it.scheme == SCHEME } ?: return null
            val decision =
                when (uri.authority) {
                    ALLOW -> ApprovalDecision.APPROVAL_DECISION_ALLOW
                    DENY -> ApprovalDecision.APPROVAL_DECISION_DENY
                    else -> return null
                }
            val (requestId, fingerprint) = uri.pathSegments.takeIf { it.size == 2 } ?: return null
            return ApprovalAction(decision, requestId, fingerprint)
        }
    }
}

internal fun parseApprovalAction(intent: Intent?): ApprovalAction? = ApprovalAction.from(intent)

/** 卡上内容的指纹:点按钮时内容和做按钮时不一样就不发 */
internal fun fingerprintOf(card: ApprovalRequest): String =
    MessageDigest
        .getInstance("SHA-256")
        .digest(card.toByteArray())
        .take(16)
        .joinToString("") { "%02x".format(it) }
