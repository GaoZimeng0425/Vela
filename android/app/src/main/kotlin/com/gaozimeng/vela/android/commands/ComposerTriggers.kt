package com.gaozimeng.vela.android.commands

import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.ResumableConversation
import com.gaozimeng.vela.android.proto.SkillCandidate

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

/**
 * 整段输入末尾的那个触发词:[start] 是「/」「$」所在的位置,[query] 是它后面打的字(拿去过滤弹窗)。
 * 中文输入法打出来的全角「／」「＄」与人民币号「¥」「￥」一样算。
 */
data class TriggerMatch(
    val trigger: ComposerTrigger,
    val start: Int,
    val query: String,
)

private const val SLASHES = "/／"

private const val DOLLARS = "$＄¥￥"

private const val YUAN = "¥￥"

/**
 * 只认末尾那一个触发符,而且它前面得是开头、空白,或汉字与中文标点(中文里常不打空格,「帮我/」也算);
 * 前面是英文、数字或另一个触发符的是网址、路径、「3/4」。「$100」「¥100」是钱,不是 skill。
 */
fun findTrigger(text: String): TriggerMatch? {
    val start = text.indexOfLast { it in SLASHES || it in DOLLARS }
    if (start < 0 || (start > 0 && !opensAfter(text[start - 1]))) return null
    val query = text.substring(start + 1)
    if (query.any { it.isWhitespace() }) return null
    val trigger = if (text[start] in SLASHES) ComposerTrigger.Commands else ComposerTrigger.Skills
    if (trigger == ComposerTrigger.Skills && query.firstOrNull()?.isDigit() == true) return null
    // 「价格是¥」:字后面的人民币号还没接着打字母,是钱
    if (query.isEmpty() && text[start] in YUAN && !standsAlone(text, start)) return null
    return TriggerMatch(trigger, start, query)
}

/** 现在开的弹窗:见 [findTrigger] */
fun sheetTrigger(text: String): ComposerTrigger? = findTrigger(text)?.trigger

/** 触发符能紧跟在这个字后面:空白、汉字、中文标点与全角符号(触发符自己除外) */
private fun opensAfter(previous: Char): Boolean {
    if (previous.isWhitespace()) return true
    if (previous in SLASHES || previous in DOLLARS) return false
    return Character.UnicodeScript.of(previous.code) == Character.UnicodeScript.HAN ||
        previous in '\u3000'..'\u303F' ||
        previous in '\uFF00'..'\uFF65' ||
        previous in "“”‘’…—"
}

/** 一条命令在输入框里的写法 */
private fun commandWord(kind: CommandKind): String =
    when (kind) {
        CommandKind.StartOver -> "/new"
        CommandKind.Resume -> "/resume"
        CommandKind.Compact -> "/compact"
        CommandKind.Reload -> "/reload"
        is CommandKind.SetEffort -> "/effort"
    }

/**
 * 输入框末尾那个词正好是弹窗里的哪几条命令(「/new」「／new」),对不上是空的。
 * 按发送键照 Mac 的回车用:对上就执行它,不把「/new」当一句话发出去
 */
fun matchingCommands(
    text: String,
    rows: List<CommandRow>,
): List<CommandKind> {
    val match = findTrigger(text)?.takeIf { it.trigger == ComposerTrigger.Commands } ?: return emptyList()
    if (!standsAlone(text, match.start)) return emptyList()
    return rows.filter { it.word == "/" + match.query }.map { it.kind }
}

/**
 * 发送键只认开头或空白后面的命令词。紧跟着汉字、中文标点的(「接口叫订单/new」)弹窗照开、点得到,
 * 按发送当一句话发:认错了会把对话归档
 */
private fun standsAlone(
    text: String,
    start: Int,
): Boolean = start == 0 || text[start - 1].isWhitespace()

/** 把末尾的触发词换掉,得新的整段输入(前面有别的字时留着);没有触发词的原样 */
fun replaceTrailingToken(
    text: String,
    replacement: String,
): String {
    val match = findTrigger(text) ?: return text
    return text.substring(0, match.start) + replacement
}

