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

/// 录音时的光的几何与叠加(纯算法,测试直接算它;画法见 RecordingGlowMetal):
/// 五团不同颜色的光从左到右排开,各自左右游动、上下浮动、半径一涨一缩、明暗一喘一喘;整片随音量亮起来、升上去。
/// 必须成立的不变量(测试守着):字的区域(上面 35% 高)说满了也染不深;没人说话时卡底一带留得住一层基础亮度;
/// 每团左右一轮不超过 8 秒、最左到最右摆开不少于卡片宽的一成——再慢再小就看不出在动(2026-12-29 第一版就是这样被打回的)
enum GlowField {
    // 参数都写在这一处,上屏后再调(2026-12-29 照参考图定的第二版)。
    /// 没人说话时每团的不透明度;说满了的时候
    static let baseOpacity: Float = 0.22
    static let peakOpacity: Float = 0.46
    /// 明暗一喘一喘的幅度:在上面两个值上下各差这么多
    static let pulse: Float = 0.16
    /// 团中心的静止高度(高的比例,在下排按钮那一带),说满了升这么多
    private static let restHeight: Float = 0.22
    private static let lift: Float = 0.06
    /// 半径:横是宽的比例,竖是高的比例;说满了竖的再涨四分之一
    private static let radiusX: Float = 0.20
    private static let radiusY: Float = 0.46

    /// 一团光怎么游
    private struct Drift {
        /// 横中心(宽的比例)
        let x: Float
        /// 左右游动、上下浮动的幅度(各是宽、高的比例)
        let sway: Float, bob: Float
        /// 半径一涨一缩的幅度(比例)
        let breath: Float
        /// 左右一轮的秒数、错开的相位
        let period: TimeInterval, phase: Float
    }

    /// 五团,从左到右。上下、呼吸、明暗各按左右那一轮乘一个不长整的数,五团又各错开相位,谁也不同步
    private static let drifts = [
        Drift(x: 0.17, sway: 0.09, bob: 0.07, breath: 0.20, period: 6.1, phase: 0.0),
        Drift(x: 0.36, sway: 0.08, bob: 0.10, breath: 0.24, period: 4.7, phase: 1.7),
        Drift(x: 0.53, sway: 0.10, bob: 0.06, breath: 0.18, period: 7.3, phase: 3.4),
        Drift(x: 0.70, sway: 0.08, bob: 0.09, breath: 0.22, period: 5.3, phase: 4.9),
        Drift(x: 0.86, sway: 0.09, bob: 0.08, breath: 0.20, period: 6.7, phase: 2.6),
    ]

    /// 静止的那张画布用的时刻:游动停在同一处,重画也不挪
    static let restingMoment = Date(timeIntervalSinceReferenceDate: 0)

    /// 此刻的每一团
    static func blobs(at date: Date, energy: Float) -> [GlowBlob] {
        let time = date.timeIntervalSinceReferenceDate
        let energy = min(max(energy, 0), 1)
        // 亮度随音量从基础提到最亮
        let strength = baseOpacity + (peakOpacity - baseOpacity) * energy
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
                x: drift.x + sway,
                y: restHeight + bob + lift * energy,
                rx: radiusX * (1 + breath),
                ry: radiusY * (1 + 0.5 * breath) * (1 + 0.25 * energy),
                opacity: strength * (1 + flicker))
        }
    }

    /// 一点上叠出来的不透明度:每团按椭圆距离走 falloff。`point` 用卡片坐标(y 向下)。
    /// 普通混合按透明合成(1 − Π(1−α));深色下发亮混合,各团是加在一起的,和就是它(封顶 1)。
    /// 着色器里是同一条算式(RecordingGlowMetal),测试拿两边对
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

    /// 浓淡沿半径的曲线 (1 − d²)²:中心平、边上软,到边上正好没了。着色器里按它逐个像素算
    static func falloff(_ d: Float) -> Float {
        guard d < 1 else { return 0 }
        let kept = 1 - d * d
        return kept * kept
    }
}

// MARK: - 视图

/// 录音时的光(DESIGN.md「录音时的光」):录音中输入卡片的底上亮起一片五色的光,集中在卡的下沿一带、
/// 铺开到大半张卡,最亮处在下面那一排按钮底下;五团各游各的,整片随音量亮起来、升上去。几何见 GlowField,画法见 RecordingGlowMetal。
/// 每拍只换「画哪一刻、多亮」(节拍由 OnScreenBeat 报,窗口看不见就停);
/// 系统开了「减少动态效果」就不走循环,只留一张静止的画布,停在没人说话时的浓淡——光表示的是状态,不是装饰。
/// 着色器是第一次用时在后台编译的,编好之前这一张是空的、编好以后淡入(只有启动后的头一回会等上几十毫秒)。
/// 裁进输入卡片的圆角,读屏不念
struct RecordingGlow: View {
    /// 麦克风电平(0…1),每拍读一次
    var level: () -> Float

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    /// 在不在视野里(滚出滚动视图就不走);不在滚动视图里时回调不来,初值按在算
    @State private var isInView = true
    /// 此刻的画面:游到哪、多亮
    @State private var frame = GlowFrame.resting
    @State private var energy = VoiceEnergy()
    /// 着色器编好了没有
    @State private var metal: GlowMetalState?
    @State private var isShown = false

    /// 循环的节拍:每秒 30 帧,与扫光同一拍
    private static let frameInterval: TimeInterval = 1 / 30

    /// 走不走循环:看得见,系统又没开「减少动态效果」
    private var animates: Bool { isInView && !reduceMotion }

    var body: some View {
        Group {
            if let metal {
                RecordingGlowLayer(metal: metal,
                                   time: animates ? frame.time : GlowFrame.resting.time,
                                   energy: animates ? frame.energy : 0,
                                   additive: colorScheme == .dark)
            } else {
                Color.clear
            }
        }
        .opacity(isShown ? 1 : 0)
        .stateChangeAnimation(value: isShown)
        .clipShape(RaisedGlassCard.shape)
        .accessibilityHidden(true)
        .onScrollVisibilityChange(threshold: 0) { isInView = $0 }
        .task {
            metal = await GlowRenderer.prepare()
            guard metal != nil else { return }
            isShown = true
        }
        .modifier(OnScreenBeat(interval: Self.frameInterval, isActive: animates) { date in
            frame = GlowFrame(time: date, energy: energy.step(at: date, toward: level()))
        })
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
