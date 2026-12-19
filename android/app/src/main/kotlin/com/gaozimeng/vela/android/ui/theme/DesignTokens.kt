// 由 DESIGN.md 文件头的令牌生成,不要手改(ADR-0029、ADR-0036)。
// 改了 DESIGN.md 的数值后,在仓库根重新生成(同一条命令也重新生成 Mac 的 DesignTokens.swift):
// VELA_WRITE_DESIGN_TOKENS=1 swift test --filter DesignTokensTests

package com.gaozimeng.vela.android.ui.theme

/**
 * `DESIGN.md` 里的设计令牌,与 Mac 端的 `DesignTokens.swift` 同一份来源、同样的组名与名字(`shade-top` → `shadeTop`);
 * 每个常量上面一行是它在文档里的路径与原值。阴影、按下时的不透明度、细边的宽度只写在文档的正文里,不在这里。
 *
 * - 颜色是 0xAARRGGBB 的 Long,可以直接交给 Compose 的 `Color(Long)`;不透明度按 255 档取整。
 *   只给手机的 `colors.mobile.*` 去掉组名放进 Colors(如 `backdrop`)。
 * - 圆角与间距是 dp 的数值(文档里 1px 就是 Mac 上的 1pt,在手机上读作 1dp)。
 * - 字号取手机自己的档(文档的 `typography.mobile-*`),名字与 Mac 的档相同:文字档读作 sp、跟着系统字体大小缩放;
 *   `icon-` 开头的四档是图标,读作 dp、不随系统字体缩放(`followsFontScale` 为假)。见 DESIGN.md「Mobile (Android)」。
 */
object DesignTokens {
    /**
     * 一档字号:size 是手机上的数值,weight 是 100–900 的字重,monospace 为真时用等宽字体;
     * followsFontScale 为真时 size 读作 sp、跟着系统字体大小缩放,为假时读作 dp(图标)
     */
    data class FontSpec(val size: Float, val weight: Int, val monospace: Boolean, val followsFontScale: Boolean)

    /** 一档动效:时长(毫秒)与三次贝塞尔缓动的两个控制点——CSS 缓动名的标准定义,与 macOS 的同名曲线一致 */
    data class MotionSpec(val durationMillis: Int, val x1: Float, val y1: Float, val x2: Float, val y2: Float)

    object Colors {
        /** colors.primary · #FFFFFF */
        const val primary: Long = 0xFFFFFFFFL

        /** colors.text-secondary · rgba(255, 255, 255, 0.60) */
        const val textSecondary: Long = 0x99FFFFFFL

        /** colors.text-tertiary · rgba(255, 255, 255, 0.35) */
        const val textTertiary: Long = 0x59FFFFFFL

        /** colors.fill · rgba(255, 255, 255, 0.06) */
        const val fill: Long = 0x0FFFFFFFL

        /** colors.fill-hover · rgba(255, 255, 255, 0.08) */
        const val fillHover: Long = 0x14FFFFFFL

        /** colors.fill-active · rgba(255, 255, 255, 0.14) */
        const val fillActive: Long = 0x24FFFFFFL

        /** colors.fill-emphasis · rgba(255, 255, 255, 0.20) */
        const val fillEmphasis: Long = 0x33FFFFFFL

        /** colors.amber · #FFB340 */
        const val amber: Long = 0xFFFFB340L

        /** colors.green · #30D159 */
        const val green: Long = 0xFF30D159L

        /** colors.red · #FF453A */
        const val red: Long = 0xFFFF453AL

        /** colors.recording · rgba(255, 115, 102, 0.85) */
        const val recording: Long = 0xD9FF7366L

        /** colors.orange · #FF9F0A */
        const val orange: Long = 0xFFFF9F0AL

        /** colors.blue · #8CC7FF */
        const val blue: Long = 0xFF8CC7FFL

        /** colors.amber-tint · rgba(255, 179, 64, 0.22) */
        const val amberTint: Long = 0x38FFB340L

        /** colors.green-tint · rgba(48, 209, 89, 0.26) */
        const val greenTint: Long = 0x4230D159L

        /** colors.blue-tint · rgba(140, 199, 255, 0.22) */
        const val blueTint: Long = 0x388CC7FFL

        /** colors.red-tint · rgba(255, 69, 58, 0.22) */
        const val redTint: Long = 0x38FF453AL

        object Glass {
            /** colors.glass.shade-top · rgba(0, 0, 0, 0.28) */
            const val shadeTop: Long = 0x47000000L

            /** colors.glass.shade-bottom · rgba(0, 0, 0, 0.55) */
            const val shadeBottom: Long = 0x8C000000L

