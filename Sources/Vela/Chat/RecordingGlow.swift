import AppKit
import StatusSurface
import SwiftUI

// MARK: - 光的算法

/// 一团光在卡片上的位置与浓淡:全是卡片宽高的比例(y 从卡底往上,原点在左下角),画的时候才乘上实际尺寸
struct GlowBlob {
    /// 用第几种颜色(`SurfaceColors.recordingGlow` 的下标,从左到右)
    let ink: Int
    /// 横中心(宽的比例)
    let x: Float
    /// 纵中心(从卡底往上的高的比例)
    let y: Float
    /// 横半径(宽的比例)与纵半径(高的比例)
    let rx: Float, ry: Float
    /// 这团此刻的不透明度(团中心的值,往边上按 falloff 掉到 0)
    let opacity: Float
}

/// 录音时的光的几何与叠加(纯算法,测试直接算它,不看像素;画法见 RecordingGlow):
/// 五团不同颜色的光从左到右挨着聚在卡片正中、彼此叠着融成一片,不铺到两端的边上(2026-12-30 用户定:更靠近、更融合、居中一些);
/// 整片一起左右游,五团各自再小幅晃、上下浮动、半径一涨一缩、明暗一喘一喘;整片随音量亮起来、升上去。
/// 必须成立的不变量(测试守着):字的区域(上面 35% 高)说满了也染不深;没人说话时卡底一带留得住一层基础亮度;
/// 每团左右一轮不超过 8 秒、最左到最右摆开不少于卡片宽的一成——再慢再小就看不出在动(2026-12-29 第一版就是这样被打回的)
enum GlowField {
    // 参数都写在这一处,上屏后再调(2026-12-29 照参考图定的第二版;2026-12-30 从铺满整张卡收拢到正中,颜色彼此叠着融)。
    /// 没人说话时每团的不透明度;说满了的时候。收拢之后相邻的团叠在一起、加起来更亮,这两档是按「聚在正中」那版定的;
    /// 2026-12-30 用户说光点还小、再大点融得更好,横半径放大到 0.22 后叠得更多、中间更亮——他明确要这个,不跟着调淡(调淡会露出透明的区域)
    static let baseOpacity: Float = 0.17
    static let peakOpacity: Float = 0.40
    /// 明暗一喘一喘的幅度:在上面两个值上下各差这么多
    static let pulse: Float = 0.16
    /// 团中心的静止高度(高的比例,在下排按钮那一带),说满了升这么多
    private static let restHeight: Float = 0.22
    private static let lift: Float = 0.06
    /// 半径:横是宽的比例,竖是高的比例。横半径(0.22)是相邻两团间距(0.10)的两倍多,相邻的团大半叠在一起、颜色才融;
    /// 说满了竖的再涨四分之一
    private static let radiusX: Float = 0.22
    private static let radiusY: Float = 0.46
    /// 整片一起左右游的幅度(宽的比例)与一轮的秒数:五团挨得近,各游各的会互相穿过、看着又散开
    private static let togetherSway: Float = 0.09
    private static let togetherPeriod: TimeInterval = 7.0

    /// 一团光怎么游
    private struct Drift {
        /// 横中心(宽的比例)。五团聚在卡片正中,从左到右 0.30…0.70,间距 0.10
        let x: Float
        /// 自己左右小幅晃、上下浮动的幅度(各是宽、高的比例);大幅度的左右游是整片一起的(togetherSway)
        let sway: Float, bob: Float
        /// 半径一涨一缩的幅度(比例)
        let breath: Float
        /// 一轮的秒数、错开的相位
        let period: TimeInterval, phase: Float
    }

    /// 五团,从左到右。上下、呼吸、明暗各按一轮乘一个不长整的数,五团又各错开相位,谁也不同步
    private static let drifts = [
        Drift(x: 0.30, sway: 0.025, bob: 0.07, breath: 0.20, period: 6.1, phase: 0.0),
        Drift(x: 0.40, sway: 0.02, bob: 0.10, breath: 0.24, period: 4.7, phase: 1.7),
        Drift(x: 0.50, sway: 0.03, bob: 0.06, breath: 0.18, period: 7.3, phase: 3.4),
        Drift(x: 0.60, sway: 0.02, bob: 0.09, breath: 0.22, period: 5.3, phase: 4.9),
        Drift(x: 0.70, sway: 0.025, bob: 0.08, breath: 0.20, period: 6.7, phase: 2.6),
    ]

    /// 静止的那张画布用的时刻:游动停在同一处,重画也不挪
    static let restingMoment = Date(timeIntervalSinceReferenceDate: 0)

