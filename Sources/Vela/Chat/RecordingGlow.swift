import StatusSurface
import SwiftUI

// MARK: - 光的算法

/// 一团光在卡片上的位置与浓淡:全是卡片宽高的比例(y 从卡底往上,原点在左下角),画的时候才乘上实际尺寸
struct GlowBlob {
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
/// 三团随时间左右游动、随音量变亮变高,另有一团更宽更淡的铺在卡底;一点上叠出来的不透明度按透明合成。
/// 必须成立的不变量(测试守着):光升到卡底以上 55% 高就没了;没人说话时卡底正中留得住一层基础亮度
enum GlowField {
    // 参数都写在这一处,上屏后再调(2026-12-28 定的初始值)。
    /// 基础不透明度:没人说话时也留着的一层;最亮:说满了的时候
    static let baseOpacity: Float = 0.24
    static let peakOpacity: Float = 0.55
    /// 三团:横中心、左右游动的幅度(宽的比例)、一轮的秒数、错开的相位(一轮十几秒、互不同步)
    private static let drifts: [(x: Float, sway: Float, period: TimeInterval, phase: Float)] = [
        (0.22, 0.05, 11, 0.0),
        (0.52, 0.06, 17, 2.1),
        (0.80, 0.04, 9, 4.2),
    ]
    /// 横半径的缓慢呼吸:幅度(±8%)与一轮的秒数
    private static let breathAmplitude: Float = 0.08
    private static let breathPeriod: TimeInterval = 13
    /// 静止的那张画布用的时刻:游动停在同一处,重画也不挪
    static let restingMoment = Date(timeIntervalSinceReferenceDate: 0)

    /// 此刻的每一团:三团游动的,加一团铺满下沿的(中心在卡底正中,更宽、淡一半)
    static func blobs(at date: Date, energy: Float) -> [GlowBlob] {
        let time = date.timeIntervalSinceReferenceDate
        // 亮度随音量从基础提到最亮
        let strength = baseOpacity + (peakOpacity - baseOpacity) * energy
        var blobs: [GlowBlob] = []
        for (index, drift) in drifts.enumerated() {
            let sway = drift.sway * Float(sin(2 * .pi * time / drift.period + Double(drift.phase)))
            let breath = breathAmplitude * Float(sin(2 * .pi * time / breathPeriod + Double(index)))
            let blob = GlowBlob(
                x: drift.x + sway,
                y: 0.08 - 0.10 * energy,
                rx: 0.30 * (1 + breath),
                ry: 0.55 * (1 + 0.35 * energy),
                opacity: strength)
            blobs.append(blob)
        }
        blobs.append(GlowBlob(x: 0.5, y: 0, rx: 0.60, ry: 0.35, opacity: baseOpacity * 0.5))
        return blobs
    }

    /// 一点上的琥珀不透明度:每团按椭圆距离走 falloff 的折线,全部按透明合成。`point` 是 Canvas 的坐标(y 向下)
    static func opacity(at point: CGPoint, size: CGSize, date: Date, energy: Float) -> Float {
        let x = Float(point.x / size.width)
        let y = Float(1 - point.y / size.height)
        var kept: Float = 1
        for blob in blobs(at: date, energy: energy) {
            let dx = (x - blob.x) / blob.rx
            let dy = (y - blob.y) / blob.ry
            let alpha = blob.opacity * falloff((dx * dx + dy * dy).squareRoot())
            kept *= 1 - alpha
        }
        return 1 - kept
    }

    /// 浓淡沿半径的折线:中心最实,0.45 处剩四成,0.70 处只剩零头,到边上没有——
    /// 0.7 以后掉得快,光才升到一半就断得干净。画的时候就是同一串梯度停靠点,画出来与算出来严格一致
    static let falloff: [(d: Float, f: Float)] = [(0, 1), (0.45, 0.40), (0.70, 0.04), (1, 0)]

    static func falloff(_ d: Float) -> Float {
        guard d < falloff[falloff.count - 1].d else { return 0 }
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

    /// 画进 Canvas:每团一枚拉成椭圆的径向渐变——先把坐标平移到团的中心、横竖各缩放一道,再画一个单位圆,
    /// 圆上的梯度停靠点就是 falloff 的折线
    static func paint(into context: inout GraphicsContext, size: CGSize, date: Date, energy: Float, ink: Color) {
        for blob in blobs(at: date, energy: energy) {
            let center = CGPoint(x: CGFloat(blob.x) * size.width, y: (1 - CGFloat(blob.y)) * size.height)
            var holder = context
            holder.translateBy(x: center.x, y: center.y)
            holder.scaleBy(x: CGFloat(blob.rx) * size.width, y: CGFloat(blob.ry) * size.height)
            // 停靠点 = 衰减 × 这团此刻的亮度,与 opacity(at:) 算的是同一串数
            let stops = falloff.map {
                Gradient.Stop(color: ink.opacity(Double($0.f * blob.opacity)), location: CGFloat($0.d))
            }
            let unit = Path(ellipseIn: CGRect(x: -1.001, y: -1.001, width: 2.002, height: 2.002))
            holder.fill(unit, with: .radialGradient(Gradient(stops: stops), center: .zero, startRadius: 0, endRadius: 1))
        }
    }
}

// MARK: - 视图

/// 录音时的光(DESIGN.md「录音时的光」):录音中输入卡片的底上亮起一片琥珀,从卡的下沿往上散开,
/// 升到一半就没了;三团慢慢左右游动,整片随音量明暗,没人说话时也留一层基础亮度。几何与画法见 GlowField。
/// 画布一直在视图树里,每拍只换「画哪一刻、多亮」(节拍由 OnScreenBeat 报,窗口看不见就停);
/// 系统开了「减少动态效果」就不走循环,只留一张静止的画布,只有基础亮度——光表示的是状态,不是装饰。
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

    var body: some View {
        Canvas { context, size in
            GlowField.paint(into: &context, size: size, date: time, energy: energy, ink: SurfaceColors.recordingGlow)
        }
    }
}

/// 光的一帧:哪一刻、多亮
struct GlowFrame {
    var time: Date
    var energy: Float

    /// 静止的那一张:游动停在同一处,只有基础亮度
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
