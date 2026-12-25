package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.unit.dp
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** 放行那一叠的地方不够时:走了一张卡、叠里换了人,从头看起,不停在只剩按钮的半截上 */
@RunWith(RobolectricTestRunner::class)
class ApprovalRoomTest {
    @get:Rule
    val compose = createComposeRule()

    private var ids by mutableStateOf(listOf("a", "b"))

    @Test
    fun aChangedStackStartsFromTheTopAgain() {
        compose.setContent {
            ApprovalRoom(ids = ids, talking = false, modifier = Modifier.height(200.dp)) {
                Box(Modifier.fillMaxWidth().height(150.dp).testTag("top"))
                Box(Modifier.fillMaxWidth().height(300.dp))
                Box(Modifier.fillMaxWidth().height(100.dp).testTag("bottom"))
            }
        }
        compose.onNodeWithTag("bottom").performScrollTo()
        compose.onNodeWithTag("top").assertIsNotDisplayed()

        ids = listOf("b")

        compose.onNodeWithTag("top").assertIsDisplayed()
    }
}
