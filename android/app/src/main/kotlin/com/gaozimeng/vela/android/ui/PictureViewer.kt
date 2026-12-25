package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.gaozimeng.vela.android.data.Thumbnail
import com.gaozimeng.vela.android.data.ThumbnailLoader
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 一张图铺满全屏:双指放大、拖着看;返回键或左上角的叉退出。大图还没到先摆列表里那张 */
@Composable
internal fun PictureViewer(
    thumbnailId: String,
    loader: ThumbnailLoader,
    onClose: () -> Unit,
) {
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val full = rememberThumbnail(loader, thumbnailId, FULL_EDGE)
        val bitmap = (full as? Thumbnail.Image)?.bitmap ?: loader.cached(thumbnailId, THUMBNAIL_EDGE)
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop).testTag("image-viewer")) {
            if (bitmap != null) {
                Zoomable {
                    Image(
                        bitmap = remember(bitmap) { bitmap.asImageBitmap() },
                        contentDescription = "大图",
                        contentScale = ContentScale.Fit,
                        modifier = Modifier.fillMaxSize(),
                    )
                }
            } else {
                Text(text = "大图没取到", style = VelaType.body, color = VelaColors.textSecondary, modifier = Modifier.align(Alignment.Center))
            }
            PressTarget(onClick = onClose, modifier = Modifier.align(Alignment.TopStart).statusBarsPadding()) {
                Icon(
                    imageVector = MaterialSymbols.Close,
                    contentDescription = "关闭",
                    tint = VelaColors.primary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconLg)),
                )
            }
        }
    }
}

/** 双指缩放到 [MAX_ZOOM] 倍;放大后拖着看,拖不出图外 */
@Composable
private fun Zoomable(content: @Composable () -> Unit) {
    var scale by remember { mutableStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    Box(
        Modifier
            .fillMaxSize()
            .pointerInput(Unit) {
                detectTransformGestures { _, pan, zoom, _ ->
                    scale = (scale * zoom).coerceIn(1f, MAX_ZOOM)
                    offset = within(offset + pan, scale, size)
                }
            }
            .graphicsLayer {
                scaleX = scale
                scaleY = scale
                translationX = offset.x
                translationY = offset.y
            },
    ) {
        content()
    }
}

private fun within(
    offset: Offset,
    scale: Float,
    size: IntSize,
): Offset {
    val x = size.width * (scale - 1) / 2
    val y = size.height * (scale - 1) / 2
    return Offset(offset.x.coerceIn(-x, x), offset.y.coerceIn(-y, y))
}

/** Mac 存下的那份最长就是这么多 */
private const val FULL_EDGE = 2048
private const val MAX_ZOOM = 4f
