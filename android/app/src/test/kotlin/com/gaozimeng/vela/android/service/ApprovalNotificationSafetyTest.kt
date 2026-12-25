package com.gaozimeng.vela.android.service

import android.app.Notification
import android.os.Bundle
import com.gaozimeng.vela.android.MainActivity
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.net.ApprovalStream.AnswerOutcome
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

private val LONG_ONE_LINE = "git log --oneline " + "--author=someone ".repeat(4) + "; rm -rf ~"

/** 没把整条命令摆在眼前就不放行;没发出去的都在通知上说 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-400dpi")
class ApprovalNotificationSafetyTest : ApprovalNotificationRig() {
    private fun allowIntent() = saved(posted().single().action("放行"))

    private fun labels() = posted().single().actions.map { it.title.toString() }

    private fun title() = posted().single().text(Notification.EXTRA_TITLE)

    private fun show(command: String) {
        ask(card("a", command))
        notifier.show(card("a", command))
    }

    private fun openedCard() = shadowOf(app).nextStartedActivity?.getStringExtra(ApprovalWatchService.EXTRA_APPROVAL_ID)

    /** 只问一次的卡没有「只这一次」:通知上只给「拒绝」,同意要点开 App 看着范围选 */
    @Test
    fun aCardAskedOnlyOnceCannotBeAllowedFromTheNotification() {
        val once = card("a", "git status").toBuilder().setOnceNotOffered(true).build()
        ask(once)

        notifier.show(once)

        assertEquals(listOf("拒绝"), labels())
        assertTrue(posted().single().text(Notification.EXTRA_BIG_TEXT).startsWith("要同意请点开"))
    }

    /** 合卡含前台:「放行」会让前台整场都同意,收起的通知看不出来,同样只给「拒绝」 */
    @Test
    fun aCardWhoseAllowRemembersMoreCannotBeAllowedFromTheNotification() {
        val combined = card("a", "git status").toBuilder().setOnceAlsoRemembers(true).build()
        ask(combined)

        notifier.show(combined)

        assertEquals(listOf("拒绝"), labels())
        assertTrue(posted().single().text(Notification.EXTRA_BIG_TEXT).startsWith("要同意请点开"))
    }

    @Test
    fun theCollapsedTextIsTheCommand() {
        show("git push origin develop")

        assertEquals("git push origin develop", posted().single().text(Notification.EXTRA_TEXT))
    }

    @Test
    fun onAndroid11AnUnlockedPhoneOpensTheAppForACommandThatDoesNotFitOneLine() {
        for (command in listOf(LONG_ONE_LINE, "ls\nrm -rf ~")) {
            show(command)

            unlockScreen(allowIntent())

            assertEquals(emptyList<Any>(), answerer.answers)
            assertEquals("a", openedCard())
            manager.cancelAll()
        }
    }

    /** 锁着屏点的也一样:解锁后那一行放不下整条命令的,开 App 到那张卡,不直接发 */
    @Test
    fun onAndroid11ALockedPhoneOpensTheAppForACommandThatDoesNotFitOneLine() {
        for (secure in listOf(true, false)) {
            for (command in listOf(LONG_ONE_LINE, "ls\nrm -rf ~")) {
                show(command)
                lock(secure)

                unlockScreen(allowIntent())
                keyguard.setIsDeviceLocked(false)
                keyguard.setKeyguardLocked(false)
                idle()

                assertEquals(emptyList<Any>(), answerer.answers)
                assertEquals("a", openedCard())
                manager.cancelAll()
            }
        }
    }

    @Test
    fun aCommandWithHiddenOrReorderingCharactersCannotBeAllowedFromTheNotification() {
        val tricks =
            listOf("\t".repeat(70), "\u202E", "\u2066", "\u200B", "\r", "\u001B", "\u2028", "\u2029", "\uE000", "\u0378")
        for (trick in tricks) {
            show("ls$trick; rm -rf ~")

            assertEquals("U+%04X".format(trick.first().code), listOf("拒绝"), labels())
            val big = posted().single().text(Notification.EXTRA_BIG_TEXT)
            assertTrue(big, trick.first() !in big && "点开" in big)
            manager.cancelAll()
        }
    }

    @Test
    fun hiddenCharactersInTheQuestionCountToo() {
        val card = card("a", command = "").toBuilder().setQuestion("删\u202E掉吗?").build()

        notifier.show(card)

        assertEquals(listOf("拒绝"), labels())
    }

    @Test
    fun hiddenCharactersAreDrawnAsVisibleMarks() {
        assertEquals("ls⟨TAB⟩⟨U+202E⟩x\ny", "ls\t\u202Ex\ny".withVisibleMarks())
        assertEquals("好😀", "好😀".withVisibleMarks())
    }

    /** 先点「放行」还在等解锁,又点了「拒绝」:那次放行不许再发,拒绝没送到也一样 */
    @Config(sdk = [35])
    @Test
    fun fromAndroid12ALaterDenyCancelsTheAllowThatIsWaitingForTheUnlock() {
        for (outcome in listOf(AnswerOutcome.Delivered, AnswerOutcome.Failed)) {
            answerer.outcome = outcome
            answerer.answers.clear()
            val id = "a-$outcome"
            ask(card(id, "ls"))
            notifier.show(card(id, "ls"))
            val allow = allowIntent()
            val deny = saved(posted().single().action("拒绝"))
            lock()

            receive(allow)
            receive(deny)
            keyguard.setIsDeviceLocked(false)
            idleFor(10)

            assertEquals(listOf(id to DENY), answerer.answers)
            manager.cancelAll()
        }
    }

    @Test
    fun onAndroid11ALaterDenyCancelsTheAllowThatIsWaitingForTheUnlock() {
        answerer.outcome = AnswerOutcome.Failed
        show("ls")
        val deny = saved(posted().single().action("拒绝"))
        lock()
        unlockScreen(allowIntent())

        receive(deny)
        keyguard.setIsDeviceLocked(false)
        keyguard.setKeyguardLocked(false)
        idle()

        assertEquals(listOf("a" to DENY), answerer.answers)
        assertTrue(title(), "没送到" in title())
    }

    @Config(sdk = [35])
    @Test
    fun fromAndroid12ACommandThatDoesNotFitOneLineCanOnlyBeDenied() {
        show(LONG_ONE_LINE)

        assertEquals(listOf("拒绝"), labels())
    }

    @Config(sdk = [35])
    @Test
    fun fromAndroid12TheQuestionCountsWhenThereIsNoCommand() {
        val long = card("a", command = "").toBuilder().setQuestion("要把下载目录里三个月以前的文件全部删掉,连同子目录,可以吗?").build()

        notifier.show(long)

        assertEquals(listOf("拒绝"), labels())
    }

    @Config(sdk = [35])
    @Test
    fun fromAndroid12TheReceiverWaitsForTheUnlockBeforeSending() {
        show("ls")
        lock()

        receive(allowIntent())
        idleFor(2)
        assertEquals(emptyList<Any>(), answerer.answers)
        keyguard.setIsDeviceLocked(false)
        idleFor(1)

        assertEquals(listOf("a" to ALLOW), answerer.answers)
    }

    @Test
    fun aCancelledUnlockSaysSoOnTheNotification() {
        show("ls")
        lock()
        unlockScreen(allowIntent())

        keyguard.setKeyguardLocked(true)
        idle()

        assertTrue(title(), "没有解锁" in title())
        assertEquals(listOf("拒绝", "放行"), labels())
    }

    /** 解锁成功的回调里再查一次:屏幕收起了、设备还锁着,不发 */
    @Test
    fun aDismissedKeyguardWithTheDeviceStillLockedSendsNothing() {
        show("ls")
        lock()
        unlockScreen(allowIntent())

        keyguard.setKeyguardLocked(false)
        idle()

        assertEquals(emptyList<Any>(), answerer.answers)
        assertTrue(title(), "没有解锁" in title())
    }

    /** 系统先解了锁、请解锁那一步却回「出错」:再查一次,已经解了就发,还锁着就不发 */
    @Test
    fun anUnlockErrorSendsOnlyWhenThePhoneIsAlreadyUnlocked() {
        ask(card("a"), card("b"))
        notifier.show(card("a"))
        val first = Robolectric.buildActivity(ApprovalUnlockActivity::class.java, allowIntent()).create()
        lock()
        first.get().unlockFailed()
        idle()
        assertEquals(emptyList<Any>(), answerer.answers)

        manager.cancelAll()
        notifier.show(card("b"))
        val second = Robolectric.buildActivity(ApprovalUnlockActivity::class.java, allowIntent()).create()
        keyguard.setIsDeviceLocked(false)
        keyguard.setKeyguardLocked(false)
        second.get().unlockFailed()
        idle()
        assertEquals(listOf("b" to ALLOW), answerer.answers)
    }

    @Test
    fun aRecreatedUnlockPageSendsNothing() {
        show("ls")

        Robolectric.buildActivity(ApprovalUnlockActivity::class.java, allowIntent()).create(Bundle()).start().resume()
        idle()

        assertEquals(emptyList<Any>(), answerer.answers)
    }

    @Test
    fun anExpiredCardIsNotAllowedFromTheNotification() {
        val expired = card("a", "ls").toBuilder().setDeadlineMs(System.currentTimeMillis() - 1_000).build()
        ask(expired)
        notifier.show(expired)

        unlockScreen(allowIntent())

        assertEquals(emptyList<Any>(), answerer.answers)
        assertTrue("超时" in posted().single().text(Notification.EXTRA_TEXT))
    }

    @Test
    fun leavingTheAppSendsWhatIsStillUndoableAtOnce() {
        ask(card("a"))
        val activity = Robolectric.buildActivity(MainActivity::class.java).create().start().resume()
        idle()
        app.approvals.answer("a", ALLOW)
        assertEquals(emptyList<Any>(), answerer.answers)

        activity.pause().stop()
        idle()

        assertEquals(listOf("a" to ALLOW), answerer.answers)
    }

    /** 卡在发送途中结束了:不把旧通知连按钮贴回去 */
    @Test
    fun aFailureForACardThatIsGoneDoesNotBringTheButtonsBack() {
        show("ls")
        answerer.outcome = AnswerOutcome.Failed
        answerer.onAnswer = { ask() }

        receive(saved(posted().single().action("拒绝")))

        assertTrue(posted().all { it.actions.isNullOrEmpty() })
    }

    @Test
    fun withdrawAllAlsoTakesDownWhatAnotherInstancePosted() {
        AndroidApprovalsNotifier(app).show(card("a"))

        notifier.withdrawAll()

        assertEquals(0, posted().size)
    }

    @Test
    fun aLostReplyDoesNotClaimWhoEndedIt() {
        show("ls")
        answerer.outcome = AnswerOutcome.Resolved

        receive(saved(posted().single().action("拒绝")))

        assertEquals("这件事已经有结果了,点开看看", posted().single().text(Notification.EXTRA_TEXT))
    }
}
