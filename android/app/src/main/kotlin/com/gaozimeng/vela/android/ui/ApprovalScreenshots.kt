package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.ApprovalEnding
import com.gaozimeng.vela.android.approvals.ApprovalHold
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.RemoteSession
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.ApprovalResolved
import com.gaozimeng.vela.android.ui.nav.ApprovalDock
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow

/**
 * 放行卡与它的几叠,给截图回归用(Roborazzi 的预览扫描把它们变成测试)。
 * 时刻全部定死:卡的剩余时间从 [NOW] 起算,校正后正好是「剩 30 分」。
 */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760

/** Mac 的时刻零点与预览的「现在」:本机快 125 秒,校正后 Mac 正好在零点 */
private const val MAC_NOW = 1_734_400_000_000L
private val NOW = MAC_NOW + 125_000L
private const val OFFSET_MS = 125_000L

private val linkVersion = VersionInfo("0.9.0", "42", "vela.remote.v1", 1)

/** 一张在等的卡;时限 = 挂出后 30 分钟,预览的「现在」校正后正好剩 30 分 */
private fun card(
    id: String,
    question: String,
    command: String = "",
    alwaysScope: String? = null,
    task: String = "任务-$id",
    conversationScope: String? = "「本次一直同意」会记到这场对话结束:普通命令",
    onceNotOffered: Boolean = false,
    onceAlsoRemembers: Boolean = false,
): ApprovalRequest {
    val builder =
        ApprovalRequest
            .newBuilder()
            .setRequestId(id)
            .setTaskId("task-$id")
            .setTaskInstruction(task)
            .setQuestion(question)
            .setCreatedAtMs(MAC_NOW)
            .setDeadlineMs(MAC_NOW + 30 * 60_000L)
    if (command.isNotEmpty()) builder.setCommand(command)
    alwaysScope?.let { builder.setAlwaysScope(it) }
    conversationScope?.let { builder.setConversationScope(it) }
    builder.setOnceNotOffered(onceNotOffered)
    builder.setOnceAlsoRemembers(onceAlsoRemembers)
    return builder.build()
}

private fun ending(id: String, text: String): ApprovalEnding =
    ApprovalEnding(
        resolved = ApprovalResolved.newBuilder().setRequestId(id).setTaskId("task-$id").setText(text).build(),
        shownAtMs = NOW,
    )

/** 什么都不连的连接:预览里状态保持种子那份,流也不会开 */
private class PreviewIdleLink : RemoteLink {
    override val state = MutableStateFlow<LinkState>(LinkState.Unpaired)
    override val session = MutableStateFlow<RemoteSession?>(null)

    override fun start(pairing: Pairing) {}

    override fun stop() {}
}

/** 种一份空列表的对话模型(流不开,状态不被覆盖) */
private fun previewChat(): ChatModel {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    return ChatModel(scope, ConversationStream(scope, PreviewIdleLink(), initialState = ConversationState()))
}

private fun approvalState(
    pending: List<ApprovalRequest> = emptyList(),
    endings: List<ApprovalEnding> = emptyList(),
): ApprovalState {
    val state = ApprovalState(pending = pending, endings = endings, serverOffsetMs = OFFSET_MS)
    // 直接种:预览不连 Mac,不走流的归约
    return state
}

