package com.gaozimeng.vela.android.data

import android.util.Log
import java.io.File
import java.io.IOException
import java.security.MessageDigest

/**
 * 缩略图在应用缓存目录里的那一份,按「编号 + 尺寸」一个文件,总量不超过 [maxBytes]:超了先删最久没用的。
 * 读写都是尽力而为——盘满了、系统清了缓存,就当没有,再去 Mac 取。
 */
class ThumbnailCache(
    private val dir: File,
    private val maxBytes: Long = MAX_BYTES,
) {
    @Synchronized
    fun read(key: String): ByteArray? {
        val file = fileFor(key)
        if (!file.isFile) return null
        return try {
            file.readBytes().also { file.setLastModified(System.currentTimeMillis()) }
        } catch (e: IOException) {
            Log.w(TAG, "缓存的缩略图读不出来:${e.javaClass.simpleName}")
            null
        }
    }

    @Synchronized
    fun write(
        key: String,
        bytes: ByteArray,
    ) {
        if (bytes.size > maxBytes) return
        try {
            dir.mkdirs()
            val temporary = File(dir, "writing.tmp")
            temporary.writeBytes(bytes)
            if (!temporary.renameTo(fileFor(key))) temporary.delete()
            trim()
        } catch (e: IOException) {
            Log.w(TAG, "缩略图没存进去:${e.javaClass.simpleName}")
        }
    }

    @Synchronized
    fun clear() {
        dir.listFiles()?.forEach { it.delete() }
    }

    private fun trim() {
        // 时间先取出来再排:排序途中时间变了,比较器会抛
        val files = dir.listFiles().orEmpty().map { it to it.lastModified() }.sortedByDescending { it.second }
        var total = 0L
        for ((file, _) in files) {
            total += file.length()
            if (total > maxBytes) file.delete()
        }
    }

    /** 编号是 Mac 给的一串外来文字,不拿它当文件名 */
    private fun fileFor(key: String): File =
        File(dir, MessageDigest.getInstance("SHA-256").digest(key.toByteArray()).joinToString("") { "%02x".format(it) })

    private companion object {
        const val MAX_BYTES = 64L * 1024 * 1024
        const val TAG = "VelaThumbnail"
    }
}