    /// 此刻的每一团
    static func blobs(at date: Date, energy: Float) -> [GlowBlob] {
        let time = date.timeIntervalSinceReferenceDate
        let energy = min(max(energy, 0), 1)
        // 亮度随音量从基础提到最亮
        let strength = baseOpacity + (peakOpacity - baseOpacity) * energy
        // 整片一起左右游,五团共用
        let together = togetherSway * Float(sin(2 * .pi * time / togetherPeriod + 0.4))
        return drifts.enumerated().map { index, drift in
            func wave(_ period: TimeInterval, _ phase: Float) -> Float {
                Float(sin(2 * .pi * time / period + Double(phase)))
            }
            let sway = drift.sway * wave(drift.period, drift.phase)
            let bob = drift.bob * wave(drift.period * 0.71, drift.phase + 1.1)
            let breath = drift.breath * wave(drift.period * 1.43, drift.phase + 2.3)
            let flicker = pulse * wave(drift.period * 0.59, drift.phase + 3.7)
            return GlowBlob(
                ink: index,
                x: drift.x + together + sway,
                y: restHeight + bob + lift * energy,
                rx: radiusX * (1 + breath),
                ry: radiusY * (1 + 0.5 * breath) * (1 + 0.25 * energy),
                opacity: strength * (1 + flicker))
        }
    }

    /// 一点上叠出来的不透明度:每团按椭圆距离走 falloff。`point` 是卡片上的坐标(y 从卡顶往下)。
    /// 普通混合按透明合成(1 − Π(1−α));深色下发亮混合,各团是加在一起的,和就是它(封顶 1)
    static func opacity(at point: CGPoint, size: CGSize, date: Date, energy: Float, additive: Bool) -> Float {
        let x = Float(point.x / size.width)
        let y = Float(1 - point.y / size.height)
        var kept: Float = 1
        var summed: Float = 0
        for blob in blobs(at: date, energy: energy) {
            let dx = (x - blob.x) / blob.rx
            let dy = (y - blob.y) / blob.ry
            let alpha = blob.opacity * falloff((dx * dx + dy * dy).squareRoot())
            kept *= 1 - alpha
            summed += alpha
        }
        return additive ? min(summed, 1) : 1 - kept
    }

    /// 最浓的时刻每团能到的不透明度(说满了、又正喘在最亮处)
    static var strongest: Float { peakOpacity * (1 + pulse) }

    /// 浓淡沿半径的曲线 (1 − d²)²:中心平、边上软,到边上正好没了。每 0.125 取一点,点与点之间走直线——
    /// 着色器画的时候用同一条曲线的精确式,这里只给 opacity(at:) 算叠加,两者差不到 0.008
    static let falloff: [(d: Float, f: Float)] = (0...8).map { step in
        let d = Float(step) / 8
        return (d, (1 - d * d) * (1 - d * d))
    }

    static func falloff(_ d: Float) -> Float {
        guard d >= 0, d < falloff[falloff.count - 1].d else { return d < 0 ? 1 : 0 }
        var lower = falloff[0]
        for knot in falloff.dropFirst() {
            guard d > knot.d else {
                let span = knot.d - lower.d
                return span > 0 ? lower.f + (knot.f - lower.f) * (d - lower.d) / span : lower.f
            }
            lower = knot
        }
        return 0
    }
}

// MARK: - 视图

/// 录音时的光(DESIGN.md「录音时的光」):录音中输入卡片的底上亮起一片五色的光,聚在卡片正中、集中在卡的下沿一带、
/// 彼此叠着融成一片,最亮处在下面那一排按钮底下;整片一起左右游,随音量亮起来、升上去。几何见 GlowField,画法是 RecordingGlowCanvas 里的一段着色器(SwiftUI 自己合成,与玻璃、裁剪、淡入同一套)。
/// 画布一直在视图树里,每拍只换「画哪一刻、多亮」(节拍由 OnScreenBeat 报,窗口看不见就停);
/// 系统开了「减少动态效果」就不走循环,只留一张静止的画布,停在没人说话时的浓淡——光表示的是状态,不是装饰。
/// 裁进输入卡片的圆角,读屏不念
struct RecordingGlow: View {
    /// 麦克风电平(0…1),每拍读一次
    var level: () -> Float

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 在不在视野里(滚出滚动视图就不走);不在滚动视图里时回调不来,初值按在算
    @State private var isInView = true
    /// 此刻的画面:游到哪、多亮
    @State private var frame = GlowFrame.resting
    @State private var energy = VoiceEnergy()

    /// 循环的节拍:每秒 30 帧,与扫光同一拍
    private static let frameInterval: TimeInterval = 1 / 30

    /// 走不走循环:看得见,系统又没开「减少动态效果」
    private var animates: Bool { isInView && !reduceMotion }

