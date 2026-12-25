package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.data.Thumbnail
import com.gaozimeng.vela.android.data.ThumbnailLoader
import com.gaozimeng.vela.android.proto.Attachment
import com.gaozimeng.vela.android.proto.AttachmentKind
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 缩略图从哪儿取;null(没接上,如预览)时图片也只出图标加名字 */
val LocalThumbnails = staticCompositionLocalOf<ThumbnailLoader?> { null }

/** 点了一张图 */
val LocalOpenPicture = compositionLocalOf<(Attachment) -> Unit> { {} }

/** 一句话带的附件:靠右,一件一行,排在气泡上方(docs/design/chat-window.md「消息列表」) */
@Composable
internal fun MessageAttachments(attachments: List<Attachment>) {
    Column(
        horizontalAlignment = Alignment.End,
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
    ) {
        attachments.forEach { attachment ->
            val loader = LocalThumbnails.current
            if (loader == null || attachment.thumbnailId.isEmpty()) {
                FileChip(attachment)
            } else {
                Picture(attachment, loader)
            }
        }
    }
}

/** 这张缩略图现在的样子,null 是还在取;连接换了而还没取到的,再要一次。离开屏幕时协程取消,在途的调用跟着停 */
@Composable
internal fun rememberThumbnail(
    loader: ThumbnailLoader,
    id: String,
    edge: Int,
): Thumbnail? {
    var thumbnail by remember(loader, id, edge) {
        mutableStateOf<Thumbnail?>(loader.cached(id, edge)?.let { Thumbnail.Image(it) })
    }
    val session by loader.online.collectAsStateWithLifecycle()
    LaunchedEffect(loader, id, edge, session) {
        if (thumbnail !is Thumbnail.Image) thumbnail = loader.load(id, edge)
    }
    return thumbnail
}

/**
 * 一张图。图的长宽比取到之前不知道,所以高定死 [PictureHeight]、只有宽跟着图走:到没到列表都不挪。
 * 太宽太窄的裁掉多出来的,整张点开看。
 */
@Composable
private fun Picture(
    attachment: Attachment,
    loader: ThumbnailLoader,
) {
    val thumbnail = rememberThumbnail(loader, attachment.thumbnailId, THUMBNAIL_EDGE)
    if (thumbnail == Thumbnail.Gone) return FileChip(attachment)
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    val open = LocalOpenPicture.current
    val bitmap = (thumbnail as? Thumbnail.Image)?.bitmap
    val width =
        bitmap?.let { (PictureHeight * it.width.toFloat() / it.height).coerceIn(PictureMinWidth, PictureMaxWidth) }
            ?: PictureMaxWidth
    PressTarget(onClick = { if (bitmap != null) open(attachment) }, onClickLabel = "看大图") {
        Box(
            Modifier
                .width(width)
                .height(PictureHeight)
                .clip(shape)
                .background(VelaColors.fill)
                .border(Hairline, VelaColors.glassEdge, shape)
                .semantics { contentDescription = "附件 ${attachment.name}" },
            contentAlignment = Alignment.Center,
        ) {
            if (bitmap == null) {
                FileLabel(attachment)
            } else {
                Image(
                    bitmap = remember(bitmap) { bitmap.asImageBitmap() },
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.size(width, PictureHeight),
                )
            }
        }
    }
}

/** 图标加名字的一块:文件、文件夹、出不了缩略图的图 */
@Composable
private fun FileChip(attachment: Attachment) {
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    FileLabel(
        attachment,
        Modifier
            .background(VelaColors.fill, shape)
            .border(Hairline, VelaColors.glassEdge, shape)
            .padding(DesignTokens.Spacing.sm.dp)
            .clearAndSetSemantics { contentDescription = "附件 ${attachment.name}" },
    )
}

@Composable
private fun FileLabel(
    attachment: Attachment,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier,
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(
            imageVector =
            if (attachment.kind == AttachmentKind.ATTACHMENT_KIND_FOLDER) MaterialSymbols.Folder else MaterialSymbols.Description,
            contentDescription = null,
            tint = VelaColors.textSecondary,
            modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
        )
        Text(
            text = attachment.name,
            style = VelaType.label,
            color = VelaColors.primary,
            maxLines = 1,
            overflow = TextOverflow.MiddleEllipsis,
        )
    }
}

/** 列表里要的尺寸:最长边的像素 */
internal const val THUMBNAIL_EDGE = 512

/** 缩略图的框:高 140、宽 44 到 180,同 Mac 的上限与短边下限 */
private val PictureHeight = TouchTarget * 2 + DesignTokens.Spacing.xxl.dp + DesignTokens.Spacing.xl.dp
private val PictureMaxWidth = TouchTarget * 3 + DesignTokens.Spacing.xxl.dp + DesignTokens.Spacing.md.dp
private val PictureMinWidth = TouchTarget - DesignTokens.Spacing.xs.dp
