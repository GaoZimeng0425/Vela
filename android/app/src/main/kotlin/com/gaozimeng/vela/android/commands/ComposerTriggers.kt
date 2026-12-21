package com.gaozimeng.vela.android.commands

import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.ResumableConversation

/**
 * 输入框的「/ 与 $ 命令弹窗」里不用连 Mac 就能定的那几样:现在该开哪个弹窗、
 * 选中之后输入框里的触发词怎么改写、命令与旧对话的候选行怎么拼。
 * 语义照 Mac 对话窗口的 ComposerMenuModel / ComposerCommands(docs/design/chat-window.md「命令弹窗」):
 * 选中命令删掉触发词立刻执行;选中 skill 把触发词换成「$名字 」(带空格,不发送);
 * /resume 不收起,原地换成旧对话列表。命令弹窗只列上手机的那几条(ADR-0036 第 4 节),
 * 不带二次确认——Mac 上也没有:命令点了就发,做没做成看回话。
 */

/** 输入框末尾的触发词打开了哪个弹窗;null = 收着 */
sealed interface ComposerTrigger {
    /** 打了「/」:命令弹窗 */
    data object Commands : ComposerTrigger

    /** 打了「$」:skill 候选 */
    data object Skills : ComposerTrigger
}

/** 光标前(手机上取整段输入)末尾的那个词:空格与换行之后的一段 */
fun trailingToken(text: String): String = text.substringAfterLast('\n').substringAfterLast(' ')

/** 末尾那个词定现在开的弹窗:「/」开头的词开命令弹窗,「$」开头的开 skill 候选 */
fun sheetTrigger(text: String): ComposerTrigger? {
    val token = trailingToken(text)
    return when {
        token.startsWith("/") -> ComposerTrigger.Commands
        token.startsWith("$") -> ComposerTrigger.Skills
        else -> null
    }
}

/** 一条命令在输入框里的写法(思考强度那几行都是「/effort」,后面跟档位) */
private fun commandWord(kind: CommandKind): String =
    when (kind) {
        CommandKind.StartOver -> "/new"
        CommandKind.Resume -> "/resume"
        CommandKind.Compact -> "/compact"
        CommandKind.Reload -> "/reload"
        is CommandKind.SetEffort -> "/effort"
    }

/**
 * 输入框末尾那个词对上了命令弹窗里的哪几行:「/new」对上一行,「/effort」对上好几行,对不上是空的。
 * 弹窗开着时按发送键照 Mac 的回车用:恰好一行就执行它,不把「/new」当一句话发出去
 */
fun matchingCommands(
    text: String,
    rows: List<CommandRow>,
): List<CommandKind> {
    val token = trailingToken(text)
    return rows.filter { commandWord(it.kind) == token }.map { it.kind }
}

/** 把末尾的触发词换掉,得新的整段输入(前面有别的字时留着) */
fun replaceTrailingToken(
    text: String,
    replacement: String,
): String {
    val token = trailingToken(text)
    return text.removeSuffix(token) + replacement
}

/** 输入条上的一条命令:选中之后该做什么在 [kind] 里 */
data class CommandRow(
    val kind: CommandKind,
    /** 行上显示的名字,如「/new」「/effort 低」 */
    val title: String,
    /** 一句说明 */
    val detail: String,
    /** 思考强度那一档是不是当前档(选中的行右侧打勾) */
    val current: Boolean,
)

/** 选中一行命令之后做的事 */
sealed interface CommandKind {
    /** /new 重新开始 */
    data object StartOver : CommandKind

    /** /resume 切回(选中后弹窗原地换成旧对话列表) */
    data object Resume : CommandKind

    /** /compact 压缩 */
    data object Compact : CommandKind

    /** /reload 重读配置 */
    data object Reload : CommandKind

    /** /effort 选中的一档 */
    data class SetEffort(val effort: Effort) : CommandKind
}

/** 思考强度一档的人话名字(EffortOption 的 label,Mac 下发的;没带才退回枚举名) */
fun effortLabel(option: EffortOption?): String {
    val label = option?.label?.trim().orEmpty()
    if (label.isNotEmpty()) return label
    return when (option?.effort) {
        Effort.EFFORT_LOW -> "低"
        Effort.EFFORT_HIGH -> "高"
        Effort.EFFORT_MAX -> "最大"
        else -> ""
    }
}

/**
 * 命令弹窗里的行,照 Mac 的次序(ComposerCommands.suggestions):/new、/resume、/compact、/reload,
 * 后面是思考强度的三档(/effort 低|高|最大,当前那档打勾)。手机不列 /stop(输入条上有停止)、
 * /settings /model /mcp /skills /tasks /pin(只动 Mac 本机,不进契约)。
 */
fun commandRows(
    currentEffort: Effort,
    efforts: List<EffortOption>,
): List<CommandRow> =
    buildList {
        add(CommandRow(CommandKind.StartOver, "/new", "重新开始对话:当前这场归档,另起一场", current = false))
        add(CommandRow(CommandKind.Resume, "/resume", "切回一段旧对话", current = false))
        add(CommandRow(CommandKind.Compact, "/compact", "压缩上下文", current = false))
        add(CommandRow(CommandKind.Reload, "/reload", "重新加载 skill、MCP、Agent 配置", current = false))
        for (option in efforts) {
            val label = effortLabel(option)
            add(CommandRow(CommandKind.SetEffort(option.effort), "/effort $label", "思考强度设为$label", current = option.effort == currentEffort))
        }
    }

/** 旧对话弹窗里的一行(照 Mac 的 conversationRows):第一句原话作名称,「时刻 · N 条」作说明 */
data class ResumeRow(
    val id: String,
    val title: String,
    val detail: String,
)

/** 能切回的旧对话 → 弹窗的行(最近的在前,同传进来的次序) */
fun resumeRows(list: List<ResumableConversation>): List<ResumeRow> =
    list.map { conversation ->
        val first = conversation.firstSaid.split('\n').firstOrNull().orEmpty()
        ResumeRow(
            id = conversation.id,
            title = first.ifBlank { "(没有用户的话)" },
            detail = "${conversation.timeLabel} · ${conversation.messageCount} 条",
        )
    }

/** 弹窗里各组的占位与提示,文案照 Mac 的 ComposerCommands(一句话只写一处的那两句) */
object ComposerHints {
    /** skill 还在读(Mac 第一次没读完,或手机这一趟还没回) */
    const val LOADING_SKILLS = "正在读取 skill…"

    /** 读完了,一个都没有 */
    const val NO_SKILLS = "~/.vela/skills 里还没有 skill"

    /** skill 读不出(重试过也没成) */
    const val FAILED_SKILLS = "读不出 skill。"

    /** 旧对话还在读 */
    const val LOADING_RESUMES = "正在读取旧对话…"

    /** 读完了,一段能切回的都没有 */
    const val NO_RESUMES = "还没有归档的旧对话"

    /** 旧对话读不出(重试过也没成) */
    const val FAILED_RESUMES = "读不出旧对话。"

    /** 弹窗的分组小标题(照 Mac:按「命令」「Skills」分组;旧对话列表一组) */
    const val GROUP_COMMANDS = "命令"
    const val GROUP_SKILLS = "Skills"
    const val GROUP_RESUMES = "旧对话"
}
