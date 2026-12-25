package com.gaozimeng.vela.android.data

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** 手机上存的那一份:读写、认主、坏了当没有 */
class LocalArchiveTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private lateinit var dir: File
    private lateinit var archive: LocalArchive
    private val slot = LocalArchive.Slot.Conversation
    private val mine = archiveOwner("token-a")

    @Before
    fun setUp() {
        dir = File(tmp.root, "archive")
        archive = LocalArchive(dir)
    }

    private suspend fun read(owner: String = mine) = archive.read(slot, owner) { it.decodeToString() }

    @Test
    fun whatWasWrittenComesBack() =
        runBlocking {
            assertNull("还没存过", read())

            assertTrue(archive.write(slot, mine, "第一份".toByteArray()))
            assertTrue(archive.write(slot, mine, "第二份".toByteArray()))

            assertEquals("第二份", read())
        }

    /** 换了一台 Mac:上一台的读不出来,也不留在盘上 */
    @Test
    fun anotherMacsArchiveIsNotShownAndIsDeleted() =
        runBlocking {
            archive.write(slot, mine, "上一台的".toByteArray())

            assertNull(read(owner = archiveOwner("token-b")))

            assertNull("已经删了", read())
        }

    @Test
    fun aDamagedArchiveCountsAsNone() =
        runBlocking {
            archive.write(slot, mine, "一段对话".toByteArray())
            val file = dir.listFiles()!!.single()
            val bytes = file.readBytes()

            file.writeBytes(bytes.copyOf(bytes.size - 3))
            assertNull("截断了", read())

            file.writeBytes(bytes.copyOf().also { it[it.size - 1] = (it.last() + 1).toByte() })
            assertNull("改了一个字节", read())

            file.writeBytes(ByteArray(0))
            assertNull("空的", read())
        }

    /** 解得开信封、解不开内容:也当没有 */
    @Test
    fun contentThatCannotBeParsedCountsAsNone() =
        runBlocking {
            archive.write(slot, mine, "不是要的格式".toByteArray())

            assertNull(archive.read<String>(slot, mine) { error("解不开") })
        }

    @Test
    fun aWriteThatFailsLeavesThePreviousOneAlone() =
        runBlocking {
            archive.write(slot, mine, "上一份".toByteArray())
            dir.setWritable(false)
            try {
                assertFalse(archive.write(slot, mine, "写不进去".toByteArray()))
                assertEquals("上一份", read())
            } finally {
                dir.setWritable(true)
            }
        }

    @Test
    fun clearingLeavesNothingBehind() =
        runBlocking {
            LocalArchive.Slot.entries.forEach { archive.write(it, mine, "内容".toByteArray()) }

            archive.clear()

            assertEquals(0, dir.listFiles()!!.size)
        }

    /** 令牌是能连上 Mac 的钥匙:盘上只有它的指纹 */
    @Test
    fun theTokenItselfIsNeverWritten() =
        runBlocking {
            archive.write(slot, mine, "内容".toByteArray())

            assertFalse(dir.listFiles()!!.single().readBytes().decodeToString().contains("token-a"))
            assertFalse(archiveOwner("token-a") == archiveOwner("token-b"))
        }
}
