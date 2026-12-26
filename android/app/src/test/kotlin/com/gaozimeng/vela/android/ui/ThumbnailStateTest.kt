package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import com.gaozimeng.vela.android.data.ThumbnailCache
import com.gaozimeng.vela.android.data.ThumbnailFetch
import com.gaozimeng.vela.android.data.ThumbnailLoader
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** 图滑出屏外(离开组合)时,在途的那次调用跟着取消 */
@RunWith(RobolectricTestRunner::class)
class ThumbnailStateTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    @get:Rule
    val tmp = TemporaryFolder()

    @Test
    fun leavingTheScreenCancelsTheFetch() {
        var asked = 0
        var cancelled = 0
        val loader =
            ThumbnailLoader(
                fetch = { _, _ ->
                    asked += 1
                    try {
                        awaitCancellation()
                    } finally {
                        cancelled += 1
                    }
                    @Suppress("UNREACHABLE_CODE")
                    ThumbnailFetch.Unavailable
                },
                cache = ThumbnailCache(tmp.root, 1_000),
                online = MutableStateFlow<Any?>(Unit),
                io = Dispatchers.Unconfined,
            )
        var visible by mutableStateOf(true)
        compose.setContent { if (visible) rememberThumbnail(loader, "a", 512) }
        compose.runOnIdle { assertEquals(1 to 0, asked to cancelled) }

        visible = false

        compose.runOnIdle { assertEquals(1 to 1, asked to cancelled) }
    }
}
