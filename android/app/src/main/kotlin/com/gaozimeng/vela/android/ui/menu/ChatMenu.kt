package com.gaozimeng.vela.android.ui.menu

import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.rememberTransition
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import com.gaozimeng.vela.android.ui.components.IconAction
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.rememberTwoStep
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaSpatial

/**
 * 对话页右上角的「⋯」与它往下拉出的菜单(docs/design/chat-window.md「手机上的对话页」的「右上角菜单」):
 * 任务拉出「现在」面板,会话、连接设备各进各的一页;重新开始对话就地点两下(第一下那一行换成「真的重新开始」)。
 * 每行一个名字、一句说明,不配图标;[deviceDetail] 是「连接设备」那行的说明:哪台 Mac、连没连着。
 * 点外面、返回键、选了一条都收;菜单从按钮那儿长出来、缩回去。
 */
@Composable
fun ChatMenuButton(
    deviceDetail: String,
    onOpenTasks: () -> Unit,
    onOpenConversations: () -> Unit,
    onOpenDevices: () -> Unit,
    onStartOver: () -> Unit,
    modifier: Modifier = Modifier,
    /** 预览用:一出来就开着 */
    initiallyOpen: Boolean = false,
) {
    val open = remember { MutableTransitionState(initiallyOpen) }
    Box(modifier) {
        IconAction(icon = MaterialSymbols.MoreHoriz, contentDescription = "打开菜单", onClick = { open.targetState = true })
        if (open.currentState || open.targetState) {
            val shown by rememberTransition(open, label = "chatMenu").animateFloat({ velaSpatial() }, label = "shown") { if (it) 1f else 0f }
            Popup(
                popupPositionProvider = BelowEnd,
                onDismissRequest = { open.targetState = false },
                properties = PopupProperties(focusable = true),
            ) {
                val close: (() -> Unit) -> () -> Unit = { then ->
                    {
                        open.targetState = false
                        then()
                    }
                }
                ChatMenuPanel(
                    deviceDetail = deviceDetail,
                    onOpenTasks = close(onOpenTasks),
                    onOpenConversations = close(onOpenConversations),
                    onOpenDevices = close(onOpenDevices),
                    onStartOver = close(onStartOver),
                    modifier =
                    Modifier.graphicsLayer {
                        val scale = MENU_START_SCALE + (1f - MENU_START_SCALE) * shown
                        scaleX = scale
                        scaleY = scale
                        alpha = shown.coerceIn(0f, 1f)
                        transformOrigin = TransformOrigin(1f, 0f)
                    },
                )
            }
        }
    }
}

/** 菜单那一块:不透的底(页面底色上叠一层白阶)——底下正滚着字 */
@Composable
internal fun ChatMenuPanel(
    deviceDetail: String,
    onOpenTasks: () -> Unit,
    onOpenConversations: () -> Unit,
    onOpenDevices: () -> Unit,
    onStartOver: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.xl.dp)
    val startOver = rememberTwoStep()
    val haptics = rememberHaptics()
    Column(
        modifier
            .width(IntrinsicSize.Max)
            .widthIn(min = MenuMinWidth, max = MenuMaxWidth)
            .clip(shape)
            .background(VelaColors.backdrop)
            .background(VelaColors.fillHover)
            .border(Hairline, VelaColors.glassEdge, shape)
            .verticalScroll(rememberScrollState())
            .padding(vertical = DesignTokens.Spacing.sm.dp),
    ) {
        MenuRow("任务", "在做的、等你点头的、做完的", onOpenTasks)
        MenuRow("会话", "切回以前的一段", onOpenConversations)
        MenuRow("连接设备", deviceDetail, onOpenDevices)
        Box(
            Modifier
                .padding(vertical = DesignTokens.Spacing.xs.dp)
                .fillMaxWidth()
                .height(Hairline)
                .background(VelaColors.glassEdge),
        )
        MenuRow(
            title = if (startOver.armed) "真的重新开始" else "重新开始对话…",
            detail = if (startOver.armed) "再点一下" else "现在这段收进「会话」",
            dangerous = startOver.armed,
            onClick = {
                if (startOver.press()) {
                    haptics.heavy()
                    onStartOver()
                } else {
                    haptics.tick()
                }
            },
        )
    }
}

@Composable
private fun MenuRow(
    title: String,
    detail: String,
    onClick: () -> Unit,
    dangerous: Boolean = false,
) {
    PressTarget(onClick = onClick, modifier = Modifier.fillMaxWidth()) {
        Column(
            Modifier
                .fillMaxWidth()
                .padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp),
        ) {
            Text(text = title, style = VelaType.body, color = if (dangerous) VelaColors.red else VelaColors.primary)
            Text(
                text = detail,
                style = VelaType.caption,
                color = VelaColors.textSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/** 菜单贴着按钮的右边往下开;右边不够就往里收,不出屏幕 */
private object BelowEnd : PopupPositionProvider {
    override fun calculatePosition(
        anchorBounds: IntRect,
        windowSize: IntSize,
        layoutDirection: LayoutDirection,
        popupContentSize: IntSize,
    ): IntOffset {
        val x = (anchorBounds.right - popupContentSize.width).coerceIn(0, (windowSize.width - popupContentSize.width).coerceAtLeast(0))
        val y = anchorBounds.bottom.coerceAtMost((windowSize.height - popupContentSize.height).coerceAtLeast(0))
        return IntOffset(x, y)
    }
}

/** 菜单从这么大长到原样 */
private const val MENU_START_SCALE = 0.85f

/** 菜单的宽:布局约束,不进令牌。最宽给说明那一行留够字,窄屏上左边也还露得出对话 */
private val MenuMinWidth = 220.dp
private val MenuMaxWidth = 300.dp
