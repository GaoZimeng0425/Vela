package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import com.gaozimeng.vela.android.ui.components.ToastHost
import com.gaozimeng.vela.android.ui.components.ToastHostState
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** toast 的状态:新顶旧、收走的只收自己那条;挂出来的那粒数秒自己滑走,换新一条计时从头数 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-port-xhdpi")
class ToastTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    /** 连发两条:新的顶掉旧的,文案当场换 */
    @Test
    fun aNewToastTakesOverTheOldOne() {
        val state = ToastHostState()
        state.show("第一条")
        assertEquals("第一条", state.current?.text)
        state.show("第二条")
        assertEquals("第二条", state.current?.text)
        assertEquals(2L, state.current?.id)
    }

    /** 收走旧的那条时,别把刚顶上来的新的误收了 */
    @Test
    fun dismissOnlyTakesDownItsOwnToast() {
        val state = ToastHostState()
        state.show("第一条")
        val first = state.current!!.id
        state.show("第二条")
        state.dismiss(first)
        assertEquals("第二条", state.current?.text)
        state.dismiss(state.current!!.id)
        assertNull(state.current)
    }

    /** 挂出来、数秒自己收走;再发一条又挂出来、又自己收走(收走的计时在墙钟上,给个短的档照常收) */
    @Test
    fun theToastShowsAndGoesAwayByItself() {
        val state = ToastHostState()
        compose.setContent { VelaTheme { ToastHost(state = state, durationMs = 1_500) } }
        compose.runOnIdle { state.show("已复制") }
        compose.waitUntil(5_000) { compose.onAllNodesWithTag("toast").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("toast").assertExists()
        // 到点自己收走(等滑出的动画也走完)
        compose.waitUntil(5_000) { compose.onAllNodesWithTag("toast").fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithTag("toast").assertDoesNotExist()
        // 再发一条:重新挂出来、又自己收走
        compose.runOnIdle { state.show("再一条") }
        compose.waitUntil(5_000) { compose.onAllNodesWithTag("toast").fetchSemanticsNodes().isNotEmpty() }
        compose.waitUntil(5_000) { compose.onAllNodesWithTag("toast").fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithTag("toast").assertDoesNotExist()
    }
}
