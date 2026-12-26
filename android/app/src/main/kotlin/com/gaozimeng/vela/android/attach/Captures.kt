package com.gaozimeng.vela.android.attach

import android.content.Context
import android.net.Uri
import androidx.core.content.FileProvider
import java.io.File
import java.util.UUID

/**
 * 拍照落在缓存里专给它的一个子目录,经 FileProvider 交给相机(res/xml/capture_paths.xml 只开这一个目录)。
 * 草稿用不着了就删;进程被收走时草稿记的地址在系统手里,启动时看不到,所以启动清理只清放了很久的。
 */

/** 与 res/xml/capture_paths.xml 一致 */
private const val DIRECTORY = "captures"

/** 与清单里 FileProvider 的 authorities 一致 */
private const val AUTHORITY_SUFFIX = ".captures"

/** 超过这么久的照片,记着它的草稿早不在了 */
private const val KEEP_MS = 7 * 24 * 60 * 60_000L

private fun Context.captureDirectory() = File(cacheDir, DIRECTORY)

/** 给相机写的一个新地址 */
fun newCapture(context: Context): Uri {
    val directory = context.captureDirectory().apply { mkdirs() }
    val file = File(directory, "照片-${UUID.randomUUID().toString().take(8)}.jpg")
    return FileProvider.getUriForFile(context, context.packageName + AUTHORITY_SUFFIX, file)
}

/** 是自己拍的就删掉;别的地址(相册、别的应用的文件)不碰 */
fun discardCapture(
    context: Context,
    uri: Uri,
) {
    if (uri.authority != context.packageName + AUTHORITY_SUFFIX) return
    val name = File(uri.lastPathSegment ?: return).name
    File(context.captureDirectory(), name).delete()
}

fun sweepCaptures(
    context: Context,
    now: Long,
) {
    context
        .captureDirectory()
        .listFiles()
        .orEmpty()
        .filter { now - it.lastModified() > KEEP_MS }
        .forEach { it.delete() }
}
