package com.gaozimeng.vela.android.ui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.github.takahirom.roborazzi.captureRoboImage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File
import kotlin.math.abs

/**
 * 顶栏与输入条上的字,身后滚着消息时也读得清(2026-12-25 用户真机截图:标题压在正文上,
 * 「说点什么…」和它身后的消息叠成一团)。那台是 Android 11,没有系统模糊,所以在 sdk 30 下画。
 *
 * 判对错的办法:同一页画两遍,一遍列表铺满字、一遍列表是空的,标题与占位字那两块的像素应当一样——
 * 有差别就是身后的字透上来了。
 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w360dp-h760dp-port-xhdpi")
class ChatLegibilityTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var chat by mutableStateOf(chatWith(scope, ConversationState(rows = longReplies(12))))

    @After
    fun tearDown() {
        scope.cancel()
    }

    private fun setPage() {
        compose.setContent {
            VelaTheme {
                ChatScreen(
                    chat = chat,
                    linkState = LinkState.Connected("100.119.43.15:7791", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0),
                    macName = MAC_NAME,
                    onOpenStatus = {},
                    now = 60_000,
                )
            }
        }
        // 往上翻一截:顶栏与输入条身后都有字
        compose.onRoot().performTouchInput { swipe(center, center.copy(y = center.y + 260f), durationMillis = 400) }
        compose.waitForIdle()
    }

    /** 把整页画进一张位图。captureToImage 走硬件拷贝,这一版系统的替身里等不到结果 */
    private fun shoot(): Bitmap =
        compose.runOnIdle {
            val page = compose.activity.findViewById<ViewGroup>(android.R.id.content)
            Bitmap.createBitmap(page.width, page.height, Bitmap.Config.ARGB_8888).also { page.draw(Canvas(it)) }
        }

    private fun show(model: ChatModel): Bitmap {
        chat = model
        compose.waitForIdle()
        return shoot()
    }

    /** 两张图在 [where] 里差得最多的那个像素差多少(0–255) */
    private fun worstDifference(
        one: Bitmap,
        other: Bitmap,
        where: Rect,
    ): Int {
        var worst = 0
        for (y in where.top.toInt() until where.bottom.toInt()) {
            for (x in where.left.toInt() until where.right.toInt()) {
                val a = one.getPixel(x, y)
                val b = other.getPixel(x, y)
                for (shift in listOf(0, 8, 16)) worst = maxOf(worst, abs((a shr shift and 0xFF) - (b shr shift and 0xFF)))
            }
        }
        return worst
    }

    @Test
    fun theHeaderAndTheHintLookTheSameWithAndWithoutMessagesBehindThem() {
        setPage()
        val title = compose.onNodeWithText(MAC_NAME, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        val composer = compose.onNodeWithTag("composer-surface").fetchSemanticsNode().boundsInRoot
        val full = shoot()
        val empty = show(chatWith(scope, ConversationState()))

        // 顶栏:从屏幕顶到标题底下那行状态,整条宽
        val header = Rect(0f, 0f, full.width.toFloat(), title.bottom + title.height * 0.7f)
        assertTrue("顶栏上透出了身后的字,最多差 ${worstDifference(full, empty, header)}", worstDifference(full, empty, header) <= TOLERANCE)
        // 输入条与它以下直到屏幕底
        val bottom = Rect(0f, composer.top, full.width.toFloat(), full.height.toFloat())
        assertTrue("输入条上透出了身后的字,最多差 ${worstDifference(full, empty, bottom)}", worstDifference(full, empty, bottom) <= TOLERANCE)
        // 中间照旧是消息,不是整页都盖黑了
        val middle = Rect(0f, full.height * 0.4f, full.width.toFloat(), full.height * 0.6f)
        assertTrue(worstDifference(full, empty, middle) > 100)
    }

    @Test
    fun scrolledPageOnAndroid11() {
        setPage()

        compose.onRoot().captureRoboImage(File(System.getProperty("roborazzi.output.dir"), "ChatLegibilityTest.scrolledPageOnAndroid11.png"))
    }

    private companion object {
        const val MAC_NAME = "测试的 Mac"

        /** 抗锯齿与取整的零头 */
        const val TOLERANCE = 2
    }
}
