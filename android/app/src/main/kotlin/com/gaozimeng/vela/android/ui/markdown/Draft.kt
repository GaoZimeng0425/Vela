package com.gaozimeng.vela.android.ui.markdown

import org.commonmark.ext.gfm.tables.TableBlock

/**
 * 正在写的回复里,末尾那张表格还没写到分隔行时先扣下不画:否则先露一串竖线、下一段又突然变成表格。
 * 只扣还可能成形的那一点——表头那一行,或表头加上正在敲的分隔行;认不认得出表格以解析器为准,
 * 认不出又不会再成形的照原样画,气泡不能一直空着。代码围栏里的照原样。
 */
fun stableDraft(text: String): String {
    val lines = text.split('\n')
    if (lines.count { it.trimStart().startsWith("```") || it.trimStart().startsWith("~~~") } % 2 == 1) return text
    val typing = lines.last().isNotEmpty()
    val end = if (typing) lines.size else lines.size - 1
    var start = end
    while (start > 0 && lines[start - 1].trimStart().startsWith("|")) start -= 1
    val forming =
        when (end - start) {
            1 -> true
            2 -> typing && DelimiterSoFar.matches(lines[start + 1]) && !isTable(lines.subList(start, end))
            else -> false
        }
    return when {
        !forming -> text
        start == 0 -> ""
        else -> lines.take(start).joinToString("\n", postfix = "\n")
    }
}

private fun isTable(lines: List<String>): Boolean = parseMarkdown(lines.joinToString("\n")).firstChild is TableBlock

private val DelimiterSoFar = Regex("""[\s|:\-]+""")
