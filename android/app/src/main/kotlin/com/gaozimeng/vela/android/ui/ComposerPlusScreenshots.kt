package com.gaozimeng.vela.android.ui

import android.graphics.Bitmap
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.attach.AttachmentUploader
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.attach.DraftAttachment
import com.gaozimeng.vela.android.attach.UploadState
import com.gaozimeng.vela.android.chat.PendingAttachment
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.chat.SendState
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.SkillList
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.proto.SkillCandidate
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationEngine
import com.gaozimeng.vela.android.voice.DictationListener
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import java.io.File

/**
 * 「+」菜单、从它点开的弹窗与附件块给截图回归用,照用户那台手机画:Android 11、432dp 宽、字体 0.91 倍。
 * 收起与展开也各一张,看得见的边距在这台机器上量。
 */

private const val PHONE_WIDTH_DP = 432
private const val PHONE_HEIGHT_DP = 600
private const val PHONE_FONT = 0.91f
private const val PHONE_API = 30
private const val HALF = 0.4f

private val auto =
    PermissionModeOption
        .newBuilder()
        .setMode(PermissionMode.PERMISSION_MODE_AUTO_APPROVE)
        .setLabel("自动放行")
        .build()

/** 只摆状态、什么都不做的附件通道 */
private class PreviewUploader(
    items: List<DraftAttachment>,
) : AttachmentUploader {
    override val state = MutableStateFlow(items)

    override fun add(uris: List<Uri>) {}

    override fun remove(id: String) {}

    override fun retry(id: String) {}

    override fun consume(ids: Set<String>) {}
}

private class SilentEngine : DictationEngine {
    override fun start(listener: DictationListener): Boolean = false

    override fun stop() {}

    override fun cancel() {}

    override fun shutdown() {}
}

private fun attachment(
    name: String,
    state: UploadState,
) = DraftAttachment(id = name, uri = Uri.parse("content://preview/$name"), name = name, isImage = false, state = state)

@Composable
private fun OnPhone(
    card: ComposerCard? = null,
    files: List<DraftAttachment> = emptyList(),
    autofocus: Boolean = false,
    initialText: String = "",
) {
    VelaTheme {
        val dictation = remember { DictationController(SilentEngine()) }
        val uploader = remember { PreviewUploader(files) }
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop), contentAlignment = Alignment.BottomCenter) {
            ComposerBar(
                running = false,
                mode = PermissionMode.PERMISSION_MODE_AUTO_APPROVE,
                permissionOptions = listOf(auto),
                effort = Effort.EFFORT_HIGH,
                efforts = emptyList(),
                commands = null,
                dictation = dictation,
                onDictationFailed = {},
                onSend = {},
                onStop = {},
                pickerOpen = card != null,
                onPickerOpenChange = {},
                onPickPermission = {},
                onPickEffort = {},
                initialText = initialText,
                autofocus = autofocus,
                attachments = ComposerAttachments(uploader) { _, _ -> },
                initialCard = card ?: ComposerCard.Picker,
            )
        }
    }
}

@Preview(name = "Phone · Collapsed", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhoneCollapsedPreview() {
    OnPhone()
}

@Preview(name = "Phone · Expanded", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhoneExpandedPreview() {
    OnPhone(autofocus = true)
}

@Preview(name = "Phone · Plus menu", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhonePlusMenuPreview() {
    OnPhone(card = ComposerCard.Menu)
}

@Preview(name = "Phone · Commands", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhoneCommandsPreview() {
    OnPhone(card = ComposerCard.Commands)
}

@Preview(name = "Phone · Skills", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhoneSkillsPreview() {
    OnPhone(card = ComposerCard.Skills)
}

@Preview(name = "Phone · Collapsed draft", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhoneCollapsedDraftPreview() {
    OnPhone(initialText = "帮我把这周的周报写了吧,顺带看看报价单")
}

/** 传着、好了、没传上各一个:发送键点不了,下面写着原因 */
@Preview(name = "Phone · Many skills", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhoneManySkillsPreview() {
    val skills = (1..9).map { SkillCandidate.newBuilder().setName("skill-$it").setDescription("第 $it 个示例 skill").build() }
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop).padding(DesignTokens.Spacing.lg.dp), contentAlignment = Alignment.BottomCenter) {
            CommandSheet(ComposerTrigger.Skills, skills = SkillList(loading = false, items = skills), onQueryChange = {})
        }
    }
}

@Preview(name = "Phone · Pending with attachments", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhonePendingAttachmentsPreview() {
    val context = LocalContext.current
    // 现画一张图存进缓存:排着的那句画的是手机上的拷贝,没有文件就只剩图标
    val picture =
        remember {
            File(context.cacheDir, "preview-picture.png").also { file ->
                val bitmap = Bitmap.createBitmap(PICTURE_WIDTH, PICTURE_HEIGHT, Bitmap.Config.ARGB_8888)
                bitmap.eraseColor(VelaColors.fillActive.toArgb())
                file.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            }
        }
    val files =
        listOf(
            PendingAttachment("p1", "截图.png", isImage = true, path = picture.path),
            PendingAttachment("p2", "报价单.pdf", path = "/nowhere/p2"),
        )
    VelaTheme {
        CompositionLocalProvider(LocalDecodeOn provides Dispatchers.Unconfined) {
            Column(Modifier.fillMaxSize().background(VelaColors.backdrop).padding(DesignTokens.Spacing.lg.dp)) {
                PendingBubble(PendingSend("a", "看看这两样", attachments = files), onResend = {}, onDiscard = {})
                PendingBubble(PendingSend("b", "", attachments = files.take(1), state = SendState.Uploading, progress = HALF), onResend = {}, onDiscard = {})
            }
        }
    }
}

private const val PICTURE_WIDTH = 480
private const val PICTURE_HEIGHT = 320

@Preview(name = "Phone · Attachments", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = PHONE_FONT, apiLevel = PHONE_API)
@Composable
internal fun PhoneAttachmentsPreview() {
    OnPhone(
        files =
        listOf(
            attachment("季度复盘.pdf", UploadState.Uploading(HALF)),
            attachment("录屏.mov", UploadState.Failed("超过 50 MB,传不了")),
            attachment("会议纪要.md", UploadState.Ready),
        ),
        initialText = "帮我看看这几个",
    )
}
