package com.gaozimeng.vela.android.voice

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher

/** 一套摆好的按住说话:假识别器、假输入框(里面先有草稿「草」)、虚拟的时钟 */
@OptIn(ExperimentalCoroutinesApi::class)
internal class TalkRig {
    class Engine : DictationEngine {
        var listener: DictationListener? = null
        var starts = 0
        var stops = 0

        override fun start(listener: DictationListener): Boolean {
            this.listener = listener
            starts += 1
            return true
        }

        override fun stop() {
            stops += 1
        }

        override fun cancel() {}

        override fun shutdown() {}
    }

    class Field(override var text: String) : TalkField {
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

    private val dispatcher = StandardTestDispatcher()
    val engine = Engine()
    val dictation = DictationController(engine)
    val field = Field("草")
    val talk = TalkSession(dictation, CoroutineScope(dispatcher)) { dispatcher.scheduler.currentTime }.also { it.field = field }
    var taps = 0
    var asks = 0
    private val finger = TalkFinger(tap = { tap() }, askPermission = { asks += 1 })

    init {
        dictation.onText = { field.text = it }
        dictation.onFailed = { field.fail(it) }
    }

    /** 点一下:在听就停,否则开听(同界面) */
    private fun tap() {
        taps += 1
        dictation.toggle(field.text)
    }

    val listening get() = dictation.state.value is DictationState.Listening

    fun advance(millis: Long) {
        dispatcher.scheduler.advanceTimeBy(millis)
        dispatcher.scheduler.runCurrent()
    }

    fun press(
        granted: Boolean = true,
        tapAllowed: Boolean = true,
    ) = talk.press(granted, tapAllowed, finger)

    fun say(words: String) = engine.listener!!.onPartial(words)

    fun hold() {
        press()
        advance(TALK_HOLD_MS)
    }

    /** 说了一句「话」、松手,最后一段还没到 */
    fun finishing() {
        hold()
        say("话")
        talk.release(TALK_HOLD_MS)
    }
}