/** 手打的「/effort」:带认得的档位就是切过去([effort]);什么都没带 [effort] 是 null,该让人自己挑 */
data class EffortCommand(
    val effort: Effort?,
    /** 命令从哪儿开始:执行完从这里往后删掉 */
    val start: Int,
)

/** 末尾是不是一句「/effort」或「/effort 低」。思考强度不在命令弹窗里列(换挡小卡里有),手打照样有效 */
fun effortCommand(
    text: String,
    efforts: List<EffortOption>,
): EffortCommand? {
    val body = text.trimEnd()
    val start = body.indexOfLast { it in SLASHES }
    if (start < 0 || !standsAlone(body, start)) return null
    val words = body.substring(start + 1).split(' ', '\u3000').filter { it.isNotEmpty() }
    if (words.firstOrNull() != "effort" || words.size > 2) return null
    val label = words.getOrNull(1) ?: return EffortCommand(null, start)
    val option = efforts.firstOrNull { effortLabel(it) == label } ?: return null
    return EffortCommand(option.effort, start)
}

/** 按打的字过滤命令:命令词的开头(「/ne」),或人话标题里有它 */
fun filterCommands(
    rows: List<CommandRow>,
    query: String,
): List<CommandRow> {
    val wanted = query.trim()
    return rows.filter { wanted.isEmpty() || it.word.drop(1).startsWith(wanted, ignoreCase = true) || it.title.contains(wanted, ignoreCase = true) }
}

/** 按打的字过滤 skill:名字或说明里有它 */
fun filterSkills(
    items: List<SkillCandidate>,
    query: String,
): List<SkillCandidate> {
    val wanted = query.trim()
    return items.filter { wanted.isEmpty() || it.name.contains(wanted, ignoreCase = true) || it.description.contains(wanted, ignoreCase = true) }
}

/** 发出去之前把认得的 skill 点名写回「$名字」:中文输入法打出来的「¥weekly」「￥weekly」也是它。认不得的不动(那是钱) */
fun normalizeSkillMentions(
    text: String,
    names: List<String>,
): String {
    if (names.isEmpty()) return text
    val alternatives = names.sortedByDescending { it.length }.joinToString("|") { Regex.escape(it) }
    return Regex("[＄¥￥]($alternatives)(?![A-Za-z0-9_-])").replace(text) { "$" + it.groupValues[1] }
}

/** 插进一个词之后整段是什么、光标在哪 */
data class Insertion(
    val text: String,
    val cursor: Int,
)

/** 把选中的那一段([from] 到 [to],没选中时两个相等)换成 [mention];前面紧挨着英文或数字时补一个空格 */
fun insertMention(
    text: String,
    from: Int,
    to: Int,
    mention: String,
): Insertion {
    val before = text.substring(0, from)
    val glue = if (before.isEmpty() || opensAfter(before.last())) "" else " "
    val head = before + glue + mention
    return Insertion(head + text.substring(to), head.length)
}

/** 命令弹窗里的一行:人话标题为主,命令词为辅 */
data class CommandRow(
    val kind: CommandKind,
    /** 主标题,如「重新开始对话」 */
    val title: String,
    /** 命令词,如「/new」:行右侧的小字,也是手打的写法 */
    val word: String,
    /** 一句说明 */
    val detail: String,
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
 * 命令弹窗里的行,照 Mac 的次序(ComposerCommands.suggestions):/new、/resume、/compact、/reload。
 * 思考强度不列(换挡小卡里有,手打见 [effortCommand])。手机不列 /stop(输入条上有停止)、
 * /settings /model /mcp /skills /tasks /pin(只动 Mac 本机,不进契约)。
 */
fun commandRows(): List<CommandRow> =
    listOf(
        CommandRow(CommandKind.StartOver, "重新开始对话", "/new", "这场归档,能从会话页切回"),
        CommandRow(CommandKind.Resume, "切回旧对话", "/resume", "接着以前的一段聊"),
        CommandRow(CommandKind.Compact, "压缩上下文", "/compact", "聊长了腾出地方"),
        CommandRow(CommandKind.Reload, "重新加载配置", "/reload", "skill、MCP、Agent"),
    )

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

    /** 过滤之后一行不剩 */
    const val NO_MATCH = "没有对得上的"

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
