package com.gaozimeng.vela.android.ui

import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import androidx.activity.ComponentActivity
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performTextInput
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.attach.AttachmentUploader
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.attach.DraftAttachment
import com.gaozimeng.vela.android.attach.UploadState
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.data.ThumbnailCache
import com.gaozimeng.vela.android.data.ThumbnailFetch
import com.gaozimeng.vela.android.data.ThumbnailLoader
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.proto.Attachment
import com.gaozimeng.vela.android.proto.AttachmentKind
import com.gaozimeng.vela.android.proto.UserInput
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
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.ByteArrayOutputStream
import java.io.File

/** 对话页上几样东西叠在一起时的样子,照真机的尺寸与字号(432dp、字体 0.91、Android 11) */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-port-xhdpi", fontScale = 0.91f)
class ChatStackedScreenshotTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    @get:Rule
    val tmp = TemporaryFolder()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    @After
    fun tearDown() = scope.cancel()

    private class Uploading : AttachmentUploader {
        override val state =
            MutableStateFlow(
                listOf(DraftAttachment("d", Uri.parse("content://draft/d"), "周报数据.xlsx", isImage = false, UploadState.Uploading(0.4f))),
            )

        override fun add(uris: List<Uri>) = Unit

        override fun remove(id: String) = Unit

        override fun retry(id: String) = Unit

        override fun consume(ids: Set<String>) = Unit
    }

    private fun picture(): ByteArray {
        val bitmap = Bitmap.createBitmap(640, 400, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.rgb(40, 70, 110)) }
        return ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.JPEG, 90, it) }.toByteArray()
    }

    private fun attachment(
        name: String,
        kind: AttachmentKind,
        thumbnail: String = "",
    ) = Attachment.newBuilder().setName(name).setKind(kind).setThumbnailId(thumbnail).build()

    @Test
    fun everythingStackedOnThePhone() {
        val asked =
            saidRow(1, "").toBuilder()
                .setTimeMs(TIME)
                .setUser(
                    UserInput.newBuilder().setPlainText("对一下这两样").setText("对一下这两样")
                        .addAttachments(attachment("示意图.png", AttachmentKind.ATTACHMENT_KIND_IMAGE, "thumb"))
                        .addAttachments(attachment("报价单.pdf", AttachmentKind.ATTACHMENT_KIND_FILE)),
                ).build()
        val answer = "对过了:\n\n| 项目 | 报价 | 图上 |\n|---|---|---|\n| 主机 | 1200 | 1200 |\n| 支架 | 80 | 90 |\n\n支架差 10,依据见[报价说明](https://example.com/quote)。"
        val chat = chatWith(scope, ConversationState(rows = listOf(asked, replyRow(2, answer, turnId = 1).toBuilder().setTimeMs(TIME).build())))
        val picture = picture()
        val loader =
            ThumbnailLoader(
                fetch = { _, _ -> ThumbnailFetch.Got(picture) },
                cache = ThumbnailCache(File(tmp.root, "thumbs"), 1_000_000),
                online = MutableStateFlow<Any?>(Unit),
                io = Dispatchers.Unconfined,
            )
        compose.setContent {
            VelaTheme {
                CompositionLocalProvider(LocalThumbnails provides loader) {
                    ChatScreen(
                        chat = chat,
                        linkState = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 2), 0, 0),
                        macName = "测试的 Mac",
                        onOpenStatus = {},
                        now = 60_000,
                        clock = { TIME + 60_000 },
                        approvals = ApprovalState(pending = listOf(approvalRequest("r1", command = "rm -rf ~/Library/Caches/Vela"))),
                        attachments = ComposerAttachments(Uploading()) { _, _ -> },
                        nowBar = { NowBar(line = NowLine("a", "把周报写了吧", "终端 从看板导出这周完成的事项", NowTone.Working, "2 件"), onOpen = {}) },
                    )
                }
            }
        }
        compose.onNodeWithTag("composer-field").performTextInput("顺带把差额写进周报")
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(2_000)
        compose.waitForIdle()

        compose.onRoot().captureRoboImage(File(System.getProperty("roborazzi.output.dir"), "ChatStackedScreenshotTest.everythingStackedOnThePhone.png"))
    }

    private companion object {
        const val TIME = 1_798_180_320_000L
    }
}
