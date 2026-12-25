package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Application
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertContentDescriptionEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotDisplayed
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeUp
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationEngine
import com.gaozimeng.vela.android.voice.DictationListener
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * 手机端的输入条(2026-12-23 用户要求照 Claude 手机应用的 Composer 复刻):
 * 没在编辑时是一粒药丸;输入框一拿到焦点就展开成两层(输入框在上,按钮在下);
 * 点输入条之外的内容区就退出编辑、缩回药丸。有字才出发送键;权限档胶囊一直在最左边,点它往上弹出换挡的小卡(2026-12-24 用户定)。
 * 尺寸按 dp 断言,数取自在参照应用上量到的(同一台屏:360 × 760dp)。
 */
// 原生图形:默认的假 Path 会把圆角的裁剪区算成点不中
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ComposerBarTest {
    @get:Rule
    val compose = createComposeRule()

    private val sent = mutableListOf<String>()
    private val pickedModes = mutableListOf<PermissionMode>()
    private val pickedEfforts = mutableListOf<Effort>()
    private val failures = mutableListOf<String>()
    private var stopped = 0
    private lateinit var engine: FakeDictationEngine
    private lateinit var view: View

    @Before
    fun setUp() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
        engine = FakeDictationEngine()
    }

    /**
     * 画输入条,接线与对话页一样:小卡开没开的状态放在页这一层。
     * [tapAway] = true 时身后垫一块「内容区」,像对话页的消息列表那样点一下就退出编辑;[pageContent] 画进内容区里。
     */
    private fun setBar(
        autofocus: Boolean = false,
        tapAway: Boolean = false,
        running: Boolean = false,
        options: List<PermissionModeOption> = OPTIONS,
        efforts: List<EffortOption> = EFFORTS,
        pageHeight: Dp = 760.dp,
        pageWidth: Dp = 360.dp,
        fontScale: Float = 1f,
        pageContent: @Composable () -> Unit = {},
    ) {
        compose.setContent {
            val focusManager = LocalFocusManager.current
            val dictation = remember { DictationController(engine) }
            var pickerOpen by remember { mutableStateOf(false) }
            view = LocalView.current
            CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, fontScale)) {
                Box(
                    Modifier
                        .width(pageWidth)
                        .height(pageHeight)
                        .background(Color.Black),
                    contentAlignment = Alignment.BottomCenter,
                ) {
                    if (tapAway) {
                        Box(
                            Modifier
                                .fillMaxSize()
                                .endEditingOnTap(focusManager, dictation)
                                .testTag("page"),
                            contentAlignment = Alignment.TopStart,
                        ) {
                            pageContent()
                        }
                    }
                    ComposerBar(
                        running = running,
                        mode = PermissionMode.PERMISSION_MODE_STANDARD,
                        permissionOptions = options,
                        effort = Effort.EFFORT_HIGH,
                        efforts = efforts,
                        commands = null,
                        dictation = dictation,
                        onDictationFailed = { failures += it },
                        onSend = { sent += it },
                        onStop = { stopped += 1 },
                        pickerOpen = pickerOpen,
                        onPickerOpenChange = { pickerOpen = it },
                        onPickPermission = { pickedModes += it },
                        onPickEffort = { pickedEfforts += it },
                        autofocus = autofocus,
                    )
                }
            }
        }
    }

    private fun px(dp: Dp): Int = with(compose.density) { dp.roundToPx() }

    /** 一个节点自己的高度 */
    private fun heightPx(tag: String): Int = compose.onNodeWithTag(tag).fetchSemanticsNode().size.height

    private fun focusField() {
        compose.onNodeWithTag("composer-field").performClick()
        compose.onNodeWithTag("composer-field").assertIsFocused()
    }

    @Test
    fun sizesMatchWhatWasMeasuredOnTheReference() {
        // 收起 56dp(参照量的就是 56);展开多出一行输入框,比参照量到的 102 多 2dp——
        // 四周留白只能取 4dp 一档,多出来的 2dp 看不出来,不为它往刻度里加新的一档
        assertEquals(56.dp, ComposerCollapsedHeight)
        assertEquals(104.dp, ComposerExpandedHeight)
        assertEquals(36.dp, ComposerButtonSize)
    }

    @Test
    fun collapsedUntilTheFieldTakesFocus() {
        setBar()

        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        assertEquals(px(56.dp), heightPx("composer-surface"))
        // 最左边写着现在哪一档,字从它右边隔一档 sm 开始
        val chip = compose.onNodeWithTag("composer-chip").getBoundsInRoot()
        assertEquals(8f, (compose.onNodeWithTag("composer-field").getBoundsInRoot().left - chip.right).value, 1f)
        compose.onNodeWithTag("composer-send").assertDoesNotExist()

        focusField()

        // 展开:上面多出一行输入框的地方,胶囊原地不动
        assertEquals(px(104.dp), heightPx("composer-surface"))
        val after = compose.onNodeWithTag("composer-chip").getBoundsInRoot()
        assertEquals(chip.left, after.left)
        assertEquals(chip.bottom.value, after.bottom.value, 1f)
        assertTrue("输入框没有升到胶囊上面", compose.onNodeWithTag("composer-field").getBoundsInRoot().bottom <= after.top)
    }

    @Test
    fun tappingThePageAwayFromTheComposerEndsEditing() {
        setBar(tapAway = true)

        focusField()
        compose.onNodeWithTag("page").performClick()

        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        assertEquals(px(56.dp), heightPx("composer-surface"))
    }

    @Test
    fun tappingSomethingClickableInThePageEndsEditingAndStillClicksIt() {
        var clicked = 0
        setBar(tapAway = true, pageContent = { PressTarget(onClick = { clicked += 1 }, modifier = Modifier.testTag("row")) {} })

        focusField()
        compose.onNodeWithTag("row").performClick()

        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        assertEquals(1, clicked)
    }

    @Test
    fun wipingAcrossThePageIsNotATapAndKeepsEditing() {
        setBar(tapAway = true)

        focusField()
        compose.onNodeWithTag("page").performTouchInput { swipeUp() }

        compose.onNodeWithTag("composer-field").assertIsFocused()
    }

    @Test
    fun tappingAButtonInsideTheComposerKeepsEditing() {
        setBar(tapAway = true)

        focusField()
        compose.onNodeWithTag("composer-mic").performClick()

        // 输入条在内容区的前面,点它的按钮轮不到「点内容区退出编辑」那一条
        assertEquals(1, engine.starts)
        compose.onNodeWithTag("composer-field").assertIsFocused()
    }

    @Test
    fun sendShowsOnceThereIsTextAndGoesAfterSending() {
        setBar(autofocus = true)

        compose.onNodeWithTag("composer-send").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").performTextInput("把周报写了吧")
        compose.onNodeWithTag("composer-send").assertIsDisplayed()

        compose.onNodeWithTag("composer-send").performClick()

        assertEquals(listOf("把周报写了吧"), sent)
        compose.onNodeWithTag("composer-send").assertDoesNotExist()
    }

    @Test
    fun aDraftKeepsItsSendKeyWhenEditingEnds() {
        setBar(autofocus = true, tapAway = true)

        compose.onNodeWithTag("composer-field").performTextInput("草稿")
        compose.onNodeWithTag("page").performClick()

        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        assertEquals(px(56.dp), heightPx("composer-surface"))
        compose.onNodeWithTag("composer-send").assertIsDisplayed()
    }

    @Test
    fun theSendKeyKeepsItsTouchTargetAtLargeFontSizes() {
        setBar(autofocus = true, running = true, options = LONG_NAME, fontScale = 1.6f)
        compose.onNodeWithTag("composer-field").performTextInput("把周报写了吧")
        compose.onNodeWithTag("composer-mic").performClick()

        val send = compose.onNodeWithTag("composer-send").getBoundsInRoot()
        assertEquals(48.dp, send.right - send.left)
    }

    @Test
    fun longTextStaysClearOfTheButtons() {
        setBar(autofocus = true)
        compose.onNodeWithTag("composer-field").performTextInput("一\n二\n三\n四")

        val field = compose.onNodeWithTag("composer-field").getUnclippedBoundsInRoot()
        val send = compose.onNodeWithTag("composer-send").getUnclippedBoundsInRoot()
        assertTrue("输入框压住了按钮:${field.bottom} > ${send.top}", field.bottom <= send.top)
    }

    @Test
    fun stopStaysAwayWhenNothingRuns() {
        setBar()

        compose.onNodeWithTag("composer-stop").assertDoesNotExist()
    }

    @Test
    fun stopShowsWhileSomethingRunsAndReportsWhenTapped() {
        setBar(running = true)

        compose.onNodeWithTag("composer-stop").assertIsDisplayed()
        compose.onNodeWithTag("composer-stop").performClick()

        assertEquals(1, stopped)
    }

    @Test
    fun theCommandSheetGivesWayToTheComposerWhenTheScreenIsShort() {
        // 键盘开着、屏幕矮:弹窗用剩下的高度、在里面滚,输入条先拿够自己的
        setBar(autofocus = true, pageHeight = 160.dp)

        compose.onNodeWithTag("composer-field").performTextInput("/")

        compose.onNodeWithTag("composer-sheet").assertIsDisplayed()
        assertEquals(px(104.dp), heightPx("composer-surface"))
    }

    @Test
    fun theChipOpensTheCardAndPickingAModeClosesIt() {
        setBar(autofocus = true)

        compose.onNodeWithTag("composer-chip").performClick()
        compose.onNodeWithTag("picker").assertIsDisplayed()
        // 换挡不打断打字:焦点还在输入框里
        compose.onNodeWithTag("composer-field").assertIsFocused()

        compose.onNodeWithTag("picker-option-PERMISSION_MODE_AUTO_APPROVE").performClick()

        assertEquals(listOf(PermissionMode.PERMISSION_MODE_AUTO_APPROVE), pickedModes)
        compose.onNodeWithTag("picker").assertDoesNotExist()
    }

    @Test
    fun pickingAnEffortClosesTheCardToo() {
        setBar()

        compose.onNodeWithTag("composer-chip").performClick()
        compose.onNodeWithTag("picker-option-EFFORT_MAX").performClick()

        assertEquals(listOf(Effort.EFFORT_MAX), pickedEfforts)
        compose.onNodeWithTag("picker").assertDoesNotExist()
    }

    @Test
    fun theCardGrowsUpFromTheChipAndMovesNothing() {
        setBar()
        val before = compose.onNodeWithTag("composer-surface").getBoundsInRoot()

        compose.onNodeWithTag("composer-chip").performClick()

        val card = compose.onNodeWithTag("picker").getBoundsInRoot()
        assertEquals(before, compose.onNodeWithTag("composer-surface").getBoundsInRoot())
        assertEquals(before.left, card.left)
        assertTrue("小卡压住了输入条:${card.bottom} > ${before.top}", card.bottom <= before.top)
    }

    @Test
    fun tappingTheChipAgainClosesTheCard() {
        setBar()

        compose.onNodeWithTag("composer-chip").performClick()
        compose.onNodeWithTag("composer-chip").performClick()

        compose.onNodeWithTag("picker").assertDoesNotExist()
    }

    @Test
    fun tappingTheFieldClosesTheCardEvenWhenItAlreadyHasFocus() {
        setBar(autofocus = true)

        compose.onNodeWithTag("composer-chip").performClick()
        compose.onNodeWithTag("composer-field").performClick()

        compose.onNodeWithTag("picker").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").assertIsFocused()
    }

    @Test
    fun theChipNamesTheCurrentModeWhetherEditingOrNot() {
        setBar()
        compose.onNodeWithText("标准", useUnmergedTree = true).assertIsDisplayed()

        focusField()

        compose.onNodeWithText("标准", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("composer-chip").assertContentDescriptionEquals("权限与强度,现在是标准")
    }

    @Test
    fun theChipIsThereBeforeTheModesArriveAndTheCardSaysWhy() {
        setBar(options = emptyList(), efforts = emptyList())

        compose.onNodeWithText("权限档", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("composer-chip").performClick()

        compose.onNodeWithTag("picker-empty").assertIsDisplayed()
    }

    @Test
    fun aNarrowScreenWithLargeTextDropsTheHintRatherThanCutIt() {
        // 320dp 宽、系统字体 1.3 倍、名字最长的那一档:「+」与麦克风都在,胶囊留得住两个字,占位字要么整句要么不出
        setBar(options = LONG_NAME, pageWidth = 320.dp, fontScale = 1.3f)

        assertHintIsWholeOrAbsent()
        assertChipKeepsTwoCharacters()
        val surface = compose.onNodeWithTag("composer-surface").getBoundsInRoot()
        listOf("composer-plus", "composer-mic").forEach { tag ->
            val button = compose.onNodeWithTag(tag).getUnclippedBoundsInRoot()
            assertEquals(48f, (button.right - button.left).value, 1f)
            assertTrue("$tag 被挤出了输入条", button.right <= surface.right)
        }
        val field = compose.onNodeWithTag("composer-field").getUnclippedBoundsInRoot()
        assertTrue(field.left >= compose.onNodeWithTag("composer-chip").getUnclippedBoundsInRoot().right)
        assertTrue(field.right <= compose.onNodeWithTag("composer-mic").getUnclippedBoundsInRoot().left)
    }

    @Test
    fun aNarrowScreenWithARunningTurnKeepsEveryButton() {
        setBar(running = true, options = LONG_NAME, pageWidth = 320.dp, fontScale = 1.3f)

        val surface = compose.onNodeWithTag("composer-surface").getBoundsInRoot()
        listOf("composer-plus", "composer-chip", "composer-stop", "composer-mic").forEach { tag ->
            val button = compose.onNodeWithTag(tag).getUnclippedBoundsInRoot()
            assertTrue("$tag 比触控区窄", (button.right - button.left).value >= 47f)
            assertTrue("$tag 被挤出了输入条", button.right <= surface.right)
        }
        compose.onNodeWithText("说点什么…", useUnmergedTree = true).assertIsNotDisplayed()
        assertChipKeepsTwoCharacters()
    }

    private fun assertHintIsWholeOrAbsent() {
        val hint = compose.onNodeWithText("说点什么…", useUnmergedTree = true)
        if (runCatching { hint.assertIsDisplayed() }.isFailure) return
        val results = mutableListOf<TextLayoutResult>()
        hint.fetchSemanticsNode().config[SemanticsActions.GetTextLayoutResult].action?.invoke(results)
        // 量的时候不限宽(放不下就不画),所以看画出来的宽够不够整句,不看那个 overflow 标记
        val layout = results.single()
        assertTrue("占位字被截了", layout.size.width >= layout.multiParagraph.maxIntrinsicWidth.toInt())
    }

    /** 两个字加省略号,外加胶囊两边的留白:1.3 倍字体下不会窄过这个数 */
    private fun assertChipKeepsTwoCharacters() {
        val chip = compose.onNodeWithTag("composer-chip").getUnclippedBoundsInRoot()
        assertTrue("胶囊只剩 ${chip.right - chip.left}", (chip.right - chip.left).value >= 68f)
    }

    @Test
    fun touchFeedbackMarksListeningStoppingAndSending() {
        setBar(running = true)
        val felt = { shadowOf(view).lastHapticFeedbackPerformed() }

        compose.onNodeWithTag("composer-stop").performClick()
        compose.runOnIdle { assertEquals(HapticFeedbackConstants.LONG_PRESS, felt()) }

        compose.onNodeWithTag("composer-mic").performClick()
        compose.runOnIdle { assertEquals(HapticFeedbackConstants.CONTEXT_CLICK, felt()) }
    }

    @Test
    fun sendingIsALightTap() {
        setBar(autofocus = true)
        compose.onNodeWithTag("composer-field").performTextInput("把周报写了吧")

        compose.onNodeWithTag("composer-send").performClick()

        compose.runOnIdle { assertEquals(HapticFeedbackConstants.CONTEXT_CLICK, shadowOf(view).lastHapticFeedbackPerformed()) }
    }

    private companion object {
        val OPTIONS =
            listOf(
                PermissionModeOption.newBuilder().setMode(PermissionMode.PERMISSION_MODE_STANDARD).setLabel("标准").setDetail("要确认的弹放行卡").build(),
                PermissionModeOption.newBuilder().setMode(PermissionMode.PERMISSION_MODE_AUTO_APPROVE).setLabel("自动放行").setDetail("都不问").build(),
            )

        /** 名字最长的一档正是当前档 */
        val LONG_NAME = listOf(OPTIONS[1].toBuilder().setMode(PermissionMode.PERMISSION_MODE_STANDARD).build())

        val EFFORTS =
            listOf(
                EffortOption.newBuilder().setEffort(Effort.EFFORT_LOW).setLabel("低").build(),
                EffortOption.newBuilder().setEffort(Effort.EFFORT_HIGH).setLabel("高").build(),
                EffortOption.newBuilder().setEffort(Effort.EFFORT_MAX).setLabel("最大").build(),
            )
    }
}

/** 听写引擎的替身:数开听、停止、作废各几次,识别结果由测试经 [listener] 报 */
internal class FakeDictationEngine : DictationEngine {
    var starts = 0
    var stops = 0
    var cancels = 0
    var listener: DictationListener? = null

    override fun start(listener: DictationListener): Boolean {
        this.listener = listener
        starts += 1
        return true
    }

    override fun stop() {
        stops += 1
    }

    override fun cancel() {
        cancels += 1
    }

    override fun shutdown() {}
}
