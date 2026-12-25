package com.gaozimeng.vela.android.approvals

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** 画出来没有字形的字符:通知上不给放行(见 service 的安全测试),界面上画成记号 */
@RunWith(RobolectricTestRunner::class)
class ReadableTextTest {
    private val blank =
        listOf(0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x3164, 0xFFA0, 0xE0100, 0xE01EF) +
            (0x180B..0x180F) + (0xFE00..0xFE0F)

    @Test
    fun everyDefaultIgnorableCountsAsHiddenAndIsDrawnAsAMark() {
        blank.forEach { code ->
            val text = "rm " + String(Character.toChars(code)) + "x"
            assertTrue("U+%04X".format(code), text.hasHiddenChars())
            assertEquals("rm ⟨U+%04X⟩x".format(code), text.withVisibleMarks())
        }
    }

    @Test
    fun ordinaryTextAndLineBreaksStayAsTheyAre() {
        val text = "rm -rf ~/下载/照片\n# 한글 ខ្មែរ 😀 é"
        assertFalse(text.hasHiddenChars())
        assertEquals(text, text.withVisibleMarks())
    }
}
