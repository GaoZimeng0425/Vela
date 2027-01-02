package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.commands.effortLabel
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 小卡最宽多少:布局约束,不进令牌。比它窄的屏照屏宽 */
private val PickerMaxWidth: Dp = 320.dp

/**
 * 换挡的小卡:从输入条左边的档位胶囊往上弹出(2026-12-24 用户定「换挡放在输入框上」,代替从屏幕底升起的
 * 「权限与强度」面板)。上面三档权限——名字、一句说明,当前档打勾;下面一排思考强度,当前档底实一些。
 * 选一项就收;返回键、点外面、再点一下胶囊也收(开合在 [ComposerBar] 与对话页手里)。
 */
@Composable
internal fun ComposerPicker(
    mode: PermissionMode,
    permissionOptions: List<PermissionModeOption>,
    effort: Effort,
    efforts: List<EffortOption>,
    onPickPermission: (PermissionMode) -> Unit,
    onPickEffort: (Effort) -> Unit,
    modifier: Modifier = Modifier,
) {
    SheetPanel(modifier.widthIn(max = PickerMaxWidth).testTag("picker")) {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            // 两组都从 Mac 来:还没连上时没有行可列,说明原因,不留两个空标题
            if (permissionOptions.isEmpty() && efforts.isEmpty()) {
                Text(
                    text = "连上 Mac 之后才能选。",
                    style = VelaType.body,
                    color = VelaColors.textSecondary,
                    modifier = Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.sm.dp).testTag("picker-empty"),
                )
            }
            if (permissionOptions.isNotEmpty()) {
                PickerTitle("权限档")
                permissionOptions.forEach { option ->
                    PermissionRow(
                        title = option.label.ifBlank { "权限档" },
                        detail = option.detail,
                        tint = permissionTint(option.mode),
                        selected = option.mode == mode,
                        onClick = { onPickPermission(option.mode) },
                        modifier = Modifier.testTag("picker-option-${option.mode}"),
                    )
                }
            }
            if (permissionOptions.isNotEmpty() && efforts.isNotEmpty()) {
                HorizontalDivider(thickness = Hairline, color = VelaColors.glassEdge, modifier = Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.xs.dp))
            }
            if (efforts.isNotEmpty()) {
                PickerTitle("思考强度")
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = DesignTokens.Spacing.md.dp),
                    horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
                ) {
                    efforts.forEach { option ->
                        EffortChoice(
                            title = effortLabel(option).ifBlank { "思考强度" },
                            selected = option.effort == effort,
                            onClick = { onPickEffort(option.effort) },
                            modifier = Modifier.testTag("picker-option-${option.effort}"),
                        )
                    }
                }
            }
        }
    }
}

/** 一组的小标题 */
@Composable
private fun PickerTitle(text: String) {
    Text(
        text = text,
        style = VelaType.caption,
        color = VelaColors.textSecondary,
        modifier = Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.xs.dp),
    )
}

/** 一档权限:名字(按档用色)与一句说明,当前档右侧打勾 */
@Composable
private fun PermissionRow(
    title: String,
    detail: String,
    tint: Color,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    PressTarget(onClick = onClick, modifier = modifier.fillMaxWidth().semantics { this.selected = selected }) {
        Row(
            Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.xs.dp),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f)) {
                Text(text = title, style = VelaType.body, color = tint, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (detail.isNotBlank()) {
                    Text(text = detail, style = VelaType.caption, color = VelaColors.textSecondary, maxLines = DETAIL_LINES, overflow = TextOverflow.Ellipsis)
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

/** 说明最多两行:小卡窄,一行放不下时换行,不截掉半句 */
private const val DETAIL_LINES = 2

/** 一档思考强度:几粒一样宽的胶囊排成一行 */
@Composable
private fun RowScope.EffortChoice(
    title: String,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
    PressTarget(onClick = onClick, modifier = modifier.weight(1f).semantics { this.selected = selected }) {
        Box(
            Modifier
                .fillMaxWidth()
                .height(ComposerButtonSize)
                .clip(shape)
                .background(if (selected) VelaColors.fillEmphasis else VelaColors.fill)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(horizontal = DesignTokens.Spacing.sm.dp),
            contentAlignment = Alignment.Center,
        ) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                // 选中的不只靠明暗
                if (selected) {
                    Icon(
                        imageVector = MaterialSymbols.Check,
                        contentDescription = null,
                        tint = VelaColors.primary,
                        modifier = Modifier.size(iconSize(DesignTokens.Typography.iconXs)),
                    )
                }
                Text(
                    text = title,
                    style = VelaType.label,
                    color = if (selected) VelaColors.primary else VelaColors.textSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}
