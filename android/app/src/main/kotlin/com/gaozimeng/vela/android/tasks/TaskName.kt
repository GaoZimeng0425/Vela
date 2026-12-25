package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.TaskCard

/**
 * 任务的名字:说明的第一句,去掉看不见的字符、空白并成一个、限长。与 Mac 同一规矩
 * (TaskPanelLayout.title 与 TaskKinship.name),改一边要改另一边。
 */
fun taskName(card: TaskCard): String {
    val head = card.instruction.takeCodePoints(SOURCE_LIMIT)
    val folded = visible(firstSentence(head)).split(' ').filter { it.isNotEmpty() }.joinToString(" ")
    val name = if (folded.codePoints().allMatch(::isInvisible)) taskKindLabel(card.kind).ifEmpty { "任务" } else folded
    return clipped(name, NAME_LIMIT)
}

/** 说明开头的一长段(不止第一句),空白并成一个:捎话时靠它认出是哪一件 */
fun taskExcerpt(card: TaskCard): String {
    val folded = visible(card.instruction.takeCodePoints(SOURCE_LIMIT)).split(' ').filter { it.isNotEmpty() }.joinToString(" ")
    return clipped(folded, EXCERPT_LIMIT).ifEmpty { taskName(card) }
}

private const val NAME_LIMIT = 24
private const val EXCERPT_LIMIT = 80
private const val SOURCE_LIMIT = 500
private const val MARK_LIMIT = 4
private const val ZWNJ = 0x200C
private const val ZWJ = 0x200D
private val blankLetters = setOf(0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800, 0xFFFC)

private fun String.takeCodePoints(limit: Int): String =
    if (codePointCount(0, length) <= limit) this else substring(0, offsetByCodePoints(0, limit))

private fun isSpace(cp: Int): Boolean = Character.isSpaceChar(cp) || cp in 0x09..0x0D || cp == 0x85

private fun isLineBreak(c: Char): Boolean = c in '\u000A'..'\u000D' || c == '\u0085' || c == '\u2028' || c == '\u2029'

private fun isMark(type: Int): Boolean =
    type == Character.NON_SPACING_MARK.toInt() || type == Character.ENCLOSING_MARK.toInt()

private fun isInvisible(cp: Int): Boolean {
    val type = Character.getType(cp)
    return isSpace(cp) ||
        cp in blankLetters ||
        isMark(type) ||
        type == Character.FORMAT.toInt() ||
        type == Character.PRIVATE_USE.toInt() ||
        type == Character.CONTROL.toInt()
}

/** 第一行里的第一句;问号、叹号留着,句号、分号去掉 */
private fun firstSentence(text: String): String {
    val line = text.trim { isSpace(it.code) || isLineBreak(it) }.takeWhile { !isLineBreak(it) }
    val end = line.indices.firstOrNull { endsSentence(line, it) } ?: return line
    return line.substring(0, if (line[end] in "?!？！") end + 1 else end)
}

/** 半角的点、问号、叹号还会出现在文件名、网址、序号里:后面是空白或中文才算,「1.」这样的序号不算 */
private fun endsSentence(
    line: String,
    index: Int,
): Boolean {
    if (index == 0) return false
    val next = line.getOrElse(index + 1) { ' ' }
    return when (line[index]) {
        '。', '！', '？', '；' -> true
        '.' -> isSpace(next.code) && !line[index - 1].isDigit()
        '!', '?', ';' -> isSpace(next.code) || next.code > 0x7F
        else -> false
    }
}

/** 空白与控制字符当空格;附加符号、变体选择符与连接符(表情合字靠它)留着,连着的最多 [MARK_LIMIT] 个;别的看不见的去掉 */
private fun visible(text: String): String {
    val kept = StringBuilder()
    var marks = 0
    text.codePoints().forEach { cp ->
        val type = Character.getType(cp)
        when {
            isSpace(cp) || type == Character.CONTROL.toInt() -> {
                kept.append(' ')
                marks = 0
            }

            isMark(type) || cp == ZWNJ || cp == ZWJ -> {
                marks += 1
                if (marks <= MARK_LIMIT) kept.appendCodePoint(cp)
            }

            !isInvisible(cp) -> {
                kept.appendCodePoint(cp)
                marks = 0
            }
        }
    }
    return kept.toString()
}

/** 超过 [limit] 个字就截;按看得见的一个个字数,不把表情、代理对切开 */
private fun clipped(
    name: String,
    limit: Int,
): String {
    val starts = clusterStarts(name)
    return if (starts.size <= limit) name else name.substring(0, starts[limit - 1]) + "…"
}

/** 每个「字」的起点:附加符号、连接符前后、肤色、成对的国旗字母并进前一个 */
private fun clusterStarts(text: String): List<Int> {
    val starts = mutableListOf<Int>()
    var index = 0
    var previous = 0
    var flags = 0
    while (index < text.length) {
        val cp = text.codePointAt(index)
        val type = Character.getType(cp)
        val flag = cp in 0x1F1E6..0x1F1FF
        val joins =
            isMark(type) ||
                type == Character.COMBINING_SPACING_MARK.toInt() ||
                cp == ZWNJ || cp == ZWJ || previous == ZWJ ||
                cp in 0x1F3FB..0x1F3FF ||
                (flag && flags % 2 == 1)
        if (index == 0 || !joins) starts += index
        flags = if (flag) flags + 1 else 0
        previous = cp
        index += Character.charCount(cp)
    }
    return starts
}
