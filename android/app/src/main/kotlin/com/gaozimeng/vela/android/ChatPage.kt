package com.gaozimeng.vela.android

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.attach.AttachmentOffer
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.attach.GrpcAttachmentUploader
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.ATTACHMENT_REVISION
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.questions.QuestionActions
import com.gaozimeng.vela.android.questions.QuestionView
import com.gaozimeng.vela.android.tasks.TaskBoardModel
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.ui.ChatScreen
import com.gaozimeng.vela.android.ui.QuestionStack
import com.gaozimeng.vela.android.ui.chatStatusLabel
import com.gaozimeng.vela.android.ui.menu.ChatMenuButton
import com.gaozimeng.vela.android.ui.now.NowHost

/** 对话页连同它上面的「现在」条与面板。[onTop] 为假时它被别的页盖着 */
@Composable
internal fun ChatPage(
    pairing: Pairing,
    onTop: Boolean,
    model: AppViewModel,
    chat: ChatModel,
    tasks: TaskBoardModel,
    commands: CommandModel,
    approvals: ApprovalCenter,
    attachments: GrpcAttachmentUploader?,
    /** 现在能出的问卡(有放行在等时是 null,见 [questionToShow]) */
    question: QuestionView?,
    questionActions: QuestionActions,
) {
    val linkState by model.linkState.collectAsStateWithLifecycle()
    val nowOpen by model.nowOpen.collectAsStateWithLifecycle()
    // 界面看的那一份:点过放行的卡挪到 held,发出去之前能撤回
    val approvalState by approvals.visible.collectAsStateWithLifecycle()
    val answering by approvals.answering.collectAsStateWithLifecycle()
    val approvalNotice by approvals.notice.collectAsStateWithLifecycle()
    val highlight by model.highlight.collectAsStateWithLifecycle()
    // 点开「做完了」的推送通知回来:滚到那一轮(ADR-0061)
    val locate by model.locate.collectAsStateWithLifecycle()
    val health by chat.health.collectAsStateWithLifecycle()
    // 对话列表里的任务卡按任务号到这里取:与「现在」面板同一份数据
    val taskState by tasks.tasks.collectAsStateWithLifecycle()
    // 认得附件的 Mac 才给入口:旧的会只收下文字,不能靠试。没连着照上次记住的给,选好了连上就发
    val remembered = attachments?.macRevision?.collectAsStateWithLifecycle()?.value
    val revision = (linkState as? LinkState.Connected)?.version?.contractRevision ?: remembered
    val offer =
        when {
            revision == null -> AttachmentOffer.Hidden
            revision < ATTACHMENT_REVISION -> AttachmentOffer.OldMac
            else -> AttachmentOffer.Offered
        }
    val composerAttachments =
        remember(attachments, chat, offer) {
            attachments?.let { real ->
                ComposerAttachments(real, offer) { text, drafts -> chat.send(text, real.handOff(drafts.map { it.id })) }
            }
        }
    // 换了另一台 Mac 就是另一场对话:草稿与翻到的位置不带过去。同一台换了令牌的,archiveId 不变,都留着
    key(pairing.archiveId) {
        NowHost(
            tasks = tasks,
            open = nowOpen,
            onOpen = model::openBoard,
            onClose = model::closeBoard,
            onOpenTask = model::openTask,
            approvals = approvalState,
            answeringIds = answering,
            onAnswer = approvals::answer,
            offline = linkState !is LinkState.Connected,
            onTop = onTop,
        ) { nowBar, underPanel ->
            ChatScreen(
                chat = chat,
                linkState = linkState,
                macName = pairing.macName,
                onOpenStatus = model::openStatus,
                commands = commands,
                attachments = composerAttachments,
                approvals = approvalState,
                answeringIds = answering,
                // 被盖着时这句在底部那一叠里说
                approvalNotice = approvalNotice.takeIf { onTop && !underPanel },
                highlightId = highlight,
                locateRowId = locate,
                onAnswer = approvals::answer,
                onDismissApprovalNotice = approvals::dismissNotice,
                question = question?.let { asking -> { QuestionStack(asking, questionActions, highlightId = highlight) } },
                taskCard = { taskId ->
                    taskState.cards.firstOrNull { it.taskId == taskId }
                        ?: taskState.olderFinished.firstOrNull { it.taskId == taskId }
                },
                taskKinship = remember(taskState.cards, taskState.olderFinished) { TaskLineage(taskState) }::kinship,
                // 从对话页点进卡详情:返回键回到对话页(面板没开着,关掉详情就落回对话页)
                onOpenTask = model::openTask,
                covered = !onTop || underPanel,
                onConnect = model::connect,
                nowBar = nowBar,
                topBarActions = {
                    ChatMenuButton(
                        deviceDetail = "${pairing.macName ?: "Mac"} · ${chatStatusLabel(linkState, health).detail}",
                        onOpenTasks = model::openBoard,
                        onOpenConversations = model::openConversations,
                        onOpenDevices = model::openStatus,
                        onStartOver = commands::startOver,
                    )
                },
            )
        }
    }
}
