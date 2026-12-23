package com.gaozimeng.vela.android.voice

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 听写的逻辑(引擎之上的那层):开听与停、半截替换着显示、一段收尾接上去、出错给一句、
 * 文字怎么接进输入框。识别引擎用替身,不碰系统 API。
 */
class DictationTest {
    /** 什么都不做的引擎:测试驱动它发半截、整句与错 */
    private class FakeEngine : DictationEngine {
        var startResult = true
        var listener: DictationListener? = null
        var stops = 0
        var cancels = 0
        var shutdowns = 0

        override fun start(listener: DictationListener): Boolean {
            this.listener = listener
            // 真引擎起不来时先给一句人话再回假;替身照这个次序
            if (!startResult) listener.onError("这台手机没有可用的语音识别。")
            return startResult
        }

        override fun stop() {
            stops += 1
        }

        override fun cancel() {
            cancels += 1
        }

        override fun shutdown() {
            shutdowns += 1
        }

        fun emitPartial(text: String) {
            listener?.onPartial(text)
        }

        fun emitFinal(text: String) {
            listener?.onFinal(text)
        }

        fun emitLevel(level: Float) {
            listener?.onLevel(level)
        }

        fun emitError(text: String) {
            listener?.onError(text)
        }
    }

    @Test
    fun togglingStartsListeningWithTheFieldAsBase() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        var fieldText: String? = null
        controller.onText = { fieldText = it }
        assertEquals(DictationState.Idle, controller.state.value)

        controller.toggle("已有的字")

