package com.gaozimeng.vela.android.service

import android.app.Notification
import android.app.NotificationManager
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.net.push
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * 推送的系统通知(ADR-0061):标题与正文照 Mac 发来的显示、走「做完了」这一路、点开带着那一轮首行的行号;
 * 同一条重发是替换不是再弹一条;全撤只撤推送自己的。
 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-400dpi")
class PushNotificationTest {
    private val app = ApplicationProvider.getApplicationContext<VelaApplication>()
    private val notifier = AndroidPushNotifier(app)
    private val manager = app.getSystemService(NotificationManager::class.java)

    @After
    fun tearDown() {
        manager.cancelAll()
    }

    private fun posted() = shadowOf(manager).allNotifications

    private fun Notification.text(key: String) = extras.getCharSequence(key)?.toString().orEmpty()

    @Test
    fun showsWhatTheMacWroteAndOpensTheChatAtThatTurn() {
        notifier.show(push("p-1", title = "定时「早报」做完了", body = "今天三件事", turnRowId = 12))

        val notification = posted().single()
        assertEquals("定时「早报」做完了", notification.text(Notification.EXTRA_TITLE))
        assertEquals("今天三件事", notification.text(Notification.EXTRA_TEXT))
        assertEquals(ApprovalWatchService.CHANNEL_PUSHES, notification.channelId)
        assertTrue(notification.flags and Notification.FLAG_ONLY_ALERT_ONCE != 0)
        val open = shadowOf(notification.contentIntent).savedIntent
        assertEquals(12L, open.getLongExtra(ApprovalWatchService.EXTRA_PUSH_ROW_ID, 0L))
    }

    @Test
    fun theSamePushAgainReplacesItsNotification() {
        notifier.show(push("p-1"))
        notifier.show(push("p-2"))
        notifier.show(push("p-1")) // 进程重启后重连补拿

        assertEquals(2, posted().size)
        assertTrue(notifier.isShowing("p-1") && notifier.isShowing("p-2"))
    }

    @Test
    fun withdrawAllTakesThePushNotificationsDown() {
        notifier.show(push("p-1"))
        notifier.show(push("p-2"))

        notifier.withdrawAll()

        assertEquals(0, posted().size)
    }
}