            /** colors.glass.raised-top · rgba(0, 0, 0, 0.36) */
            const val raisedTop: Long = 0x5C000000L

            /** colors.glass.raised-bottom · rgba(0, 0, 0, 0.46) */
            const val raisedBottom: Long = 0x75000000L

            /** colors.glass.highlight · rgba(255, 255, 255, 0.16) */
            const val highlight: Long = 0x29FFFFFFL

            /** colors.glass.edge · rgba(255, 255, 255, 0.10) */
            const val edge: Long = 0x1AFFFFFFL
        }

        /** colors.mobile.backdrop · #000000 */
        const val backdrop: Long = 0xFF000000L
    }

    object Radius {
        /** rounded.sm · 8px */
        const val sm: Float = 8f
        /** rounded.md · 12px */
        const val md: Float = 12f
        /** rounded.lg · 16px */
        const val lg: Float = 16f
        /** rounded.xl · 24px */
        const val xl: Float = 24f
        /** rounded.window · 30px */
        const val window: Float = 30f
        /** rounded.full · 9999px */
        const val full: Float = 9999f
    }

    object Spacing {
        /** spacing.xs · 4px */
        const val xs: Float = 4f
        /** spacing.sm · 8px */
        const val sm: Float = 8f
        /** spacing.md · 12px */
        const val md: Float = 12f
        /** spacing.lg · 16px */
        const val lg: Float = 16f
        /** spacing.xl · 20px */
        const val xl: Float = 20f
        /** spacing.xxl · 24px */
        const val xxl: Float = 24f
    }

    object Typography {
        /** typography.mobile-caption · sans-serif 13px 400 (Mac 那档 10px) */
        val caption = FontSpec(size = 13f, weight = 400, monospace = false, followsFontScale = true)
        /** typography.mobile-label · sans-serif 14px 500 (Mac 那档 11px) */
        val label = FontSpec(size = 14f, weight = 500, monospace = false, followsFontScale = true)
        /** typography.mobile-mono-caption · monospace 14px 400 (Mac 那档 11px) */
        val monoCaption = FontSpec(size = 14f, weight = 400, monospace = true, followsFontScale = true)
        /** typography.mobile-mono · monospace 15px 400 (Mac 那档 12px) */
        val mono = FontSpec(size = 15f, weight = 400, monospace = true, followsFontScale = true)
        /** typography.mobile-body · sans-serif 16px 400 (Mac 那档 13px) */
        val body = FontSpec(size = 16f, weight = 400, monospace = false, followsFontScale = true)
        /** typography.mobile-body-strong · sans-serif 16px 500 (Mac 那档 13px) */
        val bodyStrong = FontSpec(size = 16f, weight = 500, monospace = false, followsFontScale = true)
        /** typography.mobile-lead · sans-serif 19px 500 (Mac 那档 16px) */
        val lead = FontSpec(size = 19f, weight = 500, monospace = false, followsFontScale = true)
        /** typography.mobile-title · sans-serif 20px 600 (Mac 那档 17px) */
        val title = FontSpec(size = 20f, weight = 600, monospace = false, followsFontScale = true)
        /** typography.mobile-icon-xs · Material Symbols Rounded 13px 600 (Mac 那档 10px) */
        val iconXs = FontSpec(size = 13f, weight = 600, monospace = false, followsFontScale = false)
        /** typography.mobile-icon-sm · Material Symbols Rounded 15px 600 (Mac 那档 12px) */
        val iconSm = FontSpec(size = 15f, weight = 600, monospace = false, followsFontScale = false)
        /** typography.mobile-icon-md · Material Symbols Rounded 18px 500 (Mac 那档 15px) */
        val iconMd = FontSpec(size = 18f, weight = 500, monospace = false, followsFontScale = false)
        /** typography.mobile-icon-lg · Material Symbols Rounded 21px 500 (Mac 那档 18px) */
        val iconLg = FontSpec(size = 21f, weight = 500, monospace = false, followsFontScale = false)
    }

    object Motion {
        /** motion.state-change · 200ms ease-in-out */
        val stateChange = MotionSpec(durationMillis = 200, x1 = 0.42f, y1 = 0f, x2 = 0.58f, y2 = 1f)
        /** motion.surface-fade · 350ms ease-in */
        val surfaceFade = MotionSpec(durationMillis = 350, x1 = 0.42f, y1 = 0f, x2 = 1f, y2 = 1f)
        /** motion.micro-interaction · 100ms ease-in-out */
        val microInteraction = MotionSpec(durationMillis = 100, x1 = 0.42f, y1 = 0f, x2 = 0.58f, y2 = 1f)
    }
}
