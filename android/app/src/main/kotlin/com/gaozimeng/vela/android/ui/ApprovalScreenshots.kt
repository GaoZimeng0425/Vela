package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import com.gaozimeng.vela.android.approvals.ApprovalEnding
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.RemoteSession
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.ApprovalResolved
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

/** 对话页 · 放行卡:问的话、命令块、范围说明、三个按钮、剩余时间 */
@Preview(name = "Approval · Pending with command", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalPendingCommandPreview() {
    VelaTheme {
        ChatScreen(
            chat = previewChat(),
            linkState = LinkState.Connected("100.119.43.15:7791", linkVersion, MAC_NOW, MAC_NOW),
            macName = "测试的 Mac",
            onOpenStatus = {},
            now = NOW,
            approvals = approvalState(
                pending =
                listOf(
                    card(
                        "req-1",
                        question = "要在仓库根目录跑 scripts/build-app.sh 重新构建并重启 Vela,可以吗?",
                        command = "scripts/build-app.sh --sign VelaDev",
                        alwaysScope = "以后在这个仓库跑构建脚本都放行",
                    ),
                ),
            ),
        )
    }
}

/** 对话页 · 放行卡:没有命令、没有范围,只有两个按钮 */
@Preview(name = "Approval · Pending minimal", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ApprovalPendingMinimalPreview() {
    VelaTheme {
        ChatScreen(
            chat = previewChat(),
            linkState = LinkState.Connected("100.119.43.15:7791", linkVersion, MAC_NOW, MAC_NOW),
            macName = "测试的 Mac",
            onOpenStatus = {},
            now = NOW,
            approvals = approvalState(
                pending = listOf(card("req-2", question = "要读一下当前的开发分支,可以吗?")),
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
            now = NOW,
            approvals = approvalState(
                pending =
                listOf(
                    card("req-3", question = "要删掉 .worktree 里的旧分支,可以吗?", alwaysScope = "以后删已合并的分支都放行"),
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
            now = NOW,
            approvals = approvalState(endings = listOf(ending("req-5", "超时按拒绝"))),
        )
    }
}
