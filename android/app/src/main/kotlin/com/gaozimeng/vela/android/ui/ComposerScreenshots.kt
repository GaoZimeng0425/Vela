package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.tooling.preview.Preview
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationEngine
import com.gaozimeng.vela.android.voice.DictationListener

/**
 * 输入条(Composer.kt)的四个样子给截图回归用:收起、展开、带草稿与在跑、在听;
 * 外加「权限与强度」面板。Roborazzi 的预览扫描把它们变成测试,基线在 src/test/resources/roborazzi。
 * 会变的都在这里定死。
 */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760
private const val PICKER_BACKDROP_REPEAT = 200

private val modes =
    listOf(
        PermissionModeOption
            .newBuilder()
            .setMode(PermissionMode.PERMISSION_MODE_STANDARD)
            .setLabel("标准")
            .setDetail("要确认的动作弹审批卡,其余直接做")
            .build(),
        PermissionModeOption
            .newBuilder()
            .setMode(PermissionMode.PERMISSION_MODE_AUTO_APPROVE)
            .setLabel("自动放行")
            .setDetail("不用逐个确认,做完汇报")
            .build(),
        PermissionModeOption
            .newBuilder()
            .setMode(PermissionMode.PERMISSION_MODE_READ_ONLY)
            .setLabel("只读规划")
            .setDetail("只给办法,不动手")
            .build(),
    )

private val efforts =
    listOf(
        EffortOption.newBuilder().setEffort(Effort.EFFORT_LOW).setLabel("低").build(),
        EffortOption.newBuilder().setEffort(Effort.EFFORT_HIGH).setLabel("高").build(),
        EffortOption.newBuilder().setEffort(Effort.EFFORT_MAX).setLabel("最大").build(),
    )

/** 听写引擎的替身:开听就成,音量由预览给 */
private class PreviewDictationEngine : DictationEngine {
    var listener: DictationListener? = null

    override fun start(listener: DictationListener): Boolean {
        this.listener = listener
        return true
    }

    override fun stop() {}

    override fun cancel() {}

    override fun shutdown() {}
}

/** 输入条浮在页面底(与对话页同样的水平留白) */
@Composable
private fun ComposerAtBottom(listening: Float? = null, content: @Composable (dictation: DictationController) -> Unit) {
    VelaTheme {
        val dictation =
            remember(listening) {
                val engine = PreviewDictationEngine()
                DictationController(engine).also { controller ->
                    if (listening != null) {
                        controller.toggle("")
                        engine.listener?.onLevel(listening)
                    }
                }
            }
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop), contentAlignment = Alignment.BottomCenter) {
            content(dictation)
        }
    }
}

/** 收起:一粒药丸,没有焦点 */
@Preview(name = "Composer · Collapsed", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerCollapsedPreview() {
    ComposerAtBottom { dictation ->
        ComposerBar(
            running = false,
            mode = PermissionMode.PERMISSION_MODE_STANDARD,
            permissionOptions = modes,
            effort = Effort.EFFORT_HIGH,
            efforts = efforts,
            commands = null,
            dictation = dictation,
            onDictationFailed = {},
            onSend = {},
            onStop = {},
            onOpenPicker = {},
        )
    }
}

/** 展开:输入框拿到焦点,两层 */
@Preview(name = "Composer · Expanded", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerExpandedPreview() {
    ComposerAtBottom { dictation ->
        ComposerBar(
            running = false,
            mode = PermissionMode.PERMISSION_MODE_AUTO_APPROVE,
            permissionOptions = modes,
            effort = Effort.EFFORT_HIGH,
            efforts = efforts,
            commands = null,
            dictation = dictation,
            onDictationFailed = {},
            onSend = {},
            onStop = {},
            onOpenPicker = {},
            autofocus = true,
        )
    }
}

/** 带草稿、有一轮在跑:停止、麦克风、发送三粒 */
@Preview(name = "Composer · Draft and running", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerDraftPreview() {
    ComposerAtBottom { dictation ->
        ComposerBar(
            running = true,
            mode = PermissionMode.PERMISSION_MODE_STANDARD,
            permissionOptions = modes,
            effort = Effort.EFFORT_HIGH,
            efforts = efforts,
            commands = null,
            dictation = dictation,
            onDictationFailed = {},
            onSend = {},
            onStop = {},
            onOpenPicker = {},
            initialText = "把周报写了吧",
        )
    }
}

/** 在听:麦克风那一粒换成录音色,声纹条抬到七成 */
@Preview(name = "Composer · Listening", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerListeningPreview() {
    ComposerAtBottom(listening = 0.7f) { dictation ->
        ComposerBar(
            running = false,
            mode = PermissionMode.PERMISSION_MODE_STANDARD,
            permissionOptions = modes,
            effort = Effort.EFFORT_HIGH,
            efforts = efforts,
            commands = null,
            dictation = dictation,
            onDictationFailed = {},
            onSend = {},
            onStop = {},
            onOpenPicker = {},
        )
    }
}

/** 「权限与强度」面板:当前自动放行、高 */
@Preview(name = "Composer · Permission and effort", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerPickerPreview() {
    VelaTheme {
        // 身后垫满字:面板的底要挡得住它们
        Text(text = "身后的消息 ".repeat(PICKER_BACKDROP_REPEAT), style = VelaType.body, color = VelaColors.primary)
        ComposerPickerSheet(
            mode = PermissionMode.PERMISSION_MODE_AUTO_APPROVE,
            permissionOptions = modes,
            effort = Effort.EFFORT_HIGH,
            efforts = efforts,
            onPickPermission = {},
            onPickEffort = {},
            onClose = {},
        )
    }
}
