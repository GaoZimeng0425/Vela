package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.attach.AttachmentOffer
import com.gaozimeng.vela.android.net.OLD_MAC_HINT
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 输入条上方的小卡,同一时刻只开一张 */
internal enum class ComposerCard {
    /** 胶囊弹出的换挡小卡 */
    Picker,

    /** 「+」弹出的菜单 */
    Menu,

    /** 从菜单点开的命令弹窗 */
    Commands,

    /** 从菜单点开的 skill 候选 */
    Skills,
}

/**
 * 「+」弹出的菜单(照 Claude 手机应用的输入框):照片、拍照、文件、命令、Skill。
 * [pickers] 是 null(附件通道没接上)或没连着时前三项不显示,不留点了没反应的行;Mac 太旧时换成一句说明。
 */
@Composable
internal fun PlusMenu(
    pickers: AttachmentPickers?,
    onCommands: () -> Unit,
    onSkills: () -> Unit,
    modifier: Modifier = Modifier,
) {
    SheetPanel(modifier.width(MenuWidth).testTag("plus-menu")) {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            when (pickers?.offer) {
                AttachmentOffer.Offered -> {
                    MenuRow(MaterialSymbols.Image, "照片", pickers.photos)
                    MenuRow(MaterialSymbols.PhotoCamera, "拍照", pickers.camera)
                    MenuRow(MaterialSymbols.Description, "文件", pickers.files)
                    Divider()
                }

                AttachmentOffer.OldMac -> {
                    Note(OLD_MAC_HINT)
                    Divider()
                }

                AttachmentOffer.Hidden, null -> Unit
            }
            MenuRow(MaterialSymbols.Terminal, "命令", onCommands)
            MenuRow(MaterialSymbols.Bolt, "Skill", onSkills)
        }
    }
}

/** 菜单里的一句说明,点不了 */
@Composable
private fun Note(text: String) {
    Text(
        text,
        style = VelaType.caption,
        color = VelaColors.textSecondary,
        modifier = Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp),
    )
}

/** 附件那一组与命令那一组之间的细线 */
@Composable
private fun Divider() {
    Box(
        Modifier
            .padding(horizontal = ComposerVisibleEdge, vertical = DesignTokens.Spacing.xs.dp)
            .fillMaxWidth()
            .height(Hairline)
            .background(VelaColors.glassEdge),
    )
}

/** 一行:图标加名字,高一个触控区;图标左缘与输入条里「+」那个圆对齐 */
@Composable
private fun MenuRow(
    icon: ImageVector,
    title: String,
    onClick: () -> Unit,
) {
    PressTarget(onClick = onClick, modifier = Modifier.fillMaxWidth().height(TouchTarget).testTag("menu-$title")) {
        Row(
            Modifier.fillMaxSize().padding(start = ComposerVisibleEdge, end = DesignTokens.Spacing.lg.dp),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.md.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(icon, contentDescription = null, tint = VelaColors.primary, modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)))
            // 点了都还要再选、再拍,末尾加省略号
            Text("$title…", style = VelaType.body, color = VelaColors.primary)
        }
    }
}

/** 菜单多宽:几个两三个字的行,四个触控区够了 */
private val MenuWidth = TouchTarget * 4
