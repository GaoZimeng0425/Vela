package com.gaozimeng.vela.android.ui

import android.content.Context
import android.graphics.ImageDecoder
import android.net.Uri
import androidx.compose.foundation.Image
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.gaozimeng.vela.android.attach.AttachmentUploader
import com.gaozimeng.vela.android.attach.DraftAttachment
import com.gaozimeng.vela.android.attach.UploadState
import com.gaozimeng.vela.android.attach.sendBlocker
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * 输入框上方那一排附件块(DESIGN.md「附件块」,docs/design/chat-window.md「附件」):图片是缩略图,
 * 别的是按类型的图标加文件名;右上角移除,正在传的写百分数、底边一条细线,没传上的整块点一下重试。放不下横向滚。
 * 发不出去时下面说为什么。
 */
@Composable
internal fun AttachmentTray(
    attachments: List<DraftAttachment>,
    onRemove: (String) -> Unit,
    onRetry: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val scroll = rememberScrollState()
    ScrollToNewest(scroll, attachments.size)
    Column(modifier.testTag("attachment-tray"), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp)) {
        Row(
            Modifier.horizontalScroll(scroll),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        ) {
            attachments.forEach { item ->
                AttachmentTile(item, onRemove = { onRemove(item.id) }, onRetry = { onRetry(item.id) })
            }
        }
        sendBlocker(attachments)?.let { reason ->
            Text(
                text = reason,
                style = VelaType.caption,
                color = VelaColors.textSecondary,
                modifier = Modifier.padding(horizontal = DesignTokens.Spacing.xs.dp).testTag("attachment-blocker"),
            )
        }
    }
}

/**
 * 高度不够时的附件块:压成一行矮的,小图标加名字加进度;没传上的原因直接写在那一件里(下面不再单出一行),
 * 点它重试。放不下横向滚
 */
@Composable
internal fun CompactAttachmentTray(
    attachments: List<DraftAttachment>,
    onRemove: (String) -> Unit,
    onRetry: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val scroll = rememberScrollState()
    ScrollToNewest(scroll, attachments.size)
    Row(
        modifier.horizontalScroll(scroll).testTag("attachment-tray-compact"),
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        attachments.forEach { item ->
            CompactAttachment(item, onRemove = { onRemove(item.id) }, onRetry = { onRetry(item.id) })
        }
    }
}

@Composable
private fun CompactAttachment(
    item: DraftAttachment,
    onRemove: () -> Unit,
    onRetry: () -> Unit,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    val failed = item.state as? UploadState.Failed
    val status =
        when (val state = item.state) {
            is UploadState.Uploading -> "${(state.progress.coerceIn(0f, 1f) * 100).toInt()}%"
            is UploadState.Failed -> "点此重试:${state.reason}"
            UploadState.Ready -> null
        }
    Row(
        Modifier
            .height(ComposerButtonSize)
            .clip(shape)
            .background(VelaColors.fill)
            .border(Hairline, VelaColors.glassEdge, shape)
            .then(if (failed == null) Modifier else Modifier.clickable(onClick = onRetry))
            .padding(start = DesignTokens.Spacing.sm.dp)
            .testTag("attachment-${item.id}"),
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(
            fileKind(item.name).icon,
            contentDescription = null,
            tint = VelaColors.textSecondary,
            modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
        )
        Text(
            item.name,
            style = VelaType.caption,
            color = VelaColors.primary,
            maxLines = 1,
            overflow = TextOverflow.MiddleEllipsis,
            // 没传上时原因比名字要紧:名字让出地方,移除键留在看得见处
            modifier = Modifier.widthIn(max = if (failed == null) WideTileWidth / 2 else WideTileWidth / 3),
        )
        status?.let {
            Text(
                it,
                style = VelaType.caption,
                color = if (failed == null) VelaColors.textSecondary else VelaColors.red,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.widthIn(max = WideTileWidth),
            )
        }
        // 画出来矮,点得到的范围系统会撑到最小触控区
        Box(
            Modifier
                .size(ComposerButtonSize)
                .clickable(onClick = onRemove)
                .semantics { contentDescription = "移除 ${item.name}" },
            contentAlignment = Alignment.Center,
        ) {
            Icon(MaterialSymbols.Close, contentDescription = null, tint = VelaColors.primary, modifier = Modifier.size(iconSize(DesignTokens.Typography.iconXs)))
        }
    }
}

