package com.gaozimeng.vela.android.ui

import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.Source
import com.gaozimeng.vela.android.proto.UserInput
import kotlin.math.min

/** 指示条([MessageRail])的纯计算:哪几条是用户说的话、有限的高度里怎么摆 */

/** 读屏与浮出来的那一行最多带这么多字:只是认出是哪一句,界面上还按一行截断 */
internal const val RAIL_LABEL_LIMIT = 60

/** 开头那一行只从话的前这么多字里压出来:流式写着回复时整列每来一段重算一次,不能每次扫完几千字 */
private const val RAIL_LABEL_SOURCE = RAIL_LABEL_LIMIT * 4

private val Blanks = Regex("\\s+")

/** 指示条上的一条。[key] 是那句话在列表上的键([feedKey]) */
internal data class RailMark(
    val key: Any,
    val label: String,
)

internal class RailMarks(
    val marks: List<RailMark>,
    private val owners: Map<Any, Int>,
) {
    /** 列表上 [key] 那一条属于第几句话;列表上没有这个键是 null */
    fun owner(key: Any): Int? = owners[key]
}

/** 从列表(旧 → 新)里挑出用户说的话,并记下每一条归哪一句。开头那段没有问话的(翻页只载到半轮)算给第一句 */
internal fun railMarks(feed: List<FeedItem>): RailMarks {
    val marks = ArrayList<RailMark>()
    val owners = HashMap<Any, Int>(feed.size)
    for (item in feed) {
        val key = feedKey(item)
        saidLabel(item)?.let { marks += RailMark(key, it) }
        owners[key] = (marks.size - 1).coerceAtLeast(0)
    }
    return RailMarks(marks, owners)
}

/** 这一条是用户说的话(打字、语音、手机,含还没送到的)就给它的开头,别的是 null。同 Mac 的 isSpokenByUser */
private fun saidLabel(item: FeedItem): String? =
    when (item) {
        is FeedItem.Pending -> opening(item.send.text) { item.send.attachments.map { it.label } }
        is FeedItem.RowItem -> item.row.takeIf { it.kindCase == Row.KindCase.USER && spoken(it.user) }?.user?.let(::userOpening)
        else -> null
    }

private fun spoken(user: UserInput): Boolean =
    when (user.source) {
        Source.SOURCE_VOICE, Source.SOURCE_TEXT, Source.SOURCE_PHONE, Source.SOURCE_UNSPECIFIED -> true
        else -> false
    }

private fun userOpening(user: UserInput): String =
    // 带附件的话读 plain_text:text 末尾夹着给旧手机看的附件名
    opening(if (user.attachmentsCount > 0) user.plainText else user.text) { user.attachmentsList.map { it.name } }

private fun opening(
    text: String,
    attachments: () -> List<String>,
): String {
    val line = text.trimStart().take(RAIL_LABEL_SOURCE).replace(Blanks, " ").trimEnd()
    return line.ifEmpty { attachments().joinToString("、") }.take(RAIL_LABEL_LIMIT)
}

/** 摆法:每条占 [pitch] 高,一次摆 [shown] 条 */
internal data class RailFit(
    val pitch: Float,
    val shown: Int,
)

/** 整列最多占可视区的这么多 */
private const val RAIL_HEIGHT_FRACTION = 0.6f

/**
 * [count] 条摆进可视区高 [height] 里:先按 [comfortable] 的间距,放不下就压,压到 [tightest] 还放不下就只摆一段。
 * 不到两条、或地方小得摆不下两条,不摆(null)。
 */
internal fun railFit(
    count: Int,
    height: Float,
    comfortable: Float,
    tightest: Float,
): RailFit? {
    val room = height * RAIL_HEIGHT_FRACTION
    val capacity = (room / tightest).toInt()
    if (count < 2 || capacity < 2) return null
    if (count > capacity) return RailFit(tightest, capacity)
    return RailFit(min(comfortable, room / count), count)
}

/** 只摆得下一段时从第几条摆起:当前那条尽量在中间 */
internal fun railStart(
    current: Int,
    count: Int,
    shown: Int,
): Int = (current - shown / 2).coerceIn(0, (count - shown).coerceAtLeast(0))

/** 两头渐隐的那几条 */
private const val RAIL_FADE_STEPS = 4

/** 摆着的第 [position] 条有多实:外面还有没摆出来的那一头,越靠边越淡 */
internal fun railFade(
    position: Int,
    start: Int,
    shown: Int,
    count: Int,
): Float {
    val fromTop = if (start > 0) position + 1 else RAIL_FADE_STEPS
    val fromBottom = if (start + shown < count) shown - position else RAIL_FADE_STEPS
    return min(min(fromTop, fromBottom), RAIL_FADE_STEPS) / RAIL_FADE_STEPS.toFloat()
}
