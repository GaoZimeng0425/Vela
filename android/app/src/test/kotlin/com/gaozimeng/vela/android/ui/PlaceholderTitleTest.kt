package com.gaozimeng.vela.android.ui

import org.junit.Assert.assertEquals
import org.junit.Test

/** 冒烟：普通 JVM 单元测试能编译、能跑。 */
class PlaceholderTitleTest {
    @Test
    fun placeholderShowsAppName() {
        assertEquals("Vela", PLACEHOLDER_TITLE)
    }
}
