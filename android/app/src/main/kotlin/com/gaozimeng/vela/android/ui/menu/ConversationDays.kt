package com.gaozimeng.vela.android.ui.menu

import com.gaozimeng.vela.android.proto.ResumableConversation
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/** 「会话」页上的一行:第一句原话,与「时刻 · 几条」 */
data class ConversationLine(
    val id: String,
    val title: String,
    val detail: String,
)

/** 同一天说的那几段,最近的在前 */
data class ConversationDay(
    val label: String,
    val lines: List<ConversationLine>,
)

private val clock = DateTimeFormatter.ofPattern("HH:mm")

/** 以前的对话按日子分组(手机的时区),新的日子在前;没带时刻的归在最后的「更早」 */
fun conversationDays(
    list: List<ResumableConversation>,
    now: Long,
    zone: ZoneId = ZoneId.systemDefault(),
): List<ConversationDay> {
    val today = Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
    return list
        .sortedByDescending { it.lastAtMs }
        .groupBy { if (it.lastAtMs > 0) Instant.ofEpochMilli(it.lastAtMs).atZone(zone).toLocalDate() else null }
        .map { (day, conversations) ->
            ConversationDay(dayLabel(day, today), conversations.map { it.line(zone) })
        }
}

private fun dayLabel(
    day: LocalDate?,
    today: LocalDate,
): String =
    when {
        day == null -> "更早"
        day == today -> "今天"
        day == today.minusDays(1) -> "昨天"
        day.year == today.year -> "${day.monthValue}月${day.dayOfMonth}日"
        else -> "${day.year}年${day.monthValue}月${day.dayOfMonth}日"
    }

private fun ResumableConversation.line(zone: ZoneId): ConversationLine {
    val first = firstSaid.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() }
    val at = if (lastAtMs > 0) clock.format(Instant.ofEpochMilli(lastAtMs).atZone(zone)) else timeLabel
    return ConversationLine(
        id = id,
        title = first ?: "(没有用户的话)",
        detail = listOf(at, "$messageCount 条").filter { it.isNotEmpty() }.joinToString(" · "),
    )
}
