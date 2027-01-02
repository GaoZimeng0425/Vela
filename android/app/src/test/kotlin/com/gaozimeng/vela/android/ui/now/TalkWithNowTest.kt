package com.gaozimeng.vela.android.ui.now

import android.Manifest
import android.app.Application
import android.content.ComponentName
import android.content.Intent
import android.content.pm.ResolveInfo
import android.content.pm.ServiceInfo
import android.os.Bundle
import android.os.Looper
import android.speech.RecognitionService
import android.speech.SpeechRecognizer
import androidx.activity.ComponentActivity
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.card
import com.gaozimeng.vela.android.ui.nav.VelaAppFixture
import com.gaozimeng.vela.android.ui.nav.request
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowSpeechRecognizer

/** 按住说话与「现在」条、面板、任务详情接在一起的地方(整个应用界面,识别服务是系统的替身) */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class TalkWithNowTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val tasks =
        TaskState(cards = listOf(card("a", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "整理下载目录", "desktop")))

    @Before
    fun aPhoneThatCanRecognizeSpeech() {
        val application = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(application).grantPermissions(Manifest.permission.RECORD_AUDIO)
        val service = ComponentName("speech", "speech.Service")
        val info =
            ResolveInfo().apply {
                serviceInfo =
                    ServiceInfo().apply {
                        packageName = service.packageName
                        name = service.className
                    }
            }
        @Suppress("DEPRECATION")
        shadowOf(application.packageManager).addResolveInfoForIntent(Intent(RecognitionService.SERVICE_INTERFACE), info)
    }

    private var holdMs = 0L

    private fun show(): VelaAppFixture {
        val app = VelaAppFixture(rows = 6, tasks = tasks, holdMs = holdMs)
        compose.setContent { VelaTheme { VelaApp(app.model, app.chat, app.tasks, app.commands, app.approvals) } }
        compose.waitForIdle()
        return app
    }

    private fun bounds(tag: String): Rect = compose.onNodeWithTag(tag).fetchSemanticsNode().boundsInRoot

    /** 按住麦克风超过 0.4 秒并让识别报出半句;手指留在屏上 */
    private fun holdAndSay(text: String): Offset {
        val mic = bounds("composer-mic").center
        compose.onRoot().performTouchInput { down(0, mic) }
        compose.mainClock.advanceTimeBy(500)
        compose.waitForIdle()
        shadowOf(Looper.getMainLooper()).idle()
        val heard = Bundle().apply { putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf(text)) }
        compose.runOnUiThread { shadowOf(ShadowSpeechRecognizer.getLatestSpeechRecognizer()).triggerOnPartialResults(heard) }
        shadowOf(Looper.getMainLooper()).idle()
        compose.waitForIdle()
        return mic
    }

    private fun liftAndSettle() {
        compose.onRoot().performTouchInput { up(0) }
        compose.mainClock.advanceTimeBy(3_000)
        compose.waitForIdle()
    }

    private fun assertStoppedAndKept(
        app: VelaAppFixture,
        text: String,
    ) {
        assertEquals(emptyList<Any>(), app.chat.pending.value)
        compose.onNodeWithTag("talk-panel").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").assertTextContains(text)
    }

    @Test
    fun theTalkPanelPushesTheNowBarUp() {
        show()
        val before = bounds("now-bar")
        holdAndSay("把周报写了")

        assertTrue(bounds("now-bar").bottom <= bounds("talk-panel").top)
        assertTrue(bounds("now-bar").top < before.top)
    }

    @Test
    fun slidingUpOverTheBarStillMeansCancel() {
        show()
        holdAndSay("算了")
        val bar = bounds("now-bar").center

        compose.onRoot().performTouchInput { moveTo(0, Offset(bar.x, bar.y - 100f)) }
        compose.waitForIdle()

        compose.onNodeWithText("松开取消").assertExists()
        compose.onNodeWithTag("now-panel").assertDoesNotExist()
    }

    @Test
    fun openingThePanelInterruptsAndSendsNothing() {
        val app = show()
        holdAndSay("说到一半")

        compose.onNodeWithTag("now-bar").performTouchInput {
            down(1, center)
            up(1)
        }
        compose.waitForIdle()
        compose.onNodeWithTag("now-panel").assertIsDisplayed()
        liftAndSettle()
        compose.runOnUiThread { app.model.closeBoard() }
        compose.waitForIdle()

        assertStoppedAndKept(app, "说到一半")
    }

    @Test
    fun openingATaskInterruptsAndSendsNothing() {
        val app = show()
        holdAndSay("说到一半")

        compose.runOnUiThread { app.model.openTask("a") }
        compose.waitForIdle()
        liftAndSettle()
        compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()

        assertStoppedAndKept(app, "说到一半")
    }

    @Test
    fun theNoteAndTheComposerKeepSeparateDrafts() {
        val app = show()
        compose.onNodeWithTag("composer-field").performTextInput("主框里的半句")
        compose.runOnUiThread { app.model.openTask("a") }
        compose.waitForIdle()
        compose.onNodeWithText("捎句话…").performClick()
        compose.onNodeWithText("主框里的半句").assertDoesNotExist()
        compose.onNodeWithTag("note-field").performTextInput("捎话里的半句")
        compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()

        compose.onNodeWithTag("composer-field", useUnmergedTree = true).assertTextContains("主框里的半句")
        compose.onNodeWithText("捎话里的半句").assertDoesNotExist()
    }

    @Test
    fun aNewApprovalCardInterruptsAndSendsNothing() {
        val app = show()
        holdAndSay("说到一半")

        app.ask(request("r", task = "a"))
        compose.waitForIdle()
        liftAndSettle()

        assertStoppedAndKept(app, "说到一半")
    }

    /** 撤回把卡放回来:说着话的这一次照被打断处理,撤回照样算数 */
    @Test
    fun takingAnAllowBackWhileTalkingDoesBothCleanly() {
        holdMs = 60_000
        val app = show()
        app.ask(request("r", task = "a"))
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(1_000)
        compose.onNodeWithText("允许").performClick()
        compose.waitForIdle()
        holdAndSay("说到一半")

        compose.onNodeWithText("撤销").performTouchInput {
            down(1, center)
            up(1)
        }
        compose.waitForIdle()
        liftAndSettle()

        assertStoppedAndKept(app, "说到一半")
        compose.onNodeWithText("允许").assertExists()
        assertEquals(emptyList<Any>(), app.answerer.answers)
    }

    private fun askThenLock(app: VelaAppFixture) {
        app.link.state.value = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0)
        app.ask(request("r", task = "a", command = "rm -rf ~/Downloads/tmp", scope = "这次运行内删这个目录不再问"))
        compose.waitForIdle()
        val mic = holdAndSay("顺手把照片也按月份分一下,发票单独放一个文件夹,分完告诉我")
        compose.onRoot().performTouchInput {
            moveTo(0, Offset(mic.x - 250f, mic.y))
            up(0)
        }
        compose.mainClock.advanceTimeBy(1_000)
        compose.waitForIdle()
        compose.onNodeWithTag("talk-send").assertExists()
    }

    /** 最挤的样子:小屏、大字、锁定着听写,放行卡放不下就收成一行,不带按钮;说完原样展开,按钮冷却过了才算数 */
    @Test
    @Config(sdk = [30], qualifiers = "w320dp-h640dp-port-xhdpi", fontScale = 1.3f)
    fun stackedOnASmallScreenTheCardFoldsIntoOneLineWithoutButtons() {
        val app = show()
        askThenLock(app)
        compose.onRoot().captureRoboImage("src/test/resources/roborazzi/TalkStackedOnSmallScreen.png")

        compose.onNodeWithText("有 1 件等你放行,说完再看").assertIsDisplayed()
        compose.onNodeWithText("等你 1").assertIsDisplayed()
        compose.onNodeWithText("允许").assertDoesNotExist()
        compose.onNodeWithText("拒绝").assertDoesNotExist()
        val screen = compose.onRoot().fetchSemanticsNode().boundsInRoot
        assertTrue(bounds("now-bar").bottom <= bounds("talk-panel").top)
        assertTrue(bounds("talk-panel").bottom <= screen.bottom)
        // 最新那句整句露在顶栏与底部那一叠之间
        val said = compose.onNodeWithText("第 6 句话").fetchSemanticsNode().boundsInRoot
        val title = compose.onNodeWithText("测试的 Mac").fetchSemanticsNode().boundsInRoot
        assertTrue("said=$said title=$title", said.top >= title.bottom)

        compose.onNodeWithTag("talk-cancel").performClick()
        compose.mainClock.autoAdvance = false
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(100)
        compose.onNodeWithText("有 1 件等你放行,说完再看").assertDoesNotExist()
        compose.onNodeWithText("允许").performClick()
        compose.mainClock.advanceTimeBy(100)
        assertEquals(emptyList<Any>(), app.answerer.answers)

        compose.mainClock.advanceTimeBy(1_000)
        compose.onNodeWithText("允许").performClick()
        compose.mainClock.advanceTimeBy(100)
        assertEquals(1, app.answerer.answers.size)
    }

    @Test
    @Config(sdk = [30], qualifiers = "w400dp-h1100dp-port-xhdpi")
    fun withRoomToSpareTheCardStaysWholeWhileTalking() {
        val app = show()
        askThenLock(app)

        compose.onNodeWithText("允许").assertIsDisplayed()
        compose.onNodeWithText("rm -rf ~/Downloads/tmp").assertIsDisplayed()
        compose.onNodeWithText("说完再看", substring = true).assertDoesNotExist()
    }
}