/** 对话页 · 放行卡:问的话、范围说明、命令块、剩余时间与底下几粒按钮(范围句照 Mac 实际发的写法) */
@Preview(name = "Approval · Pending with command", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalPendingCommandPreview() {
    VelaTheme {
        ChatScreen(
            chat = previewChat(),
            linkState = LinkState.Connected("100.119.43.15:7791", linkVersion, MAC_NOW, MAC_NOW),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = NOW,
            approvals = approvalState(
                pending =
                listOf(
                    card(
                        "req-1",
                        question = "要在仓库根目录跑 scripts/build-app.sh 重新构建并重启 Vela,可以吗?",
                        command = "scripts/build-app.sh --sign VelaDev",
                        alwaysScope = "「始终允许」会记住:命令头「scripts/build-app.sh」",
                    ),
                ),
            ),
        )
    }
}

/** 对话页 · 放行卡:没有命令,也没有两种范围(旧版 Mac),只有拒绝与放行 */
@Preview(name = "Approval · Pending minimal", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalPendingMinimalPreview() {
    VelaTheme {
        ChatScreen(
            chat = previewChat(),
            linkState = LinkState.Connected("100.119.43.15:7791", linkVersion, MAC_NOW, MAC_NOW),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = NOW,
            approvals = approvalState(
                pending = listOf(card("req-2", question = "要读一下当前的开发分支,可以吗?", conversationScope = null)),
            ),
        )
    }
}

/** 对话页 · 一叠两张卡,最旧的在上面;其中一张正被点亮(点开通知直达) */
@Preview(name = "Approval · Stack with highlight", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalStackPreview() {
    VelaTheme {
        ChatScreen(
            chat = previewChat(),
            linkState = LinkState.Connected("100.119.43.15:7791", linkVersion, MAC_NOW, MAC_NOW),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = NOW,
            approvals = approvalState(
                pending =
                listOf(
                    card("req-3", question = "要删掉 .worktree 里的旧分支,可以吗?", alwaysScope = "「始终允许」会记住:命令头「git branch」"),
                    card("req-4", question = "要往缓存目录写临时文件,可以吗?"),
                ),
            ),
            highlightId = "req-4",
        )
    }
}

/** 对话页 · 卡刚结束:换上结局那句话,停四秒才撤 */
@Preview(name = "Approval · Ending", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalEndingPreview() {
    VelaTheme {
        ChatScreen(
            chat = previewChat(),
            linkState = LinkState.Connected("100.119.43.15:7791", linkVersion, MAC_NOW, MAC_NOW),
            macName = "测试的 Mac",
            onOpenStatus = {},
            topBarActions = previewMenu,
            now = NOW,
            approvals = approvalState(endings = listOf(ending("req-5", "超时按拒绝"))),
        )
    }
}

/** 一条十几行的命令:块里只露六行、自己滚,按钮还在卡内 */
internal val longCommand =
    listOf(
        "set -euo pipefail",
        "cd ~/Downloads",
        "mkdir -p 归档/2024-12",
        "for f in *.pdf; do",
        "  y=\$(stat -f %Sm -t %Y-%m \"\$f\")",
        "  mkdir -p \"归档/\$y\"",
        "  mv -n \"\$f\" \"归档/\$y/\"",
        "done",
        "find . -name '*.dmg' -mtime +30 -print",
        "find . -name '*.dmg' -mtime +30 -delete",
        "du -sh 归档",
        "ls -la 归档",
    ).joinToString("\n")

/** 放行卡 · 长命令封顶、四种回答都给得出:两句范围说明在上,按钮两行 */
@Preview(name = "Approval · Long command, four choices", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalFourChoicesPreview() {
    VelaTheme {
        ApprovalCard(
            card =
            card(
                "req-6",
                question = "要整理下载目录:按月归档 PDF、删掉一个月前的安装包,可以吗?",
                command = longCommand,
                alwaysScope = "「始终允许」会记住:命令头「set」",
            ),
            serverOffsetMs = OFFSET_MS,
            answering = false,
            highlighted = false,
            onAnswer = { _, _ -> },
            nowMs = NOW,
            modifier = Modifier.padding(DesignTokens.Spacing.lg.dp),
        )
    }
}

/** 放行卡 · 只问一次的那种(能不能用前台):没有「放行」 */
@Preview(name = "Approval · Once not offered", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalOnceNotOfferedPreview() {
    VelaTheme {
        ApprovalCard(
            card =
            card(
                "req-8",
                question = "要用前台操作「访达」吗?会占用你的键盘鼠标,同意后这场对话里不再问",
                alwaysScope = "「始终允许」会记住:任何应用的前台操作",
                conversationScope = "「本次一直同意」会记到这场对话结束:任何应用的前台操作",
                onceNotOffered = true,
            ),
            serverOffsetMs = OFFSET_MS,
            answering = false,
            highlighted = false,
            onAnswer = { _, _ -> },
            nowMs = NOW,
            modifier = Modifier.padding(DesignTokens.Spacing.lg.dp),
        )
    }
}

/** 放行卡 · 含前台的合卡,范围句最长的那种:没有「始终允许」,「放行」还会把前台记到这场对话 */
@Preview(name = "Approval · Combined with foreground", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalCombinedPreview() {
    VelaTheme {
        ApprovalCard(
            card =
            card(
                "req-9",
                question = "这个脚本要用前台,会占用你的键盘鼠标,同意后这场对话里不再问;要执行命令吗?",
                command = "sudo osascript -e 'tell application \"访达\" to activate'",
                conversationScope =
                "「本次一直同意」会记到这场对话结束:提权或改系统的命令、看不清做什么的命令、能操作别的应用的脚本、任何应用的前台操作。点「放行」:前台整场都同意,其余只这一次",
                onceAlsoRemembers = true,
            ),
            serverOffsetMs = OFFSET_MS,
            answering = false,
            highlighted = false,
            onAnswer = { _, _ -> },
            nowMs = NOW,
            modifier = Modifier.padding(DesignTokens.Spacing.lg.dp),
        )
    }
}

/** 「连接设备」页 · 来了放行:同一叠从屏幕底升起,上面还露得出原来那一页 */
@Preview(name = "Approval · Dock on status page", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalDockPreview() {
    VelaTheme {
        Box {
            StatusScreen(
                state = LinkState.Connected("100.119.43.15:7791", linkVersion, MAC_NOW, MAC_NOW),
                macName = "测试的 Mac",
                onScanAgain = {},
                onRetry = {},
                onUnpair = {},
                now = NOW,
                onBack = {},
            )
            ApprovalDock(
                state =
                approvalState(
                    pending = listOf(card("req-7", question = "要整理下载目录,可以吗?", command = longCommand, alwaysScope = "「始终允许」会记住:命令头「set」")),
                ),
                visible = true,
                answeringIds = emptySet(),
                notice = null,
                onAnswer = { _, _ -> },
                onDismissNotice = {},
                now = NOW,
            )
        }
    }
}

@Preview(name = "Approval · Allowed, undoable", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalHeldPreview() {
    val held =
        listOf(
            ApprovalHold(card("h1", "要跑一条命令,可以吗?", "git push origin develop"), ApprovalDecision.APPROVAL_DECISION_ALLOW, sending = false),
            ApprovalHold(card("h2", "要改一个文件,可以吗?"), ApprovalDecision.APPROVAL_DECISION_ALWAYS, sending = true),
            ApprovalHold(card("h3", "要删掉旧分支,可以吗?"), ApprovalDecision.APPROVAL_DECISION_ALLOW_CONVERSATION, sending = false),
        )
    VelaTheme {
        Box(Modifier.padding(DesignTokens.Spacing.lg.dp)) {
            ApprovalStack(
                state = ApprovalState(held = held, serverOffsetMs = OFFSET_MS),
                answeringIds = emptySet(),
                onAnswer = { _, _ -> },
                onDismissNotice = {},
                now = NOW,
            )
        }
    }
}
