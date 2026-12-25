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
 * Android 11 上通知的「放行」:一个透明、不导出的页,让系统解锁,解锁了才发。
 * 取消、出错(且还锁着)、超时、页被重建都不发,并在通知上说。
 *
 * 点下去时本来就解着锁的,看到的可能只是一行的横幅:那一行放不下整条命令的不发,改开 App 到那张卡。
 * 锁屏上按钮只出在展开的通知里,那里是整段(放不下的不给「放行」)。
 */
class ApprovalUnlockActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    private var asked = false
    private var settled = false

    private val action: ApprovalAction? by lazy {
        ApprovalAction.from(intent)?.takeIf { it.decision == ApprovalDecision.APPROVAL_DECISION_ALLOW }
    }

    private val keyguard by lazy { getSystemService(KeyguardManager::class.java) }

    private val locked get() = keyguard.isKeyguardLocked || keyguard.isDeviceLocked

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 系统重建出来的页不代表用户又点了一次
        if (savedInstanceState != null || action == null) giveUp()
    }

    // 页要露出来了才请得动解锁,所以放在这里
    override fun onResume() {
        super.onResume()
        if (asked || settled) return
        asked = true
        when {
            !locked -> sendOrOpenCard()
            !keyguard.isDeviceSecure -> send()
            else -> askToUnlock()
        }
    }

    private fun askToUnlock() {
        handler.postDelayed(::giveUp, UNLOCK_WAIT_MS)
        keyguard.requestDismissKeyguard(
            this,
            object : KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() {
                    if (keyguard.isDeviceLocked) giveUp() else send()
                }

                override fun onDismissCancelled() = giveUp()

                override fun onDismissError() = unlockFailed()
            },
        )
    }

    /** 系统可能先解了锁才开这一页,请解锁那一步回「出错」:已经解开的照发 */
    internal fun unlockFailed() {
        if (locked) giveUp() else send()
    }

    override fun onDestroy() {
        settled = true
        handler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    private fun sendOrOpenCard() {
        val id = action?.requestId ?: return settle()
        val card = (application as VelaApplication).approvals.state.value.pending.firstOrNull { it.requestId == id }
        if (card != null && fitsOneLine(this, askedText(card))) {
            send()
            return
        }
        sayNotSent(id, R.string.notification_approval_look)
        startActivity(
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(ApprovalWatchService.EXTRA_APPROVAL_ID, id),
        )
        settle()
    }

    private fun send() {
        if (settled) return
        action?.let(::answerFromNotification)
        settle()
    }

    /** 没发:在通知上说 */
    private fun giveUp() {
        if (settled) return
        action?.let { sayNotSent(it.requestId, R.string.notification_approval_not_unlocked) }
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
