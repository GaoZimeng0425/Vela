package com.gaozimeng.vela.android.ui

import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId

/** 消息下面的时间怎么写(DESIGN.md「消息的时间」),按手机的时区 */
class MessageTimeTest {
    private val zone = ZoneId.of("Asia/Shanghai")
    private val today = Today(LocalDate.of(2026, 12, 25), zone)

    private fun label(text: String) = messageTimeLabel(LocalDateTime.parse(text).atZone(zone).toInstant().toEpochMilli(), today)

    @Test
    fun theLabelSaysAsMuchAsTheDistanceNeeds() {
        assertEquals("09:05", label("2026-12-25T09:05:59"))
        assertEquals("昨天 23:59", label("2026-12-24T23:59:59"))
        assertEquals("12月22日 14:32", label("2026-12-22T14:32"))
        assertEquals("2025年12月31日 00:00", label("2025-12-31T00:00"))
    }

    @Test
    fun aNewDayAndAnotherZoneChangeTheWords() {
        val time = LocalDateTime.parse("2026-12-25T23:30").atZone(zone).toInstant().toEpochMilli()

        assertEquals("昨天 23:30", messageTimeLabel(time, Today(LocalDate.of(2026, 12, 26), zone)))
        assertEquals("15:30", messageTimeLabel(time, Today(LocalDate.of(2026, 12, 25), ZoneId.of("UTC"))))
    }
}
