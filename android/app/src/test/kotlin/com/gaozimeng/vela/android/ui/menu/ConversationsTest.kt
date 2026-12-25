package com.gaozimeng.vela.android.ui.menu

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.commands.ComposerHints
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.proto.ResumableConversation
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.LocalDateTime
import java.time.ZoneId

/** 「会话」页:按日子分组、选一段交出它的编号、读不到时照实说 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ConversationsTest {
    @get:Rule
    val compose = createComposeRule()

    private val zone: ZoneId = ZoneId.of("Asia/Shanghai")

    private fun at(
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        year: Int = 2026,
    ): Long = LocalDateTime.of(year, month, day, hour, minute).atZone(zone).toInstant().toEpochMilli()

    private fun talk(
        id: String,
        atMs: Long,
        said: String = "第一句 $id",
        count: Int = 4,
    ): ResumableConversation =
        ResumableConversation
            .newBuilder()
            .setId(id)
            .setLastAtMs(atMs)
            .setTimeLabel("时刻 $id")
            .setFirstSaid(said)
            .setMessageCount(count)
            .build()

    private val now = at(12, 25, 9, 0)

    @Test
    fun daysAreNamedAndTheNewestComesFirst() {
        val days =
            conversationDays(
                listOf(
                    talk("old", at(12, 31, 23, 59, year = 2025)),
                    talk("a", at(12, 25, 0, 5)),
                    talk("b", at(12, 24, 23, 55)),
                    talk("c", at(12, 25, 8, 30)),
                    talk("d", at(12, 3, 7, 0)),
                    talk("none", 0),
                ),
                now,
                zone,
            )
        assertEquals(listOf("今天", "昨天", "12月3日", "2025年12月31日", "更早"), days.map { it.label })
        assertEquals(listOf("c", "a"), days.first().lines.map { it.id })
        assertEquals("08:30 · 4 条", days.first().lines.first().detail)
        assertEquals("时刻 none · 4 条", days.last().lines.single().detail)
    }

    @Test
    fun theTitleIsTheFirstLineThatSaysSomething() {
        val days = conversationDays(listOf(talk("a", now, said = "\n  帮我看看周报 \n第二行"), talk("b", now - 1, said = "")), now, zone)
        assertEquals(listOf("帮我看看周报", "(没有用户的话)"), days.single().lines.map { it.title })
    }

    @Test
    fun pickingARowHandsBackItsId() {
        val picked = mutableListOf<String>()
        compose.setContent {
            VelaTheme {
                ConversationsScreen(
                    resumes = ResumeList(loading = false, items = listOf(talk("a", now), talk("b", at(12, 24, 9, 0)))),
                    macName = "测试的 Mac",
                    onBack = {},
                    onPick = { picked += it },
                    now = now,
                    zone = zone,
                )
            }
        }
        compose.onNodeWithText("昨天").assertIsDisplayed()
        compose.onNodeWithText("第一句 b").performClick()
        assertEquals(listOf("b"), picked)
    }

    @Test
    fun aFailedReadSaysSo() {
        compose.setContent {
            VelaTheme {
                ConversationsScreen(
                    resumes = ResumeList(loading = false, items = emptyList(), failed = true),
                    macName = null,
                    onBack = {},
                    onPick = {},
                )
            }
        }
        compose.onNodeWithText(ComposerHints.FAILED_RESUMES).assertIsDisplayed()
    }
}
