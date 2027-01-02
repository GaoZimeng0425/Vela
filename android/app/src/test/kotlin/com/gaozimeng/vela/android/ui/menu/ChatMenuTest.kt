package com.gaozimeng.vela.android.ui.menu

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 右上角的菜单:往下拉出四行,选一条就收,重新开始就地点两下 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ChatMenuTest {
    @get:Rule
    val compose = createComposeRule()

    private val picked = mutableListOf<String>()

    private fun open() {
        compose.setContent {
            VelaTheme {
                ChatMenuButton(
                    deviceDetail = "测试的 Mac · 在线",
                    onOpenTasks = { picked += "看板" },
                    onOpenConversations = { picked += "会话" },
                    onOpenDevices = { picked += "设备" },
                    onStartOver = { picked += "重新开始" },
                )
            }
        }
        compose.onNodeWithContentDescription("打开菜单").performClick()
        compose.waitForIdle()
    }

    @Test
    fun aRowGoesWhereItSaysAndTheMenuCloses() {
        open()
        compose.onNodeWithText("测试的 Mac · 在线").assertIsDisplayed()
        compose.onNodeWithText("会话").performClick()
        compose.waitForIdle()
        assertEquals(listOf("会话"), picked)
        compose.onNodeWithText("任务").assertDoesNotExist()
    }

    @Test
    fun startingOverTakesTwoTaps() {
        open()
        compose.mainClock.autoAdvance = false
        compose.onNodeWithText("重新开始对话…").performClick()
        compose.mainClock.advanceTimeBy(500)
        assertEquals(emptyList<String>(), picked)
        compose.onNodeWithText("真的重新开始").performClick()
        compose.mainClock.advanceTimeBy(100)
        assertEquals(listOf("重新开始"), picked)
    }
}