        assertTrue(engine.startResult)
        assertEquals(DictationState.Listening(level = 0f), controller.state.value)
        assertNull("半截没到之前不动输入框", fieldText)
    }

    /** 半截跟着显示:开听时的字垫底,替换着给(不再叠加) */
    @Test
    fun partialsReplaceEachOtherOnTopOfTheBase() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        val seen = mutableListOf<String>()
        controller.onText = { seen += it }
        controller.toggle("记一下 ")

        engine.emitPartial("今天")
        engine.emitPartial("今天三点的会")

        assertEquals(listOf("记一下 今天", "记一下 今天三点的会"), seen)
        assertEquals(DictationState.Listening(0f), controller.state.value)
    }

    /** 一段说完:整句接上去,回到空闲;再按一次才开下一段 */
    @Test
    fun aFinalResultAppendsAndGoesIdle() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        var fieldText: String? = null
        controller.onText = { fieldText = it }
        controller.toggle("记一下")

        engine.emitFinal("三点开会")

        assertEquals("记一下 三点开会", fieldText)
        assertEquals(DictationState.Idle, controller.state.value)
    }

    /** 说完是空的(没识别出字):输入框不动,也回到空闲 */
    @Test
    fun anEmptyFinalLeavesTheFieldAlone() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        var fieldText: String? = null
        controller.onText = { fieldText = it }
        controller.toggle("记一下")

        engine.emitFinal("   ")

        assertNull(fieldText)
        assertEquals(DictationState.Idle, controller.state.value)
    }

    /** 在听时音量跟着引擎报的走(声纹条靠它跳);停了之后迟到的那一下不算,按钮不会又亮回去 */
    @Test
    fun theLevelFollowsTheEngineOnlyWhileListening() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        controller.toggle("")

        engine.emitLevel(0.7f)
        assertEquals(DictationState.Listening(0.7f), controller.state.value)

        controller.toggle("")
        engine.emitLevel(0.4f)
        assertEquals(DictationState.Idle, controller.state.value)
    }

    /** 出错:一句人话出去,回到空闲 */
    @Test
    fun anErrorReportsAndGoesIdle() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        var failure: String? = null
        controller.onFailed = { failure = it }
        controller.toggle("")

        engine.emitError("没听清,再试一次")

        assertEquals("没听清,再试一次", failure)
        assertEquals(DictationState.Idle, controller.state.value)
    }

    /** 在听时再按一下:停止收音、回到空闲;已经听到的识别完照样接进输入框 */
    @Test
    fun togglingAgainStopsAndKeepsWhatWasHeard() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        var fieldText: String? = null
        controller.onText = { fieldText = it }
        controller.toggle("记一下")

        controller.toggle("")
        assertEquals(1, engine.stops)
        assertEquals(DictationState.Idle, controller.state.value)

        engine.emitFinal("三点开会")
        assertEquals("记一下 三点开会", fieldText)
    }

    /** 发出去之后马上再听:上一段迟到的整句与出错都不算数,新的一段照常听着 */
    @Test
    fun aLateResultFromTheSentOneDoesNotReachTheNext() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        val seen = mutableListOf<String>()
        val failures = mutableListOf<String>()
        controller.onText = { seen += it }
        controller.onFailed = { failures += it }
        controller.toggle("")
        val sent = engine.listener
        controller.discard()

        controller.toggle("")
        sent?.onPartial("把周报")
        sent?.onFinal("把周报写了吧")
        sent?.onError("没听清,再试一次")

        assertEquals(emptyList<String>(), seen)
        assertEquals(emptyList<String>(), failures)
        assertEquals(DictationState.Listening(0f), controller.state.value)
    }

    /** 开着听、改成打字发出去了:识别服务随后报的「没听清」不出来 */
    @Test
    fun anErrorAfterSendingStaysQuiet() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        val failures = mutableListOf<String>()
        controller.onFailed = { failures += it }
        controller.toggle("")
        controller.discard()

        engine.emitError("没听清,再试一次")

        assertEquals(emptyList<String>(), failures)
    }

    /** 一个字都还没写进去时手动打了字:听到的接在打的字后面,两边都不丢 */
    @Test
    fun typingBeforeAnythingIsHeardMovesTheBase() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        var fieldText: String? = null
        controller.onText = { fieldText = it }
        controller.toggle("")

        controller.edited("记一下")
        engine.emitPartial("三点开会")

        assertEquals("记一下 三点开会", fieldText)
    }

    /** 识别偶尔报一段空的:不算写过字,也不能把已经写进去的清掉 */
    @Test
    fun blankPartialsAreIgnored() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        val seen = mutableListOf<String>()
        controller.onText = { seen += it }
        controller.toggle("")

        engine.emitPartial("")
        controller.edited("记")
        engine.emitPartial("一下")
        engine.emitPartial(" ")

        assertEquals(listOf("记 一下"), seen)
    }

    /** 已经写进去半截之后又手动改了:这一次听写到此为止,不再拿听到的盖掉改过的 */
    @Test
    fun typingAfterSomethingWasHeardEndsDictation() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        val seen = mutableListOf<String>()
        controller.onText = { seen += it }
        controller.toggle("")
        engine.emitPartial("三点")

        controller.edited("三点半")
        engine.emitPartial("三点开会")

        assertEquals(listOf("三点"), seen)
        assertEquals(DictationState.Idle, controller.state.value)
        assertEquals(1, engine.cancels)
    }

    /** 引擎起不来:不进在听,一句人话出去 */
    @Test
    fun aFailedStartReportsWithoutListening() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        var failure: String? = null
        controller.onFailed = { failure = it }
        engine.startResult = false

        controller.toggle("")

        assertEquals(DictationState.Idle, controller.state.value)
        assertEquals("这台手机没有可用的语音识别。", failure)
    }

    /** 离开组合:在听的一并停,引擎收掉 */
    @Test
    fun shuttingDownCancelsAndReleasesTheEngine() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        controller.toggle("")

        controller.shutdown()

        assertEquals(1, engine.cancels)
        assertEquals(1, engine.shutdowns)
        assertEquals(DictationState.Idle, controller.state.value)
    }

    /** 结果怎么接进输入框:空垫底直接用,非空垫一个空格(已有的尾空白规整掉),空结果不动 */
    @Test
    fun dictatedTextJoinsWithASingleSpace() {
        assertEquals("今天开会", composeDictatedText("", "今天开会"))
        assertEquals("记一下 今天开会", composeDictatedText("记一下", "今天开会"))
        assertEquals("记一下 今天开会", composeDictatedText("记一下 ", "今天开会"))
        assertEquals("记一下", composeDictatedText("记一下", "  "))
    }
}
