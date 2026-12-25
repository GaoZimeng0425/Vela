package com.gaozimeng.vela.android.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationState

/** 输入条([ComposerBar])下面那一行里的几粒:圆按钮、权限档胶囊、麦克风 */

/** 一粒圆按钮:36dp 的圆里一枚图标。[filled] = 实心(底是 primary,图标用页面底色),给当前最主要的那个动作 */
@Composable
internal fun ComposerCircleButton(
    icon: ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    filled: Boolean = false,
) {
    PressTarget(onClick = onClick, modifier = modifier) {
        ComposerCircle(filled = filled) {
            Icon(
                imageVector = icon,
                contentDescription = contentDescription,
                tint = if (filled) VelaColors.backdrop else VelaColors.primary,
                modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
            )
        }
    }
}

/** 圆按钮的底:[filled] 实心;[listening] 换成录音色、拉成长条 */
@Composable
private fun ComposerCircle(
    filled: Boolean,
    listening: Boolean = false,
    content: @Composable BoxScope.() -> Unit,
) {
    val width by animateDpAsState(if (listening) ComposerListeningWidth else ComposerButtonSize, velaSpatial(), label = "width")
    Box(
        Modifier
            .padding(horizontal = (TouchTarget - ComposerButtonSize) / 2)
            .size(width = width, height = ComposerButtonSize)
            .clip(CircleShape)
            .background(
                when {
                    listening -> VelaColors.recording
                    filled -> VelaColors.primary
                    else -> VelaColors.fillHover
                },
            )
            .then(if (filled) Modifier else Modifier.border(Hairline, VelaColors.glassEdge, CircleShape)),
        contentAlignment = Alignment.Center,
        content = content,
    )
}

/** 权限档胶囊:收起、展开都在输入条最左边,一直写着现在哪一档(离开了标准档就用颜色提醒);点它开合换挡的小卡 */
@Composable
internal fun ComposerChip(
    text: String,
    tint: Color,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
    PressTarget(onClick = onClick, modifier = modifier.semantics { contentDescription = "权限与强度,现在是$text" }) {
        Box(
            Modifier
                .height(ComposerButtonSize)
                .clip(shape)
                .background(VelaColors.fillHover)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(horizontal = DesignTokens.Spacing.md.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(text = text, style = VelaType.label, color = tint, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/**
 * 麦克风那一粒:空闲时圆里一枚话筒,听的时候拉成长条、换成十二根白色的声纹条随音量跳动。
 * 首次按下先要 RECORD_AUDIO 权限:给了才开始听,问过一次没给就不再弹系统对话框,点了从 [onPermissionDenied] 出一句人话。
 */
@Composable
internal fun DictationCircle(
    dictation: DictationController,
    filled: Boolean,
    onToggle: () -> Unit,
    onPermissionDenied: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    var asked by remember { mutableStateOf(false) }
    val permissionLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            asked = true
            if (granted) onToggle() else onPermissionDenied()
        }
    val state by dictation.state.collectAsStateWithLifecycle()
    PressTarget(onClick = {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            onToggle()
        } else if (!asked) {
            permissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
        } else {
            onPermissionDenied()
        }
    }, modifier = modifier) {
        ComposerCircle(filled = filled, listening = state is DictationState.Listening) {
            if (state is DictationState.Listening) {
                VoiceBars(level = (state as DictationState.Listening).level)
            } else {
                Icon(
                    imageVector = MaterialSymbols.Mic,
                    contentDescription = "听写",
                    tint = if (filled) VelaColors.backdrop else VelaColors.primary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
                )
            }
        }
    }
}

/** 输入条里一粒圆按钮画出来多大:触控区让一圈 md(48 − 12 = 36)。参照上量到的就是 36 */
internal val ComposerButtonSize: Dp = TouchTarget - DesignTokens.Spacing.md.dp

/** 在听时麦克风那一粒从圆拉成长条(DESIGN.md「语音按钮」),宽两粒圆:十二根声纹条摊得开,不被圆边切掉 */
internal val ComposerListeningWidth: Dp = ComposerButtonSize * 2

/** 声纹条的画法:十二根,静音时也立着一点(照 Mac 的语音按钮) */
private const val BAR_COUNT = 12
private val BAR_MIN_HEIGHT = 2.dp
private val BAR_MAX_HEIGHT = 14.dp
private val BAR_WIDTH = 2.dp
private val BAR_GAP = 1.5.dp

/** 十二根白色的声纹条,音量越大抬得越高(两端矮、中间高的一副底子) */
@Composable
private fun VoiceBars(level: Float) {
    Row(
        Modifier.testTag("composer-voice-bars").semantics { contentDescription = "停止听写" },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(BAR_GAP),
    ) {
        repeat(BAR_COUNT) { index ->
            val shape01 = 1f - kotlin.math.abs(index - (BAR_COUNT - 1) / 2f) / ((BAR_COUNT - 1) / 2f)
            val lift = level * (0.4f + 0.6f * shape01)
            val jitter = if (index % 2 == 0) 1f else 0.85f
            val height = BAR_MIN_HEIGHT + (BAR_MAX_HEIGHT - BAR_MIN_HEIGHT) * (lift * jitter).coerceIn(0f, 1f)
            Box(
                Modifier
                    .size(width = BAR_WIDTH, height = height)
                    .background(VelaColors.primary, RoundedCornerShape(DesignTokens.Radius.full.dp)),
            )
        }
    }
}
