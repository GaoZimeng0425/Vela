package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertContentDescriptionEquals
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.voice.DictationController
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 输入条里的听写:听到的字怎么写进来、怎么停,与打字、发送、命令碰到一起时谁让谁。识别引擎用替身 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ComposerDictationTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val sent = mutableListOf<String>()
    private val failures = mutableListOf<String>()
    private val engine = FakeDictationEngine()

    @Before
    fun grantTheMicrophone() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
    }

    /** 整屏的内容区上浮着输入条,点内容区退出编辑,与对话页一样 */
    private fun setBar(initialText: String = "") {
        compose.setContent {
            val focusManager = LocalFocusManager.current
            val dictation = remember { DictationController(engine) }
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.BottomCenter) {
                Box(Modifier.fillMaxSize().endEditingOnTap(focusManager, dictation).testTag("page"))
                ComposerBar(
                    running = false,
                    mode = PermissionMode.PERMISSION_MODE_STANDARD,
                    permissionOptions = emptyList(),
                    effort = Effort.EFFORT_HIGH,
                    efforts = emptyList(),
                    commands = null,
                    dictation = dictation,
                    onDictationFailed = { failures += it },
                    onSend = { sent += it },
                    onStop = {},
                    onOpenPicker = {},
                    initialText = initialText,
                )
            }
        }
    }

    private fun px(dp: Dp): Int = with(compose.density) { dp.roundToPx() }

    private fun heightPx(tag: String): Int = compose.onNodeWithTag(tag).fetchSemanticsNode().size.height

    @Test
    fun theMicInTheCollapsedPillStartsDictation() {
        setBar()

        compose.onNodeWithTag("composer-mic").performClick()

        assertEquals(1, engine.starts)
    }

    @Test
    fun whatWentWrongWithDictationIsSaidAsItIs() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()

        compose.runOnIdle { engine.listener?.onError("没听清,再试一次") }

        assertEquals(listOf("没听清,再试一次"), failures)
    }

    @Test
    fun sendingWhileListeningDoesNotBringTheSentTextBack() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()
        compose.runOnIdle { engine.listener?.onPartial("把周报写了吧") }
        compose.onNodeWithTag("composer-send").performClick()

        // 识别服务收尾慢一拍,整句这时才到
        compose.runOnIdle { engine.listener?.onFinal("把周报写了吧") }

        assertEquals(listOf("把周报写了吧"), sent)
        compose.onNodeWithTag("composer-send").assertDoesNotExist()
        assertEquals(1, engine.cancels)
    }

    @Test
    fun dictatingFromThePillShowsAllThatWasHeard() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()

        // 没拿焦点(键盘不起来),但长开了:听到的字看得全
        assertEquals(px(104.dp), heightPx("composer-surface"))
        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        compose.runOnIdle { engine.listener?.onFinal("把周报写了吧") }
        assertEquals(px(56.dp), heightPx("composer-surface"))
    }

    @Test
    fun typingAfterDictationGoesOnFromItsEnd() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()
        compose.runOnIdle { engine.listener?.onFinal("把周报写了") }

        compose.onNodeWithTag("composer-field").performTextInput("吧")

        compose.onNodeWithTag("composer-field").assertTextContains("把周报写了吧")
    }

    @Test
    fun theMicSaysWhatTappingItDoesWhileListening() {
        setBar()
        compose.onNodeWithTag("composer-mic").assertContentDescriptionEquals("听写")

        compose.onNodeWithTag("composer-mic").performClick()

        compose.onNodeWithTag("composer-mic").assertContentDescriptionEquals("停止听写")
    }

    @Test
    fun theVoiceBarsAreNotCutOffWhileListening() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()

        val bars = compose.onNodeWithTag("composer-voice-bars", useUnmergedTree = true)
        assertEquals(bars.getUnclippedBoundsInRoot(), bars.getBoundsInRoot())
    }

    @Test
    fun tappingTheMicTwiceInTheSameSpotStopsInsteadOfSending() {
        setBar()
        val mic = compose.onNodeWithTag("composer-mic").fetchSemanticsNode().boundsInRoot.center
        compose.onRoot().performTouchInput { click(mic) }
        compose.runOnIdle { engine.listener?.onPartial("把周报") }

        compose.onRoot().performTouchInput { click(mic) }

        assertEquals(emptyList<String>(), sent)
        assertEquals(1, engine.stops)
        compose.onNodeWithTag("composer-field").assertTextContains("把周报")
    }

    @Test
    fun tappingThePageStopsListeningAndKeepsWhatWasHeard() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()
        compose.runOnIdle { engine.listener?.onPartial("把周报") }

        compose.onNodeWithTag("page").performTouchInput { click(topCenter.copy(y = 40f)) }

        assertEquals(1, engine.stops)
        assertEquals(px(56.dp), heightPx("composer-surface"))
        compose.runOnIdle { engine.listener?.onFinal("把周报写了吧") }
        compose.onNodeWithTag("composer-field").assertTextContains("把周报写了吧")
    }

    @Test
    fun backStopsListeningInsteadOfLeaving() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()

        // 等界面重组完再按:返回处理要到在听之后那一次重组才挂上
        compose.runOnIdle { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()

        assertEquals(1, engine.stops)
        assertEquals(px(56.dp), heightPx("composer-surface"))
        assertEquals(false, compose.activity.isFinishing)
    }

    @Test
    fun aLateResultDoesNotOverwriteWhatWasTyped() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()
        compose.runOnIdle { engine.listener?.onPartial("把周报写了") }
        compose.onNodeWithTag("composer-mic").performClick()
        compose.onNodeWithTag("composer-field").performTextInput(",下午三点前")

        compose.runOnIdle { engine.listener?.onFinal("把周报写了") }

        compose.onNodeWithTag("composer-field").assertTextContains("把周报写了,下午三点前")
    }

    @Test
    fun runningACommandEndsDictation() {
        setBar(initialText = "/new")
        compose.onNodeWithTag("composer-mic").performClick()

        compose.onNodeWithTag("composer-send").performClick()
        compose.runOnIdle { engine.listener?.onPartial("你好") }

        assertEquals(emptyList<String>(), sent)
        // 命令词清掉了、听写也停了:输入框是空的,没有发送键
        compose.onNodeWithTag("composer-send").assertDoesNotExist()
    }
}
