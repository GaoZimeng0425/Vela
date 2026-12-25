package com.gaozimeng.vela.android.commands

import android.util.Log
import com.gaozimeng.vela.android.chat.ChatNotice
import com.gaozimeng.vela.android.net.CommandClient
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.ResumableConversation
import com.gaozimeng.vela.android.proto.SkillCandidate
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicBoolean

/** 「$」弹窗的 skill 候选此刻读成什么样 */
data class SkillList(
    /** Mac 那边还没读完第一次(契约 ListSkills 的 loading)或手机这一趟还没回 */
    val loading: Boolean,
    val items: List<SkillCandidate>,
    /** 重试过也没读出来(弹窗照实说一句,不假装在读) */
    val failed: Boolean = false,
)

/** 「/resume」的旧对话候选此刻读成什么样 */
data class ResumeList(
    val loading: Boolean,
    val items: List<ResumableConversation>,
    val failed: Boolean = false,
)

/**
 * 命令弹窗要的东西,都在 [CommandClient] 之上:候选的读与缓存、八条命令的执行、
 * 错误码翻成人话。列表状态与流不在这里(权限档与思考强度的当前值从对话流的快照取,视图传入)。
 *
 * 结果的话都经 [onNotice] 交给对话页现成的末尾提示行:
 * /compact 做成了显示 Mac 回的那句(「已压缩对话上下文」等);错误给一句人话;
 * /new 做成了提示能从会话页切回;/resume、/reload 做成了不说话——Mac 上它们是作为提示行进消息列表的,经对话流自己到手机上。
 */