    var body: some View {
        RecordingGlowCanvas(time: animates ? frame.time : GlowFrame.resting.time, energy: animates ? frame.energy : 0)
            .clipShape(RaisedGlassCard.shape)
            .accessibilityHidden(true)
            .onScrollVisibilityChange(threshold: 0) { isInView = $0 }
            .modifier(OnScreenBeat(interval: Self.frameInterval, isActive: animates) { date in
                frame = GlowFrame(time: date, energy: energy.step(at: date, toward: level()))
            })
    }
}

/// 光的一帧:时间与电平都是给定的,只管画。它是 @State 上的值,不套在节拍器的内容里——
/// 那样离屏渲染时(ImageRenderer、cacheDisplay)整张会画成一片饱和色,而监测窗口的那块系统视图又画不出来;
/// 单独画它就是像素测试看到的与屏上相同的那张图
struct RecordingGlowCanvas: View {
    var time: Date
    var energy: Float

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // 底要用黑的不用透明:colorEffect 垫在透明底上整片画不出来(2026-12-30 探针实测)。
        // 着色器的输出是替换掉底色像素的:有光的地方是预乘的光色,没有光的地方输出全透明,
        // 露出来的是视图后面的东西(卡片的底),黑底自己从头到尾不会露出来
        Color.black.colorEffect(Self.shader(time: time, energy: energy, additive: colorScheme == .dark))
    }

    /// 着色器库:SwiftPM 把 RecordingGlow.metal 编进应用的资源包(default.metallib),全应用只加载这一份
    private static let library = ShaderLibrary.bundle(.module)

    /// 现在这一帧的着色器:参数每拍变,顺序见 arguments
    static func shader(time: Date, energy: Float, additive: Bool) -> Shader {
        let args = arguments(at: time, energy: energy, inks: SurfaceColors.recordingGlow, additive: additive)
        return library.recordingGlow.dynamicallyCall(withArguments: args)
    }

    /// 一帧变成着色器的参数,顺序照 RecordingGlow.metal 的形参:先画布边界(SwiftUI 填)与发亮与否,
    /// 然后先五团的 (x, y, rx, ry)、再五团的墨 (r, g, b, 此刻的不透明度),对着形参里的 b0…b4、l0…l4。
    /// 墨按 sRGB 的数直接给,不转线性。参数全是向量,个数或顺序错了 SwiftUI 发现不了、只会画错位,
    /// 所以这里只照 metal 的形参顺序来,shader 与测试守住它
    static func arguments(at date: Date, energy: Float, inks: [Color], additive: Bool) -> [Shader.Argument] {
        var args: [Shader.Argument] = [.boundingRect, .float(additive ? 1 : 0)]
        let blobs = GlowField.blobs(at: date, energy: energy)
        for blob in blobs {
            args.append(.float4(blob.x, blob.y, blob.rx, blob.ry))
        }
        for blob in blobs {
            let ink = inks.indices.contains(blob.ink) ? NSColor(inks[blob.ink]).usingColorSpace(.sRGB) : nil
            args.append(.float4(Float(ink?.redComponent ?? 0), Float(ink?.greenComponent ?? 0),
                                Float(ink?.blueComponent ?? 0), blob.opacity))
        }
        return args
    }
}

/// 光的一帧:哪一刻、多亮
struct GlowFrame {
    var time: Date
    var energy: Float

    /// 静止的那一张:游动停在同一处,停在没人说话时的浓淡
    static let resting = GlowFrame(time: GlowField.restingMoment, energy: 0)
}

/// 电平的平滑:起快落慢的指数逼近(DESIGN.md「录音时的光」:一出声几十毫秒亮起来,停了三四百毫秒暗回去)。
/// 每拍由 OnScreenBeat 推一次(主线程),画布只读结果
struct VoiceEnergy {
    /// 起与落的时间常数(秒)
    var attack: TimeInterval = 0.06
    var release: TimeInterval = 0.35
    private(set) var value: Float = 0
    private var lastAt: Date?

    /// 推进到 `date`。头一拍直接对到当前电平;时间没往前就不动
    mutating func step(at date: Date, toward level: Float) -> Float {
        let target = min(max(level, 0), 1)
        guard let previous = lastAt else {
            value = target
            lastAt = date
            return value
        }
        let step = date.timeIntervalSince(previous)
        guard step > 0 else { return value }
        lastAt = date
        // 指数逼近:走多少由时间常数定,起快落慢;夹在 0…1(target 已夹过,只防数值漂移)
        let tau = target > value ? attack : release
        value = min(max(value + (target - value) * Float(1 - exp(-step / tau)), 0), 1)
        return value
    }
}