/** 原因那一行的行高约是字号的几倍 */
private const val REASON_LINE = 1.4f

/** 没压过的附件块大约多高:那一排,发不出去时再加下面那句原因(按一行估) */
@Composable
internal fun trayHeightOf(attachments: List<DraftAttachment>): Dp {
    val reason = with(LocalDensity.current) { (DesignTokens.Typography.caption.size * REASON_LINE).sp.toDp() }
    return when {
        attachments.isEmpty() -> 0.dp
        sendBlocker(attachments) == null -> TileSize
        else -> TileSize + DesignTokens.Spacing.xs.dp + reason
    }
}

/** 给的高度够 [full] 就是整块的样子,不够就压成一行矮的 */
@Composable
internal fun FittedAttachmentTray(
    attachments: List<DraftAttachment>,
    full: Dp,
    uploader: AttachmentUploader,
) {
    BoxWithConstraints {
        if (constraints.hasBoundedHeight && maxHeight < full) {
            CompactAttachmentTray(attachments, onRemove = uploader::remove, onRetry = uploader::retry)
        } else {
            AttachmentTray(attachments, onRemove = uploader::remove, onRetry = uploader::retry)
        }
    }
}

/** 新加的那个在看得见的范围外时自己滚过去 */
@Composable
private fun ScrollToNewest(
    scroll: ScrollState,
    count: Int,
) {
    var seen by remember { mutableIntStateOf(count) }
    LaunchedEffect(count, scroll.maxValue) {
        if (count > seen && scroll.maxValue > 0) scroll.animateScrollTo(scroll.maxValue)
        if (count < seen || scroll.value == scroll.maxValue) seen = count
    }
}

@Composable
private fun AttachmentTile(
    item: DraftAttachment,
    onRemove: () -> Unit,
    onRetry: () -> Unit,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    val failed = item.state as? UploadState.Failed
    val thumbnail = item.isImage && failed == null
    Box(
        Modifier
            .height(TileSize)
            .width(if (thumbnail) TileSize else WideTileWidth)
            .clip(shape)
            .background(VelaColors.fill)
            .border(Hairline, VelaColors.glassEdge, shape)
            .testTag("attachment-${item.id}"),
    ) {
        val progress = (item.state as? UploadState.Uploading)?.progress?.coerceIn(0f, 1f)
        val percent = progress?.let { "${(it * 100).toInt()}%" }
        when {
            failed != null -> FailedBody(item.name, failed.reason, onRetry)

            thumbnail -> {
                Thumbnail(item.uri, item.name)
                percent?.let { ThumbnailPercent(it) }
            }

            else -> FileBody(item.name, status = percent, covered = RemoveSize)
        }
        progress?.let { ProgressLine(it, Modifier.align(Alignment.BottomStart)) }
        RemoveKey(item.name, onRemove, Modifier.align(Alignment.TopEnd))
    }
}

@Composable
private fun Thumbnail(
    uri: Uri,
    name: String,
) {
    val context = LocalContext.current
    val pixels = with(LocalDensity.current) { TileSize.roundToPx() }
    val image by produceState<ImageBitmap?>(null, uri) {
        value = withContext(Dispatchers.IO) { context.decodeThumbnail(uri, pixels) }
    }
    val bitmap = image
    if (bitmap == null) {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Icon(
                FileKind.Image.icon,
                contentDescription = name,
                tint = VelaColors.textSecondary,
                modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
            )
        }
    } else {
        Image(bitmap, contentDescription = name, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
    }
}

/** 缩到短边够填满一块;读不了(权限收回、不是图)回 null,画图标 */
internal fun Context.decodeThumbnail(
    uri: Uri,
    pixels: Int,
): ImageBitmap? =
    runCatching {
        ImageDecoder
            .decodeBitmap(ImageDecoder.createSource(contentResolver, uri)) { decoder, info, _ ->
                val shortSide = minOf(info.size.width, info.size.height).coerceAtLeast(1)
                decoder.setTargetSampleSize((shortSide / pixels).coerceAtLeast(1))
            }.asImageBitmap()
    }.getOrNull()

