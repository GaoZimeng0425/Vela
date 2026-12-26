package com.gaozimeng.vela.android.ui

import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.net.Uri
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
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
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.tasks.NowLine
import com.gaozimeng.vela.android.tasks.NowTone
import com.gaozimeng.vela.android.ui.now.NowBar
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.github.takahirom.roborazzi.captureRoboImage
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
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File

/** 矮屏、横屏带着附件:底下那排按钮整个在屏内,「放行」点得动 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class ChatShortScreenTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val answers = mutableListOf<ApprovalDecision>()

    @After
    fun tearDown() = scope.cancel()

    private class Files(initial: UploadState) : AttachmentUploader {
        override val state =
            MutableStateFlow(listOf(DraftAttachment("d", Uri.parse("content://draft/d"), "周报数据.xlsx", isImage = false, initial)))

        override fun add(uris: List<Uri>) = Unit

        override fun remove(id: String) = Unit

        override fun retry(id: String) = Unit

        override fun consume(ids: Set<String>) = Unit
    }

    private fun page(upload: UploadState = UploadState.Uploading(0.4f)) {
        compose.activity.window.setBackgroundDrawable(ColorDrawable(Color.BLACK))
        val chat = chatWith(scope, ConversationState(rows = listOf(replyRow(1, "上一句回复"))))
        compose.setContent {
            VelaTheme {
                ChatScreen(
                    chat = chat,
                    linkState = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 2), 0, 0),
                    macName = "测试的 Mac",
                    onOpenStatus = {},
                    approvals = ApprovalState(pending = listOf(approvalRequest("r1", command = "rm -rf ~/Library/Caches/Vela"))),
                    onAnswer = { _, decision -> answers += decision },
                    attachments = ComposerAttachments(Files(upload)) { _, _ -> },
                    nowBar = { NowBar(line = NowLine("a", "把周报写了吧", "终端 导出事项", NowTone.Working, "2 件"), onOpen = {}) },
                )
            }
        }
        settle()
    }

    private fun settle() {
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(1_500)
        compose.waitForIdle()
    }

    private fun typeWithKeyboard(height: Int) {
        compose.onNodeWithTag("composer-field").performClick()
        compose.runOnUiThread {
            val pixels = (height * compose.activity.resources.displayMetrics.density).toInt()
            val insets =
                WindowInsetsCompat
                    .Builder()
                    .setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, pixels))
                    .setVisible(WindowInsetsCompat.Type.ime(), true)
                    .build()
            ViewCompat.dispatchApplyWindowInsets(compose.activity.findViewById<ViewGroup>(android.R.id.content).getChildAt(0), insets)
        }
        settle()
        compose.onNodeWithTag("composer-field").performTextInput("顺带写进周报")
        settle()
    }

    /** 那几粒整个在键盘之上、屏幕之内,没被裁掉一点 */
    private fun assertButtonsWhole(keyboard: Int) {
        val root = compose.onRoot().getBoundsInRoot()
        for (tag in listOf("composer-plus", "composer-mic", "composer-send")) {
            val node = compose.onNodeWithTag(tag)
            val shown = node.getBoundsInRoot()
            val whole = node.getUnclippedBoundsInRoot()
            assertEquals("$tag 被裁了", (whole.bottom - whole.top).value, (shown.bottom - shown.top).value, 0.5f)
            assertTrue("$tag 伸出屏幕:${whole.top}..${whole.bottom}", whole.top.value >= 0f && whole.bottom.value <= root.bottom.value - keyboard + 0.5f)
            assertTrue("$tag 不到 36dp", (shown.bottom - shown.top).value >= 35.5f)
        }
    }

    private fun assertAllowWorks() {
        compose.onNodeWithText("放行").performScrollTo()
        settle()
        // 点的时候命令那一行整个还在眼前,不是只露个边
        val line = compose.onNodeWithText("rm -rf ~/Library/Caches/Vela")
        val whole = line.getUnclippedBoundsInRoot()
        val shown = line.getBoundsInRoot()
        assertEquals("命令被裁了", (whole.bottom - whole.top).value, (shown.bottom - shown.top).value, 0.5f)
        compose.onNodeWithText("放行").performClick()
        settle()
        assertEquals(listOf(ApprovalDecision.APPROVAL_DECISION_ALLOW), answers)
    }

    @Test
    @Config(qualifiers = "w640dp-h360dp-land-xhdpi")
    fun smallLandscape() {
        page()
        assertButtonsWhole(keyboard = 0)
        assertAllowWorks()
    }

    @Test
    @Config(qualifiers = "w640dp-h360dp-land-xhdpi")
    fun smallLandscapeTyping() {
        page()
        typeWithKeyboard(200)
        assertButtonsWhole(keyboard = 200)
    }

    @Test
    @Config(qualifiers = "w936dp-h432dp-land-xhdpi", fontScale = 0.91f)
    fun thePhoneTurnedSideways() {
        page()
        assertAllowWorks()
        typeWithKeyboard(210)
        assertButtonsWhole(keyboard = 210)
        compose.onRoot().captureRoboImage(File(System.getProperty("roborazzi.output.dir"), "ChatShortScreenTest.thePhoneTurnedSideways.png"))
    }

    @Test
    @Config(qualifiers = "w320dp-h568dp-port-xhdpi", fontScale = 1.3f)
    fun narrowWithBigTypeAndAFailedUpload() {
        page(UploadState.Failed("超过 50 MB,传不了"))
        assertAllowWorks()
        typeWithKeyboard(300)
        assertButtonsWhole(keyboard = 300)
    }
}
