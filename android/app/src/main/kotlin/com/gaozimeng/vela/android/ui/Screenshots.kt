package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.R
import com.gaozimeng.vela.android.ScanNotice
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.chat.SendState
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.RemoteSession
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.proto.AssistantReply
import com.gaozimeng.vela.android.proto.Draft
import com.gaozimeng.vela.android.proto.EventLabel
import com.gaozimeng.vela.android.proto.Generation
import com.gaozimeng.vela.android.proto.Notice
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowGrouping
import com.gaozimeng.vela.android.proto.RowPlacement
import com.gaozimeng.vela.android.proto.Source
import com.gaozimeng.vela.android.proto.TaskRef
import com.gaozimeng.vela.android.proto.ToolCall
import com.gaozimeng.vela.android.proto.ToolCategory
import com.gaozimeng.vela.android.proto.ToolGroup
import com.gaozimeng.vela.android.proto.TurnHeader
import com.gaozimeng.vela.android.proto.UserInput
import com.gaozimeng.vela.android.ui.menu.ChatMenuButton
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow

/**
 * 各个页面的几种状态,给截图回归用:Roborazzi 的预览扫描把它们变成测试,基线在 src/test/resources/roborazzi。
 * 时间之类会变的东西都在这里定死。界面有意改了才重录(做法见 android/README.md)。
 * 尺寸取一台常见的手机:360 × 760dp
 */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760

private val version = VersionInfo("0.9.0", "42", "vela.remote.v1", 1)
private const val SINCE = 1_734_400_000_000L

@Preview(name = "Start", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StartPreview() {
    VelaTheme { StartScreen(onScan = {}) }
}

@Preview(name = "Status · Connecting", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusConnectingPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Connecting("192.168.1.5:7791", 2, 3),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
            now = SINCE,
        )
    }
}

@Preview(name = "Status · Connected", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusConnectedPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
            now = SINCE + 125_000L,
        )
    }
}

@Preview(name = "Status · Unreachable", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusUnreachablePreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Unreachable(tried = 2, lastOnlineAt = SINCE),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
            now = SINCE + 180_000L,
        )
    }
}

@Preview(name = "Status · Token rejected", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusTokenRejectedPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.TokenRejected("100.119.43.15:7791"),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
        )
    }
}

@Preview(name = "Status · Refused", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusRefusedPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Refused("192.168.1.5:7791", "只接受来自 Tailscale 网络的连接"),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
        )
    }
}

/** 用户点了「断开」:只有一粒「连上」 */
@Preview(name = "Status · Paused", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusPausedPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Disconnected,
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
            onBack = {},
        )
    }
}

/** 「诊断」展开着:页面能滚,这里取高一点好把它整张画出来 */
@Preview(name = "Status · Diagnostics", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = 960)
@Composable
internal fun StatusDiagnosticsPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
            onBack = {},
            diagnosticsOpen = true,
        )
    }
}

/** 「连接设备」页作为次级页(从对话页顶栏进来):左上角有返回 */
@Preview(name = "Status · Secondary with back", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusSecondaryPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
            now = SINCE + 125_000L,
            onBack = {},
        )
    }
}

@Preview(name = "Scan · No camera permission", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ScanNoCameraPreview() {
    VelaTheme {
        ScanPairLayout(camera = false, notice = null, onBack = {}, onPairCode = {}, onRetry = {}, onOpenSettings = {})
    }
}

@Preview(name = "Scan · Camera off, settings only", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ScanSettingsOnlyPreview() {
    VelaTheme {
        ScanPairLayout(camera = false, notice = null, onBack = {}, onPairCode = {}, onRetry = null, onOpenSettings = {})
    }
}

@Preview(name = "Scan · Not a pair code", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ScanNotPairCodePreview() {
    VelaTheme {
        ScanPairLayout(
            camera = false,
            notice = ScanNotice.NotPairCode,
            onBack = {},
            onPairCode = {},
            onRetry = null,
            onOpenSettings = null,
        )
    }
}

// ── 对话页 ──

/** 什么都不连的连接:预览里状态保持种子那份,流也不会开 */
private class IdleLink : RemoteLink {
    override val state = MutableStateFlow<LinkState>(LinkState.Unpaired)
    override val session = MutableStateFlow<RemoteSession?>(null)

    override fun start(pairing: Pairing) {}

    override fun stop() {}
}

/** 种一份列表状态的对话模型(流不开,状态不被覆盖) */
private fun seededChat(chat: ConversationState): ChatModel {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    return ChatModel(scope, ConversationStream(scope, IdleLink(), initialState = chat))
}

private val previewGeneration = Generation.newBuilder().setConversationId("c1").setBootId("boot-1").build()

private fun userRow(id: Long, text: String, turnId: Long, header: TurnHeader? = null): Row {
    val grouping = RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_SHOWN).setTurnId(turnId)
    header?.let { grouping.setTurn(it) }
    return Row.newBuilder().setId(id).setUser(UserInput.newBuilder().setText(text)).setGrouping(grouping).build()
}

private fun toolRow(
    id: Long,
    turnId: Long,
    name: String,
    summary: String,
    status: com.gaozimeng.vela.android.proto.ToolStatus,
    result: String = "",
    group: ToolGroup? = null,
    action: String = "",
): Row {
    val grouping = RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_PROCESS).setTurnId(turnId)
    group?.let { grouping.setToolGroup(it) }
    val tool =
        ToolCall
            .newBuilder()
            .setCallId("call-$id")
            .setName(name)
            .setSummary(summary)
            .setAction(action)
            .setStatus(status)
    if (result.isNotEmpty()) tool.setResult(result)
    return Row.newBuilder().setId(id).setTool(tool).setGrouping(grouping).build()
}

private fun replyRow(id: Long, turnId: Long, markdown: String): Row =
    Row
        .newBuilder()
        .setId(id)
        .setAssistant(AssistantReply.newBuilder().setMarkdown(markdown))
        .setGrouping(RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_SHOWN).setTurnId(turnId))
        .build()

