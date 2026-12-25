package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Application
import android.os.SystemClock
import android.view.MotionEvent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertContentDescriptionContains
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.voice.TalkPhase
import org.junit.Assert.assertEquals
import org.junit.Test
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** 按住麦克风说话:手指怎么动、面板写什么、什么时候发、谁都抢不走这根手指 */
class ComposerHoldTest : ComposerHoldHarness() {
    @Test
    fun holdingShowsThePanelWithWhatIsHeard() {
        setBar()
        pressAndHold()
        hear("把周报写了")

        compose.onNodeWithText("松开发出 · 上滑取消 · 左滑锁定").assertExists()
        compose.onNodeWithTag("talk-text", useUnmergedTree = true).assertTextContains("把周报写了")
        compose.onNodeWithTag("composer-send").assertDoesNotExist()
        assertEquals(1, engine.starts)
    }

    @Test
    @Config(qualifiers = "w240dp-h760dp-port-xhdpi")
    fun theHintBreaksBetweenPhrasesWhenOneLineIsTooNarrow() {
        setBar()
        pressAndHold()

        compose.onNodeWithText("松开发出 · 上滑取消\n左滑锁定").assertExists()
    }

    @Test
    fun releasingSendsWhatWasSaid() {
        setBar()
        pressAndHold()
        hear("把周报")

        lift()
        finish("把周报写了")

        assertEquals(listOf("把周报写了"), sent)
        compose.onNodeWithTag("talk-panel").assertDoesNotExist()
    }

    @Test
    fun aLateLastPieceIsOnlyWaitedForSoLong() {
        setBar()
        pressAndHold()
        hear("把周报")
        lift()

        compose.mainClock.advanceTimeBy(1_600)
        compose.waitForIdle()

        assertEquals(listOf("把周报"), sent)
    }

    @Test
    fun slidingUpThenReleasingCancels() {
        setBar()
        val from = pressAndHold()
        hear("算了")

        moveTo(from.copy(y = from.y - 300f))
        compose.onNodeWithText("松开取消").assertExists()
        lift()

        assertEquals(emptyList<String>(), sent)
        assertEquals(1, engine.cancels)
        compose.onNodeWithTag("composer-send").assertDoesNotExist()
    }

    @Test
    fun slidingLeftLocksAndOffersSendAndCancel() {
        setBar()
        val from = pressAndHold()
        hear("第一句")

        moveTo(from.copy(x = from.x - 300f))
        lift()
        assertEquals(0, engine.stops)
        compose.onNodeWithTag("talk-send").performClick()
        finish("第一句")

        assertEquals(listOf("第一句"), sent)
        assertEquals(0f, draggedBy)
    }

    @Test
    fun cancellingALockedTakeKeepsOnlyTheDraft() {
        setBar(initialText = "周五前")
        val from = pressAndHold()
        hear("交周报")
        moveTo(from.copy(x = from.x - 300f))
        lift()

        compose.onNodeWithTag("talk-cancel").performClick()

        compose.onNodeWithTag("composer-field").assertTextContains("周五前")
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun theFirstHoldWithoutPermissionOnlyAsks() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).denyPermissions(Manifest.permission.RECORD_AUDIO)
        setBar()

        pressAndHold()
        lift()

        assertEquals(0, engine.starts)
        assertEquals(
            listOf(Manifest.permission.RECORD_AUDIO),
            shadowOf(compose.activity).lastRequestedPermission?.requestedPermissions?.toList(),
        )
    }

    @Test
    fun pressingTheMicPutsThePermissionPickerAway() {
        setBar()
        pickerOpen = true
        compose.waitForIdle()

        pressAndHold()

        assertEquals(false, pickerOpen)
        lift()
    }

    @Test
    fun aHoldIsStillAHoldWhenTheLiftArrivesBeforeTheTimer() {
        setBar()
        val mic = micCentre()

        // 主线程卡着时的次序:按下与抬起一口气送到,抬起的时间戳已经过了 0.4 秒,掐表的那一下还没轮到
        compose.runOnUiThread {
            val start = SystemClock.uptimeMillis()
            for ((action, at) in listOf(MotionEvent.ACTION_DOWN to start, MotionEvent.ACTION_UP to start + 500)) {
                val event = MotionEvent.obtain(start, at, action, mic.x, mic.y, 0)
                compose.activity.window.decorView.dispatchTouchEvent(event)
                event.recycle()
            }
        }
        compose.waitForIdle()

        assertEquals(true, talk.phase.value is TalkPhase.Finishing)
    }

    @Test
    fun theMicSaysBothWaysOfUsingIt() {
        setBar()

        compose.onNodeWithTag("composer-mic").assertContentDescriptionContains("按住说话", substring = true)
        compose.onNodeWithTag("composer-mic").assertContentDescriptionContains("写进输入框", substring = true)
    }
}
