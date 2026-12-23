package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.commands.effortLabel
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.ui.components.IconAction
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 输入条的「+」与权限档胶囊点开的那张面板 */

/** 面板顶上两个角多圆:触控区让一圈 xs(48 − 4 = 44)。参照上面板量到的就是 44 */
private val PickerTopRadius: Dp = TouchTarget - DesignTokens.Spacing.xs.dp

/** 面板后面把页面压暗多少 */
private const val PICKER_SCRIM_ALPHA = 0.6f

/**
 * 「权限与强度」面板(照参照的型号面板):从屏幕底升起、盖住整屏,后面压暗;左上「×」、居中标题,
 * 下面两组——权限档(名字、一句说明,当前档打勾)与思考强度(当前档打勾)。选一项面板不收,看完自己关。
 * 从对话页画在最上层;开着时按返回、点暗处、「×」都收。
 */
@Composable
internal fun ComposerPickerSheet(
    mode: PermissionMode,
    permissionOptions: List<PermissionModeOption>,
    effort: Effort,
    efforts: List<EffortOption>,
    onPickPermission: (PermissionMode) -> Unit,
    onPickEffort: (Effort) -> Unit,
    onClose: () -> Unit,
) {
    val shape = RoundedCornerShape(topStart = PickerTopRadius, topEnd = PickerTopRadius)
    Box(Modifier.fillMaxSize()) {
        // 压暗的那一层与面板是兄弟,不是父子:可点的父节点会把整张面板并成一个按钮,读屏就点不到里面的选项
        Box(
            Modifier
                .fillMaxSize()
                .background(VelaColors.backdrop.copy(alpha = PICKER_SCRIM_ALPHA))
                .clickable(
                    interactionSource = remember { MutableInteractionSource() },
                    indication = null,
                    onClickLabel = "关闭",
                    onClick = onClose,
                )
                .testTag("picker-scrim"),
        )
        Column(
            Modifier
                .align(Alignment.BottomCenter)
                .statusBarsPadding()
                .fillMaxWidth()
                .clip(shape)
                // 底先铺一层页面底色再叠白阶:面板上是要读的字,身后的消息不能透上来
                .background(VelaColors.backdrop)
                .background(VelaColors.fill)
                .border(Hairline, VelaColors.glassEdge, shape)
                // 点在面板的空处不算点了身后
                .pointerInput(Unit) { detectTapGestures {} }
                .navigationBarsPadding()
                .testTag("picker"),
        ) {
            Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                IconAction(
                    icon = MaterialSymbols.Close,
                    contentDescription = "关闭",
                    onClick = onClose,
                    modifier =
                    Modifier
                        .align(Alignment.CenterStart)
                        .testTag("picker-close"),
                )
                Text(
                    text = "权限与强度",
                    style = VelaType.bodyStrong,
                    color = VelaColors.primary,
                    modifier = Modifier.testTag("picker-title"),
                )
            }
            Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
                // 两组都从 Mac 来:还没连上时没有行可列,说明原因,不留两个空标题
                if (permissionOptions.isEmpty() && efforts.isEmpty()) {
                    Text(
                        text = "连上 Mac 之后才能选。",
                        style = VelaType.body,
                        color = VelaColors.textSecondary,
                        modifier = Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp).testTag("picker-empty"),
                    )
                }
                if (permissionOptions.isNotEmpty()) {
                    PickerGroup(title = "权限档") {
                        permissionOptions.forEach { option ->
                            PickerRow(
                                title = option.label.ifBlank { "权限档" },
                                detail = option.detail,
                                tint = permissionTint(option.mode),
                                selected = option.mode == mode,
                                onClick = { onPickPermission(option.mode) },
                                modifier = Modifier.testTag("picker-option-${option.mode}"),
                            )
                        }
                    }
                }
                if (permissionOptions.isNotEmpty() && efforts.isNotEmpty()) {
                    HorizontalDivider(thickness = Hairline, color = VelaColors.glassEdge, modifier = Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp))
                }
                if (efforts.isNotEmpty()) {
                    PickerGroup(title = "思考强度") {
                        efforts.forEach { option ->
                            PickerRow(
                                title = effortLabel(option).ifBlank { "思考强度" },
                                detail = "",
                                tint = VelaColors.primary,
                                selected = option.effort == effort,
                                onClick = { onPickEffort(option.effort) },
                                modifier = Modifier.testTag("picker-option-${option.effort}"),
                            )
                        }
                    }
                }
                Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
            }
        }
    }
}

/** 面板里的一组:小标题加这一组的行 */
@Composable
private fun PickerGroup(
    title: String,
    content: @Composable () -> Unit,
) {
    Text(
        text = title,
        style = VelaType.caption,
        color = VelaColors.textTertiary,
        modifier = Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.xs.dp),
    )
    content()
}

/** 面板里的一行:名字(按档用色)与一句说明,当前档右侧打勾 */
@Composable
private fun PickerRow(
    title: String,
    detail: String,
    tint: Color,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    PressTarget(onClick = onClick, modifier = modifier.fillMaxWidth()) {
        Row(
            Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.xs.dp),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f)) {
                Text(
                    text = title,
                    style = VelaType.body,
                    color = tint,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (detail.isNotBlank()) {
                    Text(
                        text = detail,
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
