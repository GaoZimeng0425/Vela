package com.gaozimeng.vela.android.attach

import android.net.Uri
import android.util.Log
import java.io.File
import java.io.InputStream

/**
 * 选中的文件在手机上的拷贝(应用私有目录),文件名就是 client_upload_id。排着没发出的话靠它带得上附件:
 * 原来的地址出了这次进程多半读不了。发完、丢弃、换 Mac、解除配对都删;总量有上限。都是盘上的事,别在主线程调。
 */
class AttachmentFiles(
    private val dir: File,
    private val open: (Uri) -> InputStream?,
    private val maxFileBytes: Long = MAX_FILE_BYTES,
    private val maxTotalBytes: Long = MAX_TOTAL_BYTES,
) {
    sealed interface Imported {
        data class Ok(val file: File) : Imported

        data object TooLarge : Imported

        data object NoRoom : Imported

        data object Unreadable : Imported
    }

    fun file(uploadId: String): File = File(dir, uploadId)

    /** 拷一份进来;边拷边量,超了就停,不留半截 */
    fun import(
        uploadId: String,
        uri: Uri,
    ): Imported {
        val target = file(uploadId)
        val result =
            try {
                dir.mkdirs()
                open(uri)?.use { copy(it, target) } ?: Imported.Unreadable
            } catch (e: Exception) {
                Log.w(TAG, "附件拷不进来:${e.javaClass.simpleName}")
                Imported.Unreadable
            }
        if (result !is Imported.Ok) target.delete()
        return result
    }

    private fun copy(
        input: InputStream,
        target: File,
    ): Imported {
        val others = dir.listFiles().orEmpty().filter { it.name != target.name }.sumOf { it.length() }
        var size = 0L
        target.outputStream().use { output ->
            val buffer = ByteArray(BUFFER_BYTES)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                size += read
                if (size > maxFileBytes) return Imported.TooLarge
                if (others + size > maxTotalBytes) return Imported.NoRoom
                output.write(buffer, 0, read)
            }
        }
        return Imported.Ok(target)
    }

    fun delete(uploadId: String) {
        file(uploadId).delete()
    }

    /** 删掉上一次运行留下、又没有哪句话还要的([before] 之后写的是这次的,不动) */
    fun sweep(
        keep: Set<String>,
        before: Long,
    ) {
        dir.listFiles().orEmpty().filter { it.name !in keep && it.lastModified() < before }.forEach { it.delete() }
    }

    fun clear() {
        dir.listFiles()?.forEach { it.delete() }
    }

    companion object {
        /** 单个 50 MiB(attachments.proto) */
        const val MAX_FILE_BYTES = 50L * 1024 * 1024

        /** 手机上这些拷贝合计最多这么多,与 Mac 上待发的上限一致 */
        const val MAX_TOTAL_BYTES = 200L * 1024 * 1024

        private const val BUFFER_BYTES = 64 * 1024
        private const val TAG = "VelaAttach"
    }
}
