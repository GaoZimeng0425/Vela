package com.gaozimeng.vela.android.ui.components

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 浮层身后取层的错位:有模糊的系统上(API 31+),底上那一条连键盘那一段一起长高之后,
 * 取录制层要从它的上沿取——Robolectric 画不出 RenderEffect,这一段只能把算错位的式子单独钉住
 * (2026-12-23 评审挑出来的:垫在键盘上之后还按贴屏幕底取层,糊到的是键盘底下的内容)。
 */
class ScrimOffsetTest {
    /** 一块 360 × 760dp、两倍密度的屏(与截图基线同一台) */
    private val layerHeight = 1520

    @Test
    fun topBandTakesTheTopOfTheLayer() {
        assertEquals(0f, scrimLayerOffsetY(fromTop = true, layerHeight = layerHeight, boxHeight = 96f), 0f)
    }

    @Test
    fun bottomBandFlushWithTheScreenTakesTheBottom() {
        // 盒子占 1376..1520 那一段,层从 1376 开始画:相对盒顶是 -1376
        assertEquals(-1376f, scrimLayerOffsetY(false, layerHeight, boxHeight = 144f), 0f)
    }

    @Test
    fun bottomBandGrownByTheKeyboardTakesWhatIsBehindIt() {
        // 键盘 300dp = 600px 垫在盒子里面:盒子占 776..1520 那一段,层从 776 开始画
        assertEquals(-776f, scrimLayerOffsetY(false, layerHeight, boxHeight = 744f), 0f)
    }
}
