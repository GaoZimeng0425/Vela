package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.TalkFinger
import com.gaozimeng.vela.android.voice.TalkPhase
import com.gaozimeng.vela.android.voice.TalkSession
import org.junit.Assert.assertEquals
import org.junit.Test

/** 按住说话:上一句还在路上时又按下,以及半路被打断 */
class ComposerHoldQueueTest : ComposerHoldHarness() {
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

    /** 上一句没发成、手指还等着:它的字当下一句的草稿,面板上看得见,不会不声不响地带出去 */
    @Test
    fun wordsKeptFromAFailedSentenceShowInTheNextPanel() {
        downWhileTheLastSentenceIsStillOut(heard = "第一句")

        compose.runOnIdle { engine.listener?.onError("听写出了错,再试一次") }
        pass(500)

        compose.onNodeWithTag("talk-text", useUnmergedTree = true).assertTextContains("第一句")
        assertEquals(emptyList<String>(), sent)
        lift()
    }
}
