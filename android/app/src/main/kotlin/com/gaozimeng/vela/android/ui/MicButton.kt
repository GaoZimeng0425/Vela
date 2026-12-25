package com.gaozimeng.vela.android.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.AwaitPointerEventScope
import androidx.compose.ui.input.pointer.PointerId
import androidx.compose.ui.input.pointer.changedToUpIgnoreConsumed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.PRESSED_ALPHA
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.iconSize
import com.gaozimeng.vela.android.ui.theme.motion
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationState
import com.gaozimeng.vela.android.voice.TalkPhase
import com.gaozimeng.vela.android.voice.TalkSession

/**
 * 麦克风那一粒:空闲时圆里一枚话筒,听的时候拉成长条、换成声纹条。两种用法:
 *
 * - **点一下**(按住不到 [HOLD_MS]):听写写进输入框,再点一下停,改了再发。读屏点两下走这条。
 * - **按住**:手指一落就开始听,松开发出;往上滑过 [SLIDE] 再松开是取消,往左滑过 [SLIDE] 锁住、手可以拿开。
 *
 * 手指落下起这根指头归它:移动全部吃掉,列表滚动与页面拖回去抢不走。手势被系统收走算打断,不发。
 * 听写刚停下的那一小会儿与松手后等最后一段时([enabled] 为假),点一下不算数;按满 [HOLD_MS] 照常开听,
 * 而且手指一落就已经在听。两种情形例外,都是为了不丢上一次的:「点一下停、整句还没到」时等按满了才另开;
 * 上一句松手后还在收尾时排着([TalkSession.queue]),它到齐就开,按满了还没到齐最多再等 [LAST_WORDS_GRACE_MS]——
 * 这时新一句开头最坏丢约 0.55 秒。短点一律不打断上一句。
 *
 * 首次用要 RECORD_AUDIO 权限:按住时只弹系统的权限框,给了也要重新按;点一下的给了就开始听。
 * 问过一次没给就不再弹,从 [onPermissionDenied] 出一句人话。
 */
