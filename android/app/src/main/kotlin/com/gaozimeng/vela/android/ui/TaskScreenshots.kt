package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.RemoteSession
import com.gaozimeng.vela.android.net.TaskStream
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskFailure
import com.gaozimeng.vela.android.proto.TaskFailureReason
import com.gaozimeng.vela.android.proto.TaskHandling
import com.gaozimeng.vela.android.proto.TaskHandlingAction
import com.gaozimeng.vela.android.proto.TaskStep
import com.gaozimeng.vela.android.proto.TaskStepState
import com.gaozimeng.vela.android.proto.TokenUsage
import com.gaozimeng.vela.android.tasks.TaskBoardModel
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.tasks.TaskStepDetail
import com.gaozimeng.vela.android.ui.now.NowList
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow

/**
 * 「现在」面板与条、卡详情与步全文的几种状态,给截图回归用(Roborazzi 的预览扫描把它们变成测试,基线在
 * src/test/resources/roborazzi)。时间与用量都在这里定死。界面有意改了才重录(做法见 android/README.md)。
 * 尺寸取一台常见的手机:360 × 760dp
 */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760

/** 定死的「此刻」:2026-12-21 14:00 前后,截图不随真实时刻变 */
private const val NOW = 1_766_300_000_000L

/** 什么都不连的连接:预览里状态保持种子那份,流也不会开、不会发调用 */
private class IdleTasksLink : RemoteLink {
    override val state = MutableStateFlow(LinkState.Unpaired)
    override val session = MutableStateFlow<RemoteSession?>(null)

    override fun start(pairing: Pairing) {}

    override fun stop() {}
}

/** 种一份看板状态的模型(流不开,状态不被覆盖) */
internal fun seededTasks(state: TaskState): TaskBoardModel {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    return TaskBoardModel(scope, TaskStream(scope, IdleTasksLink(), initialState = state))
}

/** 一张卡:时间、用量、失败那句、经手记录都按需给 */
internal fun card(
    id: String,
    column: TaskColumn,
    label: String,
    instruction: String,
    kind: String,
    version: Long = 1,
    worker: String? = null,
    dispatchedAtMs: Long = 0,
    startedAtMs: Long = 0,
    endedAtMs: Long = 0,
    stepCount: Int = 0,
    conclusion: String? = null,
    failureText: String? = null,
    usageInput: Long? = null,
    usageOutput: Long? = null,
    handlings: List<TaskHandling> = emptyList(),
): TaskCard {
    val builder =
        TaskCard
            .newBuilder()
            .setTaskId(id)
            .setVersion(version)
            .setColumn(column)
            .setColumnLabel(label)
            .setInstruction(instruction)
            .setKind(kind)
            .setStepCount(stepCount)
    worker?.let { builder.setWorker(it) }
    if (dispatchedAtMs > 0) builder.setDispatchedAtMs(dispatchedAtMs)
    if (startedAtMs > 0) builder.setStartedAtMs(startedAtMs)
    if (endedAtMs > 0) builder.setEndedAtMs(endedAtMs)
    conclusion?.let { builder.setConclusion(it) }
    if (failureText != null) {
        builder.setFailure(
            TaskFailure
                .newBuilder()
                .setReason(TaskFailureReason.TASK_FAILURE_REASON_ERROR)
                .setText(failureText),
        )
    }
    if (usageInput != null && usageOutput != null) {
        builder.setUsage(
            TokenUsage
                .newBuilder()
                .setInput(usageInput)
                .setOutput(usageOutput)
                .setTotal(usageInput + usageOutput)
                .setCachedInput(usageInput * 7 / 10),
        )
    }
    handlings.forEach { builder.addHandlings(it) }
    return builder.build()
}

