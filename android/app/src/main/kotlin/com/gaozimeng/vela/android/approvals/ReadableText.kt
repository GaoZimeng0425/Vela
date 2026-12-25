package com.gaozimeng.vela.android.approvals

/*
 * 命令与问的话里看不见、或会打乱显示顺序的字符:制表符与别的控制字符、方向控制与零宽这类格式字符、
 * 行与段分隔符、私有区与未分配的字符。带这些的不许从通知上放行;界面上画成记号,只改显示,
 * 核对与发回去的还是原文。
 */

internal fun String.hasHiddenChars(): Boolean = codePoints().anyMatch(::isHidden)

internal fun String.withVisibleMarks(): String {
    if (!hasHiddenChars()) return this
    val out = StringBuilder()
    codePoints().forEach { code ->
        when {
            !isHidden(code) -> out.appendCodePoint(code)
            code == '\t'.code -> out.append("⟨TAB⟩")
            else -> out.append("⟨U+%04X⟩".format(code))
        }
    }
    return out.toString()
}

/** 普通换行之外,属于这几类的都算 */
private fun isHidden(code: Int): Boolean = code != '\n'.code && Character.getType(code).toByte() in HIDDEN_TYPES

private val HIDDEN_TYPES =
    setOf(
        Character.CONTROL,
        Character.FORMAT,
        Character.LINE_SEPARATOR,
        Character.PARAGRAPH_SEPARATOR,
        Character.PRIVATE_USE,
        Character.UNASSIGNED,
        Character.SURROGATE,
    )
