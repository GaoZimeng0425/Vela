package com.gaozimeng.vela.android.ui

import android.net.Uri
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasAnyDescendant
import androidx.compose.ui.test.hasScrollAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.attach.AttachmentUploader
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.attach.DraftAttachment
import com.gaozimeng.vela.android.attach.UploadState
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.tasks.NowLine
import com.gaozimeng.vela.android.tasks.NowTone
import com.gaozimeng.vela.android.ui.now.NowBar
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.ParameterizedRobolectricTestRunner
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * 带着附件、放行区被挤矮时:把放行卡从头一格 4dp 滚到底,每格点一次「放行」。凡是点得成的那一格,
 * 命令至少露出一整行连上下内边距(整块不到这么高的露整块);并且总有一格点得成、那时「放行」至少露半个。
 *
 * 936x432 一行命令时,点得成的格子里最靠边的那一两格「放行」只露一条边,这里只要求存在露过半的格子。
 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(ParameterizedRobolectricTestRunner::class)
@Config(sdk = [30])
class ChatAllowSightTest(
    private val screen: String,
    private val fontScale: Float,
    private val fourButtons: Boolean,
) {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var allowed = 0

    @After
    fun tearDown() = scope.cancel()

    private fun page() {
        val base = approvalRequest("r1", command = COMMAND, alwaysScope = "以后都放行 rm".takeIf { fourButtons })
        val request = if (fourButtons) base.toBuilder().setConversationScope("本次对话里放行 rm").build() else base
        val chat = chatWith(scope, ConversationState(rows = listOf(replyRow(1, "上一句回复"))))
        compose.setContent {
            VelaTheme {
                ChatScreen(
                    chat = chat,
                    linkState = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 2), 0, 0),
                    macName = "测试的 Mac",
                    onOpenStatus = {},
                    approvals = ApprovalState(pending = listOf(request)),
                    onAnswer = { _, _ -> allowed++ },
                    attachments = ComposerAttachments(Failed) { _, _ -> },
                    nowBar = { NowBar(line = NowLine("a", "把周报写了吧", "终端 导出事项", NowTone.Working, "2 件"), onOpen = {}) },
                )
            }
        }
        settle()
    }

    private fun settle() {
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(500)
        compose.waitForIdle()
    }

    private fun room() = compose.onNode(hasScrollAction() and hasAnyDescendant(hasText("放行")))

    private fun SemanticsNode.shown(): Float = boundsInRoot.height

    @Test
    fun allowOnlyCountsWithAWholeCommandLineInSight() {
        RuntimeEnvironment.setQualifiers("+$screen")
        RuntimeEnvironment.setFontScale(fontScale)
        compose.activityRule.scenario.recreate()
        page()
        val density = compose.activity.resources.displayMetrics.density
        val step = STEP_DP * density
        var counted = 0
        var halfAllow = false
        var at = 0
        while (true) {
            check(at++ < MAX_STEPS) { "滚了 $MAX_STEPS 格还没到底" }
            val allow = compose.onNodeWithText("放行").fetchSemanticsNode()
            val command = compose.onNodeWithTag("approval-asked", useUnmergedTree = true).fetchSemanticsNode()
            val target = allow.boundsInRoot
            if (target.height > 0f) {
                val before = allowed
                compose.onRoot().performTouchInput { click(target.center) }
                settle()
                if (allowed > before) {
                    counted++
                    val needed = minOf(command.size.height.toFloat(), SEEN_DP * density)
                    assertTrue("第 $at 格点成了,命令只露 ${command.shown() / density}dp", command.shown() >= needed - 1f)
                    if (allow.shown() >= allow.size.height / 2f) halfAllow = true
                }
            }
            val range = room().fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange]
            if (range.value() >= range.maxValue()) break
            room().performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, step) }
            settle()
        }
        assertTrue("一格都点不成", counted > 0)
        assertTrue("点得成的格子里「放行」都露不到半个", halfAllow)
    }

    companion object {
        private const val COMMAND = "rm -rf ~/Library/Caches/Vela"
        private const val STEP_DP = 4f
        private const val SEEN_DP = 40f
        private const val MAX_STEPS = 300

        @JvmStatic
        @ParameterizedRobolectricTestRunner.Parameters(name = "{0} 字{1} 四按钮={2}")
        fun cases(): List<Array<Any>> =
            listOf("w640dp-h360dp-land", "w936dp-h432dp-land", "w320dp-h568dp-port", "w360dp-h640dp-port").flatMap { screen ->
                listOf(1.0f, 1.3f).flatMap { font -> listOf(false, true).map { arrayOf<Any>(screen, font, it) } }
            }
    }
}