/** 一步:动作名、说明、状态;没成的带原因 */
internal fun step(
    seq: Long,
    tool: String,
    action: String,
    detail: String,
    state: TaskStepState = TaskStepState.TASK_STEP_STATE_OK,
    note: String = "",
    atMs: Long = NOW - 300_000 + seq * 9_000,
): TaskStep.Builder =
    TaskStep
        .newBuilder()
        .setSeq(seq)
        .setTool(tool)
        .setAction(action)
        .setDetail(detail)
        .setState(state)
        .setNote(note)
        .setAtMs(atMs)

/** 一笔经手 */
private fun handling(
    seq: Long,
    text: String,
    actor: String = "keyboard",
    atMs: Long = NOW,
    action: TaskHandlingAction = TaskHandlingAction.TASK_HANDLING_ACTION_MOVED,
): TaskHandling =
    TaskHandling
        .newBuilder()
        .setSeq(seq)
        .setActor(actor)
        .setAtMs(atMs)
        .setAction(action)
        .setText(text)
        .build()

/** 一张挂着的放行:问的话、命令块、可记的范围、挂出与截止时刻 */
private fun approval(taskId: String): ApprovalRequest =
    ApprovalRequest
        .newBuilder()
        .setRequestId("req-1")
        .setTaskId(taskId)
        .setTaskInstruction("清一圈缓存,把角落的临时文件也扫掉")
        .setTaskKind("清理")
        .setQuestion("要在写入方式里跑一条命令")
        .setCommand("rm -rf \"\$HOME/Library/Caches/Vela/scratch\"")
        .setAlwaysScope("「始终允许」:对 Vela 的缓存目录不再问")
        .setConversationScope("「本次一直同意」:这场对话里删除覆盖类命令不再问")
        .setCreatedAtMs(NOW - 90_000)
        .setDeadlineMs(NOW + 20 * 60_000)
        .build()

/** 「现在」面板:等你(带放行条)、在做、刚做完,末尾更早的已结束任务 */
@Preview(name = "Tasks · Now panel", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun NowPanelPreview() {
    val state =
        TaskState(
            cards =
            listOf(
                card(
                    "t-approval",
                    TaskColumn.TASK_COLUMN_AWAITING_APPROVAL,
                    "等放行",
                    "清一圈缓存,把角落的临时文件也扫掉",
                    "清理",
                    worker = "desktop",
                    dispatchedAtMs = NOW - 240_000,
                    startedAtMs = NOW - 200_000,
                    stepCount = 3,
                    handlings =
                    listOf(
                        handling(1, "推到「已派」", actor = "schedule", action = TaskHandlingAction.TASK_HANDLING_ACTION_MOVED),
                        handling(2, "推到「进行中」", actor = "desktop", action = TaskHandlingAction.TASK_HANDLING_ACTION_MOVED),
                        handling(3, "走了一步", actor = "desktop", action = TaskHandlingAction.TASK_HANDLING_ACTION_STEPPED),
                    ),
                ),
                card(
                    "t-running",
                    TaskColumn.TASK_COLUMN_RUNNING,
                    "进行中",
                    "把周报写了吧,数据用这周的看板",
                    "写作",
                    worker = "worker-write",
                    dispatchedAtMs = NOW - 320_000,
                    startedAtMs = NOW - 300_000,
                    stepCount = 7,
                    usageInput = 28_000,
                    usageOutput = 3_000,
                ).toBuilder()
                    .addSteps(step(7, "run_script", "终端", "从看板导出这周完成的事项", TaskStepState.TASK_STEP_STATE_RUNNING))
                    .build(),
                card(
                    "t-queued",
                    TaskColumn.TASK_COLUMN_DISPATCHED,
                    "已派",
                    "晚上八点提醒我交周报",
                    "提醒",
                    dispatchedAtMs = NOW - 60_000,
                ),
                card(
                    "t-done",
                    TaskColumn.TASK_COLUMN_COMPLETED,
                    "完成",
                    "查一下明天的天气再报给我",
                    "查询",
                    worker = "worker-look",
                    dispatchedAtMs = NOW - 3_600_000,
                    startedAtMs = NOW - 3_590_000,
                    endedAtMs = NOW - 3_570_000,
                    stepCount = 4,
                    conclusion = "明天晴,12 到 19 度,风不大,适合骑车。",
                    usageInput = 41_000,
                    usageOutput = 1_100,
                ),
                card(
                    "t-failed",
                    TaskColumn.TASK_COLUMN_FAILED,
                    "失败",
                    "把这三张表整理成一个文件",
                    "整理",
                    worker = "desktop",
                    dispatchedAtMs = NOW - 7_200_000,
                    startedAtMs = NOW - 7_100_000,
                    endedAtMs = NOW - 7_000_000,
                    stepCount = 12,
                    failureText = "步数用尽:表格对不齐,停下来等你",
                    usageInput = 96_000,
                    usageOutput = 8_400,
                ),
                card(
                    "t-stopped",
                    TaskColumn.TASK_COLUMN_STOPPED,
                    "已停止",
                    "把相册里的截图都归档",
                    "整理",
                    worker = "desktop",
                    dispatchedAtMs = NOW - 10_800_000,
                    startedAtMs = NOW - 10_700_000,
                    endedAtMs = NOW - 10_650_000,
                    stepCount = 5,
                ),
            ),
            moreFinished = true,
            finishedCursor = "c-1",
            olderFinished =
            listOf(
                card("t-old-1", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "上周的账目对一遍", "整理", endedAtMs = NOW - 86_400_000),
                card("t-old-2", TaskColumn.TASK_COLUMN_FAILED, "失败", "抓一次首页的截图", "查询", failureText = "出错:目标站点没响应"),
            ),
            olderMore = true,
        )
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop)) {
            NowList(
                state = state,
                now = NOW,
                onOpenTask = {},
                onStopTask = {},
                onLoadOlder = {},
                pendings = listOf(approval("t-approval")),
                modifier = Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp),
            )
        }
    }
}