private fun noticeRow(id: Long, text: String): Row =
    Row
        .newBuilder()
        .setId(id)
        .setNotice(Notice.newBuilder().setText(text))
        .setGrouping(RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_LOOSE))
        .build()

private fun eventLabelRow(id: Long, sourceLabel: String, title: String): Row =
    Row
        .newBuilder()
        .setId(id)
        .setEventLabel(EventLabel.newBuilder().setTitle(title).setSource(Source.SOURCE_WEBHOOK).setSourceLabel(sourceLabel))
        .setGrouping(RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_SHOWN))
        .build()

private fun taskRow(id: Long, taskId: String): Row =
    Row
        .newBuilder()
        .setId(id)
        .setTask(TaskRef.newBuilder().setTaskId(taskId))
        .setGrouping(RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_SHOWN))
        .build()

private fun finishedHeader(label: String) =
    TurnHeader.newBuilder().setRunning(false).setHasFinalReply(true).setLabel(label).build()

/** 跑完的一场历史:两轮,第一轮的工具合成了组,都收着 */
private fun historyState(): ConversationState {
    // 工具组:合进同一组的每一行都带同一个 tool_group,group_id = 组首行(第 3 行)的行号
    val lookUp =
        ToolGroup.newBuilder().setGroupId(3).setSummary("已查阅 1 项,已调用工具 1 次").setIcon(ToolCategory.TOOL_CATEGORY_LOOK_UP).build()
    return ConversationState(
        generation = previewGeneration,
        rows =
        listOf(
            noticeRow(1, "以上内容已压缩成摘要"),
            userRow(2, "看看今天的安排", turnId = 2, header = finishedHeader("已工作 12 秒")),
            toolRow(3, turnId = 2, "search_history", "今天的任务", com.gaozimeng.vela.android.proto.ToolStatus.TOOL_STATUS_OK, result = "3 项", group = lookUp, action = "翻记录"),
            toolRow(4, turnId = 2, "mcp__calendar__events", "下午的会", com.gaozimeng.vela.android.proto.ToolStatus.TOOL_STATUS_FAILED, result = "没有读日历的权限", group = lookUp, action = "调用工具"),
            replyRow(5, turnId = 2, "今天有 3 件安排:\n\n1. 上午写周报\n2. 下午两点评审\n3. 傍晚同步\n\n> 细节都在看板上"),
            eventLabelRow(6, "定时", "每晚的盘点"),
            userRow(7, "都推到明天", turnId = 7, header = finishedHeader("已处理")),
            taskRow(8, "task-4f2a"),
            replyRow(9, turnId = 7, "已把三件都挪到明天早上,卡片在「排队」列里。"),
        ),
        more = true,
        permissionMode = com.gaozimeng.vela.android.proto.PermissionMode.PERMISSION_MODE_STANDARD,
    )
}

/** 对话页右上角的菜单,预览里只画、不接去处 */
internal val previewMenu: @Composable RowScope.() -> Unit = {
    ChatMenuButton(deviceDetail = "测试的 Mac", onOpenTasks = {}, onOpenConversations = {}, onOpenDevices = {}, onStartOver = {})
}

