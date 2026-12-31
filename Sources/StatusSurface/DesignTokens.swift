// 由 DESIGN.md 文件头的令牌生成,不要手改(ADR-0029)。
// 改了 DESIGN.md 的数值后重新生成:VELA_WRITE_DESIGN_TOKENS=1 swift test --filter DesignTokensTests

import SwiftUI

/// `DESIGN.md` 里的设计令牌。组名与文档的顶层键一一对应,名字由令牌名机械转来(`shade-top` → `shadeTop`);
/// 每个常量上面一行是它在文档里的路径与原值。阴影、按下时的不透明度、细边的宽度只写在文档的正文里,不在这里。
/// 单位按 Web 的写法,在 Vela 里 1px 就是 1pt
public enum DesignTokens {
    public enum Colors {
        /// colors.primary · #FFFFFF
        public static let primary = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 1.0)

        /// colors.text-secondary · rgba(255, 255, 255, 0.60)
        public static let textSecondary = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.6)

        /// colors.text-tertiary · rgba(255, 255, 255, 0.35)
        public static let textTertiary = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.35)

        /// colors.fill · rgba(255, 255, 255, 0.06)
        public static let fill = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.06)

        /// colors.fill-hover · rgba(255, 255, 255, 0.08)
        public static let fillHover = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.08)

        /// colors.fill-active · rgba(255, 255, 255, 0.14)
        public static let fillActive = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.14)

        /// colors.fill-emphasis · rgba(255, 255, 255, 0.20)
        public static let fillEmphasis = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.2)

        /// colors.amber · #FFB340
        public static let amber = Color(.sRGB, red: 255 / 255, green: 179 / 255, blue: 64 / 255, opacity: 1.0)

        /// colors.green · #30D159
        public static let green = Color(.sRGB, red: 48 / 255, green: 209 / 255, blue: 89 / 255, opacity: 1.0)

        /// colors.red · #FF453A
        public static let red = Color(.sRGB, red: 255 / 255, green: 69 / 255, blue: 58 / 255, opacity: 1.0)

        /// colors.recording · rgba(255, 115, 102, 0.85)
        public static let recording = Color(.sRGB, red: 255 / 255, green: 115 / 255, blue: 102 / 255, opacity: 0.85)

        /// colors.orange · #FF9F0A
        public static let orange = Color(.sRGB, red: 255 / 255, green: 159 / 255, blue: 10 / 255, opacity: 1.0)

        /// colors.blue · #8CC7FF
        public static let blue = Color(.sRGB, red: 140 / 255, green: 199 / 255, blue: 255 / 255, opacity: 1.0)

        /// colors.amber-tint · rgba(255, 179, 64, 0.22)
        public static let amberTint = Color(.sRGB, red: 255 / 255, green: 179 / 255, blue: 64 / 255, opacity: 0.22)

        /// colors.green-tint · rgba(48, 209, 89, 0.26)
        public static let greenTint = Color(.sRGB, red: 48 / 255, green: 209 / 255, blue: 89 / 255, opacity: 0.26)

        /// colors.blue-tint · rgba(140, 199, 255, 0.22)
        public static let blueTint = Color(.sRGB, red: 140 / 255, green: 199 / 255, blue: 255 / 255, opacity: 0.22)

        /// colors.red-tint · rgba(255, 69, 58, 0.22)
        public static let redTint = Color(.sRGB, red: 255 / 255, green: 69 / 255, blue: 58 / 255, opacity: 0.22)

        public enum Glass {
            /// colors.glass.shade-top · rgba(0, 0, 0, 0.28)
            public static let shadeTop = Color(.sRGB, red: 0 / 255, green: 0 / 255, blue: 0 / 255, opacity: 0.28)

            /// colors.glass.shade-bottom · rgba(0, 0, 0, 0.55)
            public static let shadeBottom = Color(.sRGB, red: 0 / 255, green: 0 / 255, blue: 0 / 255, opacity: 0.55)

            /// colors.glass.highlight · rgba(255, 255, 255, 0.16)
            public static let highlight = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.16)

            /// colors.glass.edge · rgba(255, 255, 255, 0.10)
            public static let edge = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.1)

        }

        public enum Mac {
            /// colors.mac.glass-veil-light · rgba(255, 255, 255, 0.50)
            public static let glassVeilLight = Color(.sRGB, red: 255 / 255, green: 255 / 255, blue: 255 / 255, opacity: 0.5)

            /// colors.mac.glass-veil-dark · rgba(0, 0, 0, 0.60)
            public static let glassVeilDark = Color(.sRGB, red: 0 / 255, green: 0 / 255, blue: 0 / 255, opacity: 0.6)

            /// colors.mac.glass-raised-veil-dark · rgba(0, 0, 0, 0.10)
            public static let glassRaisedVeilDark = Color(.sRGB, red: 0 / 255, green: 0 / 255, blue: 0 / 255, opacity: 0.1)

            /// colors.mac.amber-light · #7D5000
            public static let amberLight = Color(.sRGB, red: 125 / 255, green: 80 / 255, blue: 0 / 255, opacity: 1.0)

            /// colors.mac.amber-light-contrast · #5C3A00
            public static let amberLightContrast = Color(.sRGB, red: 92 / 255, green: 58 / 255, blue: 0 / 255, opacity: 1.0)

            /// colors.mac.amber-dark-contrast · #FFC870
            public static let amberDarkContrast = Color(.sRGB, red: 255 / 255, green: 200 / 255, blue: 112 / 255, opacity: 1.0)

            /// colors.mac.amber-raised-dark · #FFC870
            public static let amberRaisedDark = Color(.sRGB, red: 255 / 255, green: 200 / 255, blue: 112 / 255, opacity: 1.0)

            /// colors.mac.amber-tint-dark · rgba(255, 179, 64, 0.18)
            public static let amberTintDark = Color(.sRGB, red: 255 / 255, green: 179 / 255, blue: 64 / 255, opacity: 0.18)

            /// colors.mac.green-tint-dark · rgba(48, 209, 89, 0.20)
            public static let greenTintDark = Color(.sRGB, red: 48 / 255, green: 209 / 255, blue: 89 / 255, opacity: 0.2)

            /// colors.mac.green-light · #136429
            public static let greenLight = Color(.sRGB, red: 19 / 255, green: 100 / 255, blue: 41 / 255, opacity: 1.0)

            /// colors.mac.green-light-contrast · #0B4A1C
            public static let greenLightContrast = Color(.sRGB, red: 11 / 255, green: 74 / 255, blue: 28 / 255, opacity: 1.0)

            /// colors.mac.red-light · #B3131B
            public static let redLight = Color(.sRGB, red: 179 / 255, green: 19 / 255, blue: 27 / 255, opacity: 1.0)

            /// colors.mac.red-light-contrast · #8A0E14
            public static let redLightContrast = Color(.sRGB, red: 138 / 255, green: 14 / 255, blue: 20 / 255, opacity: 1.0)

            /// colors.mac.red-dark · #FF5C5C
            public static let redDark = Color(.sRGB, red: 255 / 255, green: 92 / 255, blue: 92 / 255, opacity: 1.0)

            /// colors.mac.red-dark-contrast · #FF8A8A
            public static let redDarkContrast = Color(.sRGB, red: 255 / 255, green: 138 / 255, blue: 138 / 255, opacity: 1.0)

            /// colors.mac.orange-light · #9A3D00
            public static let orangeLight = Color(.sRGB, red: 154 / 255, green: 61 / 255, blue: 0 / 255, opacity: 1.0)

            /// colors.mac.orange-light-contrast · #6E2B00
            public static let orangeLightContrast = Color(.sRGB, red: 110 / 255, green: 43 / 255, blue: 0 / 255, opacity: 1.0)

            /// colors.mac.blue-light · #0A54B8
            public static let blueLight = Color(.sRGB, red: 10 / 255, green: 84 / 255, blue: 184 / 255, opacity: 1.0)

            /// colors.mac.blue-light-contrast · #063A82
            public static let blueLightContrast = Color(.sRGB, red: 6 / 255, green: 58 / 255, blue: 130 / 255, opacity: 1.0)

            /// colors.mac.red-ink-dark · #FF9C9C
            public static let redInkDark = Color(.sRGB, red: 255 / 255, green: 156 / 255, blue: 156 / 255, opacity: 1.0)

            /// colors.mac.orange-ink-dark · #FFB35C
            public static let orangeInkDark = Color(.sRGB, red: 255 / 255, green: 179 / 255, blue: 92 / 255, opacity: 1.0)

            /// colors.mac.blue-ink-dark · #6CB6FF
            public static let blueInkDark = Color(.sRGB, red: 108 / 255, green: 182 / 255, blue: 255 / 255, opacity: 1.0)

            /// colors.mac.viewer-ground · #000000
            public static let viewerGround = Color(.sRGB, red: 0 / 255, green: 0 / 255, blue: 0 / 255, opacity: 1.0)

            /// colors.mac.viewer-scrim · rgba(0, 0, 0, 0.60)
            public static let viewerScrim = Color(.sRGB, red: 0 / 255, green: 0 / 255, blue: 0 / 255, opacity: 0.6)

            /// colors.mac.glow-indigo · #6F7CFF
            public static let glowIndigo = Color(.sRGB, red: 111 / 255, green: 124 / 255, blue: 255 / 255, opacity: 1.0)

            /// colors.mac.glow-teal · #2BD9C8
            public static let glowTeal = Color(.sRGB, red: 43 / 255, green: 217 / 255, blue: 200 / 255, opacity: 1.0)

            /// colors.mac.glow-sky · #3FA9F5
            public static let glowSky = Color(.sRGB, red: 63 / 255, green: 169 / 255, blue: 245 / 255, opacity: 1.0)

            /// colors.mac.glow-rose · #FF5E8A
            public static let glowRose = Color(.sRGB, red: 255 / 255, green: 94 / 255, blue: 138 / 255, opacity: 1.0)

            /// colors.mac.glow-coral · #FF7A4D
            public static let glowCoral = Color(.sRGB, red: 255 / 255, green: 122 / 255, blue: 77 / 255, opacity: 1.0)

        }
    }

    public enum Radius {
        /// rounded.xs · 4px
        public static let xs: CGFloat = 4
        /// rounded.sm · 8px
        public static let sm: CGFloat = 8
        /// rounded.md · 12px
        public static let md: CGFloat = 12
        /// rounded.lg · 16px
        public static let lg: CGFloat = 16
        /// rounded.xl · 24px
        public static let xl: CGFloat = 24
        /// rounded.window · 30px
        public static let window: CGFloat = 30
        /// rounded.full · 9999px
        public static let full: CGFloat = 9999
    }

    public enum Spacing {
        /// spacing.xs · 4px
        public static let xs: CGFloat = 4
        /// spacing.sm · 8px
        public static let sm: CGFloat = 8
        /// spacing.md · 12px
        public static let md: CGFloat = 12
        /// spacing.lg · 16px
        public static let lg: CGFloat = 16
        /// spacing.xl · 20px
        public static let xl: CGFloat = 20
        /// spacing.xxl · 24px
        public static let xxl: CGFloat = 24
    }

    public enum Typography {
        /// typography.caption · -apple-system 10px 400
        public static let caption = Font.system(size: 10, weight: .regular)
        /// typography.caption 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let captionSize: CGFloat = 10

        /// typography.label · -apple-system 11px 500
        public static let label = Font.system(size: 11, weight: .medium)
        /// typography.label 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let labelSize: CGFloat = 11

        /// typography.mono-caption · SF Mono 11px 400
        public static let monoCaption = Font.system(size: 11, weight: .regular, design: .monospaced)
        /// typography.mono-caption 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let monoCaptionSize: CGFloat = 11

        /// typography.mono · SF Mono 12px 400
        public static let mono = Font.system(size: 12, weight: .regular, design: .monospaced)
        /// typography.mono 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let monoSize: CGFloat = 12

        /// typography.body · -apple-system 13px 400
        public static let body = Font.system(size: 13, weight: .regular)
        /// typography.body 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let bodySize: CGFloat = 13

        /// typography.body-strong · -apple-system 13px 500
        public static let bodyStrong = Font.system(size: 13, weight: .medium)
        /// typography.body-strong 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let bodyStrongSize: CGFloat = 13

        /// typography.lead · -apple-system 16px 500
        public static let lead = Font.system(size: 16, weight: .medium)
        /// typography.lead 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let leadSize: CGFloat = 16

        /// typography.title · -apple-system 17px 600
        public static let title = Font.system(size: 17, weight: .semibold)
        /// typography.title 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let titleSize: CGFloat = 17

        /// typography.icon-xs · -apple-system 10px 600
        public static let iconXs = Font.system(size: 10, weight: .semibold)
        /// typography.icon-xs 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let iconXsSize: CGFloat = 10

        /// typography.icon-sm · -apple-system 12px 600
        public static let iconSm = Font.system(size: 12, weight: .semibold)
        /// typography.icon-sm 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let iconSmSize: CGFloat = 12

        /// typography.icon-md · -apple-system 15px 500
        public static let iconMd = Font.system(size: 15, weight: .medium)
        /// typography.icon-md 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let iconMdSize: CGFloat = 15

        /// typography.icon-lg · -apple-system 18px 500
        public static let iconLg = Font.system(size: 18, weight: .medium)
        /// typography.icon-lg 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)
        public static let iconLgSize: CGFloat = 18
    }

    public enum Motion {
        /// motion.state-change · 200ms ease-in-out
        public static let stateChange = Animation.easeInOut(duration: 0.2)
        /// motion.state-change 的时长(秒):给 AppKit 那边自己起动画的地方用
        public static let stateChangeDuration: TimeInterval = 0.2

        /// motion.surface-fade · 350ms ease-in
        public static let surfaceFade = Animation.easeIn(duration: 0.35)
        /// motion.surface-fade 的时长(秒):给 AppKit 那边自己起动画的地方用
        public static let surfaceFadeDuration: TimeInterval = 0.35

        /// motion.micro-interaction · 100ms ease-in-out
        public static let microInteraction = Animation.easeInOut(duration: 0.1)
        /// motion.micro-interaction 的时长(秒):给 AppKit 那边自己起动画的地方用
        public static let microInteractionDuration: TimeInterval = 0.1

        /// motion.travel · 300ms cubic-bezier(0.2, 0, 0, 1)
        public static let travel = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.3)
        /// motion.travel 的时长(秒):给 AppKit 那边自己起动画的地方用
        public static let travelDuration: TimeInterval = 0.3
        /// motion.travel 的曲线:给自己一拍拍推进的地方用
        public static let travelCurve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.2, y: 0), endControlPoint: UnitPoint(x: 0, y: 1))
    }
}
