package com.gaozimeng.vela.android.voice

import org.junit.Assert.assertEquals
import org.junit.Test

/** 整张表([TalkSessionTableTest])之外的几段经过:时间点、草稿、接连几段、收尾时又按下 */
class TalkSessionTest {
    private val rig = TalkRig()
    private val talk = rig.talk
    private val field = rig.field
    private val engine = rig.engine

    private fun lastPiece(words: String) = engine.listener!!.onFinal(words)

    private fun release() = talk.release(TALK_HOLD_MS)

    @Test
    fun aStopPressNeverOpensTheMicWhenListeningEndsUnderTheFinger() {
        rig.dictation.toggle(field.text)
        rig.say("话")
        rig.press()
        lastPiece("话完")

        talk.release(0)

        assertEquals(1, engine.starts)
        assertEquals(false, rig.listening)
    }

    @Test
    fun slidingUpWhileATapStoppedSentenceIsStillOutTouchesNothing() {
        rig.dictation.toggle(field.text)
        rig.say("话")
        rig.dictation.stop()
        rig.press(tapAllowed = false)

        talk.move(cancel = true, lock = false)
        talk.release(500)
        lastPiece("话完")

        assertEquals(1, engine.starts)
        assertEquals("草 话完", field.text)
    }

    /** 「停下」这一下:中间发生什么、怎么抬手,都不再开麦 */
    @Test
    fun aStopPressNeverStartsListeningWhateverHappens() {
        val stopping =
            listOf<TalkRig.() -> Unit>(
                {
                    dictation.toggle(field.text)
                    press()
                },
                {
                    hold()
                    talk.move(cancel = false, lock = true)
                    press()
                },
                {
                    finishing()
                    press()
                    talk.move(cancel = false, lock = true)
                    talk.release(0)
                    press()
                },
            )
        val between =
            listOf<TalkRig.() -> Unit>(
                {},
                { engine.listener?.onFinal("话完") },
                { engine.listener?.onSilence("没出话") },
                { engine.listener?.onError("断网了") },
                { talk.move(cancel = true, lock = false) },
                { talk.move(cancel = false, lock = true) },
                { advance(10_000) },
            )
        for (arrive in stopping) {
            for (happen in between) {
                for (held in listOf(0L, 500L)) {
                    val each = TalkRig()
                    each.arrive()
                    val starts = each.engine.starts

                    each.happen()
                    each.talk.release(held)
                    each.advance(10_000)

                    assertEquals(starts, each.engine.starts)
                    assertEquals(false, each.listening)
                }
            }
        }
    }

    @Test
    fun theNextSentenceStartsAsSoonAsTheTapStoppedOneArrives() {
        rig.dictation.toggle(field.text)
        rig.say("话")
        rig.dictation.stop()
        rig.press(tapAllowed = false)

        lastPiece("话完")

        assertEquals(2, engine.starts)
        assertEquals("草 话完", field.text)
        talk.release(0)
        assertEquals(false, rig.listening)
    }

    @Test
    fun losingTheGestureThatWasStoppingALockedWaitStartsNothing() {
        rig.finishing()
        rig.press()
        talk.move(cancel = false, lock = true)
        talk.release(0)
        rig.press()

        talk.lost()
        lastPiece("话完")

        assertEquals(1, engine.starts)
        assertEquals(listOf("草 话完"), field.sent)
    }

    @Test
    fun aSentenceGivenUpWithNoWordsIsSaidSoWhileTheNextOneStarts() {
        rig.hold()
        release()
        rig.press()

        rig.advance(TALK_WAITER_MS)

        assertEquals(listOf("上一句没听清"), field.failures)
        assertEquals(2, engine.starts)
    }

    @Test
    fun aSilentLastSentenceIsNamedAsThePreviousOne() {
        rig.hold()
        release()
        rig.press()

        engine.listener!!.onSilence("没听到说话,再试一次")

        assertEquals(listOf("上一句没听清"), field.failures)
        assertEquals(2, engine.starts)
    }

    @Test
    fun aTapStoppedSentenceReplacedBeforeAnyWordIsSaidSo() {
        rig.dictation.toggle(field.text)
        rig.dictation.stop()
        rig.press(tapAllowed = false)

        rig.advance(TALK_HOLD_MS)

        assertEquals(listOf("上一句没听清"), field.failures)
        assertEquals(2, engine.starts)
    }

    @Test
    fun theDeadlineIsFixedWhenWaitingStarts() {
        rig.finishing()

        repeat(14) {
            rig.advance(100)
            talk.move(cancel = false, lock = false)
        }
        assertEquals(emptyList<String>(), field.sent)
        rig.advance(100)

        assertEquals(listOf("草 话"), field.sent)
    }

    @Test
    fun aWaitingFingerBringsTheDeadlineForwardAndJitterDoesNotMoveIt() {
        rig.finishing()
        rig.press()

        repeat(5) {
            rig.advance(100)
            talk.move(cancel = false, lock = false)
        }
        assertEquals(1, engine.starts)
        rig.advance(50)

        assertEquals(listOf("草 话"), field.sent)
        assertEquals(2, engine.starts)
    }

    @Test
    fun afterAnInterruptTheWaitingIsOverForGood() {
        rig.finishing()
        rig.press()
        rig.advance(300)

        talk.interrupt()
        rig.advance(400)
        assertEquals(emptyList<String>(), field.sent)
        lastPiece("话完")

        assertEquals(listOf("草 话完"), field.sent)
        assertEquals(1, engine.starts)
    }

