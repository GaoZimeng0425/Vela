package com.gaozimeng.vela.android.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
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
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.graphics.vector.group
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import com.gaozimeng.vela.android.voice.DictationState

/**
 * 输入条的两样(第 7 步):权限档选择器与语音按钮(docs/design/chat-window.md「输入卡片」的手机版)。
 * 都是从输入条左边点开的小控件,画法照 DESIGN.md「下拉单」「语音按钮」「权限档选择器」,
 * 数值只从 DesignTokens 取。
 */

/** 权限档一档的字色:标准档不抢眼,离开了标准档就用颜色提醒(DESIGN.md「权限档选择器」) */
fun permissionTint(mode: PermissionMode): Color =
    when (mode) {
        PermissionMode.PERMISSION_MODE_AUTO_APPROVE -> VelaColors.orange
        PermissionMode.PERMISSION_MODE_READ_ONLY -> VelaColors.blue
        else -> VelaColors.primary
    }

/** 当前档在选项表里的那一项(没对上就 null) */
private fun currentOption(
    mode: PermissionMode,
    options: List<PermissionModeOption>,
): PermissionModeOption? = options.firstOrNull { it.mode == mode }

/**
 * 权限档选择器:一粒胶囊,里面是当前档的名字与箭头;点开是下拉单(底与输入卡片同一张玻璃,
 * 浮在输入卡片上方、贴着选择器),每行是名字、一句说明,选中的行右侧打勾。
 * 当前档与全部档位从对话流的快照取(选项表没来之前不出)。
 */
@Composable
fun PermissionModeSelector(
    mode: PermissionMode,
    options: List<PermissionModeOption>,
    onPick: (PermissionMode) -> Unit,
    modifier: Modifier = Modifier,
) {
    val current = currentOption(mode, options) ?: return
    var open by remember { mutableStateOf(false) }
    Column(modifier) {
        if (open) {
            PermissionModeMenu(
                mode = mode,
                options = options,
                onPick = {
                    open = false
                    onPick(it)
                },
            )
        }
        PressTarget(onClick = { open = !open }) {
            val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
            Row(
                Modifier
                    .clip(shape)
                    .background(VelaColors.fillHover)
                    .border(Hairline, VelaColors.glassEdge, shape)
                    .padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.xs.dp),
                horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = current.label.ifBlank { "权限档" },
                    style = VelaType.label,
                    color = permissionTint(mode),
                    maxLines = 1,
                )
                Icon(
                    imageVector = MaterialSymbols.ExpandMore,
                    contentDescription = null,
                    tint = VelaColors.textTertiary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconXs)),
                )
            }
        }
    }
}

