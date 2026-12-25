package com.gaozimeng.vela.android.ui

import android.content.ClipboardManager
import android.content.Context
import android.widget.Magnifier
import androidx.activity.ComponentActivity
import androidx.compose.foundation.ComposeFoundationFlags
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.text.contextmenu.data.TextContextMenuComponent
import androidx.compose.foundation.text.contextmenu.data.TextContextMenuItem
import androidx.compose.foundation.text.contextmenu.data.TextContextMenuKeys
import androidx.compose.foundation.text.contextmenu.data.TextContextMenuSession
import androidx.compose.foundation.text.contextmenu.provider.LocalTextContextMenuToolbarProvider
import androidx.compose.foundation.text.contextmenu.provider.TextContextMenuDataProvider
import androidx.compose.foundation.text.contextmenu.provider.TextContextMenuProvider
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performTouchInput
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.github.takahirom.roborazzi.captureRoboImage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import java.io.File

/** 对话页读消息:长按出「复制」、一问一答之间分得开 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-port-xhdpi", shadows = [NoMagnifier::class])
class ChatReadingTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    /** 系统的选字菜单换成记账的一份:记下摆了哪几项、现在开着没有 */
    private val menu =
        object : TextContextMenuProvider {
            var items: List<TextContextMenuComponent> = emptyList()
            var open = false

            override suspend fun showTextContextMenu(dataProvider: TextContextMenuDataProvider) {
                items = dataProvider.data().components
                open = true
                try {
                    awaitCancellation()
                } finally {
                    open = false
                }
            }
        }

    /** 系统的智能选词要去后台线程问分类器,测试的调度器接回来时落在那条线程上,偶发读到没挂上的坐标;这里不测它 */
    @OptIn(ExperimentalFoundationApi::class)
    @Before
    fun noSmartSelection() {
        ComposeFoundationFlags.isSmartSelectionEnabled = false
    }

    @OptIn(ExperimentalFoundationApi::class)
    @After
    fun tearDown() {
        ComposeFoundationFlags.isSmartSelectionEnabled = true
        scope.cancel()
    }

    private fun setPage(rows: List<Row> = listOf(replyRow(1, "上一轮的回复"), saidRow(2, "这一句问话"), replyRow(3, "这一句回答", turnId = 2))) {
        val state = ConversationState(rows = rows)
        val chat = chatWith(scope, state)
        compose.setContent {
            VelaTheme {
                CompositionLocalProvider(LocalTextContextMenuToolbarProvider provides menu) {
                    ChatScreen(
                        chat = chat,
                        linkState = LinkState.Connected("100.119.43.15:7791", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0),
                        macName = "测试的 Mac",
                        onOpenStatus = {},
                        now = 60_000,
                    )
                }
            }
        }
        compose.waitForIdle()
    }

    private fun longPressThenCopy(text: String): String? {
        compose.onNodeWithText(text).performTouchInput { longClick() }
        compose.waitForIdle()
        val copy = menu.items.filterIsInstance<TextContextMenuItem>().firstOrNull { it.key == TextContextMenuKeys.CopyKey }
        assertNotNull("长按「$text」要出复制", copy)
        assertTrue("松手之后菜单还在", menu.open)
        val session =
            object : TextContextMenuSession {
                override fun close() {}
            }
        compose.runOnIdle { copy?.onClick?.invoke(session) }
        val clipboard = compose.activity.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        return clipboard.primaryClip?.getItemAt(0)?.text?.toString()
    }

    @Test
    fun longPressOnAReplySelectsTextToCopy() {
        setPage()

        val copied = longPressThenCopy("这一句回答")

        assertTrue("$copied", !copied.isNullOrEmpty() && copied in "这一句回答")
    }

    @Test
    fun longPressOnWhatISaidSelectsTextToCopy() {
        setPage()

        val copied = longPressThenCopy("这一句问话")

        assertTrue("$copied", !copied.isNullOrEmpty() && copied in "这一句问话")
    }

    @Test
    fun aQuestionSitsCloserToItsAnswerThanToThePreviousTurn() {
        setPage()

        fun bounds(text: String) = compose.onNodeWithText(text).fetchSemanticsNode().boundsInRoot
        val before = bounds("这一句问话").top - bounds("上一轮的回复").bottom
        val after = bounds("这一句回答").top - bounds("这一句问话").bottom

        assertTrue("两轮之间 $before、同一轮里 $after", before >= after + 12 * compose.density.density)
    }

    /** 接近用户那台手机:Android 11、432dp 宽、字体 0.91 倍。表格、链接、引用、代码、长列表摆在一页上 */
    @Test
    @Config(fontScale = 0.91f)
    fun readingPageOnAndroid11() {
        setPage(listOf(replyRow(1, "上一轮说完了。"), saidRow(2, "把这张架构图总结一下"), replyRow(3, SAMPLE, turnId = 2), saidRow(4, "好,存下来")))

        compose.onRoot().captureRoboImage(File(System.getProperty("roborazzi.output.dir"), "ChatReadingTest.readingPageOnAndroid11.png"))
    }

    private companion object {
        val SAMPLE =
            """
            ## 三个层

            | 层 | 角色 | 模块 |
            |---|---|---|
            | 运营平台 | 内部管理 | 客户信息、员工管理、财务管理、模型资源管理 |
            | 基础设施 | 运行与模型 | 集群与实例 |

            说明见[设计文档](https://example.com/design),原始地址 https://example.org/a。

            > 引用:用量从模型层直通运营侧,~~人工对账~~自动计费。

            ```sh
            git status
            swift test --filter DesignTokensTests
            ```

            1. **配置**:员工管理里建一个
            2. **实例化**:主控向集群要一个实例
            3. **心跳**:实例回连主控,上报状态
            """.trimIndent()
    }
}

/** 选字时的放大镜要一块真的硬件画面,Robolectric 给不出来 */
@Implements(Magnifier::class)
class NoMagnifier {
    @Implementation
    fun show(
        x: Float,
        y: Float,
    ) = Unit

    @Implementation
    fun show(
        x: Float,
        y: Float,
        windowX: Float,
        windowY: Float,
    ) = Unit
}
