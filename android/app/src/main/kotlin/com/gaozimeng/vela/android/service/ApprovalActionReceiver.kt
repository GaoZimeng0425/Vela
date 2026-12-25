package com.gaozimeng.vela.android.service

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.proto.ApprovalDecision
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 通知按钮直达的接收器(不导出):拒绝不用解锁;放行只在 Android 12 起走这里(系统已经要过解锁),
 * 设备还锁着的一律不发。更早的版本放行只走 [ApprovalUnlockActivity]。
 */
class ApprovalActionReceiver : BroadcastReceiver() {
    override fun onReceive(
        context: Context,
        intent: Intent,
    ) {
        val action = ApprovalAction.from(intent) ?: return
        if (action.decision == ApprovalDecision.APPROVAL_DECISION_ALLOW && !mayAllow(context)) {
            Log.w("VelaApproval", "通知上的放行没有经过解锁,不发")
            return
        }
        val sending = context.answerFromNotification(action)
        // 系统只给接收器十秒左右;到点先交差,发送在应用的作用域里接着跑
        val pending = goAsync() ?: return
        (context.applicationContext as VelaApplication).appScope.launch {
            withTimeoutOrNull(RECEIVER_WAIT_MS) { sending.join() }
            pending.finish()
        }
    }

    private fun mayAllow(context: Context): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            !context.getSystemService(KeyguardManager::class.java).isDeviceLocked

    private companion object {
        const val RECEIVER_WAIT_MS = 9_000L
    }
}
