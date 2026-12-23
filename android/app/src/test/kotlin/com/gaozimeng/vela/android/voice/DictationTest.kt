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
        var cancels = 0
        var shutdowns = 0

        override fun start(newListener: DictationListener): Boolean {
            listener = newListener
            // 真引擎起不来时先给一句人话再回假;替身照这个次序
            if (!startResult) newListener.onError("这台手机没有可用的语音识别。")
            return startResult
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

    /** 在听时再按一下:停(结果作废),回到空闲 */
    @Test
    fun togglingAgainCancels() {
        val engine = FakeEngine()
        val controller = DictationController(engine)
        controller.toggle("")

        controller.toggle("")

        assertEquals(1, engine.cancels)
        assertEquals(DictationState.Idle, controller.state.value)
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