/** 对话页 · 空列表 */
@Preview(name = "Chat · Empty", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatEmptyPreview() {
    VelaTheme {
        ChatScreen(
            chat = seededChat(ConversationState(generation = previewGeneration)),
            linkState = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = SINCE + 125_000L,
        )
    }
}

/** 对话页 · 有历史:收着的轮组头与工具组 */
@Preview(name = "Chat · History collapsed", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatHistoryCollapsedPreview() {
    VelaTheme {
        ChatScreen(
            chat = seededChat(historyState()),
            linkState = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = SINCE + 125_000L,
        )
    }
}

/** 对话页 · 点开了一轮的过程:组头下面是逐行过程,工具组还收着(一条组头) */
@Preview(name = "Chat · Turn expanded", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatTurnExpandedPreview() {
    VelaTheme {
        val chat = seededChat(historyState())
        chat.toggle(2)
        ChatScreen(
            chat = chat,
            linkState = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = SINCE + 125_000L,
        )
    }
}

/** 对话页 · 工具组也点开了:组头下面见每一行 */
@Preview(name = "Chat · Tool group expanded", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatToolGroupExpandedPreview() {
    VelaTheme {
        val chat = seededChat(historyState())
        chat.toggle(2)
        chat.toggle(3)
        ChatScreen(
            chat = chat,
            linkState = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = SINCE + 125_000L,
        )
    }
}

/** 对话页 · 正在跑、带草稿:过程摊开,末尾有草稿与「进行中」 */
@Preview(name = "Chat · Running with draft", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatRunningDraftPreview() {
    // 还没闭合的工具组:组头是最近一步的说明
    val live =
        ToolGroup.newBuilder().setGroupId(21).setSummary("派活 起草这周的周报,数据用看板上的").setIcon(ToolCategory.TOOL_CATEGORY_TASK).setOpen(true).build()
    val rows =
        listOf(
            userRow(
                20,
                "把周报写了吧",
                turnId = 20,
                header = TurnHeader.newBuilder().setRunning(true).setHasFinalReply(false).build(),
            ),
            toolRow(21, turnId = 20, "search_history", "上周的周报", com.gaozimeng.vela.android.proto.ToolStatus.TOOL_STATUS_OK, group = live, action = "翻记录"),
            toolRow(22, turnId = 20, "dispatch_task", "起草这周的周报,数据用看板上的", com.gaozimeng.vela.android.proto.ToolStatus.TOOL_STATUS_RUNNING, group = live, action = "派活"),
        )
    val state =
        ConversationState(
            generation = previewGeneration,
            rows = rows,
            running = true,
            draft = Draft.newBuilder().setId(-1).setText("正在写:周报的骨架已经好了,这周完成的事有……").build(),
        )
    VelaTheme {
        ChatScreen(
            chat = seededChat(state),
            linkState = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = SINCE + 125_000L,
        )
    }
}

/** 对话页 · 连不上:顶栏如实显示,列表保持上次的内容 */
@Preview(name = "Chat · Disconnected", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatDisconnectedPreview() {
    VelaTheme {
        ChatScreen(
            chat = seededChat(historyState()),
            linkState = LinkState.Unreachable(tried = 2, lastOnlineAt = SINCE),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = SINCE + 180_000L,
        )
    }
}

/** 对话页 · 用户点了「断开」:输入条换成「已断开」与一粒「连上」,旧内容照常看 */
@Preview(name = "Chat · Paused", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatPausedPreview() {
    VelaTheme {
        ChatScreen(
            chat = seededChat(historyState()),
            linkState = LinkState.Disconnected,
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
        )
    }
}

/** 没送到的话的几种样子 */
@Preview(name = "Chat · Unsent", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatUnsentPreview() {
    VelaTheme {
        Column(Modifier.fillMaxSize().padding(DesignTokens.Spacing.lg.dp)) {
            listOf(
                PendingSend("1", "把评审挪到明天", state = SendState.Sending),
                PendingSend("2", "再提醒我带电脑"),
                PendingSend("3", "周报先发给我看", firstSentAt = SINCE),
                PendingSend("4", "晚上七点叫我", state = SendState.Stale),
                PendingSend("5", "把那封邮件发出去", firstSentAt = SINCE, state = SendState.Unsure),
                PendingSend("6", "看看今天的安排", state = SendState.Rejected, reason = "话与编号都不能为空"),
            ).forEach { PendingBubble(it, onResend = {}, onDiscard = {}) }
        }
    }
}

/**
 * 应用图标(自适应图标,`mipmap-anydpi-v26/ic_launcher.xml`)按启动器的裁法画:
 * 画布 216dp,外层可见圆取画布的 2/3(自适应图标规范:108dp 画布、可见 72dp、66dp 安全区;
 * 2 倍下即画布 216、可见 144),两层 Image 用 requiredSize 画满 216dp、居中,超出可见圆的被裁掉:父容器只有可见圆那么大,普通 size 会被父约束夹回去,画布就整个缩进了可见圆里。
 * 守构图与用色:帆约占可见圆直径的 64%(46/72,与 Mac 的 530/824 一致)、完整没被裁、渐变方向对。
 * Robolectric 画不出系统对 adaptive icon 的真实渲染(mask 由启动器套),真机桌面上的样子没验。
 */
@Preview(name = "Launcher icon", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun LauncherIconPreview() {
    VelaTheme {
        Box(Modifier.fillMaxSize().padding(DesignTokens.Spacing.xl.dp), contentAlignment = Alignment.Center) {
            // 画布与可见圆:216 = 108dp 画布的 2 倍;可见 144 = 216 × 2/3
            val iconCanvas = 216.dp
            val iconVisible = iconCanvas * 2 / 3
            Box(
                Modifier
                    .size(iconVisible)
                    .clip(CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                Image(
                    painter = painterResource(R.drawable.ic_launcher_background),
                    contentDescription = null,
                    modifier = Modifier.requiredSize(iconCanvas),
                )
                Image(
                    painter = painterResource(R.drawable.ic_launcher_foreground),
                    contentDescription = null,
                    modifier = Modifier.requiredSize(iconCanvas),
                )
            }
        }
    }
}
