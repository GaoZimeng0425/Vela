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

    /**
     * 只有记账在这把锁里:读来源都在锁外,一个卡住的来源(云盘文件)挡不住别的。
     * 正在拷的那几件按 [reserved] 算占用,拷完了按盘上的大小算,总量上限绕不过去
     */
    private val lock = Any()
    private val reserved = mutableMapOf<String, Long>()

    /** 不要了的编号:拷到一半的见了就停,也不再建文件。编号是一次性的,不会再用 */
    private val dropped = mutableSetOf<String>()

    /** 正在读的来源,移除时关掉,好让读着的那一下返回 */
    private val reading = mutableMapOf<String, InputStream>()

    fun file(uploadId: String): File = File(dir, uploadId)

    /** 拷一份进来;边拷边量,超了就停,不留半截。读来源那一下可能一直不返回,调用方要能不等它 */
    fun import(
        uploadId: String,
        uri: Uri,
    ): Imported {
        val result =
            try {
                dir.mkdirs()
                open(uri)?.use { copy(it, uploadId) } ?: Imported.Unreadable
            } catch (e: Exception) {
                Log.w(TAG, "附件拷不进来:${e.javaClass.simpleName}")
                Imported.Unreadable
            }
        synchronized(lock) {
            reading.remove(uploadId)
            reserved.remove(uploadId)
            if (result !is Imported.Ok) file(uploadId).delete()
        }
        return result
    }

    private fun copy(
        input: InputStream,
        uploadId: String,
    ): Imported {
        // 建文件与 [delete] 在同一把锁里:删过之后不会又冒出来
        val output =
            synchronized(lock) {
                if (uploadId in dropped) return Imported.Unreadable
                reading[uploadId] = input
                reserved[uploadId] = 0
                file(uploadId).outputStream()
            }
        output.use {
            val buffer = ByteArray(BUFFER_BYTES)
            var size = 0L
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                size += read
                if (size > maxFileBytes) return Imported.TooLarge
                synchronized(lock) {
                    if (uploadId in dropped) return Imported.Unreadable
                    if (othersUsing(uploadId) + size > maxTotalBytes) return Imported.NoRoom
                    reserved[uploadId] = size
                }
                it.write(buffer, 0, read)
            }
        }
        return Imported.Ok(file(uploadId))
    }

    /** 除了这一件,别的占了多少;要拿着 [lock] 调 */
    private fun othersUsing(uploadId: String): Long {
        val copied = dir.listFiles().orEmpty().filter { it.name != uploadId && it.name !in reserved }.sumOf { it.length() }
        return copied + reserved.filterKeys { it != uploadId }.values.sum()
    }

    /** 不要这一件了:额度马上还回来、文件删掉,正在读的关掉。不等读着的那一下返回 */
    fun delete(uploadId: String) {
        val input =
            synchronized(lock) {
                dropped += uploadId
                reserved.remove(uploadId)
                file(uploadId).delete()
                reading.remove(uploadId)
            }
        runCatching { input?.close() }
    }

    /** 删掉上一次运行留下、又没有哪句话还要的([before] 之后写的是这次的,不动) */
    fun sweep(
        keep: Set<String>,
        before: Long,
    ) {
        dir.listFiles().orEmpty().filter { it.name !in keep && it.lastModified() < before }.forEach { it.delete() }
    }

    fun clear() {
        synchronized(lock) { reading.keys.toList() }.forEach { delete(it) }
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
