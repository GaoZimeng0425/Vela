package com.gaozimeng.vela.android.ui.markdown

/**
 * 正在写的回复里,末尾那张表格还没写到分隔行时先扣下不画:否则先露一串竖线、下一段又突然变成表格。
 * 只扣末尾连着的「|」开头的几行;代码围栏里的、后面已经接了别的字的照原样。
 */
fun stableDraft(text: String): String {
    val lines = text.split('\n')
    if (lines.count { it.trimStart().startsWith("```") || it.trimStart().startsWith("~~~") } % 2 == 1) return text
    val end = if (lines.last().isEmpty()) lines.size - 1 else lines.size
    var start = end
    while (start > 0 && lines[start - 1].trimStart().startsWith("|")) start -= 1
    if (start == end) return text
    val table = end - start >= 2 && DelimiterRow.matches(lines[start + 1]) && cells(lines[start + 1]) == cells(lines[start])
    return when {
        table -> text
        start == 0 -> ""
        else -> lines.take(start).joinToString("\n", postfix = "\n")
    }
}

private fun cells(row: String): Int = row.trim().removePrefix("|").removeSuffix("|").split('|').size

private val DelimiterRow = Regex("""\s*\|(\s*:?-+:?\s*\|)+\s*""")
