package com.gaozimeng.vela.android.service

import android.app.Activity
import android.app.KeyguardManager
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import com.gaozimeng.vela.android.MainActivity
import com.gaozimeng.vela.android.R
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.proto.ApprovalDecision

/**
 * Android 11 上通知的「允许」:一个透明、不导出的页,让系统解锁,解锁了才发。
 * 取消、出错(且还锁着)、超时、页被重建都不发,并在通知上说;等解锁时又点了别的按钮,这次作废。
 *
 * 不管点的时候锁没锁着,能直接发的只有横幅那一行放得下整条命令、又没有看不见的字符的;
 * 别的改开 App 到那张卡,看全了再点「允许」。
 */
class ApprovalUnlockActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    private var asked = false
    private var settled = false

    /** 这次点的编号;后面又点过就作废。重建出来的页没有 */
    private var ticket: Int? = null

    private val action: ApprovalAction? by lazy {
        ApprovalAction.from(intent)?.takeIf { it.decision == ApprovalDecision.APPROVAL_DECISION_ALLOW }
    }

    private val keyguard by lazy { getSystemService(KeyguardManager::class.java) }

    private val locked get() = keyguard.isKeyguardLocked || keyguard.isDeviceLocked

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 系统重建出来的页不代表用户又点了一次
        val tapped = action
        if (savedInstanceState != null || tapped == null) {
            giveUp()
        } else {
            ticket = center.tapped(tapped.requestId)
        }
    }

    private val center get() = (application as VelaApplication).approvals

    private val superseded: Boolean
        get() {
            val id = action?.requestId ?: return false
            return ticket?.let { !center.isLatestTap(id, it) } == true
        }

    // 页要露出来了才请得动解锁,所以放在这里
    override fun onResume() {
        super.onResume()
        if (asked || settled) return
        asked = true
        when {
            !locked -> sendOrOpenCard()
            !keyguard.isDeviceSecure -> sendOrOpenCard()
            else -> askToUnlock()
        }
    }

    private fun askToUnlock() {
        handler.postDelayed(::giveUp, UNLOCK_WAIT_MS)
        keyguard.requestDismissKeyguard(
            this,
            object : KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() {
                    if (keyguard.isDeviceLocked) giveUp() else sendOrOpenCard()
                }

                override fun onDismissCancelled() = giveUp()

                override fun onDismissError() = unlockFailed()
            },
        )
    }

    /** 系统可能先解了锁才开这一页,请解锁那一步回「出错」:已经解开的照发 */
    internal fun unlockFailed() {
        if (locked) giveUp() else sendOrOpenCard()
    }

    override fun onDestroy() {
        settled = true
        handler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    private fun sendOrOpenCard() {
        if (settled) return
        val tapped = action
        if (tapped == null || superseded) return settle()
        val id = tapped.requestId
        val card = center.state.value.pending.firstOrNull { it.requestId == id }
        if (card != null && !card.hasHiddenChars() && fitsOneLine(this, askedText(card))) {
            ticket?.let { answerFromNotification(tapped, it) }
            return settle()
        }
        sayNotSent(id, R.string.notification_approval_look)
        startActivity(
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(ApprovalWatchService.EXTRA_APPROVAL_ID, id),
        )
        settle()
    }

    /** 没发:在通知上说 */
    private fun giveUp() {
        if (settled) return
        if (!superseded) action?.let { sayNotSent(it.requestId, R.string.notification_approval_not_unlocked) }
        settle()
    }

    private fun settle() {
        settled = true
        handler.removeCallbacksAndMessages(null)
        finish()
    }

    private companion object {
        /** 解锁界面最多等这么久,过了就当没点过 */
        const val UNLOCK_WAIT_MS = 60_000L
    }
}
