package com.gaozimeng.vela.android.ui

/**
 * 给人看的 token 数,与 Mac 的 `TokenCount.short` 一种写法:一千以上记 K、一百万以上记 M,四舍五入到一位小数、
 * 整数不带小数(24K、2.8K、1M);不满一千原样写。两端只留这一种写法,要换两端一起换。
 */
fun tokenShort(tokens: Long): String {
    if (tokens < 1_000) return tokens.toString()
    val millions = Math.round(tokens / 100_000.0) / 10.0
    return if (millions >= 1.0) trimmed(millions, "M") else trimmed(Math.round(tokens / 100.0) / 10.0, "K")
}

private fun trimmed(
    value: Double,
    unit: String,
): String = if (value == Math.rint(value)) "${value.toLong()}$unit" else "$value$unit"
