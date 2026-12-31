import AppKit
import SwiftUI

/// Mac 界面的颜色都从这里取,跟着系统的深浅色与「增强对比度」走(DESIGN.md「Colors」、ADR-0027 第 13 节)。
/// 系统有语义色的用系统的;系统没有的(琥珀、浅色下深一档的状态色、玻璃的叠色)从 `DesignTokens` 取,在这里对到两种外观。
/// 界面代码不直接写 `DesignTokens.Colors` 与 `Color.white`:它们是固定值,只在深色底上成立(有扫描测试守着)。
///
/// 状态色只给图标、圆点和淡底,字一律用 `text`:系统的绿、橙写成字,在浅色底上只有 1.3–2.0 比 1
public enum SurfaceColors {
    // MARK: 字

    /// 正文与图形,同 SwiftUI 的 `.primary`
    public static let text = Color.primary
    /// 说明文字与输入框里的占位字:比主文字淡,又读得清。取主色的八成:窗口的底上叠不叠一层填充、深浅两种外观、
    /// 白灰黑三种桌面上都刚过 4.5 比 1(上屏量的,ADR-0027 第 13 节;取 78% 就有一处是 4.48)。不用系统的二级色:浅色的玻璃上它只有 2.6–3.0
    public static let secondaryText = Color.primary.opacity(0.8)
    /// 浮起的一层(输入卡片、下拉单、审批卡)上的说明文字与灰图标:深色下提到 86%。窗口在前台时系统把那层玻璃画得更亮,
    /// 八成在白桌面上只有 3.8;再实就和主文字分不出主次(ADR-0027 第 14 节)
    public static let secondaryTextOnGlass = SystemInDark(light: secondaryText, dark: .primary.opacity(0.86))
    /// 点不了的控件上的字:要一眼看出它点不了,所以比说明文字更淡
    public static let disabledText = Color.secondary

    // MARK: 状态色

    /// 系统的绿、红、橙、蓝压在浅色的玻璃与淡底上只有 1.2–2.9 比 1(上屏量的),浅色下各给深一档的;深色下就是系统的,
    /// 只有红再亮一点:系统的红在工具行的底上、白桌面时是 2.9,不到图标要的 3
    public static let green = adaptive(light: DesignTokens.Colors.Mac.greenLight, dark: .green,
                                       lightContrast: DesignTokens.Colors.Mac.greenLightContrast)
    public static let red = adaptive(light: DesignTokens.Colors.Mac.redLight, dark: DesignTokens.Colors.Mac.redDark,
                                     lightContrast: DesignTokens.Colors.Mac.redLightContrast,
                                     darkContrast: DesignTokens.Colors.Mac.redDarkContrast)
    public static let orange = adaptive(light: DesignTokens.Colors.Mac.orangeLight, dark: .orange,
                                        lightContrast: DesignTokens.Colors.Mac.orangeLightContrast)
    public static let blue = adaptive(light: DesignTokens.Colors.Mac.blueLight, dark: .blue,
                                      lightContrast: DesignTokens.Colors.Mac.blueLightContrast)
    /// 可能落在浮起的一层上的图标用这三个,颜色同上面的
    public static let greenOnGlass = SystemInDark(light: green, dark: .green)
    public static let orangeOnGlass = SystemInDark(light: orange, dark: .orange)
    public static let blueOnGlass = SystemInDark(light: blue, dark: .blue)
    /// 写成小字的颜色:回复里的链接、代码块的上色。上面的状态色只够图标要的 3 比 1,这几个在四种桌面上都够字要的 4.5(上屏量的)
    public enum Ink {
        public static let red = adaptive(light: DesignTokens.Colors.Mac.redLightContrast, dark: DesignTokens.Colors.Mac.redInkDark)
        public static let orange = adaptive(light: DesignTokens.Colors.Mac.orangeLightContrast, dark: DesignTokens.Colors.Mac.orangeInkDark)
        public static let green = adaptive(light: DesignTokens.Colors.Mac.greenLightContrast, dark: .green)
        public static let blue = adaptive(light: DesignTokens.Colors.Mac.blueLightContrast, dark: DesignTokens.Colors.Mac.blueInkDark)
    }

    /// 琥珀:系统没有这个色。深色下是原来的那盏灯,浅色下压成深褐才看得出
    public static let amber = adaptive(light: DesignTokens.Colors.Mac.amberLight, dark: DesignTokens.Colors.amber,
                                       lightContrast: DesignTokens.Colors.Mac.amberLightContrast,
                                       darkContrast: DesignTokens.Colors.Mac.amberDarkContrast)
    /// 可能落在浮起的一层上的琥珀图标:深色下再亮一档。窗口在前台时原来那盏在自己的淡底上只有 2.7
    public static let amberOnGlass = adaptive(light: DesignTokens.Colors.Mac.amberLight, dark: DesignTokens.Colors.Mac.amberRaisedDark,
                                              lightContrast: DesignTokens.Colors.Mac.amberLightContrast,
                                              darkContrast: DesignTokens.Colors.Mac.amberDarkContrast)
    /// 录音中的语音按钮的底;压在它上面的声纹条两种外观都是白的
    public static let recording = DesignTokens.Colors.recording
    /// 录音时输入卡片底上那片光的五种颜色(Mac,DESIGN.md「录音时的光」),从左到右:靛、青、天蓝、玫红、珊瑚。
    /// 两种外观同一组值,浓淡在画的时候给
    public static let recordingGlow = [DesignTokens.Colors.Mac.glowIndigo, DesignTokens.Colors.Mac.glowTeal,
                                       DesignTokens.Colors.Mac.glowSky, DesignTokens.Colors.Mac.glowRose,
                                       DesignTokens.Colors.Mac.glowCoral]
    /// 滑块那一粒圆钮:两种外观都是白的,同系统的滑块(压在填充上靠投影分得开)
    public static let knob = DesignTokens.Colors.primary

