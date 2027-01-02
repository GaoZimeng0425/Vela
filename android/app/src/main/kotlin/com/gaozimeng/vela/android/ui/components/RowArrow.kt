package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 点得开的行末尾那枚箭头(DESIGN.md「Interaction」的「点一行」):收着朝右,开着朝下。说明在行自己身上,箭头不另念 */
@Composable
internal fun RowArrow(
    modifier: Modifier = Modifier,
    open: Boolean = false,
) {
    Icon(
        imageVector = if (open) MaterialSymbols.ExpandMore else MaterialSymbols.ChevronRight,
        contentDescription = null,
        tint = VelaColors.textTertiary,
        modifier = modifier.size(iconSize(DesignTokens.Typography.iconSm)),
    )
}