/** 卡详情 · 在跑:26 步(流上只有最近 20 步,详情取整份),带停止;带 call_id 的步可点开 */
@Preview(name = "Tasks · Detail running", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun TaskDetailRunningPreview() {
    val builder =
        card(
            "t-running",
            TaskColumn.TASK_COLUMN_RUNNING,
            "进行中",
            "把周报写了吧,数据用这周的看板",
            "写作",
            worker = "worker-write",
            dispatchedAtMs = NOW - 320_000,
            startedAtMs = NOW - 300_000,
            stepCount = 26,
            usageInput = 28_000,
            usageOutput = 3_000,
        ).toBuilder()
    for (seq in 1L..26L) {
        val step =
            when {
                seq == 26L -> step(seq, "type_text", "打字", "本周完成:三件事都上线了", TaskStepState.TASK_STEP_STATE_RUNNING)
                seq % 5 == 0L -> step(seq, "run_script", "终端", "ls ~/Desktop/周报", TaskStepState.TASK_STEP_STATE_FAILED, note = "退出码 1:No such file or directory")
                seq % 3 == 0L -> step(seq, "open_app", "打开应用", "备忘录")
                else -> step(seq, "run_script", "终端", "从看板导出第 $seq 项数据")
            }
        // 早先的进度没有调用号(点不开),最近的有
        if (seq >= 7) step.setCallId("call-$seq")
        builder.addSteps(step)
    }
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop)) {
            TaskDetailList(
                card = builder.build(),
                now = NOW,
                loadedFull = true,
                loadFailed = false,
                pendingApproval = null,
                onAnswerApproval = null,
                onStop = {},
                onOpenStep = {},
                onNote = {},
            )
        }
    }
}