@Composable
internal fun DictationCircle(
    dictation: DictationController,
    talk: TalkSession,
    filled: Boolean,
    /** 此刻点一下算不算数(听写刚停下的那一小会儿不算) */
    enabled: Boolean,
    /** 按下开听了 */
    onListen: () -> Unit,
    onToggle: () -> Unit,
    onPermissionDenied: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    var asked by remember { mutableStateOf(false) }
    var startOnGrant by remember { mutableStateOf(false) }
    val permissionLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            asked = true
            if (!granted) {
                onPermissionDenied()
            } else if (startOnGrant) {
                onToggle()
            }
        }
    val state by dictation.state.collectAsStateWithLifecycle()
    val listening = state is DictationState.Listening

    fun granted() = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun ask(thenStart: Boolean) {
        startOnGrant = thenStart
        if (!asked) permissionLauncher.launch(Manifest.permission.RECORD_AUDIO) else onPermissionDenied()
    }

    // 点一下:锁着的时候点麦克风是「停止听写」,停下、字留着
    val tap by rememberUpdatedState {
        when {
            !enabled || talk.phase.value == TalkPhase.Finishing -> Unit
            talk.phase.value == TalkPhase.Locked -> talk.interrupt()
            granted() -> onToggle()
            else -> ask(thenStart = true)
        }
    }
    val listen by rememberUpdatedState { talk.press().also { if (it) onListen() } }
    val press by rememberUpdatedState {
        when {
            !granted() -> MicPress.NeedsPermission
            talk.phase.value == TalkPhase.Finishing -> {
                talk.queue(onStarted = onListen)
                MicPress.Queued
            }
            !enabled && dictation.awaitingResult -> MicPress.Waiting
            !listen() -> MicPress.Tap
            !enabled -> MicPress.HoldOnly
            else -> MicPress.Talking
        }
    }
    val askWhileHolding by rememberUpdatedState { ask(thenStart = false) }

    var pressed by remember { mutableStateOf(false) }
    val alpha by animateFloatAsState(if (pressed) PRESSED_ALPHA else 1f, motion(DesignTokens.Motion.microInteraction), label = "micAlpha")
    var coordinates by remember { mutableStateOf<LayoutCoordinates?>(null) }

    Box(
        modifier
            .sizeIn(minWidth = TouchTarget, minHeight = TouchTarget)
            .graphicsLayer { this.alpha = alpha }
            // 左滑锁定从屏幕右沿附近起手,别让系统的返回手势接走
            .systemGestureExclusion()
            .onPlaced { coordinates = it }
            .semantics(mergeDescendants = true) {
                role = Role.Button
                contentDescription = if (listening) "停止听写" else MIC_DESCRIPTION
                onClick {
                    tap()
                    true
                }
            }
            .pointerInput(talk) {
                awaitEachGesture {
                    val down = awaitFirstDown()
                    down.consume()
                    pressed = true
                    // 长条一拉开、面板一出来这个节点就挪了,位移要按窗口里的位置量
                    fun inWindow(local: Offset) = coordinates?.takeIf { it.isAttached }?.localToWindow(local) ?: local
                    val kind = press()
                    val actions = MicActions(talk, listen, askWhileHolding, tap)
                    var settled = false
                    try {
                        settled = track(down.id, inWindow(down.position), ::inWindow, kind, actions)
                    } finally {
                        pressed = false
                        if (!settled && kind != MicPress.Tap) talk.interrupt()
                    }
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        ComposerCircle(filled = filled, listening = listening) {
            if (listening) {
                VoiceBars(level = (state as DictationState.Listening).level, modifier = Modifier.testTagVoiceBars())
            } else {
                Icon(
                    imageVector = MaterialSymbols.Mic,
                    contentDescription = null,
                    tint = if (filled) VelaColors.backdrop else VelaColors.primary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
                )
            }
        }
    }
}

/** 手指落下那一刻定下这一下算什么 */
private enum class MicPress {
    NeedsPermission,

    /** 开了一次按住说话(松得早就还是点一下) */
    Talking,

    /** 开了一次,但这会儿点一下不算数:松得早就当没按过 */
    HoldOnly,

    /** 上一次的整句还没到,按满了才开 */
    Waiting,

    /** 上一句按住说的还在收尾,排在它后面 */
    Queued,

    /** 本来就在听:这一下是点一下停 */
    Tap,
}

private class MicActions(
    val talk: TalkSession,
    val listen: () -> Boolean,
    val askWhileHolding: () -> Unit,
    val tap: () -> Unit,
)

/** 跟着这根手指直到抬起。回假 = 手势被系统收走了 */
private suspend fun AwaitPointerEventScope.track(
    id: PointerId,
    origin: Offset,
    inWindow: (Offset) -> Offset,
    first: MicPress,
    actions: MicActions,
): Boolean {
    val talk = actions.talk
    val slide = SLIDE.toPx()
    var kind = first
    var held = false

    fun talking() = kind == MicPress.Talking || kind == MicPress.HoldOnly || kind == MicPress.Queued

    fun hold() {
        held = true
        if (kind == MicPress.Waiting && actions.listen()) kind = MicPress.Talking
        if (talking()) talk.held()
        if (kind == MicPress.NeedsPermission) actions.askWhileHolding()
        if (kind == MicPress.Queued) talk.cutIn()
    }

    var waited = 0L
    // 按满了、上一句还一个字都没有:再等这么一小会儿
    var graceOver = false
    var last = currentEvent.changes.firstOrNull { it.id == id }?.uptimeMillis ?: 0L
    while (true) {
        val grace = held && !graceOver && talk.isQueued
        val limit =
            when {
                !held -> (HOLD_MS - waited).coerceAtLeast(1)
                grace -> LAST_WORDS_GRACE_MS
                else -> null
            }
        val event = if (limit == null) awaitPointerEvent() else withTimeoutOrNull(limit) { awaitPointerEvent() }
        if (event == null) {
            if (!held) {
                hold()
            } else {
                graceOver = true
                talk.timeUp()
            }
            continue
        }
        val change = event.changes.firstOrNull { it.id == id } ?: return false
        waited += change.uptimeMillis - last
        last = change.uptimeMillis
        if (change.changedToUpIgnoreConsumed()) {
            // 系统收走手势时给的抬起是已经被吃掉的
            if (change.isConsumed) return false
            change.consume()
            // 主线程卡着时抬起可能比掐表先到:按时间戳已经按满的,照按住算
            if (!held && waited >= HOLD_MS) hold()
            when (kind) {
                MicPress.Talking -> talk.release()
                MicPress.HoldOnly, MicPress.Queued -> if (held) talk.release() else talk.drop()
                MicPress.Tap -> actions.tap()
                MicPress.NeedsPermission -> if (!held) actions.tap()
                MicPress.Waiting -> Unit
            }
            return true
        }
        change.consume()
        val moved = inWindow(change.position) - origin
        val lock = -moved.x > slide && -moved.x > -moved.y
        val cancel = !lock && -moved.y > slide
        // 没到时间就滑过了线,也算按住
        if (!held && (lock || cancel)) hold()
        if (held && talking()) talk.slide(cancel = cancel, lock = lock)
    }
}

private const val MIC_DESCRIPTION = "听写。点两下写进输入框,改了再发;按住说话,松开直接发出"

/** 按住不到这么久算点一下 */
private const val HOLD_MS = 400L

/** 按满了而上一句一个字都还没到:再给它这么久 */
private const val LAST_WORDS_GRACE_MS = 150L

/** 上滑取消、左滑锁定要滑过这么远 */
private val SLIDE = TouchTarget + DesignTokens.Spacing.xl.dp
