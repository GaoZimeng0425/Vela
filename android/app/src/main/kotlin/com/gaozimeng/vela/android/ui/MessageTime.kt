package com.gaozimeng.vela.android.ui

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/** 今天是哪一天、按哪个时区写:消息下面的时间照它说「14:32」还是「昨天 14:32」 */
data class Today(val date: LocalDate, val zone: ZoneId)

/** 列表里的行从这里取「今天」;对话页用 [rememberToday] 给,过了零点自己换 */
val LocalToday = compositionLocalOf { todayAt(System.currentTimeMillis()) }

private fun todayAt(nowMs: Long): Today {
    val zone = ZoneId.systemDefault()
    return Today(Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate(), zone)
}

/** 24 小时制;越远的写得越全(DESIGN.md「消息的时间」) */
fun messageTimeLabel(
    timeMs: Long,
    today: Today,
): String {
    val time = Instant.ofEpochMilli(timeMs).atZone(today.zone)
    val date = time.toLocalDate()
    val clock = CLOCK.format(time)
    return when {
        date == today.date -> clock
        date == today.date.minusDays(1) -> "昨天 $clock"
        date.year == today.date.year -> "${date.monthValue}月${date.dayOfMonth}日 $clock"
        else -> "${date.year}年${date.monthValue}月${date.dayOfMonth}日 $clock"
    }
}

/**
 * 跟着系统走的「今天」:亮屏时系统每分钟报一次时,改了时间、时区当场报;日子或时区变了才换值,
 * 平时列表不重画。
 */
@Composable
fun rememberToday(clock: () -> Long): Today {
    val context = LocalContext.current
    val read by rememberUpdatedState(clock)
    var today by remember { mutableStateOf(todayAt(clock())) }
    DisposableEffect(context) {
        val receiver =
            object : BroadcastReceiver() {
                override fun onReceive(
                    context: Context?,
                    intent: Intent?,
                ) {
                    today = todayAt(read())
                }
            }
        val filter =
            IntentFilter().apply {
                addAction(Intent.ACTION_TIME_TICK)
                addAction(Intent.ACTION_TIME_CHANGED)
                addAction(Intent.ACTION_TIMEZONE_CHANGED)
            }
        context.registerReceiver(receiver, filter)
        today = todayAt(read())
        onDispose { context.unregisterReceiver(receiver) }
    }
    return today
}

private val CLOCK = DateTimeFormatter.ofPattern("HH:mm")
