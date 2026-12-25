package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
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
import com.gaozimeng.vela.android.voice.TalkFinger
import com.gaozimeng.vela.android.voice.TalkSession

/**
 * 输入条(Composer.kt)的四个样子给截图回归用:收起、展开、带草稿与在跑、在听;
 * 外加从胶囊往上弹出的换挡小卡。Roborazzi 的预览扫描把它们变成测试,基线在 src/test/resources/roborazzi。
 * 会变的都在这里定死。
 */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760
private const val PICKER_BACKDROP_REPEAT = 200
private const val NARROW_WIDTH_DP = 320
private const val LARGE_TEXT = 1.3f
private const val TALK_LEVEL = 0.7f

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
private fun ComposerAtBottom(
    listening: Float? = null,
    behind: String = "",
    content: @Composable (dictation: DictationController) -> Unit,
) {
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
            if (behind.isNotEmpty()) Text(text = behind, style = VelaType.body, color = VelaColors.primary, modifier = Modifier.fillMaxSize())
            content(dictation)
        }
    }
}

/** 收起:一粒药丸,没有焦点 */
@Preview(name = "Composer · Collapsed", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerCollapsedPreview() {
    ComposerAtBottom { dictation ->
        PreviewBar(dictation)
    }
}

/** 展开:输入框拿到焦点,两层 */
@Preview(name = "Composer · Expanded", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerExpandedPreview() {
    ComposerAtBottom { dictation ->
        PreviewBar(dictation, mode = PermissionMode.PERMISSION_MODE_AUTO_APPROVE, autofocus = true)
    }
}

/** 带草稿、有一轮在跑:停止、麦克风、发送三粒 */
@Preview(name = "Composer · Draft and running", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerDraftPreview() {
    ComposerAtBottom { dictation ->
        PreviewBar(dictation, running = true, initialText = "把周报写了吧")
    }
}

/** 在听:麦克风那一粒换成录音色,声纹条抬到七成 */
@Preview(name = "Composer · Listening", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerListeningPreview() {
    ComposerAtBottom(listening = 0.7f) { dictation ->
        PreviewBar(dictation)
    }
}

/** 按住说话:输入条长成听写面板 */
@Preview(name = "Composer · Holding to talk", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerHoldingPreview() {
    TalkPreview {}
}

/** 窄屏、大字时按住说话:提示整句仍排得下、不截断(再窄才分行) */
@Preview(name = "Composer · Holding narrow with large text", showBackground = true, backgroundColor = 0xFF000000, widthDp = NARROW_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = LARGE_TEXT)
@Composable
internal fun ComposerHoldingNarrowPreview() {
    TalkPreview {}
}

/** 上滑过了线:松开就取消 */
@Preview(name = "Composer · Release to cancel", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerCancellingPreview() {
    TalkPreview { it.move(cancel = true, lock = false) }
}

/** 左滑锁住:手拿开了,面板给「取消」与「发出」 */
@Preview(name = "Composer · Locked talk", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerLockedPreview() {
    TalkPreview { it.move(cancel = false, lock = true) }
}

@Composable
private fun TalkPreview(move: (TalkSession) -> Unit) {
    ComposerAtBottom {
        val engine = remember { PreviewDictationEngine() }
        val dictation = remember { DictationController(engine) }
        val scope = rememberCoroutineScope()
        val talk =
            remember {
                TalkSession(dictation, scope).also {
                    it.press(granted = true, tapAllowed = true, TalkFinger())
                    it.elapse()
                    move(it)
                    engine.listener?.onLevel(TALK_LEVEL)
                }
            }
        PreviewBar(dictation, talk = talk, initialText = "周报里把手机端的进展也写上")
    }
}

/** 换挡的小卡:从左边的胶囊往上弹出,当前自动放行、高。身后垫满字:小卡的底要挡得住它们 */
@Preview(name = "Composer · Permission and effort", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ComposerPickerPreview() {
    ComposerAtBottom(behind = "身后的消息 ".repeat(PICKER_BACKDROP_REPEAT)) { dictation ->
        PreviewBar(dictation, mode = PermissionMode.PERMISSION_MODE_AUTO_APPROVE, pickerOpen = true)
    }
}

/** 窄屏、系统字体 1.3 倍、有一轮在跑:占位字与右边两粒都在,让出宽度的是胶囊 */
@Preview(name = "Composer · Narrow with large text", showBackground = true, backgroundColor = 0xFF000000, widthDp = NARROW_WIDTH_DP, heightDp = PHONE_HEIGHT_DP, fontScale = LARGE_TEXT)
@Composable
internal fun ComposerNarrowPreview() {
    ComposerAtBottom { dictation ->
        PreviewBar(dictation, running = true, mode = PermissionMode.PERMISSION_MODE_AUTO_APPROVE, pickerOpen = true)
    }
}

/** 预览里的输入条:只写与默认不同的几样 */
@Composable
private fun PreviewBar(
    dictation: DictationController,
    running: Boolean = false,
    mode: PermissionMode = PermissionMode.PERMISSION_MODE_STANDARD,
    pickerOpen: Boolean = false,
    autofocus: Boolean = false,
    initialText: String = "",
    talk: TalkSession = rememberTalkSession(dictation),
) {
    ComposerBar(
        running = running,
        mode = mode,
        permissionOptions = modes,
        effort = Effort.EFFORT_HIGH,
        efforts = efforts,
        commands = null,
        dictation = dictation,
        talk = talk,
        onDictationFailed = {},
        onSend = {},
        onStop = {},
        pickerOpen = pickerOpen,
        onPickerOpenChange = {},
        onPickPermission = {},
        onPickEffort = {},
        initialText = initialText,
        autofocus = autofocus,
    )
}
