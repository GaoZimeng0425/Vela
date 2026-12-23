package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Application
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertContentDescriptionEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeUp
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
 * 点输入条之外的内容区就退出编辑、缩回药丸。有字才出发送键;「+」与权限档胶囊点开「权限与强度」面板。
 * 尺寸按 dp 断言,数取自在参照应用上量到的(同一台屏:360 × 760dp)。
 */
// 原生图形:默认的假 Path 会把「上圆下直」的裁剪区算成点不中,面板里的点击全落到身后的压暗层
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

    @Before
    fun setUp() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
        engine = FakeDictationEngine()
    }

    /**
     * 画输入条,接线与对话页一样:面板的状态放在页这一层、画在最上层,开面板时先退出编辑。
     * [tapAway] = true 时身后垫一块「内容区」,像对话页的消息列表那样点一下就退出编辑;[pageContent] 画进内容区里。
     */
    private fun setBar(
        autofocus: Boolean = false,
        tapAway: Boolean = false,
        running: Boolean = false,
        options: List<PermissionModeOption> = OPTIONS,
        pageHeight: Dp = 760.dp,
        fontScale: Float = 1f,
        pageContent: @Composable () -> Unit = {},
    ) {
        compose.setContent {
            val focusManager = LocalFocusManager.current
            var pickerOpen by remember { mutableStateOf(false) }
            BackHandler(enabled = pickerOpen) { pickerOpen = false }
            CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, fontScale)) {
                Box(
                    Modifier
                        .fillMaxWidth()
                        .height(pageHeight)
                        .background(Color.Black),
                    contentAlignment = Alignment.BottomCenter,
                ) {
                    if (tapAway) {
                        Box(
                            Modifier
                                .fillMaxSize()
                                .endEditingOnTap(focusManager)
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
                        efforts = EFFORTS,
                        commands = null,
                        dictation = remember { DictationController(engine) },
                        onDictationFailed = { failures += it },
                        onSend = { sent += it },
                        onStop = { stopped += 1 },
                        onOpenPicker = {
                            focusManager.clearFocus()
                            pickerOpen = true
                        },
                        autofocus = autofocus,
                    )
                    if (pickerOpen) {
                        ComposerPickerSheet(
                            mode = PermissionMode.PERMISSION_MODE_STANDARD,
                            permissionOptions = options,
                            effort = Effort.EFFORT_HIGH,
                            efforts = EFFORTS,
                            onPickPermission = { pickedModes += it },
                            onPickEffort = { pickedEfforts += it },
                            onClose = { pickerOpen = false },
                        )
                    }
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
        // 字从「+」右边开始,不压在它上面
        val surface = compose.onNodeWithTag("composer-surface").getBoundsInRoot()
        assertEquals(60.dp, compose.onNodeWithTag("composer-field").getBoundsInRoot().left - surface.left)
        compose.onNodeWithTag("composer-send").assertDoesNotExist()
        compose.onNodeWithTag("composer-chip").assertDoesNotExist()

        focusField()

        // 展开:上面多出一行输入框的地方,权限档胶囊出来了
        assertEquals(px(104.dp), heightPx("composer-surface"))
        compose.onNodeWithTag("composer-chip").assertIsDisplayed()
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
    fun theMicInTheCollapsedPillStartsDictation() {
        setBar()

        compose.onNodeWithTag("composer-mic").performClick()

        assertEquals(1, engine.starts)
    }

    @Test
    fun whatWentWrongWithDictationIsSaidAsItIs() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()

        compose.runOnIdle { engine.listener?.onError("没听清,再试一次") }

        assertEquals(listOf("没听清,再试一次"), failures)
    }

    @Test
    fun sendingWhileListeningDoesNotBringTheSentTextBack() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()
        compose.runOnIdle { engine.listener?.onPartial("把周报写了吧") }
        compose.onNodeWithTag("composer-send").performClick()

        // 识别服务收尾慢一拍,整句这时才到
        compose.runOnIdle { engine.listener?.onFinal("把周报写了吧") }

        assertEquals(listOf("把周报写了吧"), sent)
        compose.onNodeWithTag("composer-send").assertDoesNotExist()
        assertEquals(1, engine.cancels)
    }

    @Test
    fun dictatingFromThePillShowsAllThatWasHeard() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()

        // 没拿焦点(键盘不起来),但长开了:听到的字看得全
        assertEquals(px(104.dp), heightPx("composer-surface"))
        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        compose.runOnIdle { engine.listener?.onFinal("把周报写了吧") }
        assertEquals(px(56.dp), heightPx("composer-surface"))
    }

    @Test
    fun typingAfterDictationGoesOnFromItsEnd() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()
        compose.runOnIdle { engine.listener?.onFinal("把周报写了") }

        compose.onNodeWithTag("composer-field").performTextInput("吧")

        compose.onNodeWithTag("composer-field").assertTextContains("把周报写了吧")
    }

    @Test
    fun theSendKeyKeepsItsTouchTargetAtLargeFontSizes() {
        setBar(autofocus = true, running = true, options = listOf(OPTIONS[1].toBuilder().setMode(PermissionMode.PERMISSION_MODE_STANDARD).build()), fontScale = 1.6f)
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
    fun theMicSaysWhatTappingItDoesWhileListening() {
        setBar()
        compose.onNodeWithTag("composer-mic").assertContentDescriptionEquals("听写")

        compose.onNodeWithTag("composer-mic").performClick()

        compose.onNodeWithTag("composer-mic").assertContentDescriptionEquals("停止听写")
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
    fun theVoiceBarsAreNotCutOffWhileListening() {
        setBar()
        compose.onNodeWithTag("composer-mic").performClick()

        val bars = compose.onNodeWithTag("composer-voice-bars", useUnmergedTree = true)
        assertEquals(bars.getUnclippedBoundsInRoot(), bars.getBoundsInRoot())
    }

    @Test
    fun plusOpensThePickerAndPickingReports() {
        setBar(autofocus = true)

        compose.onNodeWithTag("composer-add").performClick()
        compose.onNodeWithTag("picker-title").assertIsDisplayed()
        // 开面板时退出编辑(照参照)
        compose.onNodeWithTag("composer-field").assertIsNotFocused()

        compose.onNodeWithTag("picker-option-PERMISSION_MODE_AUTO_APPROVE").performClick()
        assertEquals(listOf(PermissionMode.PERMISSION_MODE_AUTO_APPROVE), pickedModes)
        compose.onNodeWithTag("picker-option-EFFORT_MAX").performClick()
        assertEquals(listOf(Effort.EFFORT_MAX), pickedEfforts)

        compose.onNodeWithTag("picker-close").performClick()
        compose.onNodeWithTag("picker-title").assertDoesNotExist()
    }

    @Test
    fun theChipOpensThePickerToo() {
        setBar(autofocus = true)

        compose.onNodeWithTag("composer-chip").performClick()

        compose.onNodeWithTag("picker-title").assertIsDisplayed()
    }

    @Test
    fun tappingTheDimmedPageClosesThePicker() {
        setBar()

        compose.onNodeWithTag("composer-add").performClick()
        compose.onNodeWithTag("picker-title").assertIsDisplayed()
        compose.onNodeWithTag("picker-scrim").performTouchInput { click(Offset(4f, 4f)) }

        compose.onNodeWithTag("picker-title").assertDoesNotExist()
    }

    @Test
    fun theChipNamesTheCurrentPermissionMode() {
        setBar(autofocus = true)

        compose.onNodeWithTag("composer-chip").assertTextContains("标准")
    }

    @Test
    fun theChipStaysAwayUntilTheModesArrive() {
        setBar(autofocus = true, options = emptyList())

        compose.onNodeWithTag("composer-chip").assertDoesNotExist()
        compose.onNodeWithTag("composer-add").assertIsDisplayed()
    }

    private companion object {
        val OPTIONS =
            listOf(
                PermissionModeOption.newBuilder().setMode(PermissionMode.PERMISSION_MODE_STANDARD).setLabel("标准").setDetail("要确认的弹放行卡").build(),
                PermissionModeOption.newBuilder().setMode(PermissionMode.PERMISSION_MODE_AUTO_APPROVE).setLabel("自动放行").setDetail("都不问").build(),
            )

        val EFFORTS =
            listOf(
                EffortOption.newBuilder().setEffort(Effort.EFFORT_LOW).setLabel("低").build(),
                EffortOption.newBuilder().setEffort(Effort.EFFORT_HIGH).setLabel("高").build(),
                EffortOption.newBuilder().setEffort(Effort.EFFORT_MAX).setLabel("最大").build(),
            )
    }
}

/** 听写引擎的替身:只数开听过几次 */
private class FakeDictationEngine : DictationEngine {
    var starts = 0
    var cancels = 0
    var listener: DictationListener? = null

    override fun start(listener: DictationListener): Boolean {
        this.listener = listener
        starts += 1
        return true
    }

    override fun stop() {}

    override fun cancel() {
        cancels += 1
    }

    override fun shutdown() {}
}
