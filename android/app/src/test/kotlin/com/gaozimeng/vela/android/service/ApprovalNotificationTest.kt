package com.gaozimeng.vela.android.service

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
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
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

private val ALLOW = ApprovalDecision.APPROVAL_DECISION_ALLOW
private val DENY = ApprovalDecision.APPROVAL_DECISION_DENY

/** 锁屏上的放行通知:按钮绑死那张卡,放行要先解锁,拒绝不用 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class ApprovalNotificationTest {
    private class Answerer : ApprovalAnswerer {
        override val state = MutableStateFlow(ApprovalState())
        val answers = mutableListOf<Pair<String, ApprovalDecision>>()
        var outcome = AnswerOutcome.Delivered

        override suspend fun answer(
            requestId: String,
            decision: ApprovalDecision,
        ): AnswerOutcome {
            answers += requestId to decision
            return outcome
        }
    }

    private val app = ApplicationProvider.getApplicationContext<VelaApplication>()
    private val answerer = Answerer()
    private val notifier = AndroidApprovalsNotifier(app)
    private val manager = app.getSystemService(NotificationManager::class.java)
    private val keyguard = shadowOf(app.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager)

    private val deadline = System.currentTimeMillis() + 30 * 60_000

    @After
    fun tearDown() {
        app.approvals.detach()
        NotificationClaims.clear()
        manager.cancelAll()
    }

    private fun card(
        id: String,
        command: String = "git push origin develop",
    ) = approvalRequest(id)
        .toBuilder()
        .setTaskInstruction("推送代码")
        .setQuestion("要跑一条命令,可以吗?")
        .setCommand(command)
        .setDeadlineMs(deadline)
        .build()

    private fun ask(vararg cards: ApprovalRequest) {
        answerer.state.value = ApprovalState(pending = cards.toList())
        app.approvals.attach(answerer)
        idle()
    }

    private fun idle() = shadowOf(Looper.getMainLooper()).idle()

    private fun posted(): List<Notification> = shadowOf(manager).allNotifications

    private fun Notification.action(label: String) = actions.single { it.title.toString() == label }.actionIntent

    private fun Notification.text(key: String) = extras.getCharSequence(key)?.toString().orEmpty()

    private fun saved(pendingIntent: android.app.PendingIntent): Intent = shadowOf(pendingIntent).savedIntent

    private fun lock(secure: Boolean = true) {
        keyguard.setIsDeviceSecure(secure)
        keyguard.setIsDeviceLocked(secure)
        keyguard.setKeyguardLocked(true)
    }

    private fun unlockScreen(intent: Intent) =
        Robolectric.buildActivity(ApprovalUnlockActivity::class.java, intent).setup().also { idle() }

    private fun receive(intent: Intent) {
        ApprovalActionReceiver().onReceive(app, intent)
        idle()
    }

    @Test
    fun theNotificationSaysWhatAndShowsTheCommandWithTwoButtons() {
        notifier.show(card("a"))

        val n = posted().single()
        assertEquals("推送代码", n.text(Notification.EXTRA_TITLE))
        val big = n.text(Notification.EXTRA_BIG_TEXT)
        assertTrue(big, "要跑一条命令,可以吗?" in big && "git push origin develop" in big)
        assertEquals(listOf("拒绝", "放行"), n.actions.map { it.title.toString() })
    }

    @Test
    fun aCommandTooLongToShowCannotBeAllowedFromTheNotification() {
        notifier.show(card("a", command = (1..20).joinToString("\n") { "line $it" }))

        val n = posted().single()
        assertEquals(listOf("拒绝"), n.actions.map { it.title.toString() })
        assertTrue("点开" in n.text(Notification.EXTRA_BIG_TEXT))
    }

    @Test
    fun everyButtonIsImmutableAndBoundToItsOwnCard() {
        notifier.show(card("a"))
        notifier.show(card("b"))
        val intents = posted().flatMap { n -> n.actions.map { it.actionIntent } }

        assertEquals(4, intents.map { saved(it).dataString }.distinct().size)
        intents.forEach { assertTrue(shadowOf(it).isImmutable) }
        ask(card("a"), card("b"))
        val first = posted().first { "a" == parseApprovalAction(saved(it.action("拒绝")))?.requestId }
        receive(saved(first.action("拒绝")))
        assertEquals(listOf("a" to DENY), answerer.answers)
    }

    @Test
    fun denyNeedsNoUnlockAndTheNotificationTurnsIntoAShortResult() {
        ask(card("a"))
        notifier.show(card("a"))
        lock()

        receive(saved(posted().single().action("拒绝")))

        assertEquals(listOf("a" to DENY), answerer.answers)
        val n = posted().single()
        assertEquals("已拒绝", n.text(Notification.EXTRA_TEXT))
        assertEquals(2_000L, n.timeoutAfter)
        // Mac 随后送来结局、撤卡:结果那一句不被立刻撤掉
        notifier.withdraw("a")
        assertEquals(1, posted().size)
    }

    @Test
    fun aForgedOrStaleButtonDoesNothing() {
        ask(card("a"))
        notifier.show(card("a"))
        val real = saved(posted().single().action("放行"))
        val forged = Intent(real).setData(real.data!!.buildUpon().path("/nope/0000").build())
        unlockScreen(forged)
        ask(card("a", command = "rm -rf /"))
        unlockScreen(real)

        assertEquals(emptyList<Any>(), answerer.answers)
        assertTrue("内容变了" in posted().single().text(Notification.EXTRA_BIG_TEXT))
    }

    @Test
    fun onALockedPhoneAllowWaitsForTheUnlock() {
        ask(card("a"))
        notifier.show(card("a"))
        lock()

        val activity = unlockScreen(saved(posted().single().action("放行")))
        assertEquals("还没解锁就不发", emptyList<Any>(), answerer.answers)

        keyguard.setIsDeviceLocked(false)
        keyguard.setKeyguardLocked(false)
        idle()

        assertEquals(listOf("a" to ALLOW), answerer.answers)
        assertTrue(activity.get().isFinishing)
        assertEquals("已放行,接着干了", posted().single().text(Notification.EXTRA_TEXT))
    }

    @Test
    fun cancellingTheUnlockSendsNothing() {
        ask(card("a"))
        notifier.show(card("a"))
        lock()
        val activity = unlockScreen(saved(posted().single().action("放行")))

        // 影子实现:再设一次「锁着」就是用户取消了解锁
        keyguard.setKeyguardLocked(true)
        idle()

        assertEquals(emptyList<Any>(), answerer.answers)
        assertTrue(activity.get().isFinishing)
        assertNotNull(posted().single().actions)
    }

    @Test
    fun noUnlockInTimeSendsNothingEvenIfItComesLate() {
        ask(card("a"))
        notifier.show(card("a"))
        lock()
        val activity = unlockScreen(saved(posted().single().action("放行")))

        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMinutes(2))
        assertTrue(activity.get().isFinishing)
        keyguard.setIsDeviceLocked(false)
        keyguard.setKeyguardLocked(false)
        idle()

        assertEquals(emptyList<Any>(), answerer.answers)
    }

    @Test
    fun anUnlockedOrUnsecuredPhoneAllowsStraightAway() {
        ask(card("a"), card("b"))
        notifier.show(card("a"))
        unlockScreen(saved(posted().single().action("放行")))
        manager.cancelAll()
        notifier.show(card("b"))
        lock(secure = false)
        unlockScreen(saved(posted().single().action("放行")))

        assertEquals(listOf("a" to ALLOW, "b" to ALLOW), answerer.answers)
    }

    /** Android 11 上放行只走解锁页:往接收器里塞放行不起作用 */
    @Test
    fun theReceiverDoesNotAllowOnAndroid11() {
        ask(card("a"))
        notifier.show(card("a"))

        receive(saved(posted().single().action("放行")))

        assertEquals(emptyList<Any>(), answerer.answers)
    }

    @Config(sdk = [35])
    @Test
    fun fromAndroid12TheSystemAsksForTheUnlockAndALockedDeviceStillSendsNothing() {
        ask(card("a"))
        notifier.show(card("a"))
        val notification = posted().single()
        val allow = notification.actions.single { it.title.toString() == "放行" }
        assertTrue(allow.isAuthenticationRequired)
        assertFalse(notification.actions.single { it.title.toString() == "拒绝" }.isAuthenticationRequired)

        lock()
        receive(saved(allow.actionIntent))
        assertEquals(emptyList<Any>(), answerer.answers)

        keyguard.setIsDeviceLocked(false)
        receive(saved(allow.actionIntent))
        assertEquals(listOf("a" to ALLOW), answerer.answers)
    }

    @Test
    fun aFailedSendKeepsTheNotificationWithTheReasonAndTheButtons() {
        answerer.outcome = AnswerOutcome.Failed
        ask(card("a"))
        notifier.show(card("a"))

        receive(saved(posted().single().action("拒绝")))

        val n = posted().single()
        assertTrue("没送到" in n.text(Notification.EXTRA_BIG_TEXT))
        assertEquals(listOf("拒绝", "放行"), n.actions.map { it.title.toString() })
        assertEquals(0L, n.timeoutAfter)
        // 之后在 Mac 上答了:照旧撤掉
        notifier.withdraw("a")
        assertEquals(0, posted().size)
    }

    @Test
    fun theUnlockPageIsNotExported() {
        val info = app.packageManager.getPackageInfo(app.packageName, 0x1 or 0x2)
        assertFalse(info.activities!!.single { it.name == ApprovalUnlockActivity::class.java.name }.exported)
        assertFalse(info.receivers!!.single { it.name == ApprovalActionReceiver::class.java.name }.exported)
        assertNotEquals(0, info.activities!!.size)
    }
}
