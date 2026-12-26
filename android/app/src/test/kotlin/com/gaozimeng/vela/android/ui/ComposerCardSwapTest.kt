package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.attach.AttachmentOffer
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.attach.FakeUploader
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.voice.DictationController
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * 输入条上方的几张小卡互相换(2026-12-26 用户:点 skill、命令以后弹窗从上面位移到下面):
 * 上一张还在淡出、占着自己的高度时,新的一张从头到尾都贴着输入条,不先悬在上面再掉下来。
 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w432dp-h936dp-port-400dpi")
class ComposerCardSwapTest {
    @get:Rule
    val compose = createComposeRule()

    private fun setBar() {
        compose.setContent {
            val dictation = remember { DictationController(FakeDictationEngine()) }
            var open by remember { mutableStateOf(false) }
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.BottomCenter) {
                ComposerBar(
                    running = false,
                    mode = PermissionMode.PERMISSION_MODE_STANDARD,
                    permissionOptions = emptyList(),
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
                    attachments = ComposerAttachments(FakeUploader(), AttachmentOffer.Offered) { _, _ -> },
                )
            }
        }
    }

    /** 点 [button],一帧一帧量 [card] 的底边;放大缩小的动画绕着底边走,底边该一直不动 */
    private fun bottomsWhileOpening(
        button: String,
        card: String,
    ): List<Float> {
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        compose.onNodeWithTag(button).performClick()
        val bottoms =
            (0 until FRAMES).mapNotNull {
                compose.mainClock.advanceTimeByFrame()
                compose
                    .onAllNodesWithTag(card)
                    .fetchSemanticsNodes()
                    .singleOrNull()
                    ?.boundsInRoot
                    ?.bottom
            }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
        return bottoms
    }

    private fun assertStaysOnTheBar(
        bottoms: List<Float>,
        card: String,
    ) {
        val bar = compose.onNodeWithTag("composer-surface").fetchSemanticsNode().boundsInRoot.top
        val settled = compose.onNodeWithTag(card).fetchSemanticsNode().boundsInRoot.bottom
        val dp = compose.density.density
        assertTrue("$card 只量到 ${bottoms.size} 帧", bottoms.size > FRAMES / 2)
        assertTrue("$card 停下时没贴着输入条", (bar - settled) / dp in 0f..GAP)
        bottoms.forEachIndexed { frame, bottom -> assertEquals("$card 第 $frame 帧的底边挪了", settled / dp, bottom / dp, TOLERANCE) }
    }

    @Test
    fun commandsOpenInPlaceWhileTheMenuLeaves() {
        setBar()
        compose.onNodeWithTag("composer-plus").performClick()

        assertStaysOnTheBar(bottomsWhileOpening("menu-命令", "composer-sheet"), "composer-sheet")
    }

    @Test
    fun theLeavingMenuDoesNotJumpUp() {
        setBar()
        compose.onNodeWithTag("composer-plus").performClick()
        compose.waitForIdle()
        val before = compose.onNodeWithTag("plus-menu").fetchSemanticsNode().boundsInRoot.bottom

        // 命令弹窗比菜单高:菜单收走的那几帧不能被它顶上去
        val leaving = bottomsWhileOpening("menu-命令", "plus-menu")

        val dp = compose.density.density
        assertTrue("没量到收走的那几帧", leaving.isNotEmpty())
        leaving.forEachIndexed { frame, bottom -> assertEquals("菜单第 $frame 帧的底边挪了", before / dp, bottom / dp, TOLERANCE) }
    }

    @Test
    fun skillsOpenInPlaceWhileTheMenuLeaves() {
        setBar()
        compose.onNodeWithTag("composer-plus").performClick()

        assertStaysOnTheBar(bottomsWhileOpening("menu-Skill", "composer-sheet"), "composer-sheet")
    }

    @Test
    fun thePickerAndTheMenuSwapInPlace() {
        setBar()
        compose.onNodeWithTag("composer-plus").performClick()

        assertStaysOnTheBar(bottomsWhileOpening("composer-chip", "picker"), "picker")
        compose.onNodeWithTag("composer-chip").performClick()
        compose.onNodeWithTag("composer-chip").performClick()
        assertStaysOnTheBar(bottomsWhileOpening("composer-plus", "plus-menu"), "plus-menu")
    }

    private companion object {
        /** 开合的弹簧走完还有余 */
        const val FRAMES = 60

        /** 小卡离输入条最多这么远(dp) */
        const val GAP = 12f

        /** 缩放时卡底那点内边距跟着缩,差不到这么多(dp) */
        const val TOLERANCE = 2f
    }
}
