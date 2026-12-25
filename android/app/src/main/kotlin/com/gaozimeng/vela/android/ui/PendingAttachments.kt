package com.gaozimeng.vela.android.ui

import android.net.Uri
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import com.gaozimeng.vela.android.chat.PendingAttachment
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

/** 在哪解手机上那份拷贝。截图预览换成当场解:不然拍的那一下解没解完看运气 */
internal val LocalDecodeOn = staticCompositionLocalOf<CoroutineDispatcher> { Dispatchers.IO }

/** 还没送到的那句带的附件:和送到之后同一副样子([AttachmentPiece]),发出那一刻不换模样;点不开 */
@Composable
internal fun PendingAttachments(attachments: List<PendingAttachment>) {
    AttachmentColumn(Modifier.testTag("pending-attachments")) {
        attachments.forEach { item ->
            if (item.isImage) PendingPicture(item) else AttachmentPiece(fileKind(item.label), item.label)
        }
    }
}

/** 解手机上那份拷贝的结果;[picture] 为 null = 解不开 */
private class Decoded(val picture: ImageBitmap?)

@Composable
private fun PendingPicture(item: PendingAttachment) {
    val context = LocalContext.current
    val decodeOn = LocalDecodeOn.current
    val pixels = with(LocalDensity.current) { PictureHeight.roundToPx() }
    val decoded by produceState<Decoded?>(null, item.path) {
        value = withContext(decodeOn) { Decoded(context.decodeThumbnail(Uri.fromFile(File(item.path)), pixels)) }
    }
    // 还在解的时候先把框占着
    AttachmentPiece(FileKind.Image, item.label, decoded?.picture, framed = decoded?.let { it.picture != null } ?: true)
}
