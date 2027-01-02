package com.gaozimeng.vela.android.ui

import android.net.Uri
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import com.gaozimeng.vela.android.attach.AttachmentOffer
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.attach.DraftAttachment
import com.gaozimeng.vela.android.attach.FakeUploader
import com.gaozimeng.vela.android.attach.FakeUploader.Companion.draft
import com.gaozimeng.vela.android.attach.MAX_ATTACHMENTS
import com.gaozimeng.vela.android.attach.UploadState
import com.gaozimeng.vela.android.attach.admit
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.SkillList
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.SkillCandidate
import com.gaozimeng.vela.android.voice.DictationController
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File

/** 「+」菜单、从它点开的命令与 skill、打字过滤、附件块与带附件的发送 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w432dp-h936dp-port-400dpi")
class ComposerPlusTest {
    @get:Rule
    val compose = createComposeRule()

    private val sent = mutableListOf<String>()
    private val sentFiles = mutableListOf<Pair<String, List<DraftAttachment>>>()
    private val notices = mutableListOf<String>()

    private fun setBar(
        uploader: FakeUploader? = null,
        initialText: String = "",
        offer: AttachmentOffer = AttachmentOffer.Offered,
    ) {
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
                    onDictationFailed = { notices += it },
                    onSend = { sent += it },
                    onStop = {},
                    pickerOpen = open,
                    onPickerOpenChange = { open = it },
                    onPickPermission = {},
                    onPickEffort = {},
                    initialText = initialText,
                    attachments = uploader?.let { ComposerAttachments(it, offer) { text, files -> sentFiles += text to files } },
                )
            }
        }
    }

    private fun tap(tag: String) = compose.onNodeWithTag(tag).performClick()

    @Test
    fun anOldMacGetsNoAttachmentRowsAndSaysWhy() {
        setBar(FakeUploader(), offer = AttachmentOffer.OldMac)
        tap("composer-plus")
        compose.onNodeWithTag("menu-照片").assertDoesNotExist()
        compose.onNodeWithText("更新 Mac 上的 Vela 后能发附件").assertIsDisplayed()
    }

    @Test
    fun offlineTheDraftStaysButNothingNewIsOffered() {
        setBar(FakeUploader(listOf(draft("a"))), offer = AttachmentOffer.Hidden)
        compose.onNodeWithTag("attachment-a").assertExists()
        tap("composer-plus")
        compose.onNodeWithTag("menu-照片").assertDoesNotExist()
        compose.onNodeWithText("更新 Mac 上的 Vela 后能发附件").assertDoesNotExist()
    }

    @Test
    fun withoutAChannelThereAreNoAttachmentRows() {
        setBar()

        tap("composer-plus")

        compose.onNodeWithTag("menu-命令").assertIsDisplayed()
        compose.onNodeWithTag("menu-Skill").assertIsDisplayed()
        listOf("照片", "拍照", "文件").forEach { compose.onNodeWithTag("menu-$it").assertDoesNotExist() }
    }

    @Test
    fun withAChannelTheMenuOffersPhotosCameraAndFiles() {
        setBar(FakeUploader())

        tap("composer-plus")

        listOf("照片", "拍照", "文件", "命令", "Skill").forEach { compose.onNodeWithTag("menu-$it").assertIsDisplayed() }
    }

    @Test
    fun onlyOneCardAtATimeAndPlusClosesItsOwn() {
        setBar()

        tap("composer-plus")
        tap("composer-chip")
        compose.onNodeWithTag("plus-menu").assertDoesNotExist()
        compose.onNodeWithTag("picker").assertIsDisplayed()
        tap("composer-plus")
        compose.onNodeWithTag("picker").assertDoesNotExist()
        tap("composer-plus")

        compose.onNodeWithTag("plus-menu").assertDoesNotExist()
    }

    @Test
    fun commandsOpenFromTheMenuWithoutTouchingTheDraft() {
        setBar(initialText = "写到一半")

        tap("composer-plus")
        tap("menu-命令")

        compose.onNodeWithTag("composer-sheet").assertIsDisplayed()
        compose.onNodeWithText("重新开始对话").assertIsDisplayed()
        // 命令就四条,不给搜索框
        compose.onNodeWithTag("sheet-search").assertDoesNotExist()
        compose.onNodeWithText("重新开始对话").performClick()
        compose.onNodeWithTag("composer-sheet").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").assertTextContains("写到一半")
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun typingAfterTheSlashFilters() {
        setBar()
        tap("composer-field")

        compose.onNodeWithTag("composer-field").performTextInput("帮我／ne")

        compose.onNodeWithText("重新开始对话").assertIsDisplayed()
        compose.onNodeWithText("压缩上下文").assertDoesNotExist()
        compose.onNodeWithTag("sheet-search").assertDoesNotExist()
    }

    @Test
    fun aBareEffortCommandOpensThePicker() {
        setBar(initialText = "/effort")

        tap("composer-send")

        compose.onNodeWithTag("picker").assertIsDisplayed()
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun attachmentsAloneCanBeSentAndAreClearedAfterwards() {
        val uploader = FakeUploader(listOf(draft("a"), draft("b")))
        setBar(uploader)

        compose.onNodeWithTag("attachment-tray").assertIsDisplayed()
        tap("composer-send")

        assertEquals(listOf("a", "b"), sentFiles.single().second.map { it.id })
        assertEquals("", sentFiles.single().first)
        assertTrue(uploader.state.value.isEmpty())
        compose.onNodeWithTag("attachment-tray").assertDoesNotExist()
    }

    @Test
    fun sendWaitsForUploadsAndSaysWhy() {
        val uploader = FakeUploader(listOf(draft("a", UploadState.Uploading(0.4f))))
        setBar(uploader, initialText = "看看这个")

        compose.onNodeWithText("附件还在传,传完才能发").assertIsDisplayed()
        compose.onNodeWithTag("composer-send").assertIsNotEnabled()
        compose.onNodeWithText("40%").assertIsDisplayed()

        uploader.state.value = listOf(draft("a"))
        compose.waitForIdle()
        tap("composer-send")

        assertEquals("看看这个", sentFiles.single().first)
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun aFailedUploadCanBeRetriedOrRemoved() {
        val uploader = FakeUploader(listOf(draft("a", UploadState.Failed("传断了"))))
        setBar(uploader)

        compose.onNodeWithContentDescription("a.pdf,传断了,点一下重试").performClick()
        assertEquals(listOf("a"), uploader.retried)
        compose.onNodeWithContentDescription("移除 a.pdf").performClick()

        assertEquals(listOf("a"), uploader.removed)
        compose.onNodeWithTag("attachment-tray").assertDoesNotExist()
    }

    @Test
    fun runningACommandLeavesTheAttachments() {
        val uploader = FakeUploader(listOf(draft("a")))
        setBar(uploader, initialText = "/compact")

        tap("composer-send")

        assertEquals(1, uploader.state.value.size)
        assertTrue(sentFiles.isEmpty())
    }

    @Test
    fun picksAreCappedAndNotAddedTwice() {
        val current = (1..MAX_ATTACHMENTS - 1).map { draft("$it") }
        val picked = listOf(current.first().uri, Uri.parse("content://fake/x"), Uri.parse("content://fake/y"))

        val admission = admit(current, picked)

        assertEquals(listOf(Uri.parse("content://fake/x")), admission.accepted)
        assertTrue(admission.overflow)
    }

    /** 进程被收走再回来:通道手里是空的,按记下的地址重新加;读不了的直说,不装作还在 */
    @Test
    fun attachmentsComeBackAfterTheProcessIsRebuilt() {
        val kept = File.createTempFile("kept", ".txt").apply { deleteOnExit() }
        val restoration = StateRestorationTester(compose)
        var uploader =
            FakeUploader(listOf(draft("a", uri = Uri.fromFile(kept)), draft("b", uri = Uri.parse("file:///gone/b.txt"))))
        restoration.setContent {
            val tray = rememberDraftAttachments(uploader) { notices += it }
            Text("${tray.size} 个")
        }
        compose.waitForIdle()
        uploader = FakeUploader()

        restoration.emulateSavedInstanceStateRestore()

        compose.waitUntil(timeoutMillis = 5_000) { uploader.added.isNotEmpty() }
        assertEquals(listOf(Uri.fromFile(kept)), uploader.added)
        compose.waitUntil(timeoutMillis = 5_000) { notices.isNotEmpty() }
        assertEquals(listOf("有 1 个附件读不到了,要再选一次"), notices)
    }

    /** 进程被收走后相机的结果先到:原来那几个照样加回来,不因为手里已经有一个就丢掉 */
    @Test
    fun aPhotoArrivingFirstDoesNotDropTheRestoredDraft() {
        val kept = File.createTempFile("kept", ".txt").apply { deleteOnExit() }
        val restoration = StateRestorationTester(compose)
        var uploader = FakeUploader(listOf(draft("a", uri = Uri.fromFile(kept))))
        restoration.setContent {
            val tray = rememberDraftAttachments(uploader) { notices += it }
            Text("${tray.size} 个")
        }
        compose.waitForIdle()
        uploader = FakeUploader(listOf(draft("photo")))

        restoration.emulateSavedInstanceStateRestore()

        compose.waitUntil(timeoutMillis = 5_000) { uploader.added.isNotEmpty() }
        assertEquals(listOf(Uri.fromFile(kept)), uploader.added)
    }

    @Test
    fun theSkillSearchOnlyShowsForALongList() {
        var count by mutableStateOf(0)
        compose.setContent {
            val items = (1..count).map { SkillCandidate.newBuilder().setName("s$it").build() }
            CommandSheet(ComposerTrigger.Skills, skills = SkillList(loading = count == 0, items = items), onQueryChange = {})
        }
        compose.onNodeWithTag("sheet-search").assertDoesNotExist()
        count = 8
        compose.onNodeWithTag("sheet-search").assertDoesNotExist()
        count = 9
        compose.onNodeWithTag("sheet-search").assertIsDisplayed()
    }

    @Test
    fun skillsOpenFromTheMenu() {
        setBar()

        tap("composer-plus")
        tap("menu-Skill")

        compose.onNodeWithContentDescription("正在读取 skill").assertExists()
    }
}
