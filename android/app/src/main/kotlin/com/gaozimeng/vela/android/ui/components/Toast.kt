package com.gaozimeng.vela.android.ui.components

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatialFast
import kotlinx.coroutines.delay

/**
 * 全局的 toast:顶部居中、滑进滑出、数秒自己收走。消息下面那枚「复制」按下后报一声「已复制」用它。
 * 状态在 [ToastHostState],谁拿得到谁就能发一条;显示交给挂在页面根布局上的 [ToastHost](对话页照这个做),
 * 页面里的组件经 [LocalToast] 拿状态,不必层层传回调。
 */

/** 一条挂着的 toast:[id] 用来分新旧的,[text] 是要说给人听的那句话 */
data class ToastData(val id: Long, val text: String)

/**
 * toast 的状态:一屏只挂一个 [ToastHost] 显示它;连发多条时新的顶掉旧的(位置不动、文案当场换、计时从头数)。
 * 纯状态、不带界面,测它不用摆界面。
 */
class ToastHostState {
    /** 现在挂着的这条;没收走时是 null */
    var current: ToastData? by mutableStateOf(null)
        private set

    private var seq = 0L

    /** 发一条 toast:顶掉正在挂的那条 */
    fun show(text: String) {
        current = ToastData(id = ++seq, text = text)
    }

    /** 收走 [id] 那条;它要是已经被更新的顶掉了就不动手(别把新的误收了) */
    fun dismiss(id: Long) {
        if (current?.id == id) current = null
    }
}

/** 任何屏幕都能从这里拿 [ToastHostState] 发一条;由显示的那一屏 provide(对话页在根布局 provide 并挂 [ToastHost]) */
val LocalToast = compositionLocalOf<ToastHostState?> { null }

/**
 * toast 怎么显示:顶部正中(让开状态栏),出现时从屏幕外滑进来,数秒后自己滑出去。
 * 底照「回到最新」那一粒的配方(实黑压一层白阶、一圈细边):身后的字滚过去,toast 上的字照样看得清。
 *
 * @param durationMs 挂多久自动收走;连发多条时从最新的那条重新数
 */
@Composable
fun ToastHost(
    state: ToastHostState,
    modifier: Modifier = Modifier,
    durationMs: Long = TOAST_MS,
) {
    val data = state.current
    // 计时跟着这条的 id 走:没换新(id 没变)不重数,换新了从头数
    LaunchedEffect(data?.id) {
        val id = data?.id ?: return@LaunchedEffect
        delay(durationMs)
        state.dismiss(id)
    }
    // 滑出去的那几百毫秒里 current 已经空了:留住最后一条的文案,收走的路上字不先消失
    var last by remember { mutableStateOf<ToastData?>(null) }
    if (data != null) last = data
    Box(modifier.fillMaxWidth()) {
        AnimatedVisibility(
            visible = data != null,
            enter = slideInVertically(velaSpatialFast(), initialOffsetY = { -it }) + fadeIn(velaEffects()),
            exit = slideOutVertically(velaSpatialFast(), targetOffsetY = { -it }) + fadeOut(velaEffects()),
            modifier = Modifier.align(Alignment.TopCenter),
        ) {
            ToastPill(text = last?.text.orEmpty())
        }
    }
}

/** toast 的那一粒:实底圆胶囊,一条短句(label 档) */
@Composable
private fun ToastPill(text: String) {
    val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
    Row(
        Modifier
            .statusBarsPadding()
            .padding(top = DesignTokens.Spacing.sm.dp)
            .testTag("toast")
            .clip(shape)
            .background(VelaColors.backdrop)
            .background(VelaColors.fillActive)
            .border(Hairline, VelaColors.glassEdge, shape)
            .padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.sm.dp),
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(text = text, style = VelaType.label, color = VelaColors.primary)
    }
}

/** toast 挂多久自己收走(「数秒」) */
private const val TOAST_MS = 3_000L
