package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Application
import android.os.SystemClock
import android.view.MotionEvent
import androidx.activity.ComponentActivity
import androidx.compose.foundation.gestures.DraggableState
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.WindowInfo
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertContentDescriptionContains
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.click
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.TalkFinger
import com.gaozimeng.vela.android.voice.TalkPhase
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
    private var pickerOpen by mutableStateOf(false)
    private val window =
        object : WindowInfo {
            override var isWindowFocused by mutableStateOf(true)
        }

    @Before
    fun grantTheMicrophone() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
    }

    private fun setBar(initialText: String = "") {
        compose.setContent {
            val dictation = remember { DictationController(engine) }
            val scope = rememberCoroutineScope()
            talk = remember { TalkSession(dictation, scope) { compose.mainClock.currentTime } }
            // 外面套一层横向拖动,当作页面的拖回去:按住说话时它不能抢走手指
            val drag = rememberDraggableState { draggedBy += it }
            CompositionLocalProvider(LocalWindowInfo provides window) {
                Bar(dictation, drag, initialText)
            }
        }
    }

    @Composable
    private fun Bar(
        dictation: DictationController,
        drag: DraggableState,
        initialText: String,
    ) {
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
                pickerOpen = pickerOpen,
                onPickerOpenChange = { pickerOpen = it },
                onPickPermission = {},
                onPickEffort = {},
                initialText = initialText,
            )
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
        assertEquals(
            listOf(Manifest.permission.RECORD_AUDIO),
            shadowOf(compose.activity).lastRequestedPermission?.requestedPermissions?.toList(),
        )
    }

    private fun micCentre(): Offset = compose.onNodeWithTag("composer-mic").fetchSemanticsNode().boundsInRoot.center

    private fun tapMic() {
        val mic = micCentre()
        compose.onRoot().performTouchInput { click(mic) }
        compose.waitForIdle()
    }

    /** 上一句松手了、还在等最后一段时,手指又落在麦克风上 */
    private fun downWhileTheLastSentenceIsStillOut(heard: String?) {
        setBar()
        pressAndHold()
        if (heard != null) hear(heard)
        lift()
        compose.onRoot().performTouchInput { down(micCentre()) }
        compose.waitForIdle()
    }

    private fun pass(millis: Long) {
        compose.mainClock.advanceTimeBy(millis)
        compose.waitForIdle()
    }

    @Test
    fun theLastSentenceFinishesBeforeTheNextOneStarts() {
        downWhileTheLastSentenceIsStillOut(heard = null)
        assertEquals(1, engine.starts)

        finish("第一句")

        assertEquals(listOf("第一句"), sent)
        assertEquals(2, engine.starts)
        pass(500)
        hear("第二句")
        lift()
        finish("第二句")
        assertEquals(listOf("第一句", "第二句"), sent)
    }

    @Test
    fun holdingLongEnoughSendsWhatWasHeardAndStartsTheNextOne() {
        downWhileTheLastSentenceIsStillOut(heard = "第一句")
        assertEquals(emptyList<String>(), sent)

        pass(600)

        assertEquals(listOf("第一句"), sent)
        assertEquals(2, engine.starts)
        lift()
    }

    @Test
    fun aSentenceWithNoWordsYetGetsALittleLonger() {
        setBar()
        pressAndHold()
        lift()
        // 停掉自动走表:按下算起正好走多久由这里说了算(过了 0.4 秒、没过再加的那一小会儿)
        compose.mainClock.autoAdvance = false
        compose.onRoot().performTouchInput { down(micCentre()) }

        compose.mainClock.advanceTimeBy(450)
        assertEquals(1, engine.starts)
        finish("第一句")

        assertEquals(listOf("第一句"), sent)
        assertEquals(2, engine.starts)
        assertEquals(emptyList<String>(), failures)
        lift()
    }

    @Test
    fun aSentenceThatNeverShowsUpIsGivenUpOutLoud() {
        downWhileTheLastSentenceIsStillOut(heard = null)

        pass(700)

        assertEquals(listOf("没听清,再试一次"), failures)
        assertEquals(2, engine.starts)
        assertEquals(TalkPhase.Holding(), talk.phase.value)
        lift()
    }

    @Test
    fun aShortTapLetsTheLastSentenceFinishInItsOwnTime() {
        setBar()
        pressAndHold()
        lift()

        tapMic()
        assertEquals(true, talk.phase.value is TalkPhase.Finishing)
        finish("第一句")

        assertEquals(listOf("第一句"), sent)
        assertEquals(1, engine.starts)
        assertEquals(emptyList<String>(), failures)
    }

    @Test
    fun tinyFingerMovesDoNotPushTheDeadlineBack() {
        setBar()
        pressAndHold()
        lift()
        compose.mainClock.autoAdvance = false
        val mic = micCentre()
        compose.onRoot().performTouchInput { down(mic) }

        repeat(10) { step ->
            compose.mainClock.advanceTimeBy(100)
            compose.onRoot().performTouchInput { moveTo(mic.copy(x = mic.x - step % 2)) }
        }

        assertEquals(2, engine.starts)
    }

    @Test
    fun liftingBeforeTheNextOneStartsKeepsTheLastSentence() {
        setBar()
        pressAndHold()
        lift()
        compose.mainClock.autoAdvance = false
        compose.onRoot().performTouchInput { down(micCentre()) }
        compose.mainClock.advanceTimeBy(450)
        compose.onRoot().performTouchInput { up() }

        compose.mainClock.advanceTimeBy(300)
        finish("第一句")

        assertEquals(listOf("第一句"), sent)
        assertEquals(1, engine.starts)
        assertEquals(emptyList<String>(), failures)
    }

    @Test
    fun theReadersTapDoesNothingWhileTheLastSentenceIsOnItsWay() {
        setBar()
        pressAndHold()
        hear("第一句")
        lift()

        compose.onNodeWithTag("composer-mic").performSemanticsAction(SemanticsActions.OnClick)
        compose.waitForIdle()

        assertEquals(1, engine.starts)
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun holdingRightAfterSendingListensFromTheFirstMoment() {
        setBar()
        pressAndHold()
        hear("第一句")
        lift()
        finish("第一句")

        compose.onRoot().performTouchInput { down(micCentre()) }
        compose.waitForIdle()
        assertEquals(2, engine.starts)
        hear("第二句")
        compose.mainClock.advanceTimeBy(500)
        lift()
        finish("第二句")

        assertEquals(listOf("第一句", "第二句"), sent)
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
    fun pullingDownTheShadeStopsALockedTake() {
        setBar()
        val from = pressAndHold()
        hear("把周报")
        moveTo(from.copy(x = from.x - 300f))
        lift()

        window.isWindowFocused = false
        compose.waitForIdle()

        assertEquals(1, engine.stops)
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun aNewApprovalCardStopsTheTake() {
        var ids by mutableStateOf(setOf("旧的"))
        val dictation = DictationController(engine)
        lateinit var session: TalkSession
        compose.setContent {
            session = rememberTalkSession(dictation)
            InterruptOnNewApproval(session, ids)
        }
        compose.runOnIdle {
            session.press(granted = true, tapAllowed = true, TalkFinger())
            session.elapse()
        }

        ids = emptySet()
        compose.waitForIdle()
        assertEquals(0, engine.stops)
        ids = setOf("新的")
        compose.waitForIdle()

        assertEquals(1, engine.stops)
        assertEquals(TalkPhase.Idle, session.phase.value)
    }

    @Test
    fun theMicSaysBothWaysOfUsingIt() {
        setBar()

        compose.onNodeWithTag("composer-mic").assertContentDescriptionContains("按住说话", substring = true)
        compose.onNodeWithTag("composer-mic").assertContentDescriptionContains("写进输入框", substring = true)
    }
}
