package com.gaozimeng.vela.android.ui

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.toSize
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

/** 一张图铺满全屏:双指放大、拖着看;返回键或左上角的叉退出。大图还没到、取不到时摆手上的小图 */
@Composable
internal fun PictureViewer(
    thumbnailId: String,
    loader: ThumbnailLoader,
    onClose: () -> Unit,
) {
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val full = rememberThumbnail(loader, thumbnailId, FULL_EDGE)
        val small by produceState<Bitmap?>(null, loader, thumbnailId) { value = loader.stored(thumbnailId, THUMBNAIL_EDGE) }
        val bitmap = (full as? Thumbnail.Image)?.bitmap ?: small
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop).testTag("image-viewer")) {
            if (bitmap != null) {
                Zoomable(IntSize(bitmap.width, bitmap.height)) {
                    Image(
                        bitmap = remember(bitmap) { bitmap.asImageBitmap() },
                        contentDescription = "大图",
                        contentScale = ContentScale.Fit,
                        modifier = Modifier.fillMaxSize(),
                    )
                }
            }
            if (full !is Thumbnail.Image) {
                val place = if (bitmap == null) Alignment.Center else Alignment.BottomCenter
                Note(if (full == null) "正在取大图" else "大图没取到", Modifier.align(place))
            }
            CloseButton(onClose, Modifier.align(Alignment.TopStart).statusBarsPadding())
        }
    }
}

/** 垫一块底色:压在图上也看得清 */
@Composable
private fun Note(
    text: String,
    modifier: Modifier,
) {
    Text(
        text = text,
        style = VelaType.body,
        color = VelaColors.textSecondary,
        modifier =
        modifier
            .navigationBarsPadding()
            .padding(DesignTokens.Spacing.md.dp)
            .background(VelaColors.backdrop, CircleShape)
            .padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.xs.dp),
    )
}

/** 叉下面垫一个深色圆底:白底长截图上也看得见 */
@Composable
private fun CloseButton(
    onClose: () -> Unit,
    modifier: Modifier,
) {
    PressTarget(onClick = onClose, modifier = modifier) {
        Icon(
            imageVector = MaterialSymbols.Close,
            contentDescription = "关闭",
            tint = VelaColors.primary,
            modifier =
            Modifier
                .background(VelaColors.backdrop, CircleShape)
                .padding(DesignTokens.Spacing.xs.dp)
                .size(iconSize(DesignTokens.Typography.iconLg)),
        )
    }
}

/** 双指缩放到 [MAX_ZOOM] 倍;放大后拖着看,拖不出图外 */
@Composable
private fun Zoomable(
    image: IntSize,
    content: @Composable () -> Unit,
) {
    var scale by remember { mutableStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    val shown by rememberUpdatedState(image)
    Box(
        Modifier
            .fillMaxSize()
            .pointerInput(Unit) {
                detectTransformGestures { _, pan, zoom, _ ->
                    scale = (scale * zoom).coerceIn(1f, MAX_ZOOM)
                    offset = clampPan(offset + pan, scale, size.toSize(), shown)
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

/** 位移最多到图的边贴着屏幕的边:按图实际画出来的大小([image] 按比例塞进 [screen])算,某一向没超出屏幕就居中 */
internal fun clampPan(
    offset: Offset,
    scale: Float,
    screen: Size,
    image: IntSize,
): Offset {
    val fit = minOf(screen.width / image.width, screen.height / image.height)
    val x = maxOf(0f, (image.width * fit * scale - screen.width) / 2)
    val y = maxOf(0f, (image.height * fit * scale - screen.height) / 2)
    // 加 0f:范围是零时不留下 -0.0
    return Offset(offset.x.coerceIn(-x, x) + 0f, offset.y.coerceIn(-y, y) + 0f)
}

/** Mac 存下的那份最长就是这么多 */
private const val FULL_EDGE = 2048
private const val MAX_ZOOM = 4f
