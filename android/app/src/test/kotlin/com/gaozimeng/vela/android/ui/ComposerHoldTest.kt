package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.assertContentDescriptionContains
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.TalkSession
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 按住麦克风说话:手指怎么动、面板写什么、什么时候发、谁都抢不走这根手指 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ComposerHoldTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val sent = mutableListOf<String>()
    private val failures = mutableListOf<String>()
    private val engine = FakeDictationEngine()
    private var draggedBy = 0f
    private lateinit var talk: TalkSession

    @Before
    fun grantTheMicrophone() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
    }

    private fun setBar(initialText: String = "") {
        compose.setContent {
            val dictation = remember { DictationController(engine) }
            talk = remember { TalkSession(dictation) }
            // 外面套一层横向拖动,当作页面的拖回去:按住说话时它不能抢走手指
            val drag = rememberDraggableState { draggedBy += it }
            Box(Modifier.fillMaxSize().draggable(drag, Orientation.Horizontal), contentAlignment = Alignment.BottomCenter) {
                ComposerBar(
                    running = false,
                    mode = PermissionMode.PERMISSION_MODE_STANDARD,
                    permissionOptions = emptyList(),
                    effort = Effort.EFFORT_HIGH,
                    efforts = emptyList(),
                    commands = null,
                    dictation = dictation,
                    talk = talk,
                    onDictationFailed = { failures += it },
                    onSend = { sent += it },
                    onStop = {},
                    pickerOpen = false,
                    onPickerOpenChange = {},
                    onPickPermission = {},
                    onPickEffort = {},
                    initialText = initialText,
                )
            }
        }
    }

    /** 按住麦克风超过 0.4 秒,手指留在屏上;返回按下的位置 */
    private fun pressAndHold(): Offset {
        val mic = compose.onNodeWithTag("composer-mic").fetchSemanticsNode().boundsInRoot.center
        compose.onRoot().performTouchInput { down(mic) }
        compose.mainClock.advanceTimeBy(500)
        compose.waitForIdle()
        return mic
    }

    private fun moveTo(position: Offset) {
        compose.onRoot().performTouchInput { moveTo(position) }
        compose.waitForIdle()
    }

    private fun lift() {
        compose.onRoot().performTouchInput { up() }
        compose.waitForIdle()
    }

    private fun hear(text: String) = compose.runOnIdle { engine.listener?.onPartial(text) }

    private fun finish(text: String) = compose.runOnIdle { engine.listener?.onFinal(text) }

    @Test
    fun holdingShowsThePanelWithWhatIsHeard() {
        setBar()
        pressAndHold()
        hear("把周报写了")

        compose.onNodeWithText("松开发出 · 上滑取消").assertExists()
        compose.onNodeWithTag("talk-text", useUnmergedTree = true).assertTextContains("把周报写了")
        compose.onNodeWithTag("composer-send").assertDoesNotExist()
        assertEquals(1, engine.starts)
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
    fun aGestureTheSystemTakesAwayKeepsTheWords() {
        setBar()
        pressAndHold()
        hear("把周报")

        compose.onRoot().performTouchInput { cancel() }
        compose.waitForIdle()

        assertEquals(emptyList<String>(), sent)
        assertEquals(1, engine.stops)
        compose.onNodeWithTag("composer-field").assertTextContains("把周报")
    }

    @Test
    fun backWhileHoldingKeepsTheWords() {
        setBar()
        pressAndHold()
        hear("把周报")

        compose.runOnIdle { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()
        lift()

        assertEquals(emptyList<String>(), sent)
        compose.onNodeWithTag("composer-field").assertTextContains("把周报")
    }

    @Test
    fun goingToTheBackgroundStopsALockedTake() {
        setBar()
        val from = pressAndHold()
        hear("把周报")
        moveTo(from.copy(x = from.x - 300f))
        lift()

        compose.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.STARTED)
        compose.waitForIdle()

        assertEquals(1, engine.stops)
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun theFirstHoldWithoutPermissionOnlyAsks() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).denyPermissions(Manifest.permission.RECORD_AUDIO)
        setBar()

        pressAndHold()
        lift()

        assertEquals(0, engine.starts)
    }

    @Test
    fun theMicSaysBothWaysOfUsingIt() {
        setBar()

        compose.onNodeWithTag("composer-mic").assertContentDescriptionContains("按住说话", substring = true)
        compose.onNodeWithTag("composer-mic").assertContentDescriptionContains("写进输入框", substring = true)
    }
}
