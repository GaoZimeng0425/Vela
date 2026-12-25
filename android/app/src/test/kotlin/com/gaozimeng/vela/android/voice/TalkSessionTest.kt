package com.gaozimeng.vela.android.voice

import org.junit.Assert.assertEquals
import org.junit.Test

/** 按住说话这一次的来龙去脉:按下、按住、上滑、左滑、松开,以及识别那边先结束、没听清、出错、被打断 */
class TalkSessionTest {
    private class Engine : DictationEngine {
        var listener: DictationListener? = null
        var starts = 0
        var stops = 0
        var cancels = 0

        override fun start(listener: DictationListener): Boolean {
            this.listener = listener
            starts += 1
            return true
        }

        override fun stop() {
            stops += 1
        }

        override fun cancel() {
            cancels += 1
        }

        override fun shutdown() {}
    }

    private class Field(override var text: String = "") : TalkField {
        val sent = mutableListOf<String>()
        val failures = mutableListOf<String>()

        override fun send() {
            sent += text
            text = ""
        }

        override fun restore(draft: String) {
            text = draft
        }

        override fun fail(reason: String) {
            failures += reason
        }
    }

    private val engine = Engine()
    private val dictation = DictationController(engine)
    private val field = Field()
    private val talk = TalkSession(dictation).also { it.field = field }

    init {
        dictation.onText = { field.text = it }
        dictation.onFailed = { field.fail(it) }
    }

    private fun hold() {
        talk.press()
        talk.held()
    }

    private fun say(text: String) = engine.listener!!.onPartial(text)

    @Test
    fun releasingWaitsForTheLastPieceThenSends() {
        hold()
        say("把周报")

        talk.release()
        assertEquals(TalkPhase.Finishing, talk.phase.value)
        assertEquals(emptyList<String>(), field.sent)
        engine.listener!!.onFinal("把周报写了")

        assertEquals(listOf("把周报写了"), field.sent)
        assertEquals(TalkPhase.Idle, talk.phase.value)
    }

    @Test
    fun whenTheLastPieceIsLateItSendsWhatWasHeardAndIgnoresTheRest() {
        hold()
        say("把周报")
        talk.release()

        talk.timeUp()
        engine.listener!!.onFinal("把周报写了")

        assertEquals(listOf("把周报"), field.sent)
        assertEquals("", field.text)
    }

    @Test
    fun nothingHeardSendsNothingEvenWithADraft() {
        field.text = "周五前"
        hold()
        talk.release()

        talk.timeUp()

        assertEquals(emptyList<String>(), field.sent)
        assertEquals("周五前", field.text)
        assertEquals(1, field.failures.size)
    }

    @Test
    fun theDraftGoesAlongWithWhatWasSaid() {
        field.text = "周五前"
        hold()
        say("交周报")
        talk.release()

        engine.listener!!.onFinal("交周报")

        assertEquals(listOf("周五前 交周报"), field.sent)
    }

    @Test
    fun releasingAboveTheLineDropsWhatWasHeardAndKeepsTheDraft() {
        field.text = "周五前"
        hold()
        say("算了")
        talk.slide(cancel = true, lock = false)
        assertEquals(TalkPhase.Holding(cancelArmed = true), talk.phase.value)

        talk.release()

        assertEquals("周五前", field.text)
        assertEquals(emptyList<String>(), field.sent)
        assertEquals(1, engine.cancels)
    }

    @Test
    fun slidingBackDownRestores() {
        hold()
        talk.slide(cancel = true, lock = false)
        talk.slide(cancel = false, lock = false)
        say("好")
        talk.release()
        engine.listener!!.onFinal("好")

        assertEquals(listOf("好"), field.sent)
    }

    @Test
    fun aShortPressLeavesOrdinaryDictationRunning() {
        talk.press()
        talk.release()
        say("记一下")
        engine.listener!!.onFinal("记一下")

        assertEquals("记一下", field.text)
        assertEquals(emptyList<String>(), field.sent)
        assertEquals(1, engine.starts)
        assertEquals(0, engine.stops)
    }

    @Test
    fun lockedKeepsListeningAfterReleaseUntilSent() {
        hold()
        talk.slide(cancel = false, lock = true)
        talk.release()
        assertEquals(TalkPhase.Locked, talk.phase.value)
        say("第一句")
        engine.listener!!.onFinal("第一句")
        say("第二句")

        talk.finish()
        engine.listener!!.onFinal("第二句")

        assertEquals(listOf("第一句 第二句"), field.sent)
    }

    @Test
    fun aPauseAfterASentenceDoesNotStopTheSending() {
        hold()
        engine.listener!!.onFinal("第一句")
        assertEquals(2, engine.starts)

        talk.release()
        engine.listener!!.onSilence("没听清,再试一次")

        assertEquals(listOf("第一句"), field.sent)
        assertEquals(emptyList<String>(), field.failures)
    }

    @Test
    fun silenceIsOnlyRetriedAFewTimes() {
        hold()
        repeat(10) { engine.listener!!.onSilence("没听到说话,再试一次") }

        assertEquals(3, engine.starts)
        assertEquals(TalkPhase.Idle, talk.phase.value)
        assertEquals(listOf("没听到说话,再试一次"), field.failures)
    }

