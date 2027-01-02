package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.click
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.nav.VelaAppFixture
import com.gaozimeng.vela.android.ui.nav.request
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowToast

/** 整条命令没摆在眼前就点不到「允许」:键盘升着放不下、底部那一叠让开键盘、叠着时命令滚出去了的那张 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [30], qualifiers = "w360dp-h640dp-port-xhdpi", fontScale = 1.3f)
class ApprovalKeyboardTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val app =
        VelaAppFixture(rows = 3, tasks = TaskState(cards = listOf(card("a", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "整理下载目录", "desktop"))))

    private fun show() {
        compose.setContent { VelaTheme { VelaApp(app.model, app.chat, app.tasks, app.commands, app.approvals) } }
        app.link.state.value = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0)
        settle()
    }

    private fun settle() {
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(1_500)
        compose.waitForIdle()
    }

    private fun keyboard(visible: Boolean) {
        compose.runOnUiThread { compose.activity.dispatchKeyboard(visible) }
        settle()
    }

    private fun ask(task: String = "a") {
        app.ask(request("r", task = task, command = "rm -rf ~/Downloads/tmp"))
        settle()
    }

    @Test
    fun withTheKeyboardUpACardThatDoesNotFitFoldsAndATapBringsItBack() {
        show()
        ask()
        compose.onNodeWithTag("composer-field").performClick()
        compose.onNodeWithTag("composer-field").performTextInput("一\n二\n三\n四\n五\n六")
        keyboard(visible = true)

        compose.onNodeWithText("有 1 件等你放行,收起键盘再看").assertIsDisplayed()
        compose.onNodeWithText("允许").assertDoesNotExist()
        compose.onRoot().captureRoboImage("src/test/resources/roborazzi/ApprovalFoldedOverKeyboard.png")

        compose.mainClock.autoAdvance = false
        compose.onNodeWithText("有 1 件等你放行,收起键盘再看").performClick()
        compose.mainClock.advanceTimeBy(100)
        compose.onNodeWithTag("composer-field", useUnmergedTree = true).assertIsNotFocused()
        compose.runOnUiThread { compose.activity.dispatchKeyboard(false) }
        compose.mainClock.advanceTimeBy(100)
        compose.onNodeWithText("允许").performClick()
        compose.mainClock.advanceTimeBy(100)
        assertEquals(emptyList<Any>(), app.answerer.answers)

        compose.mainClock.advanceTimeBy(1_500)
        compose.onNodeWithText("允许").performClick()
        compose.mainClock.advanceTimeBy(100)
        assertEquals(listOf("r" to ApprovalDecision.APPROVAL_DECISION_ALLOW), app.answerer.answers)
    }

    private fun writeNote() {
        show()
        compose.runOnUiThread { app.model.openTask("a") }
        settle()
        compose.onNodeWithText("捎句话…").performClick()
        compose.onNodeWithTag("note-field").performTextInput("捎话里的半句")
        keyboard(visible = true)
        ask(task = "别的任务")
    }

    private fun keyboardTop(): Float = compose.onRoot().fetchSemanticsNode().boundsInRoot.bottom - KEYBOARD_PX

    private fun bounds(text: String): Rect = compose.onNodeWithText(text).fetchSemanticsNode().boundsInRoot

    /** 放得下也收成一行:升起来的卡正好压在「发出」那儿,手快会把放行当发出点了 */
    @Test
    @Config(sdk = [30], qualifiers = "w360dp-h760dp-port-xhdpi", fontScale = 1.0f)
    fun whileTypingTheRisingStackIsOneLineSoNothingCanBeAllowedByAccident() {
        show()
        compose.runOnUiThread { app.model.openTask("a") }
        settle()
        compose.onNodeWithText("捎句话…").performClick()
        compose.onNodeWithTag("note-field").performTextInput("捎话里的半句")
        keyboard(visible = true)
        val send = bounds("发出").center
        ask(task = "别的任务")

        val line = "有 1 件等你放行,收起键盘再看"
        compose.onNodeWithText(line).assertIsDisplayed()
        assertTrue("${bounds(line)}", bounds(line).bottom <= keyboardTop())
        compose.onNodeWithText("允许").assertDoesNotExist()
        compose.onRoot().performTouchInput { click(send) }
        settle()
        assertEquals(emptyList<Any>(), app.answerer.answers)

        keyboard(visible = false)
        compose.onNodeWithText("允许").assertIsDisplayed()
        compose.onNodeWithTag("note-field").assertTextContains("捎话里的半句")
    }

    @Test
    @Config(sdk = [30], qualifiers = "w360dp-h480dp-port-xhdpi", fontScale = 1.3f)
    fun theRisingCardFoldsWhenTheKeyboardLeavesNoRoom() {
        writeNote()

        val line = "有 1 件等你放行,收起键盘再看"
        compose.onNodeWithText(line).assertIsDisplayed()
        assertTrue(bounds(line).bottom <= keyboardTop())
        compose.onNodeWithText("允许").assertDoesNotExist()

        compose.onNodeWithText(line).performClick()
        keyboard(visible = false)
        compose.onNodeWithText("允许").assertExists()
        compose.onNodeWithTag("note-field").assertTextContains("捎话里的半句")
    }

    /** 两张叠着,滚到第一张的命令整个出了视口、或只露半行,按钮还在:点了不算;露够了才算 */
    @Test
    fun aCardWhoseCommandHasScrolledAwayCannotBeAllowed() {
        val answers = mutableListOf<String>()
        val state =
            ApprovalState(
                pending = listOf(request("one", command = "echo one"), request("two", command = "echo two")),
            )
        compose.setContent {
            VelaTheme {
                Column(Modifier.height(200.dp).testTag("window").verticalScroll(rememberScrollState())) {
                    ApprovalStack(state, emptySet(), { id, _ -> answers += id }, onDismissNotice = {})
                }
            }
        }
        settle()

        fun allow() = compose.onAllNodesWithText("允许")[0]
        fun scrollBy(dy: Float) {
            compose.onNodeWithTag("window").performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, dy) }
            settle()
        }
        val top = compose.onNodeWithTag("window").fetchSemanticsNode().boundsInRoot.top
        val command = compose.onAllNodesWithTag("approval-asked", useUnmergedTree = true)[0].fetchSemanticsNode()
        val bottom = command.positionInRoot.y + command.size.height - top
        scrollBy(bottom + 20f)

        allow().assertIsDisplayed()
        allow().performClick()
        settle()
        assertEquals(emptyList<String>(), answers)
        // 挡下了要说一声,不能点了没反应
        assertEquals("先看一眼上面的命令", ShadowToast.getTextOfLatestToast())

        // 露出半块(二十多 dp)还认不全那一行,照样不算
        scrollBy(-20f - command.size.height / 2f)
        allow().performClick()
        settle()
        assertEquals(emptyList<String>(), answers)

        scrollBy(-command.size.height / 2f)
        allow().performClick()
        settle()
        assertEquals(listOf("one"), answers)
    }

    private companion object {
        /** [dispatchKeyboard] 给的键盘高度 */
        const val KEYBOARD_PX = 600
    }
}
