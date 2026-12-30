package com.gaozimeng.vela.android.ui

import org.junit.Assert.assertEquals
import org.junit.Test

/** token 数给人看的写法(DESIGN.md「本轮用量」):与 Mac 一种写法 */
class TokenCountTest {
    @Test
    fun thousandsAreKMillionsAreMWithOneDecimalOnlyWhenNeeded() {
        assertEquals("0", tokenShort(0))
        assertEquals("987", tokenShort(987))
        assertEquals("1K", tokenShort(1_000))
        assertEquals("2.8K", tokenShort(2_780))
        assertEquals("24K", tokenShort(24_000))
        assertEquals("1M", tokenShort(999_950)) // 进位到一百万
        assertEquals("1.2M", tokenShort(1_230_000))
    }
}
