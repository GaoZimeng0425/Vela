package com.gaozimeng.vela.android.ui

import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.PendingAttachment
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import java.io.File

/** 还没送到的那句带的附件:与输入条里的附件块同一副样子,不能点;放不下横向滚 */
@Composable
internal fun PendingAttachments(
    attachments: List<PendingAttachment>,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    Row(
        modifier.horizontalScroll(rememberScrollState()).padding(bottom = DesignTokens.Spacing.xs.dp).testTag("pending-attachments"),
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        attachments.forEach { item ->
            Box(
                Modifier
                    .height(TileSize)
                    .width(if (item.isImage) TileSize else WideTileWidth)
                    .clip(shape)
                    .background(VelaColors.fill)
                    .border(Hairline, VelaColors.glassEdge, shape),
            ) {
                if (item.isImage) Thumbnail(Uri.fromFile(File(item.path)), item.label) else FileBody(item.label)
            }
        }
    }
}