    /** 上一句一个字都还没有时又按下,0.4 到 0.55 秒之间松手或上滑:上一句照常等完 */
    @Test
    fun givingUpOnTheNextSentenceNeverCostsTheLastOne() {
        for (giveUp in listOf<TalkRig.() -> Unit>({ talk.release(450) }, { talk.move(cancel = true, lock = false) })) {
            val each = TalkRig()
            each.hold()
            each.talk.release(TALK_HOLD_MS)
            each.press()
            each.advance(450)

            each.giveUp()
            each.advance(500)
            each.engine.listener!!.onFinal("第一句")

            assertEquals(listOf("草 第一句"), each.field.sent)
            assertEquals(emptyList<String>(), each.field.failures)
            assertEquals(1, each.engine.starts)
        }
    }

    @Test
    fun typingWhileANextSentenceWaitsNeverOpensTheMicLater() {
        rig.finishing()
        rig.press()

        talk.typed()
        rig.advance(5_000)
        rig.hold()
        rig.say("新话")
        release()
        lastPiece("新话")
        rig.advance(5_000)

        assertEquals(listOf("草 话 新话"), field.sent)
        assertEquals(2, engine.starts)
        assertEquals(false, rig.listening)
    }

    @Test
    fun aWaitingFingerThatSlidesBackDownIsWaitingAgain() {
        rig.finishing()
        rig.press()
        talk.move(cancel = true, lock = false)
        talk.move(cancel = false, lock = false)

        rig.advance(TALK_WAITER_MS)

        assertEquals(2, engine.starts)
    }

    @Test
    fun nothingHeardSaysSoAndSendsNothing() {
        rig.hold()
        release()

        rig.advance(TALK_FINISH_WAIT_MS)

        assertEquals(emptyList<String>(), field.sent)
        assertEquals("草", field.text)
        assertEquals(listOf("没听清,再试一次"), field.failures)
    }

    @Test
    fun aLateResultAfterTheDeadlineIsIgnored() {
        rig.finishing()
        rig.advance(TALK_FINISH_WAIT_MS)

        lastPiece("话完")

        assertEquals(listOf("草 话"), field.sent)
        assertEquals("", field.text)
    }

    @Test
    fun aShortPressLeavesOrdinaryDictationRunning() {
        rig.press()
        talk.release(0)
        rig.advance(5_000)
        lastPiece("记一下")

        assertEquals("草 记一下", field.text)
        assertEquals(emptyList<String>(), field.sent)
        assertEquals(1, engine.starts)
        assertEquals(0, engine.stops)
    }

    @Test
    fun aLiftThatBeatsTheTimerStillCountsAsAHold() {
        rig.press()
        rig.say("话")

        talk.release(500)

        assertEquals(true, talk.phase.value is TalkPhase.Finishing)
    }

    @Test
    fun severalSentencesInOneLockedTakeGoTogether() {
        rig.hold()
        talk.move(cancel = false, lock = true)
        release()
        lastPiece("第一句")
        rig.say("第二句")

        talk.finish()
        lastPiece("第二句")

        assertEquals(listOf("草 第一句 第二句"), field.sent)
    }

    @Test
    fun silenceIsOnlyRetriedAFewTimes() {
        rig.hold()

        repeat(10) { engine.listener!!.onSilence("没听到说话,再试一次") }

        assertEquals(3, engine.starts)
        assertEquals(TalkPhase.Idle, talk.phase.value)
        assertEquals(listOf("没听到说话,再试一次"), field.failures)
    }

    @Test
    fun anEmptyLastSegmentThatFailsDoesNotHoldBackTheSentence() {
        rig.hold()
        lastPiece("第一句")

        release()
        engine.listener!!.onClientError("听写出了错,再试一次")

        assertEquals(listOf("草 第一句"), field.sent)
        assertEquals(emptyList<String>(), field.failures)
    }

    @Test
    fun aNetworkFailureOnTheLastSegmentSendsNothingAndSaysWhy() {
        rig.hold()
        lastPiece("第一句")

        release()
        engine.listener!!.onError("听写出了错,再试一次")

        assertEquals("草 第一句", field.text)
        assertEquals(emptyList<String>(), field.sent)
        assertEquals(listOf("听写出了错,再试一次"), field.failures)
    }

    @Test
    fun withoutPermissionAHoldOnlyAsksAndATapGoesTheTapWay() {
        rig.press(granted = false)
        rig.advance(TALK_HOLD_MS)
        release()
        assertEquals(1, rig.asks)
        assertEquals(0, rig.askedToStart)

        rig.press(granted = false)
        talk.release(0)

        assertEquals(1, rig.askedToStart)
    }

    @Test
    fun whileATapStoppedSentenceIsStillOutOnlyAHoldStartsANewOne() {
        rig.dictation.toggle(field.text)
        rig.dictation.stop()

        rig.press(tapAllowed = false)
        talk.release(0)
        assertEquals(1, engine.starts)
        rig.press(tapAllowed = false)
        rig.advance(TALK_HOLD_MS)

        assertEquals(2, engine.starts)
        assertEquals(TalkPhase.Holding(), talk.phase.value)
    }

    @Test
    fun aShortPressRightAfterListeningStoppedIsNotCounted() {
        rig.press(tapAllowed = false)
        rig.say("话")

        talk.release(0)

        assertEquals("草", field.text)
        assertEquals(false, rig.listening)
    }
}
