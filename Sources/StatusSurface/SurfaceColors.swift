import AppKit
import SwiftUI

/// Mac 界面的颜色都从这里取,跟着系统的深浅色与「增强对比度」走(DESIGN.md「Colors」、ADR-0027 第 13 节)。
/// 系统有语义色的用系统的;系统没有的(琥珀、浅色下的绿、玻璃的叠色)从 `DesignTokens` 取,在这里对到两种外观。
/// 界面代码不直接写 `DesignTokens.Colors` 与 `Color.white`:它们是固定值,只在深色底上成立(有扫描测试守着)。
///
/// 状态色只给图标、圆点和淡底,字一律用 `text`:系统的绿、橙写成字,在浅色底上只有 1.3–2.0 比 1
public enum SurfaceColors {
    // MARK: 字

    /// 正文与图形,同 SwiftUI 的 `.primary`
    public static let text = Color.primary
    /// 说明文字,同 `.secondary`。再低一级的系统色在哪种底上都不到 3 比 1,要读的字不用它
    public static let secondaryText = Color.secondary
    /// 输入框里的占位字:比打进去的字淡,又读得清。二级色在 Liquid Glass 上只有 2.6–3.4 比 1(上屏量的),取主色的八成
    public static let placeholder = Color.primary.opacity(0.8)

    // MARK: 状态色

    /// 绿:系统的绿压在浅色的淡绿底上只有 1.2–1.4 比 1(上屏量的),浅色下另给深一档的;深色下就是系统的绿
    public static let green = adaptive(light: DesignTokens.Colors.Mac.greenLight, dark: .green,
                                       lightContrast: DesignTokens.Colors.Mac.greenLightContrast)
    /// 可能落在 Liquid Glass 上的绿图标用这个,颜色同 `green`
    public static let greenOnGlass = GreenOnGlass()
    public static let red = Color.red
    public static let orange = Color.orange
    public static let blue = Color.blue
    /// 琥珀:系统没有这个色。深色下是原来的那盏灯,浅色下压成深褐才看得出
    public static let amber = adaptive(light: DesignTokens.Colors.Mac.amberLight, dark: DesignTokens.Colors.amber,
                                       lightContrast: DesignTokens.Colors.Mac.amberLightContrast,
                                       darkContrast: DesignTokens.Colors.Mac.amberDarkContrast)
    /// 录音中的语音按钮的底;压在它上面的声纹条两种外观都是白的
    public static let recording = DesignTokens.Colors.recording

    // MARK: 淡底:同一个颜色降不透明度

    /// 琥珀与绿的淡底两种外观都用亮的那个:拿深的铺底会发脏。深色下琥珀的底淡一点:22% 时图标在 Liquid Glass 上不到 3 比 1
    public static let amberTint = adaptive(light: DesignTokens.Colors.amberTint, dark: DesignTokens.Colors.Mac.amberTintDark)
    public static let greenTint = Color.green.opacity(0.26)
    public static let blueTint = blue.opacity(0.22)
    public static let redTint = red.opacity(0.22)

    // MARK: 填充:静止、可点、突出、最重要,一档比一档实

    public static let fill = Color(nsColor: .quaternarySystemFill)
    public static let fillHover = Color(nsColor: .tertiarySystemFill)
    public static let fillActive = Color(nsColor: .secondarySystemFill)
    public static let fillEmphasis = Color(nsColor: .systemFill)

    /// 细边与分隔线
    public static let edge = Color(nsColor: .separatorColor)

    // MARK: 玻璃面(画法见 GlassCard)

    public enum Glass {
        /// 叠在毛玻璃上的那层纵深。只有深色叠:浅色的材质本身就够亮,黑字压得住
        public static let shadeTop = adaptive(light: .clear, dark: DesignTokens.Colors.Mac.glassShadeTop)
        public static let shadeBottom = adaptive(light: .clear, dark: DesignTokens.Colors.Mac.glassShadeBottom)
        /// 卡顶那道受光。只有深色画:白光落在浅色玻璃上看不见
        public static let highlight = adaptive(light: .clear, dark: DesignTokens.Colors.Glass.highlight)
        /// 投影,只用来把玻璃和身后分开。浅色下减半:同样的黑落在亮的桌面上重得多
        public static let shadow = adaptive(light: .black.opacity(0.25), dark: .black.opacity(0.5))
        /// 系统开了「降低透明度」或「增强对比度」时,玻璃换成的不透明底与加重的边
        public static let opaque = Color(nsColor: .windowBackgroundColor)
        public static let opaqueEdge = Color(nsColor: .secondaryLabelColor)
    }

    /// 深色下原样交出系统的绿:系统会把自己的颜色在 Liquid Glass 上提亮,合成出来的动态色没有这一手,
    /// 同一个绿从 3.7 掉到 2.8 比 1(上屏量的)。所以不能只用 `green`
    public struct GreenOnGlass: ShapeStyle {
        public func resolve(in environment: EnvironmentValues) -> Color {
            environment.colorScheme == .dark ? .green : SurfaceColors.green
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
