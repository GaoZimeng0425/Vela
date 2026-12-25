package com.gaozimeng.vela.android.service

import android.app.Activity
import android.app.KeyguardManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import com.gaozimeng.vela.android.proto.ApprovalDecision

/**
 * Android 11 上通知的「放行」:一个透明、不导出的页,让系统解锁,只在解锁成功的回调里发。
 * 取消、出错、超时、页被重建都不发。本来就解着锁、或手机没设锁屏密码的,直接发。
 */
class ApprovalUnlockActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    private var asked = false
    private var settled = false

    private val action: ApprovalAction? by lazy {
        ApprovalAction.from(intent)?.takeIf { it.decision == ApprovalDecision.APPROVAL_DECISION_ALLOW }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 系统重建出来的页不代表用户又点了一次
        if (savedInstanceState != null || action == null) settle()
    }

    // 页要露出来了才请得动解锁,所以放在这里
    override fun onResume() {
        super.onResume()
        if (asked || settled) return
        asked = true
        val keyguard = getSystemService(KeyguardManager::class.java)
        if (!keyguard.isDeviceSecure || (!keyguard.isKeyguardLocked && !keyguard.isDeviceLocked)) {
            send()
            return
        }
        handler.postDelayed(::settle, UNLOCK_WAIT_MS)
        keyguard.requestDismissKeyguard(
            this,
            object : KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() {
                    if (keyguard.isDeviceLocked) settle() else send()
                }

                override fun onDismissCancelled() = settle()

                override fun onDismissError() = settle()
            },
        )
    }

    override fun onDestroy() {
        settled = true
        handler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    private fun send() {
        if (settled) return
        action?.let(::answerFromNotification)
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