class CommandModel(
    private val scope: CoroutineScope,
    private val client: CommandClient,
    private val onNotice: (ChatNotice) -> Unit,
    /** Mac 第一次没读完时隔多久再去取(「稍后再取」,契约 ListSkills) */
    private val skillsPollMs: Long = SKILLS_POLL_MS,
    /** loading=true 的重取至多几回,不无限轮下去 */
    private val skillsPollLimit: Int = SKILLS_POLL_LIMIT,
) {
    /** 有一条命令在途(弹窗的行先按住,防连点把同一条命令发两遍) */
    private val _working = MutableStateFlow(false)
    val working: StateFlow<Boolean> = _working.asStateFlow()

    private val _skills = MutableStateFlow(SkillList(loading = true, items = emptyList()))
    val skills: StateFlow<SkillList> = _skills.asStateFlow()

    private val _resumables = MutableStateFlow(ResumeList(loading = true, items = emptyList()))
    val resumables: StateFlow<ResumeList> = _resumables.asStateFlow()

    /** 弹窗弹出时调:候选照 Mac 的做法在后台读,先给上次的,读完换新的 */
    fun refreshCandidates() {
        refreshSkills()
        refreshResumables()
    }

    /** 不再是原来那台 Mac 了:它的候选不留 */
    fun forget() {
        _skills.value = SkillList(loading = true, items = emptyList())
        _resumables.value = ResumeList(loading = true, items = emptyList())
    }

    private val skillsPoll = AtomicBoolean(false)

    private fun refreshSkills() {
        if (!skillsPoll.compareAndSet(false, true)) return
        scope.launch {
            try {
                _skills.value = _skills.value.copy(loading = true, failed = false)
                var outcome = client.listSkills()
                var polls = 1
                // Mac 第一次还没读完:稍后再取(契约 ListSkills),至多几回,不无限轮下去
                while (outcome is CommandClient.Outcome.Ok && outcome.reply.loading && polls < skillsPollLimit) {
                    _skills.value = SkillList(loading = true, items = emptyList())
                    delay(skillsPollMs)
                    polls += 1
                    outcome = client.listSkills()
                }
                when (outcome) {
                    is CommandClient.Outcome.Ok -> {
                        _skills.value = SkillList(loading = outcome.reply.loading, items = outcome.reply.skillsList)
                        Log.i(TAG, "skill 候选:${outcome.reply.skillsList.size} 个,loading=${outcome.reply.loading}")
                    }

                    is CommandClient.Outcome.Failure ->
                        // 读类重试过也没成:留上次的候选,照实说读不出
                        _skills.value = SkillList(loading = false, items = _skills.value.items, failed = true)
                }
            } finally {
                skillsPoll.set(false)
            }
        }
    }

    private val resumeLoad = AtomicBoolean(false)

    private fun refreshResumables() {
        if (!resumeLoad.compareAndSet(false, true)) return
        scope.launch {
            try {
                _resumables.value = _resumables.value.copy(loading = true, failed = false)
                when (val outcome = client.listResumable()) {
                    is CommandClient.Outcome.Ok -> {
                        _resumables.value = ResumeList(loading = false, items = outcome.reply.conversationsList)
                        Log.i(TAG, "旧对话候选:${outcome.reply.conversationsList.size} 段")
                    }

                    is CommandClient.Outcome.Failure ->
                        _resumables.value = ResumeList(loading = false, items = _resumables.value.items, failed = true)
                }
            } finally {
                resumeLoad.set(false)
            }
        }
    }

    // ── 四条不自动重试的命令(网络层管重试规矩,这里管话) ──

    /** /new 重新开始。做成了提示一句刚才那场在哪能切回 */
    fun startOver() {
        runCommand {
            when (val outcome = client.startOver()) {
                // 不加确认(照 Mac),做完说一句去哪找回来
                is CommandClient.Outcome.Ok -> onNotice(ChatNotice.Text(STARTED_OVER))

                is CommandClient.Outcome.Failure -> onNotice(ChatNotice.Text(failureText(outcome, NOT_SAVED_START_OVER)))
            }
        }
    }

    /** /resume 切回一段。做成了不说话(「已切回 …」经对话流来) */
    fun resume(id: String) {
        runCommand {
            when (val outcome = client.resume(id)) {
                is CommandClient.Outcome.Ok -> Log.i(TAG, "已切回,等对话流换场")

                is CommandClient.Outcome.Failure -> onNotice(ChatNotice.Text(failureText(outcome, NOT_SAVED_RESUME)))
            }
        }
    }

    /** /compact 压缩。做成了把 Mac 回的那句当一句告知显示一下 */
    fun compact() {
        runCommand {
            when (val outcome = client.compact()) {
                is CommandClient.Outcome.Ok -> {
                    Log.i(TAG, "压缩回话:${outcome.reply.text}")
                    onNotice(ChatNotice.Text(outcome.reply.text))
                }

                is CommandClient.Outcome.Failure -> onNotice(ChatNotice.Text(failureText(outcome, compactFailed = true)))
            }
        }
    }

    /** /reload 重读配置。摘要不在这里显示:Mac 把它作为提示行进消息列表,经对话流来 */
    fun reload() {
        runCommand {
            when (val outcome = client.reload()) {
                is CommandClient.Outcome.Ok -> Log.i(TAG, "重读完成,摘要走对话流")

                is CommandClient.Outcome.Failure -> onNotice(ChatNotice.Text(failureText(outcome)))
            }
        }
    }

    // ── 两处幂等的切换(变了经对话流推,弹窗与选择器自己跟着走) ──

    /** 切权限档(权限档选择器用) */
    fun setPermissionMode(mode: PermissionMode) {
        runCommand {
            when (val outcome = client.setPermissionMode(mode)) {
                is CommandClient.Outcome.Ok -> Log.i(TAG, "权限档已切,等对话流推")

                is CommandClient.Outcome.Failure -> onNotice(ChatNotice.Text(failureText(outcome)))
            }
        }
    }

    /** 切思考强度(/effort 行用) */
    fun setEffort(effort: Effort) {
        runCommand {
            when (val outcome = client.setEffort(effort)) {
                is CommandClient.Outcome.Ok -> Log.i(TAG, "思考强度已切,等对话流推")

                is CommandClient.Outcome.Failure -> onNotice(ChatNotice.Text(failureText(outcome)))
            }
        }
    }

    /** 一次只跑一条:在途时再点不重复发 */
    private fun runCommand(run: suspend () -> Unit) {
        if (!_working.compareAndSet(false, true)) return
        scope.launch {
            try {
                run()
            } finally {
                _working.value = false
            }
        }
    }

    /**
     * 错误码 → 一句人话,照 Mac 的 AgentCommands(`common.proto` 的错误表):
     * busy「正在进行中,先停止再试」;not_saved 看是哪条命令(重新开始 / 切回);
     * conversation_not_found「找不到这段旧对话」;compact_failed「没能压缩:<原因>」;
     * 没连着会话或其余错「没做成,再试一次」。
     */
    private fun failureText(
        failure: CommandClient.Outcome.Failure,
        notSaved: String = NOT_SAVED_START_OVER,
        compactFailed: Boolean = false,
    ): String =
        when (failure.reason) {
            "busy" -> "正在进行中,先停止再试"

            "not_saved" -> notSaved

            "conversation_not_found" -> "找不到这段旧对话"

            "compact_failed" -> if (failure.detail.isEmpty()) "没能压缩" else "没能压缩:${failure.detail}"

            else -> {
                if (compactFailed && failure.detail.isNotEmpty()) {
                    // 压缩的错码认不得时也带上原因
                    "没能压缩:${failure.detail}"
                } else {
                    "没做成,再试一次"
                }
            }
        }

    private companion object {
        const val STARTED_OVER = "已重新开始,刚才那场能从「会话」里切回"

        const val NOT_SAVED_START_OVER = "没能写入会话记录,没有重新开始"

        const val NOT_SAVED_RESUME = "没能写入会话记录,没有切回"

        /** Mac 第一次没读完时隔多久再去取 */
        const val SKILLS_POLL_MS = 1_500L

        const val SKILLS_POLL_LIMIT = 4

        /** 诊断日志的 tag */
        const val TAG = "VelaCommand"
    }
}
