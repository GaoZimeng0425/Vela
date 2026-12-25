package com.gaozimeng.vela.android.service

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.approvals.ApprovalAnswerer
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.net.ApprovalStream.AnswerOutcome
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.After
import org.robolectric.Robolectric
import org.robolectric.Shadows.shadowOf
import java.time.Duration

internal val ALLOW = ApprovalDecision.APPROVAL_DECISION_ALLOW
internal val DENY = ApprovalDecision.APPROVAL_DECISION_DENY

/** 通知测试共用的场景:假的放行流、发出去的通知、锁屏、按钮点下去 */
abstract class ApprovalNotificationRig {
    protected class Answerer : ApprovalAnswerer {
        override val state = MutableStateFlow(ApprovalState())
        val answers = mutableListOf<Pair<String, ApprovalDecision>>()
        var outcome = AnswerOutcome.Delivered
        var onAnswer: () -> Unit = {}

        override suspend fun answer(
            requestId: String,
            decision: ApprovalDecision,
        ): AnswerOutcome {
            answers += requestId to decision
            onAnswer()
            return outcome
        }
    }

    protected val app = ApplicationProvider.getApplicationContext<VelaApplication>()
    protected val answerer = Answerer()
    protected val notifier = AndroidApprovalsNotifier(app)
    protected val manager = app.getSystemService(NotificationManager::class.java)
    protected val keyguard = shadowOf(app.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager)

    protected val deadline = System.currentTimeMillis() + 30 * 60_000

    @After
    fun tearDown() {
        app.approvals.detach()
        NotificationClaims.clear()
        manager.cancelAll()
    }

    protected fun card(
        id: String,
        command: String = "git push origin develop",
    ) = approvalRequest(id)
        .toBuilder()
        .setTaskInstruction("推送代码")
        .setQuestion("要跑一条命令,可以吗?")
        .setCommand(command)
        .setDeadlineMs(deadline)
        .build()

    protected fun ask(vararg cards: ApprovalRequest) {
        answerer.state.value = ApprovalState(pending = cards.toList())
        app.approvals.attach(answerer)
        idle()
    }

    protected fun idle() = shadowOf(Looper.getMainLooper()).idle()

    protected fun posted(): List<Notification> = shadowOf(manager).allNotifications

    protected fun Notification.action(label: String) = actions.single { it.title.toString() == label }.actionIntent

    protected fun Notification.text(key: String) = extras.getCharSequence(key)?.toString().orEmpty()

    protected fun saved(pendingIntent: PendingIntent): Intent = shadowOf(pendingIntent).savedIntent

    protected fun lock(secure: Boolean = true) {
        keyguard.setIsDeviceSecure(secure)
        keyguard.setIsDeviceLocked(secure)
        keyguard.setKeyguardLocked(true)
    }

    protected fun unlockScreen(intent: Intent) =
        Robolectric.buildActivity(ApprovalUnlockActivity::class.java, intent).setup().also { idle() }

    protected fun receive(intent: Intent) {
        ApprovalActionReceiver().onReceive(app, intent)
        idle()
    }

    protected fun idleFor(seconds: Long) = shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(seconds))
}
