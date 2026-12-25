package com.gaozimeng.vela.android.service

import android.content.Context
import android.graphics.Typeface
import android.os.Build
import android.text.StaticLayout
import android.text.TextPaint
import android.util.Log
import android.util.TypedValue

/*
 * 通知里看不看得全一段话(问的话、命令)。从通知上放行的前提是整条摆在眼前,所以这里只往少里算:
 * 按系统模板的正文字号与这台手机的字体缩放实际排一遍版,宽度扣得比模板多,高度再留一行。
 * 量的时候出任何异常都按看不全算。
 */

/** 展开的通知:整段正文排下来还余一行,才算看得全 */
internal fun fitsExpanded(
    context: Context,
    text: String,
): Boolean =
    measured {
        if (text.length > MAX_CHARS) return@measured false
        val paint = bodyPaint(context)
        val width = shadeWidth(context) - context.dp(EXPANDED_SIDE_DP)
        val layout = StaticLayout.Builder.obtain(text, 0, text.length, paint, width).setUseLineSpacingFromFallbacks(true).build()
        val lineHeight = layout.height / layout.lineCount
        // 系统给展开通知的高度上限,扣掉头、标题、按钮与上下留白;Android 12 起标题可能占两行
        val titleLines = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) 2 else 1
        val fontScale = context.resources.configuration.fontScale
        val room = context.dp(SHADE_MAX_DP - CHROME_DP) - (context.dp(TITLE_LINE_DP) * titleLines * fontScale).toInt()
        layout.height + lineHeight <= room
    }

/** 收起与横幅的样式:正文只有一行,这段话得整段排进那一行 */
internal fun fitsOneLine(
    context: Context,
    text: String,
): Boolean =
    measured {
        text.length <= MAX_CHARS &&
            text.none { it in LINE_BREAKS } &&
            bodyPaint(context).measureText(text) <= shadeWidth(context) - context.dp(COLLAPSED_SIDE_DP)
    }

private fun measured(measure: () -> Boolean): Boolean =
    try {
        measure()
    } catch (e: Exception) {
        Log.w("VelaApproval", "通知里的字量不出来,按看不全算:${e.javaClass.simpleName}")
        false
    }

private fun bodyPaint(context: Context) =
    TextPaint(TextPaint.ANTI_ALIAS_FLAG).apply {
        typeface = Typeface.DEFAULT
        textSize = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, BODY_SP, context.resources.displayMetrics)
    }

/** 通知栏按竖屏的短边算:横屏时只会更宽 */
private fun shadeWidth(context: Context): Int = context.resources.displayMetrics.let { minOf(it.widthPixels, it.heightPixels) }

private fun Context.dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

private const val BODY_SP = 14f
private const val MAX_CHARS = 1_000
private const val LINE_BREAKS = "\n\r\u000B\u000C\u0085\u2028\u2029"

/** 正文两侧被占掉的宽:通知栏边距、模板缩进(Android 12 起让出图标那一列),收起样式右边还有展开钮 */
private const val EXPANDED_SIDE_DP = 100
private const val COLLAPSED_SIDE_DP = 140
private const val SHADE_MAX_DP = 294
private const val CHROME_DP = 135
private const val TITLE_LINE_DP = 20
