package com.gaozimeng.vela.android.ui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.pinch
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.chat.PendingAttachment
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.data.ThumbnailCache
import com.gaozimeng.vela.android.data.ThumbnailFetch
import com.gaozimeng.vela.android.data.ThumbnailLoader
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.proto.Attachment
import com.gaozimeng.vela.android.proto.AttachmentKind
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.UserInput
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.github.takahirom.roborazzi.captureRoboImage
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowDialog
import java.io.ByteArrayOutputStream
import java.io.File
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.TimeZone

/** 对话页里一句话带的附件与消息时间(docs/design/chat-window.md)。图是这里自己画的 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-port-xhdpi")
class ChatAttachmentsTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    @get:Rule
    val tmp = TemporaryFolder()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val zone = ZoneId.of("Asia/Shanghai")
    private val answer = CompletableDeferred<ThumbnailFetch>()
    private var systemZone: TimeZone? = null

    @Before
    fun fixZone() {
        systemZone = TimeZone.getDefault()
        TimeZone.setDefault(TimeZone.getTimeZone(zone))
    }

    @After
    fun tearDown() {
        TimeZone.setDefault(systemZone)
        scope.cancel()
    }

    private fun at(text: String) = LocalDateTime.parse(text).atZone(zone).toInstant().toEpochMilli()

    private fun attachment(
        name: String,
        kind: AttachmentKind,
        thumbnail: String = "",
    ) = Attachment.newBuilder().setName(name).setKind(kind).setThumbnailId(thumbnail).build()

    private fun said(
        id: Long,
        plain: String,
        vararg attachments: Attachment,
    ): Row {
        val names = "附件:" + attachments.joinToString("、") { it.name }
        val input =
            UserInput
                .newBuilder()
                .setText(if (plain.isEmpty()) names else "$plain\n$names")
                .setPlainText(plain)
                .addAllAttachments(attachments.toList())
        return saidRow(id, "").toBuilder().setUser(input).setTimeMs(at("2026-12-25T14:32")).build()
    }

    private fun photo() = attachment("示意图.png", AttachmentKind.ATTACHMENT_KIND_IMAGE, "thumb-1")

    private fun setPage(rows: List<Row>) {
        val loader =
            ThumbnailLoader(
                fetch = { _, _ -> answer.await() },
                cache = ThumbnailCache(File(tmp.root, "thumbs"), 1_000_000),
                online = MutableStateFlow<Any?>(Unit),
                io = Dispatchers.Unconfined,
            )
        val chat = chatWith(scope, ConversationState(rows = rows))
        compose.setContent {
            VelaTheme {
                CompositionLocalProvider(LocalThumbnails provides loader) {
                    ChatScreen(
                        chat = chat,
                        linkState = LinkState.Connected("100.119.43.15:7791", VersionInfo("0.9.0", "42", "vela.remote.v1", 2), 0, 0),
                        macName = "测试的 Mac",
                        onOpenStatus = {},
                        now = 60_000,
                        clock = { at("2026-12-25T18:00") },
                    )
                }
            }
        }
        compose.waitForIdle()
    }

    private fun picture(): ByteArray {
        val bitmap = Bitmap.createBitmap(640, 400, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        canvas.drawColor(Color.rgb(40, 70, 110))
        val paint = Paint().apply { color = Color.rgb(230, 180, 80) }
        canvas.drawRect(40f, 60f, 280f, 340f, paint)
        canvas.drawCircle(460f, 200f, 120f, paint)
        return ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.JPEG, 90, it) }.toByteArray()
    }

    private fun bounds(text: String) = compose.onNodeWithText(text).fetchSemanticsNode().boundsInRoot

    private fun image() = compose.onNodeWithContentDescription("附件 示意图.png")

    @Test
    fun theWordsGoInTheBubbleAndTheFilesSitAboveIt() {
        setPage(listOf(said(1, "看看这个", attachment("报价单.pdf", AttachmentKind.ATTACHMENT_KIND_FILE))))

        compose.onAllNodesWithText("附件:", substring = true).assertCountEquals(0)
        val file = compose.onNodeWithContentDescription("附件 报价单.pdf").fetchSemanticsNode().boundsInRoot
        assertTrue(file.bottom <= bounds("看看这个").top)
    }

    @Test
    fun attachmentsWithoutWordsDrawNoEmptyBubbleAndKeepTheTime() {
        setPage(listOf(said(1, "", attachment("资料", AttachmentKind.ATTACHMENT_KIND_FOLDER))))

        compose.onNodeWithText("14:32").assertIsDisplayed()
        compose.onNodeWithContentDescription("附件 资料").assertIsDisplayed()
        val texts =
            compose
                .onNodeWithText("14:32")
                .fetchSemanticsNode()
                .config[SemanticsProperties.Text]
                .map { it.text }
        assertEquals(listOf("14:32"), texts)
    }

    @Test
    fun theTimeSitsUnderTheMessageAndReadsAsOneItemWithIt() {
        setPage(
            listOf(
                saidRow(1, "问一句").toBuilder().setTimeMs(at("2026-12-24T09:00")).build(),
                replyRow(2, "答一句", turnId = 1).toBuilder().setTimeMs(at("2026-12-25T09:01")).build(),
            ),
        )

        for ((words, time) in listOf("问一句" to "昨天 09:00", "答一句" to "09:01")) {
            val node = compose.onNodeWithText(words).fetchSemanticsNode()
            assertEquals(listOf(words, time), node.config[SemanticsProperties.Text].map { it.text })
        }
    }

    @Test
    fun anOldMacShowsNoTimesAndTheNamesAsBefore() {
        setPage(listOf(saidRow(1, "看看\n附件:a.txt")))

        compose.onNodeWithText("看看\n附件:a.txt").assertIsDisplayed()
        compose.onAllNodesWithText(":", substring = true).assertCountEquals(1)
    }

    @Test
    fun theListDoesNotMoveWhenThePictureArrives() {
        setPage(listOf(replyRow(1, "上一句"), said(2, "看图", photo())))
        val before = bounds("上一句")

        answer.complete(ThumbnailFetch.Got(picture()))
        compose.waitForIdle()

        assertEquals(before.top, bounds("上一句").top, 0.5f)
        val shown = image().fetchSemanticsNode().boundsInRoot
        val density = compose.density.density
        assertEquals(140f, shown.height / density, 1f)
        assertTrue(shown.width / density in 44f..180f)
    }

    @Test
    fun aPictureThatCannotBeFetchedFallsBackToItsName() {
        answer.complete(ThumbnailFetch.Gone)
        setPage(listOf(said(1, "看图", photo())))

        // 一块图标加名字:比缩略图的框矮得多
        val chip = image().fetchSemanticsNode().boundsInRoot
        assertTrue("${chip.height}", chip.height / compose.density.density < 60f)
    }

    @Test
    fun tappingAPictureShowsItFullScreenAndBackCloses() {
        answer.complete(ThumbnailFetch.Got(picture()))
        setPage(listOf(said(1, "看图", photo())))

        image().performClick()
        compose.waitForIdle()
        val viewer = compose.onNodeWithTag("image-viewer")
        viewer.assertIsDisplayed()
        viewer.performTouchInput {
            pinch(center - Offset(20f, 0f), center - Offset(200f, 0f), center + Offset(20f, 0f), center + Offset(200f, 0f))
        }
        viewer.assertIsDisplayed()

        compose.runOnUiThread { ShadowDialog.getLatestDialog().onBackPressed() }
        compose.waitForIdle()
        compose.onNodeWithTag("image-viewer").assertDoesNotExist()
    }

    /** 排着的那句与送到的那句:附件同样大小、靠同一条右边,发出那一刻不跳 */
    @Test
    fun aPendingAttachmentSitsExactlyLikeTheSentOne() {
        answer.complete(ThumbnailFetch.Got(picture()))
        val photoFile = tmp.newFile("local.jpg").apply { writeBytes(picture()) }
        val pendingFiles =
            listOf(
                PendingAttachment("p1", "示意图.png", isImage = true, path = photoFile.path),
                PendingAttachment("p2", "报价单.pdf", path = "/nowhere"),
            )
        val sentFiles = arrayOf(photo(), attachment("报价单.pdf", AttachmentKind.ATTACHMENT_KIND_FILE))
        val loader =
            ThumbnailLoader(
                fetch = { _, _ -> answer.await() },
                cache = ThumbnailCache(File(tmp.root, "thumbs"), 1_000_000),
                online = MutableStateFlow<Any?>(Unit),
                io = Dispatchers.Unconfined,
            )
        compose.setContent {
            VelaTheme {
                CompositionLocalProvider(LocalThumbnails provides loader) {
                    Column {
                        UserBubble("看看", null, null, attachments = { MessageAttachments(sentFiles.toList()) })
                        PendingBubble(PendingSend("r", "看看", attachments = pendingFiles), onResend = {}, onDiscard = {})
                    }
                }
            }
        }

        for (name in listOf("示意图.png", "报价单.pdf")) {
            val both = compose.onAllNodesWithContentDescription("附件 $name")
            compose.waitUntil(timeoutMillis = 5_000) {
                val widths = both.fetchSemanticsNodes().map { it.size.width }
                widths.size == 2 && widths.toSet().size == 1
            }
            val (sent, pending) = both.fetchSemanticsNodes().map { it.boundsInRoot }
            assertEquals(sent.height, pending.height, 0.5f)
            assertEquals(sent.right, pending.right, 0.5f)
        }
    }

    /** 大图盖满整屏:新来一张放行卡、点放行通知回来都让开;早就挂着的卡不拦着开图 */
    @Test
    fun aNewApprovalOrItsNotificationClosesThePicture() {
        answer.complete(ThumbnailFetch.Got(picture()))
        val first = approvalRequest("r1", command = "ls")
        var approvals by mutableStateOf(ApprovalState(pending = listOf(first)))
        var highlight by mutableStateOf<String?>(null)
        val loader =
            ThumbnailLoader(
                fetch = { _, _ -> answer.await() },
                cache = ThumbnailCache(File(tmp.root, "thumbs"), 1_000_000),
                online = MutableStateFlow<Any?>(Unit),
                io = Dispatchers.Unconfined,
            )
        val chat = chatWith(scope, ConversationState(rows = listOf(said(1, "看图", photo()))))
        compose.setContent {
            VelaTheme {
                CompositionLocalProvider(LocalThumbnails provides loader) {
                    ChatScreen(
                        chat = chat,
                        linkState = LinkState.Unpaired,
                        macName = "测试的 Mac",
                        onOpenStatus = {},
                        approvals = approvals,
                        highlightId = highlight,
                    )
                }
            }
        }
        fun open() {
            image().performClick()
            compose.onNodeWithTag("image-viewer").assertIsDisplayed()
        }

        open()
        approvals = ApprovalState(pending = listOf(first, approvalRequest("r2", command = "pwd")))
        compose.onNodeWithTag("image-viewer").assertDoesNotExist()
        compose.onNodeWithText("pwd").assertExists()

        open()
        highlight = "r1"
        compose.onNodeWithTag("image-viewer").assertDoesNotExist()
    }

    @Test
    fun attachmentsAndTimesOnAndroid11() {
        answer.complete(ThumbnailFetch.Got(picture()))
        setPage(
            listOf(
                saidRow(1, "昨天的那句").toBuilder().setTimeMs(at("2026-12-24T21:10")).build(),
                replyRow(2, "昨天的回复。", turnId = 1).toBuilder().setTimeMs(at("2026-12-24T21:11")).build(),
                said(3, "看看这两样", photo(), attachment("报价单.pdf", AttachmentKind.ATTACHMENT_KIND_FILE)),
                replyRow(4, "图是一张示意图,文件是报价单。", turnId = 3).toBuilder().setTimeMs(at("2026-12-25T14:33")).build(),
                said(5, "", attachment("资料", AttachmentKind.ATTACHMENT_KIND_FOLDER)),
            ),
        )

        compose.onRoot().captureRoboImage(File(System.getProperty("roborazzi.output.dir"), "ChatAttachmentsTest.attachmentsAndTimesOnAndroid11.png"))
    }
}