/**
 * 左边按类型的图标,右边文件名,底下一行状态([status]:传到百分之几、没传上)。
 * [covered] 是右上角被移除键占掉的宽,名字让开它
 */
@Composable
internal fun FileBody(
    name: String,
    status: String? = null,
    statusColor: Color = VelaColors.textSecondary,
    covered: Dp = 0.dp,
) {
    Row(
        Modifier.fillMaxSize().padding(horizontal = DesignTokens.Spacing.sm.dp),
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(
            fileKind(name).icon,
            contentDescription = null,
            tint = VelaColors.textSecondary,
            modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
        )
        Column {
            Text(
                name,
                style = VelaType.caption,
                color = VelaColors.primary,
                maxLines = 1,
                overflow = TextOverflow.MiddleEllipsis,
                modifier = Modifier.padding(end = covered),
            )
            status?.let { Text(it, style = VelaType.caption, color = statusColor, maxLines = 1) }
        }
    }
}

@Composable
private fun FailedBody(
    name: String,
    reason: String,
    onRetry: () -> Unit,
) {
    PressTarget(onClick = onRetry, modifier = Modifier.fillMaxSize().semantics { contentDescription = "$name,$reason,点一下重试" }) {
        FileBody(name, status = "没传上 · 重试", statusColor = VelaColors.red, covered = RemoveSize)
    }
}

/** 图片块没有名字那一行:百分数压在左下角的一小块底上 */
@Composable
private fun BoxScope.ThumbnailPercent(percent: String) {
    Text(
        percent,
        style = VelaType.caption,
        color = VelaColors.primary,
        modifier =
        Modifier
            .align(Alignment.BottomStart)
            .padding(DesignTokens.Spacing.sm.dp)
            .clip(RoundedCornerShape(DesignTokens.Radius.sm.dp))
            .background(VelaColors.backdrop.copy(alpha = UPLOADING_DIM))
            .padding(horizontal = DesignTokens.Spacing.xs.dp),
    )
}

/** 贴着底的一条细进度线,两头让开圆角 */
@Composable
private fun ProgressLine(
    done: Float,
    modifier: Modifier = Modifier,
) {
    Box(modifier.fillMaxWidth().padding(horizontal = DesignTokens.Radius.md.dp).padding(bottom = DesignTokens.Spacing.xs.dp)) {
        Box(
            Modifier
                .fillMaxWidth(done)
                .height(ProgressThickness)
                .clip(CircleShape)
                .background(VelaColors.textSecondary),
        )
    }
}

/** 右上角的移除键:画一个小圆,点得到的范围是整个 [TouchTarget] */
@Composable
private fun RemoveKey(
    name: String,
    onRemove: () -> Unit,
    modifier: Modifier = Modifier,
) {
    PressTarget(onClick = onRemove, modifier = modifier.size(TouchTarget).semantics { contentDescription = "移除 $name" }) {
        Box(
            Modifier
                .align(Alignment.TopEnd)
                .padding(DesignTokens.Spacing.xs.dp)
                .size(RemoveSize)
                .clip(CircleShape)
                .background(VelaColors.backdrop)
                .border(Hairline, VelaColors.glassEdge, CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            Icon(MaterialSymbols.Close, contentDescription = null, tint = VelaColors.primary, modifier = Modifier.size(iconSize(DesignTokens.Typography.iconXs)))
        }
    }
}

/** 一个附件块多高、图片块多宽 */
internal val TileSize: Dp = TouchTarget + DesignTokens.Spacing.lg.dp

/** 带文件名的块多宽 */
internal val WideTileWidth: Dp = TouchTarget * 7 / 2

/** 移除键画出来多大 */
private val RemoveSize: Dp = DesignTokens.Spacing.xl.dp

/** 进度线多粗 */
private val ProgressThickness: Dp = DesignTokens.Spacing.xs.dp / 2

private const val UPLOADING_DIM = 0.6f
