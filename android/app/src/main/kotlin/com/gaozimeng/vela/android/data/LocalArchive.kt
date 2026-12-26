package com.gaozimeng.vela.android.data

import android.util.Log
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.zip.CRC32

/**
 * 手机上存的一份:上次的对话、任务卡、还没送到的话。放应用私有目录,打开应用先摆出来,连上再换新的。
 *
 * - 每份都写明属于哪台 Mac([Pairing.archiveId]),读的时候对不上就当没有:换了一台 Mac 不会露出上一台的内容。
 * - 写是原子的(先写临时文件再换名):写到一半断电、被杀,留下的是上一份。
 * - 存坏了、版本对不上、读不出来,都当没有,不往上抛:这一份只是垫着看的,真的在 Mac 上。
 * - 盘上的事都在 [io] 上做,不占主线程。
 */
class LocalArchive(
    private val dir: File,
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    enum class Slot(internal val fileName: String) {
        Conversation("conversation"),
        Tasks("tasks"),
        Outbox("outbox"),
        Revision("revision"),
    }

    /** 读写都排队:同一份的两次写不会交错 */
    private val lock = Mutex()

    /** 读一份并用 [parse] 解开;没有、不是这台 Mac 的、坏了都是 null */
    suspend fun <T> read(
        slot: Slot,
        owner: String,
        parse: (ByteArray) -> T,
    ): T? =
        locked {
            val file = File(dir, slot.fileName)
            if (!file.exists()) return@locked null
            val saved =
                try {
                    payload(file, owner)?.let(parse)
                } catch (e: Exception) {
                    Log.w(TAG, "${slot.fileName} 读不出来,当没有:${e.javaClass.simpleName}")
                    null
                }
            // 坏了的、上一台 Mac 的都没有用了,不留在手机上
            if (saved == null) file.delete()
            saved
        }

    /** 写一份;写不进去(空间满了)返回 false,上一份还在 */
    suspend fun write(
        slot: Slot,
        owner: String,
        bytes: ByteArray,
    ): Boolean =
        locked {
            try {
                dir.mkdirs()
                val temporary = File(dir, "${slot.fileName}.tmp")
                FileOutputStream(temporary).use { file ->
                    val out = DataOutputStream(file.buffered())
                    out.writeInt(MAGIC)
                    out.writeInt(VERSION)
                    out.writeUTF(owner)
                    out.writeLong(checksum(bytes))
                    out.writeInt(bytes.size)
                    out.write(bytes)
                    out.flush()
                    file.fd.sync()
                }
                Files.move(
                    temporary.toPath(),
                    File(dir, slot.fileName).toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                    StandardCopyOption.ATOMIC_MOVE,
                )
                true
            } catch (e: Exception) {
                Log.w(TAG, "${slot.fileName} 没存进去:${e.javaClass.simpleName}")
                false
            }
        }

    /** 全部删掉(解除配对) */
    suspend fun clear() {
        locked { dir.listFiles()?.forEach { it.delete() } }
    }

    private suspend fun <T> locked(work: () -> T): T = lock.withLock { withContext(io) { work() } }

    private fun payload(
        file: File,
        owner: String,
    ): ByteArray? =
        DataInputStream(file.inputStream().buffered()).use { input ->
            if (input.readInt() != MAGIC || input.readInt() != VERSION || input.readUTF() != owner) return null
            val expected = input.readLong()
            val size = input.readInt()
            if (size < 0 || size > file.length()) return null
            val bytes = ByteArray(size)
            input.readFully(bytes)
            bytes.takeIf { checksum(it) == expected }
        }

    private fun checksum(bytes: ByteArray): Long = CRC32().apply { update(bytes) }.value

    private companion object {
        /** 「VELA」 */
        const val MAGIC = 0x56454C41

        /** 存法改了就加一:旧的当没有,连上之后自然换成新的 */
        const val VERSION = 1

        const val TAG = "VelaArchive"
    }
}

/** 配对令牌的指纹:存档里靠它认是哪台 Mac、哪一次配对,不写令牌本身 */
fun archiveOwner(token: String): String =
    MessageDigest
        .getInstance("SHA-256")
        .digest(token.toByteArray())
        .take(8)
        .joinToString("") { "%02x".format(it) }
