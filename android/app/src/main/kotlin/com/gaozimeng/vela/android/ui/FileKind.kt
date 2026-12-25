package com.gaozimeng.vela.android.ui

import androidx.compose.ui.graphics.vector.ImageVector
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols

/** 附件按文件名后缀粗分,决定块上画哪个图标 */
internal enum class FileKind(val icon: ImageVector) {
    Image(MaterialSymbols.Image),
    Document(MaterialSymbols.Description),

    /** 只有 Mac 那边说了是文件夹才用,不按后缀认 */
    Folder(MaterialSymbols.Folder),
    Media(MaterialSymbols.Movie),
    Archive(MaterialSymbols.FolderZip),
    Other(MaterialSymbols.Draft),
}

internal fun fileKind(name: String): FileKind {
    val suffix = name.substringAfterLast('.', "").lowercase()
    return KINDS.entries.firstOrNull { suffix in it.value }?.key ?: FileKind.Other
}

private val KINDS =
    mapOf(
        FileKind.Image to setOf("png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "svg"),
        FileKind.Document to setOf("pdf", "doc", "docx", "txt", "md", "rtf", "xls", "xlsx", "csv", "ppt", "pptx", "pages", "numbers", "key"),
        FileKind.Media to setOf("mp3", "m4a", "wav", "aac", "flac", "ogg", "mp4", "mov", "mkv", "avi", "webm"),
        FileKind.Archive to setOf("zip", "rar", "7z", "gz", "tar", "tgz", "bz2", "xz"),
    )