/** 权限档的下拉单:每行是名字(按档用色)与一句说明,当前档打勾(预览直接画它) */
@Composable
internal fun PermissionModeMenu(
    mode: PermissionMode,
    options: List<PermissionModeOption>,
    onPick: (PermissionMode) -> Unit,
    modifier: Modifier = Modifier,
) {
    SheetPanel(modifier = modifier.padding(bottom = DesignTokens.Spacing.xs.dp)) {
        options.forEach { option ->
            val selected = option.mode == mode
            PressTarget(onClick = { onPick(option.mode) }, modifier = Modifier.fillMaxWidth()) {
                Row(
                    Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.sm.dp),
                    horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(Modifier.weight(1f)) {
                        Text(
                            text = option.label.ifBlank { "权限档" },
                            style = VelaType.body,
                            color = permissionTint(option.mode),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        if (option.detail.isNotBlank()) {
                            Text(
                                text = option.detail,
                                style = VelaType.caption,
                                color = VelaColors.textSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                    if (selected) {
                        Icon(
                            imageVector = MaterialSymbols.Check,
                            contentDescription = "当前档",
                            tint = VelaColors.primary,
                            modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
                        )
                    }
                }
            }
        }
    }
}

/** 下拉单的底(与输入卡片同一张玻璃:圆角 md、白阶、细边、顶边受光——DESIGN.md「下拉单」) */
@Composable
internal fun SheetPanel(
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    Box(
        modifier
            .fillMaxWidth()
            .clip(shape)
            .background(VelaColors.fill)
            .drawBehind {
                val inset = HighlightInset.toPx()
                drawLine(
                    color = VelaColors.glassHighlight,
                    start = Offset(inset, Hairline.toPx() / 2),
                    end = Offset(size.width - inset, Hairline.toPx() / 2),
                    strokeWidth = Hairline.toPx(),
                )
            }
            .border(Hairline, VelaColors.glassEdge, shape)
            .padding(vertical = DesignTokens.Spacing.xs.dp),
    ) {
        Column {
            content()
        }
    }
}

/**
 * 语音按钮(DESIGN.md「语音按钮」):一粒胶囊,空闲时白阶底里一枚话筒;
 * 听的时候底换成录音色,里面十二根白色的声纹条随音量跳动。
 * 首次按下先要 RECORD_AUDIO 权限:给了才开始听,问过一次没给就不再弹系统对话框,
 * 点了从 [onPermissionDenied] 出一句人话。
 */
@Composable
fun VoiceButton(
    state: DictationState,
    onToggle: () -> Unit,
    modifier: Modifier = Modifier,
    onPermissionDenied: () -> Unit = {},
    glyphSize: Dp = iconSize(DesignTokens.Typography.iconMd),
) {
    val context = LocalContext.current
    var asked by remember { mutableStateOf(false) }
    val permissionLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            asked = true
            if (granted) onToggle() else onPermissionDenied()
        }
    val listening = state is DictationState.Listening
    PressTarget(onClick = {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            onToggle()
        } else if (!asked) {
            permissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
        } else {
            onPermissionDenied()
        }
    }) {
        val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
        Box(
            Modifier
                .clip(shape)
                .background(if (listening) VelaColors.recording else VelaColors.fillHover)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(DesignTokens.Spacing.sm.dp),
            contentAlignment = Alignment.Center,
        ) {
            if (state is DictationState.Listening) {
                VoiceBars(level = state.level)
            } else {
                Icon(
                    imageVector = MicGlyph,
                    contentDescription = "听写",
                    tint = VelaColors.primary,
                    modifier = Modifier.size(glyphSize),
                )
            }
        }
    }
}

/** 声纹条的画法:十二根,静音时也立着一点(照 Mac 的语音按钮) */
private const val BAR_COUNT = 12
private val BAR_MIN_HEIGHT = 2.dp
private val BAR_MAX_HEIGHT = 14.dp
private val BAR_WIDTH = 2.dp
private val BAR_GAP = 1.5.dp

/** 十二根白色的声纹条,音量越大抬得越高(两端矮、中间高的一副底子) */
@Composable
private fun VoiceBars(level: Float) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(BAR_GAP)) {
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

/**
 * 话筒(Material Symbols Rounded 的 mic,字重 500,与 icon-md 同档;画法同 [MaterialSymbols])。
 * 这枚不在 [MaterialSymbols] 里:那份是生成物,要加图标得改 android/scripts/export_material_symbols.py
 * 重跑——本步不许动它,先把同源 SVG 的路径手抄在这里;整合时把它挪进脚本与生成物,这一份删掉。
 */
private val MicGlyph: ImageVector by lazy {
    ImageVector.Builder(
        name = "Mic",
        defaultWidth = iconSize(DesignTokens.Typography.iconMd),
        defaultHeight = iconSize(DesignTokens.Typography.iconMd),
        viewportWidth = 960f,
        viewportHeight = 960f,
    ).apply {
        // 画布 y 从 -960 起:整组往下挪 960,进 0 到 960 的可视区(与 MaterialSymbols.kt 同一步)
        group(translationY = 960f) {
            addPath(
                pathData = addPathNodes(
                    "M403.22-447.74q-30.92-32.87-30.92-79.83v-249.8q0-44.26 31.41-75.48 31.42-31.22 76.29-31.22 " +
                        "44.87 0 76.4 31.22 31.53 31.22 31.53 75.48v249.8q0 46.96-31.01 79.83-31.02 32.87-76.91 32.87" +
                        " -45.88 0-76.79-32.87ZM480-649.09Zm-32.63 507.22v-103.85q-98.63-11-170.69-79.41-72.05-68.41" +
                        " -83.77-168.8-2.24-13.81 7.07-23.73 9.31-9.91 23.42-9.91 14.1 0 23.56 9.84 9.45 9.84 11.93 24.03" +
                        " 12.72 81.72 76.29 133.34 63.56 51.62 144.46 51.62 82.32 0 145.53-51.62 63.22-51.62 76.18-133.34" +
                        " 2.24-14.19 11.87-24.03 9.63-9.84 23.65-9.84 14.02 0 23.12 10.03 9.1 10.03 7.1 23.84-11.96 99.16" +
                        " -83.39 168.07-71.44 68.91-171.07 79.91v103.85q0 13.97-9.46 23.42-9.46 9.45-23.3 9.45-13.83 0" +
                        " -23.16-9.45-9.34-9.45-9.34-23.42Zm61.17-354.22q11.03-13.08 11.03-31.48v-249.77q0-16.22-11.43" +
                        " -27.41-11.43-11.18-28.14-11.18t-28.14 11.18q-11.43 11.19-11.43 27.41v249.77q0 18.4 11.05 31.48" +
                        "Q462.53-483 480.03-483q17.49 0 28.51-13.09Z",
                ),
                fill = SolidColor(Color.Black),
            )
        }
    }.build()
}