    // MARK: 淡底:同一个颜色降不透明度

    /// 淡底两种外观都用亮的那个:拿深的铺底会发脏。深色下琥珀与绿的底淡一点:琥珀 22% 时图标在 Liquid Glass 上不到 3 比 1,
    /// 绿 26% 时窗口在前台、白桌面,审批卡上「允许」两个字只有 4.3
    public static let amberTint = adaptive(light: DesignTokens.Colors.amberTint, dark: DesignTokens.Colors.Mac.amberTintDark)
    public static let greenTint = adaptive(light: Color.green.opacity(0.26), dark: DesignTokens.Colors.Mac.greenTintDark)
    public static let blueTint = Color.blue.opacity(0.22)
    public static let redTint = Color.red.opacity(0.22)

    // MARK: 填充:静止、可点、突出、最重要,一档比一档实

    public static let fill = Color(nsColor: .quaternarySystemFill)
    public static let fillHover = Color(nsColor: .tertiarySystemFill)
    public static let fillActive = Color(nsColor: .secondarySystemFill)
    public static let fillEmphasis = Color(nsColor: .systemFill)

    /// 细边与分隔线
    public static let edge = Color(nsColor: .separatorColor)

    // MARK: 看大图

    /// 黑底与压在图上的那层黑。两种外观同值:大图层固定深色(DESIGN.md「看大图」)
    public enum Viewer {
        public static let backdrop = DesignTokens.Colors.Mac.viewerGround
        public static let scrim = DesignTokens.Colors.Mac.viewerScrim
    }

    // MARK: 玻璃面(画法见 GlassBase)

    public enum Glass {
        /// 压在系统玻璃上的一层中性色,字与图标靠它读得清。浓淡是上屏量的(ADR-0027 第 14 节)
        public static let veil = adaptive(light: DesignTokens.Colors.Mac.glassVeilLight, dark: DesignTokens.Colors.Mac.glassVeilDark)
        /// 压在浮起的一层上的:只有深色压,而且很淡,它得比窗口的底亮一档
        public static let raisedVeil = adaptive(light: .clear, dark: DesignTokens.Colors.Mac.glassRaisedVeilDark)
        /// 投影,只用来把玻璃和身后分开。浅色下减半:同样的黑落在亮的桌面上重得多
        public static let shadow = adaptive(light: .black.opacity(0.25), dark: .black.opacity(0.5))
        /// 系统开了「降低透明度」或「增强对比度」时,玻璃换成的不透明底与加重的边
        public static let opaque = Color(nsColor: .windowBackgroundColor)
        public static let opaqueEdge = Color(nsColor: .secondaryLabelColor)
    }

    /// 深色下原样交出系统色:系统会把自己的颜色在 Liquid Glass 上提亮,合成出来的动态色没有这一手,
    /// 同一个绿从 3.7 掉到 2.8 比 1(上屏量的)。所以那一层上的图标不能只用 `green` 这些
    public struct SystemInDark: ShapeStyle {
        let light: Color, dark: Color

        public func resolve(in environment: EnvironmentValues) -> Color {
            environment.colorScheme == .dark ? dark : light
        }
    }

    // MARK: 合成

    /// 几种外观各一个值,画的时候按当时的外观挑。「增强对比度」没另给值的用平时的
    static func adaptive(light: Color, dark: Color, lightContrast: Color? = nil, darkContrast: Color? = nil) -> Color {
        let values = Variants(light: NSColor(light), dark: NSColor(dark),
                              lightContrast: NSColor(lightContrast ?? light), darkContrast: NSColor(darkContrast ?? dark))
        return Color(nsColor: NSColor(name: nil) { appearance in
            values.pick(appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]))
        })
    }

    /// 四种外观各一个值。挑哪个单独拿出来测:高对比的外观只有系统真开了「增强对比度」才有,测试造不出来
    struct Variants<Value> {
        let light: Value, dark: Value, lightContrast: Value, darkContrast: Value

        func pick(_ name: NSAppearance.Name?) -> Value {
            switch name {
            case .darkAqua: dark
            case .accessibilityHighContrastAqua: lightContrast
            case .accessibilityHighContrastDarkAqua: darkContrast
            default: light
            }
        }
    }
}