    @Test
    fun aFailureKeepsTheWordsAndSaysWhy() {
        hold()
        say("把周报")

        engine.listener!!.onError("听写出了错,再试一次")
        talk.release()

        assertEquals("把周报", field.text)
        assertEquals(emptyList<String>(), field.sent)
        assertEquals(listOf("听写出了错,再试一次"), field.failures)
    }

    @Test
    fun aStopFromOutsideEndsItWithoutSending() {
        hold()
        say("把周报")

        dictation.stop()
        talk.release()

        assertEquals(TalkPhase.Idle, talk.phase.value)
        assertEquals("把周报", field.text)
        assertEquals(emptyList<String>(), field.sent)
    }

    @Test
    fun aStopAfterReleaseDoesNotUndoTheSending() {
        hold()
        say("把周报")
        talk.release()

        dictation.stop()
        engine.listener!!.onFinal("把周报写了")

        assertEquals(listOf("把周报写了"), field.sent)
    }

    @Test
    fun closingWhileWaitingForTheLastPieceSendsNothing() {
        hold()
        say("把周报")
        talk.release()

        talk.close()
        engine.listener!!.onFinal("把周报写了")

        assertEquals(TalkPhase.Idle, talk.phase.value)
        assertEquals("把周报", field.text)
        assertEquals(emptyList<String>(), field.sent)
    }

    /** 第一句松手了、还在等最后一段时又按下 */
    private fun queueWhileTheFirstIsStillOut(heard: String?): DictationListener {
        hold()
        if (heard != null) say(heard)
        talk.release()
        talk.queue {}
        return engine.listener!!
    }

    @Test
    fun aQueuedPressStartsOnceTheLastSentenceIsIn() {
        val first = queueWhileTheFirstIsStillOut(heard = null)
        assertEquals(1, engine.starts)

        talk.held()
        first.onFinal("第一句")
        assertEquals(TalkPhase.Holding(), talk.phase.value)
        say("第二句")
        talk.release()
        engine.listener!!.onFinal("第二句")

        assertEquals(listOf("第一句", "第二句"), field.sent)
    }

    @Test
    fun cuttingInOnlyCutsASentenceThatHasWords() {
        queueWhileTheFirstIsStillOut(heard = null)

        talk.cutIn()

        assertEquals(TalkPhase.Finishing, talk.phase.value)
        assertEquals(1, engine.starts)
    }

    @Test
    fun droppingAQueuedPressLeavesTheLastSentenceAlone() {
        val first = queueWhileTheFirstIsStillOut(heard = "第一句")

        talk.drop()
        first.onFinal("第一句完")

        assertEquals(listOf("第一句完"), field.sent)
        assertEquals(TalkPhase.Idle, talk.phase.value)
        assertEquals(1, engine.starts)
    }

    @Test
    fun anInterruptedQueuedPressNeverStarts() {
        val first = queueWhileTheFirstIsStillOut(heard = "第一句")

        talk.interrupt()
        first.onFinal("第一句完")

        assertEquals(listOf("第一句完"), field.sent)
        assertEquals(1, engine.starts)
    }

    @Test
    fun aNetworkFailureOnTheLastSegmentSendsNothingAndSaysWhy() {
        hold()
        engine.listener!!.onFinal("第一句")

        talk.release()
        engine.listener!!.onError("听写出了错,再试一次")

        assertEquals("第一句", field.text)
        assertEquals(emptyList<String>(), field.sent)
        assertEquals(listOf("听写出了错,再试一次"), field.failures)
    }

    @Test
    fun anEmptyLastSegmentThatFailsDoesNotHoldBackTheSentence() {
        hold()
        engine.listener!!.onFinal("第一句")

        talk.release()
        engine.listener!!.onClientError("听写出了错,再试一次")

        assertEquals(listOf("第一句"), field.sent)
        assertEquals(emptyList<String>(), field.failures)
    }

    @Test
    fun aFailureAboveTheCancelLineDropsTheWords() {
        field.text = "周五前"
        hold()
        say("算了")
        talk.slide(cancel = true, lock = false)

        engine.listener!!.onError("听写出了错,再试一次")

        assertEquals("周五前", field.text)
        assertEquals(TalkPhase.Idle, talk.phase.value)
    }

    @Test
    fun silenceAboveTheCancelLineAlsoDropsTheWords() {
        hold()
        engine.listener!!.onFinal("算了")
        talk.slide(cancel = true, lock = false)

        repeat(3) { engine.listener!!.onSilence("没听到说话,再试一次") }

        assertEquals("", field.text)
        assertEquals(TalkPhase.Idle, talk.phase.value)
    }

    @Test
    fun interruptingStopsTheMicAndKeepsTheWords() {
        hold()
        say("把周报")

        talk.interrupt()

        assertEquals(1, engine.stops)
        assertEquals("把周报", field.text)
        assertEquals(emptyList<String>(), field.sent)
    }
}
