package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 草稿写完换成带时间的真行:高度不变,字不挪位 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-port-xhdpi")
class DraftHeightTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    @Test
    fun theRealRowTakesExactlyTheDraftsPlace() {
        val text = "第一段回复。\n\n- 一条\n- 两条"
        var item by mutableStateOf<FeedItem>(FeedItem.Draft(text, timed = true))
        compose.setContent {
            VelaTheme {
                Box(Modifier.testTag("item")) {
                    FeedItemView(item = item, onToggle = {}, onResumeFollow = {}, onDismissNotice = {})
                }
            }
        }

        fun height() = compose.onNodeWithTag("item").fetchSemanticsNode().size.height
        val draft = height()

        item = FeedItem.RowItem(replyRow(1, text).toBuilder().setTimeMs(1_000).build())
        compose.waitForIdle()

        assertEquals(draft, height())
    }
}