/** 卡详情 · 等放行:放行条(三个按钮,中间那个出在说得清范围的时候)、经手记录 */
@Preview(name = "Tasks · Detail approval", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun TaskDetailApprovalPreview() {
    val card =
        card(
            "t-approval",
            TaskColumn.TASK_COLUMN_AWAITING_APPROVAL,
            "等放行",
            "清一圈缓存,把角落的临时文件也扫掉",
            "清理",
            worker = "desktop",
            dispatchedAtMs = NOW - 240_000,
            startedAtMs = NOW - 200_000,
            stepCount = 3,
            handlings =
            listOf(
                handling(1, "推到「已派」", actor = "schedule", atMs = NOW - 240_000),
                handling(2, "推到「进行中」", actor = "desktop", atMs = NOW - 200_000),
                handling(3, "走了一步", actor = "desktop", atMs = NOW - 120_000, action = TaskHandlingAction.TASK_HANDLING_ACTION_STEPPED),
                handling(4, "捎话没送到", actor = "schedule", atMs = NOW - 60_000, action = TaskHandlingAction.TASK_HANDLING_ACTION_UNDELIVERED),
            ),
        ).toBuilder()
            .addSteps(
                TaskStep.newBuilder().setSeq(1).setTool("翻记录").setNote("清点了缓存目录").setAtMs(NOW - 190_000),
            )
            .addSteps(
                TaskStep
                    .newBuilder()
                    .setSeq(2)
                    .setTool("写入")
                    .setNote("要删缓存,先问一句")
                    .setAtMs(NOW - 90_000)
                    .setCallId("call-2"),
            )
            .build()
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop)) {
            TaskDetailList(
                card = card,
                now = NOW,
                loadedFull = true,
                loadFailed = false,
                pendingApproval = approval("t-approval"),
                onAnswerApproval = {},
                onStop = {},
                onOpenStep = {},
                onNote = {},
            )
        }
    }
}

/** 单步全文的底部弹层:全文可以选,下面一行那一步的用量 */
@Preview(name = "Tasks · Step detail", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun TaskStepDetailPreview() {
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop)) {
            TaskStepDetailSheet(
                detail =
                TaskStepDetail(
                    loading = false,
                    text =
                    "$ du -sh ~/Library/Caches/Vela/scratch/*\n\n退出码 0\n已清点缓存目录:scratch 下有 3 项,共 412 MB。\n" +
                        "weekly-2026-12-14/\nweekly-2026-12-07/\nscan-leftovers/\n" +
                        "都可以删,等放行。",
                    usage = TokenUsage.newBuilder().setInput(2_400).setOutput(180).setTotal(2_580).build(),
                ),
                onClose = {},
            )
        }
    }
}

/** 失败那张卡的详情:失败那句是红的,结论不出,用量照在 */
@Preview(name = "Tasks · Detail failed", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun TaskDetailFailedPreview() {
    val card =
        card(
            "t-failed",
            TaskColumn.TASK_COLUMN_FAILED,
            "失败",
            "把这三张表整理成一个文件",
            "整理",
            worker = "desktop",
            dispatchedAtMs = NOW - 7_200_000,
            startedAtMs = NOW - 7_100_000,
            endedAtMs = NOW - 7_000_000,
            stepCount = 12,
            failureText = "步数用尽:表格对不齐,停下来等你",
            usageInput = 96_000,
            usageOutput = 8_400,
            handlings =
            listOf(
                handling(1, "推到「已派」", actor = "keyboard", atMs = NOW - 7_200_000),
                handling(2, "推到「进行中」", actor = "desktop", atMs = NOW - 7_100_000),
            ),
        ).toBuilder()
            .addSteps(step(11, "look", "看屏幕", "第三张表的表头", atMs = NOW - 7_010_000).setCallId("call-11"))
            .addSteps(step(12, "run_script", "终端", "把三张表按日期拼起来", TaskStepState.TASK_STEP_STATE_FAILED, "退出码 1:表格对不齐", NOW - 7_005_000).setCallId("call-12"))
            .build()
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop)) {
            TaskDetailList(
                card = card,
                now = NOW,
                loadedFull = true,
                loadFailed = false,
                pendingApproval = null,
                onAnswerApproval = null,
                onStop = null,
                onOpenStep = {},
                onNote = {},
            )
        }
    }
}
