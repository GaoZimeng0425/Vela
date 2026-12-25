package com.gaozimeng.vela.android.service

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import com.gaozimeng.vela.android.R
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.proto.ApprovalDecision
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 通知按钮直达的接收器(不导出):拒绝不用解锁;放行只在 Android 12 起走这里(系统已经要过解锁)。
 * 系统可能在锁屏收起之前就发广播,所以设备还锁着时等它真的解开,等不到就不发、在通知上写明。
 * 更早的版本放行只走 [ApprovalUnlockActivity]。
 */
class ApprovalActionReceiver : BroadcastReceiver() {
    override fun onReceive(
        context: Context,
        intent: Intent,
    ) {
        val action = ApprovalAction.from(intent) ?: return
        val allow = action.decision == ApprovalDecision.APPROVAL_DECISION_ALLOW
        if (allow && Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            Log.w("VelaApproval", "这个版本的放行要经解锁页,接收器里的不发")
            return
        }
        val app = context.applicationContext as VelaApplication
        // 点的这一下就记上:还在等解锁的放行,后面又点了别的就作废
        val ticket = app.approvals.tapped(action.requestId)
        val pending = goAsync()
        app.appScope.launch {
            try {
                // 系统只给接收器十秒左右;到点先交差,发送在应用的作用域里接着跑
                withTimeoutOrNull(RECEIVER_WAIT_MS) {
                    val open = !allow || unlocked(app)
                    when {
                        !app.approvals.isLatestTap(action.requestId, ticket) -> Unit
                        open -> app.answerFromNotification(action, ticket).join()
                        else -> app.sayNotSent(action.requestId, R.string.notification_approval_locked)
                    }
                }
            } finally {
                pending?.finish()
            }
        }
    }

    /** 等到设备真的解开;到点还锁着是 false */
    private suspend fun unlocked(context: Context): Boolean {
        val keyguard = context.getSystemService(KeyguardManager::class.java)
        return withTimeoutOrNull(UNLOCK_WAIT_MS) {
            while (keyguard.isDeviceLocked) delay(UNLOCK_POLL_MS)
            true
        } == true
    }

    private companion object {
        const val RECEIVER_WAIT_MS = 9_000L
        const val UNLOCK_WAIT_MS = 8_000L
        const val UNLOCK_POLL_MS = 200L
    }
}
