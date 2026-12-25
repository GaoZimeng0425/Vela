package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Application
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
import androidx.compose.ui.test.click
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performTouchInput
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.TalkSession
import org.junit.Before
import org.junit.Rule
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 按住说话的界面测试共用的架子:摆好输入条,手指怎么按、识别那边报什么 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
abstract class ComposerHoldHarness {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    protected val sent = mutableListOf<String>()
    protected val failures = mutableListOf<String>()
    internal val engine = FakeDictationEngine()
    protected var draggedBy = 0f
    protected lateinit var talk: TalkSession
    protected var pickerOpen by mutableStateOf(false)
    protected val window = FakeWindow()

    protected class FakeWindow : WindowInfo {
        override var isWindowFocused by mutableStateOf(true)
    }

    @Before
    fun grantTheMicrophone() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
    }

    protected fun setBar(initialText: String = "") {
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
    protected fun Bar(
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
    protected fun pressAndHold(): Offset {
        val mic = compose.onNodeWithTag("composer-mic").fetchSemanticsNode().boundsInRoot.center
        compose.onRoot().performTouchInput { down(mic) }
        compose.mainClock.advanceTimeBy(500)
        compose.waitForIdle()
        return mic
    }

    protected fun moveTo(position: Offset) {
        compose.onRoot().performTouchInput { moveTo(position) }
        compose.waitForIdle()
    }

    protected fun lift() {
        compose.onRoot().performTouchInput { up() }
        compose.waitForIdle()
    }

    protected fun hear(text: String) = compose.runOnIdle { engine.listener?.onPartial(text) }

    protected fun finish(text: String) = compose.runOnIdle { engine.listener?.onFinal(text) }

    protected fun micCentre(): Offset = compose.onNodeWithTag("composer-mic").fetchSemanticsNode().boundsInRoot.center

    protected fun tapMic() {
        val mic = micCentre()
        compose.onRoot().performTouchInput { click(mic) }
        compose.waitForIdle()
    }

    /** 上一句松手了、还在等最后一段时,手指又落在麦克风上 */
    protected fun downWhileTheLastSentenceIsStillOut(heard: String?) {
        setBar()
        pressAndHold()
        if (heard != null) hear(heard)
        lift()
        compose.onRoot().performTouchInput { down(micCentre()) }
        compose.waitForIdle()
    }

    protected fun pass(millis: Long) {
        compose.mainClock.advanceTimeBy(millis)
        compose.waitForIdle()
    }
}
