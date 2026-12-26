package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpRect
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.voice.DictationController
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * 看得见的边界(2026-12-25 用户:「自动放行按钮为什么左面没有 padding,跟上下不一致」):
 * 量的是画出来的圆与胶囊,不是外面那圈透明的触控区。左、下、右与收起时的上边同为 10dp,圆角与外框同心。
 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w432dp-h936dp-port-400dpi")
class ComposerEdgesTest {
    @get:Rule
    val compose = createComposeRule()

    private fun setBar(
        width: Dp = 432.dp,
        fontScale: Float = 1f,
        autofocus: Boolean = false,
    ) {
        compose.setContent {
            val dictation = remember { DictationController(FakeDictationEngine()) }
            var open by remember { mutableStateOf(false) }
            CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, fontScale)) {
                Box(Modifier.width(width).height(760.dp), contentAlignment = Alignment.BottomCenter) {
                    ComposerBar(
                        running = false,
                        mode = PermissionMode.PERMISSION_MODE_AUTO_APPROVE,
                        permissionOptions = listOf(AUTO),
                        effort = Effort.EFFORT_HIGH,
                        efforts = emptyList(),
                        commands = null,
                        dictation = dictation,
                        onDictationFailed = {},
                        onSend = {},
                        onStop = {},
                        pickerOpen = open,
                        onPickerOpenChange = { open = it },
                        onPickPermission = {},
                        onPickEffort = {},
                        autofocus = autofocus,
                    )
                }
            }
        }
    }

    private fun surface(): DpRect = compose.onNodeWithTag("composer-surface").getUnclippedBoundsInRoot()

    private fun face(owner: String): DpRect =
        compose.onNode(hasTestTag(COMPOSER_FACE) and hasAnyAncestor(hasTestTag(owner)), useUnmergedTree = true).getUnclippedBoundsInRoot()

    private fun assertDp(
        expected: Float,
        actual: Dp,
        what: String,
    ) = assertEquals(what, expected, actual.value, TOLERANCE)

    private fun assertEvenEdges(checkTop: Boolean) {
        val bar = surface()
        val plus = face("composer-plus")
        val chip = face("composer-chip")
        val mic = face("composer-mic")
        assertDp(VISIBLE_EDGE, plus.left - bar.left, "左")
        assertDp(VISIBLE_EDGE, bar.bottom - plus.bottom, "下(+)")
        assertDp(VISIBLE_EDGE, bar.bottom - chip.bottom, "下(胶囊)")
        assertDp(VISIBLE_EDGE, bar.right - mic.right, "右")
        if (checkTop) assertDp(VISIBLE_EDGE, plus.top - bar.top, "上")
    }

    @Test
    fun collapsedEdgesAreEven() {
        setBar()

        assertEvenEdges(checkTop = true)
    }

    @Test
    fun expandedEdgesAreEven() {
        setBar(autofocus = true)

        assertEvenEdges(checkTop = false)
    }

    @Test
    fun narrowScreenWithLargeTextKeepsTheEdges() {
        setBar(width = 320.dp, fontScale = 1.3f)

        assertEvenEdges(checkTop = true)
    }

    @Test
    fun theCardsLineUpWithTheBar() {
        setBar()
        val left = surface().left

        compose.onNodeWithTag("composer-plus").performClick()

        compose.onNodeWithTag("plus-menu").assertExists()
        assertDp(left.value, compose.onNodeWithTag("plus-menu").getUnclippedBoundsInRoot().left, "菜单左沿对齐输入条")
        assertDp(left.value, surface().left, "输入条没挪")
    }

    private companion object {
        /** 胶囊高 36,药丸高 56:上下各 10 */
        const val VISIBLE_EDGE = 10f
        const val TOLERANCE = 0.5f
        val AUTO: PermissionModeOption =
            PermissionModeOption.newBuilder().setMode(PermissionMode.PERMISSION_MODE_AUTO_APPROVE).setLabel("自动放行").build()
    }
}
