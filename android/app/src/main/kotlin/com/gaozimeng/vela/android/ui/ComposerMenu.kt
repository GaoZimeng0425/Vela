package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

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
 * [pickers] 是 null(附件通道没接上)时前三项不显示,不留点了没反应的行。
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
            if (pickers != null) {
                MenuRow("照片", pickers.photos)
                MenuRow("拍照", pickers.camera)
                MenuRow("文件", pickers.files)
            }
            MenuRow("命令", onCommands)
            MenuRow("Skill", onSkills)
        }
    }
}

@Composable
private fun MenuRow(
    title: String,
    onClick: () -> Unit,
) {
    PressTarget(onClick = onClick, modifier = Modifier.fillMaxWidth().testTag("menu-$title")) {
        Box(Modifier.fillMaxWidth().padding(horizontal = DesignTokens.Spacing.lg.dp), contentAlignment = Alignment.CenterStart) {
            Text(title, style = VelaType.body, color = VelaColors.primary)
        }
    }
}

/** 菜单多宽:几个两三个字的行,四个触控区够了 */
private val MenuWidth = TouchTarget * 4