private object Failed : AttachmentUploader {
    override val state =
        MutableStateFlow(
            listOf(
                DraftAttachment("d", Uri.parse("content://draft/d"), "周报数据.xlsx", false, UploadState.Failed("超过 50 MB,传不了")),
            ),
        )

    override fun add(uris: List<Uri>) = Unit

    override fun remove(id: String) = Unit

    override fun retry(id: String) = Unit

    override fun consume(ids: Set<String>) = Unit
}

/** 一叠里按钮高度不一样的两张卡、加长草稿:给上面那张留的地方不能被下面那张顶掉 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w320dp-h568dp-port-xhdpi", fontScale = 1.3f)
class ChatStackedAllowTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val allowed = mutableListOf<String>()
    private val four =
        approvalRequest("r1", command = "rm -rf ~/Library/Caches/Vela", alwaysScope = "以后都放行 rm")
            .toBuilder()
            .setConversationScope("本次对话里放行 rm")
            .build()
    private val two = approvalRequest("r2", command = "ls")
    private var approvals by mutableStateOf(ApprovalState(pending = listOf(four, two)))

    @After
    fun tearDown() = scope.cancel()

    private fun page() {
        val chat = chatWith(scope, ConversationState(rows = listOf(replyRow(1, "上一句回复"))))
        compose.setContent {
            VelaTheme {
                ChatScreen(
                    chat = chat,
                    linkState = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 2), 0, 0),
                    macName = "测试的 Mac",
                    onOpenStatus = {},
                    approvals = approvals,
                    onAnswer = { id, _ -> allowed += id },
                    attachments = ComposerAttachments(Failed) { _, _ -> },
                    nowBar = { NowBar(line = NowLine("a", "把周报写了吧", "终端 导出事项", NowTone.Working, "2 件"), onOpen = {}) },
                )
            }
        }
        settle()
        compose.onNodeWithTag("composer-field").performTextInput("一\n二\n三\n四\n五\n六")
        settle()
    }

    private fun settle() {
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(500)
        compose.waitForIdle()
    }

    /** 从头一格 4dp 滚到底,每格点一次最上面那张的「放行」;点成过就算 */
    private fun topCardCanBeAllowed(): Boolean {
        val room = compose.onNode(hasScrollAction() and hasAnyDescendant(hasText("放行")))
        room.performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, -100_000f) }
        settle()
        val step = 4f * compose.activity.resources.displayMetrics.density
        repeat(400) {
            val target = compose.onAllNodesWithText("放行")[0].fetchSemanticsNode().boundsInRoot
            if (target.height > 0f) {
                compose.onRoot().performTouchInput { click(target.center) }
                settle()
                if ("r1" in allowed) return true
            }
            val range = room.fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange]
            if (range.value() >= range.maxValue()) return false
            room.performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, step) }
            settle()
        }
        error("滚了 400 格还没到底")
    }

    @Test
    fun aShorterCardBelowDoesNotTakeTheRoomOfTheTopOne() {
        page()
        assertTrue("上面那张四粒的怎么滚都点不成", topCardCanBeAllowed())
    }

    @Test
    fun theTopCardStillCanBeAllowedAfterTheOtherOneLeaves() {
        page()
        approvals = ApprovalState(pending = listOf(four))
        compose.mainClock.advanceTimeBy(5_000)
        settle()
        assertTrue("下面那张走了之后上面那张点不成", topCardCanBeAllowed())
    }

    /** 矮屏带键盘时附件那一块在输入条里滚:拖开过,一打字就回到光标那一行 */
    @Test
    @Config(sdk = [30], qualifiers = "w640dp-h360dp-land-xhdpi", fontScale = 1.0f)
    fun typingAfterDraggingComesBackToTheCursorLine() {
        approvals = ApprovalState()
        page()
        compose.runOnUiThread {
            val pixels = (200 * compose.activity.resources.displayMetrics.density).toInt()
            val insets =
                WindowInsetsCompat
                    .Builder()
                    .setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, pixels))
                    .setVisible(WindowInsetsCompat.Type.ime(), true)
                    .build()
            ViewCompat.dispatchApplyWindowInsets(compose.activity.findViewById<ViewGroup>(android.R.id.content).getChildAt(0), insets)
        }
        settle()

        fun fieldTop() = compose.onNodeWithTag("composer-field").getUnclippedBoundsInRoot().top.value
        val before = fieldTop()
        compose.onNodeWithTag("composer-surface").performTouchInput {
            swipe(Offset(centerX, 1f), Offset(centerX, height - 1f))
        }
        settle()
        assertTrue("没拖动:$before -> ${fieldTop()}", fieldTop() > before + 1f)

        compose.onNodeWithTag("composer-field").performTextInput("七")
        settle()
        assertEquals(before, fieldTop(), 0.5f)
    }
}
