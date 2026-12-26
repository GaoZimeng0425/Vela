package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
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
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import com.gaozimeng.vela.android.data.Thumbnail
import com.gaozimeng.vela.android.data.ThumbnailLoader
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 一张图铺满全屏:双指放大、拖着看,没放大时往下拖走;返回键或左上角的叉退出。大图还没到、取不到时摆手上的小图 */
@Composable
internal fun PictureViewer(
    thumbnailId: String,
    loader: ThumbnailLoader,
    onClose: () -> Unit,
) {
    // 弹窗默认不盖状态栏与导航栏,撤掉系统暗层后那两条会全亮露出对话:让自己画的底色铺到整块屏
    val wholeScreen = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)
    Dialog(onDismissRequest = onClose, properties = wholeScreen) {
        val full = rememberThumbnail(loader, thumbnailId, FULL_EDGE)
        val small by produceState(loader.cached(thumbnailId, THUMBNAIL_EDGE), loader, thumbnailId) { value = loader.stored(thumbnailId, THUMBNAIL_EDGE) }
        val bitmap = (full as? Thumbnail.Image)?.bitmap ?: small
        // 底色由自己画、跟着下拉变淡;系统给弹窗垫的那层暗撤掉,底下的对话才露得出来
        val window = (LocalView.current.parent as? DialogWindowProvider)?.window
        SideEffect { window?.setDimAmount(0f) }
        val zoom = rememberZoomState()
        Box(
            Modifier
                .fillMaxSize()
                .drawBehind { drawRect(VelaColors.backdrop, alpha = zoom.backdrop) }
                .testTag("image-viewer"),
        ) {
            if (bitmap != null) {
                Zoomable(zoom, IntSize(bitmap.width, bitmap.height), onDismiss = onClose) {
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

/** Mac 存下的那份最长就是这么多 */
private const val FULL_EDGE = 2048
