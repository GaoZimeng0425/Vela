package com.gaozimeng.vela.android.ui

import org.junit.Assert.assertEquals
import org.junit.Test

class FileKindTest {
    @Test
    fun filesAreSortedRoughlyBySuffix() {
        assertEquals(FileKind.Document, fileKind("报价单.PDF"))
        assertEquals(FileKind.Media, fileKind("录屏.mov"))
        assertEquals(FileKind.Archive, fileKind("日志.tar.gz"))
        assertEquals(FileKind.Image, fileKind("截图.png"))
        assertEquals(FileKind.Other, fileKind("Makefile"))
    }
}
