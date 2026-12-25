package com.gaozimeng.vela.android.ui

import android.content.Intent
import androidx.activity.ComponentActivity
import androidx.compose.material3.Text
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.TimeZone

/** 消息下面的时间怎么写(DESIGN.md「消息的时间」),按手机的时区 */
@RunWith(RobolectricTestRunner::class)
class MessageTimeTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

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

    /** 页面开着过了零点、换了时区:收到系统广播就换说法 */
    @Test
    fun anOpenPageFollowsMidnightAndAZoneChange() {
        val system = TimeZone.getDefault()
        TimeZone.setDefault(TimeZone.getTimeZone(zone))
        try {
            val sent = LocalDateTime.parse("2026-12-25T23:30").atZone(zone).toInstant().toEpochMilli()
            var now = sent
            compose.setContent { Text(messageTimeLabel(sent, rememberToday { now })) }
            compose.onNodeWithText("23:30").assertExists()

            now = sent + 60 * 60 * 1000
            compose.activity.sendBroadcast(Intent(Intent.ACTION_TIME_TICK))
            compose.onNodeWithText("昨天 23:30").assertExists()

            TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
            compose.activity.sendBroadcast(Intent(Intent.ACTION_TIMEZONE_CHANGED))
            compose.onNodeWithText("15:30").assertExists()
        } finally {
            TimeZone.setDefault(system)
        }
    }

    @Test
    fun aNewDayAndAnotherZoneChangeTheWords() {
        val time = LocalDateTime.parse("2026-12-25T23:30").atZone(zone).toInstant().toEpochMilli()

        assertEquals("昨天 23:30", messageTimeLabel(time, Today(LocalDate.of(2026, 12, 26), zone)))
        assertEquals("15:30", messageTimeLabel(time, Today(LocalDate.of(2026, 12, 25), ZoneId.of("UTC"))))
    }
}
