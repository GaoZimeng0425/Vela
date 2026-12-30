import AppKit
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Vela

/// 录音时的光(DESIGN.md「录音时的光」):电平的平滑、几何的不变量、看得出在动、离屏出图的五色与净、只在屏上读电平。
/// 几何直接算 GlowField;「光不淹到字」两道都守:几何那条不变量(字的区域说满了也染不深)与像素
@MainActor
@Suite("RecordingGlow 录音时的光", .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct RecordingGlowTests {
    /// 真窗宽下输入卡片的尺寸
    private static let cardSize = CGSize(width: 520, height: 92)
    /// 每秒 30 帧看 12 秒:比最长的一轮游动还长,每团至少摆完一个来回
    private static let moments = (0..<360).map { Date(timeIntervalSinceReferenceDate: 1_000 + Double($0) / 30) }

    // MARK: - 电平

    @Test("电平平滑:起得快、落得慢,夹在 0…1;时间没往前就不动")
    func energyAttacksFastAndReleasesSlow() {
        var energy = VoiceEnergy()
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
        // 头一拍直接对到当前电平
        #expect(energy.step(at: t0, toward: 0) == 0)
        // 一跳到 1:约 60ms 到 63% 上下(起的时间常数 60ms)
        let attack = energy.step(at: t0.addingTimeInterval(0.06), toward: 1)
        #expect(abs(attack - 0.632) < 0.05, "\(attack)")
        var level: Float = 0
        for step in 2...10 { level = energy.step(at: t0.addingTimeInterval(0.06 * Double(step)), toward: 1) }
        #expect(level > 0.99, "\(level)")
        // 从 1 跳回 0:200ms 后还在 50% 以上,1 秒后低于 10%(落的时间常数 350ms)
        let after200 = energy.step(at: t0.addingTimeInterval(0.80), toward: 0)
        #expect(after200 > 0.5, "\(after200)")
        let after1000 = energy.step(at: t0.addingTimeInterval(1.60), toward: 0)
        #expect(after1000 < 0.1, "\(after1000)")
        // 时间没往前(同一拍又来一次、或倒退)就不动
        #expect(energy.step(at: t0.addingTimeInterval(1.60), toward: 1) == after1000)
        #expect(energy.step(at: t0.addingTimeInterval(1), toward: 1) == after1000)
        // 出界的电平也夹在 0…1
        _ = energy.step(at: t0.addingTimeInterval(1.70), toward: 5)
        let capped = energy.step(at: t0.addingTimeInterval(1.80), toward: 5)
        #expect(capped <= 1, "\(capped)")
        let floored = energy.step(at: t0.addingTimeInterval(9), toward: -3)
        #expect(floored >= 0, "\(floored)")
    }

    // MARK: - 几何

    /// 一点上的不透明度;`x`、`height` 是宽、高的比例(高度从卡底往上算)
    private func opacity(x: Float, height: Float, date: Date, energy: Float, additive: Bool) -> Float {
        let size = Self.cardSize
        let point = CGPoint(x: CGFloat(x) * size.width, y: CGFloat(1 - height) * size.height)
        return GlowField.opacity(at: point, size: size, date: date, energy: energy, additive: additive)
    }

    /// 卡底一带(离卡底 0.2H)最亮处的普通混合不透明度
    private func bandPeak(at date: Date, energy: Float) -> Float {
        (0...100).map { opacity(x: Float($0) / 100, height: 0.2, date: date, energy: energy, additive: false) }.max()!
    }

    @Test("几何:字的区域说满了也染不深;没人说话时卡底一带留得住一层,说满了更亮")
    func glowKeepsTheTextClearAndRestsAtTheBottom() {
        var restingText: Float = 0 // 字的区域(0.65–0.85H,输入框那一行)最浓的一下:没人说话时、说满了时。发亮混合是最坏的情况
        var speakingText: Float = 0
        var faintestBand = Float.infinity // 没人说话时卡底一带最淡的一下;说满了比它提亮最少多少
        var smallestRise = Float.infinity
        for date in Self.moments {
            let resting = bandPeak(at: date, energy: 0)
            faintestBand = min(faintestBand, resting)
            smallestRise = min(smallestRise, bandPeak(at: date, energy: 1) - resting)
            for energy in [Float(0), 0.25, 0.6, 1] {
                let blobs = GlowField.blobs(at: date, energy: energy)
                #expect(blobs.count == SurfaceColors.recordingGlow.count, "\(blobs.count)")
                for blob in blobs {
                    #expect(SurfaceColors.recordingGlow.indices.contains(blob.ink), "\(blob)")
                    #expect(blob.opacity >= 0 && blob.opacity <= GlowField.strongest, "\(blob)")
                    #expect(blob.rx > 0 && blob.ry > 0, "\(blob)")
                    // 团心一直在卡内;五团聚在卡片正中、不铺到两边(2026-12-30 用户定):团心都在卡片宽的 0.15…0.85 之间
                    #expect((0.15...0.85).contains(blob.x), "第 \(blob.ink) 团团心到了 \(blob.x)")
                }
                // 相邻两团始终挨着(间距不超过横半径 0.22),才叠得进彼此、颜色才融;左右顺序也不换
                for (left, right) in zip(blobs, blobs.dropFirst()) {
                    #expect(right.x - left.x <= 0.22, "第 \(left.ink) 团到第 \(right.ink) 团隔了 \(right.x - left.x)")
                }
                for height in stride(from: Float(0.65), through: 0.85, by: 0.04) {
                    for x in stride(from: 0.0, through: 1, by: 0.02) {
                        let alpha = opacity(x: Float(x), height: height, date: date, energy: energy, additive: true)
                        if energy == 0 { restingText = max(restingText, alpha) }
                        if energy == 1 { speakingText = max(speakingText, alpha) }
                    }
                }
            }
        }
        // 字的那一行:没人说话时几乎不沾(12 秒里最浓的一下约 0.07),说满了也只到四成多(约 0.42)
        #expect(restingText < 0.15, "\(restingText)")
        #expect(speakingText < 0.6, "\(speakingText)")
        // 没人说话时卡底一带最亮处留得住三成上下(12 秒里最淡的一下约 0.33);说满了至少提亮 0.2(最少约 0.30)
        #expect(faintestBand >= 0.2, "\(faintestBand)")
        #expect(smallestRise >= 0.2, "\(smallestRise)")
    }

    @Test("看得出在动:整片一轮不超过 8 秒就左右摆一个来回,每团最左到最右摆开不少于卡片宽的一成")
    func glowVisiblyWanders() {
        for ink in SurfaceColors.recordingGlow.indices {
            let xs = Self.moments.map { GlowField.blobs(at: $0, energy: 0)[ink].x }
            let travel = xs.max()! - xs.min()!
            #expect(travel >= 0.12, "第 \(ink) 团左右只摆了 \(travel)")
            // 相邻两个最左点之间的时间就是一轮
            let turns = (1..<(xs.count - 1)).filter { xs[$0 - 1] > xs[$0] && xs[$0] <= xs[$0 + 1] }
            #expect(!turns.isEmpty, "第 \(ink) 团 12 秒里没有摆完一个来回")
            for pair in zip(turns, turns.dropFirst()) {
                let period = Double(pair.1 - pair.0) / 30
                #expect(period <= 8, "第 \(ink) 团一轮 \(period) 秒")
            }
        }
    }

    // MARK: - 像素

    /// 离屏出图:光垫在一块已知的平色底上(深色、浅色各一种玻璃的近似),外观也照着给,没有光的那张作底。
    /// 用 ImageRenderer,画的是屏上那张画布(RecordingGlowCanvas)本身;不带 glassEffect,它离屏画不出
    private func render(_ energy: Float?, scheme: ColorScheme) throws -> NSBitmapImageRep {
        let size = Self.cardSize
        let view = ZStack {
            Rectangle().fill(Color(white: scheme == .dark ? 0.16 : 0.86))
            if let energy {
                RecordingGlowCanvas(time: GlowField.restingMoment, energy: energy).frame(width: size.width, height: size.height)
            }
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.nsImage)
        return try #require(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
    }

    /// 一点上的通道(0–255);`point` 用卡片坐标,y 从卡顶往下(位图的行也从上往下数)
    private func channels(_ rep: NSBitmapImageRep, at point: CGPoint) throws -> (r: Double, g: Double, b: Double) {
        let color = try #require(rep.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.sRGB))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &alpha)
        return (Double(r) * 255, Double(g) * 255, Double(b) * 255)
    }

    /// 一个颜色方向的色相(0–360 度):三个通道的差也行,一起加减不变色相;三个一样就没有色相(−1)
    private func hue(_ r: Double, _ g: Double, _ b: Double) -> Double {
        let top = max(r, g, b), bottom = min(r, g, b), span = top - bottom
        guard span > 0 else { return -1 }
        var degrees = top == r ? 60 * ((g - b) / span).truncatingRemainder(dividingBy: 6)
            : top == g ? 60 * ((b - r) / span + 2) : 60 * ((r - g) / span + 4)
        if degrees < 0 { degrees += 360 }
        return degrees
    }

    @Test("像素:卡底正中一片五色、每团的颜色都看得出,说满了更浓;字那一行(上面 35% 高)染得浅")
    func glowShowsFiveColorsAndStaysLightAtTheText() throws {
        let size = Self.cardSize
        for scheme in [ColorScheme.dark, .light] {
            let plain = try render(nil, scheme: scheme)
            let resting = try render(0, scheme: scheme)
            let speaking = try render(1, scheme: scheme)
            func gap(_ from: NSBitmapImageRep, _ to: NSBitmapImageRep, _ point: CGPoint) throws -> Double {
                let before = try channels(from, at: point), after = try channels(to, at: point)
                let dr = after.r - before.r, dg = after.g - before.g, db = after.b - before.b
                return (dr * dr + dg * dg + db * db).squareRoot()
            }
            // 每团的中心上:与没有光时的差指着它那种颜色的方向,深浅两种外观都看得出;说满了更浓。
            // 五团叠着融成一片,团心处的颜色掺了邻居。这条只量没人说话的那张(离线复算色相最多偏约 31 度);
            // 容差给到 50 度是给说满了的那张留的余量(它不做色相检查,复算最多约 51 度)
            for blob in GlowField.blobs(at: GlowField.restingMoment, energy: 0) {
                let point = CGPoint(x: CGFloat(blob.x) * size.width, y: (1 - CGFloat(blob.y)) * size.height)
                let base = try channels(plain, at: point), lit = try channels(resting, at: point)
                let ink = try #require(NSColor(SurfaceColors.recordingGlow[blob.ink]).usingColorSpace(.sRGB))
                let inkHue = hue(Double(ink.redComponent) * 255, Double(ink.greenComponent) * 255, Double(ink.blueComponent) * 255)
                let litHue = hue(lit.r - base.r, lit.g - base.g, lit.b - base.b)
                var apart = abs(litHue - inkHue)
                if apart > 180 { apart = 360 - apart }
                #expect(apart <= 50, "第 \(blob.ink) 团 \(scheme == .dark ? "深色" : "浅色"):墨 \(inkHue)°,画出来 \(litHue)°")
                let rest = try gap(plain, resting, point), peak = try gap(plain, speaking, point)
                #expect(rest >= 8, "第 \(blob.ink) 团没人说话时只差 \(rest)")
                #expect(peak >= rest + 6, "第 \(blob.ink) 团说满了 \(peak),没人说话时 \(rest)")
            }
            // 上面 35% 高那一带:说满了时平均每个通道与没有光时相差不超过一成半(约 38)
            func band(_ rep: NSBitmapImageRep) throws -> (r: Double, g: Double, b: Double) {
                var sums = (r: 0.0, g: 0.0, b: 0.0)
                var count = 0.0
                for y in stride(from: 0.0, to: 0.35 * size.height, by: 2) {
                    for x in stride(from: 0.0, to: size.width, by: 8) {
                        let channels = try channels(rep, at: CGPoint(x: x, y: y))
                        sums = (sums.r + channels.r, sums.g + channels.g, sums.b + channels.b)
                        count += 1
                    }
                }
                return (sums.r / count, sums.g / count, sums.b / count)
            }
            let quiet = try band(plain), lit = try band(speaking)
            let drift = max(abs(lit.r - quiet.r), abs(lit.g - quiet.g), abs(lit.b - quiet.b))
            #expect(drift <= 38, "\(scheme == .dark ? "深色" : "浅色") \(quiet) → \(lit)")
        }
    }

    // MARK: - 着色器

    @Test("画法编进资源包、按 colorEffect 编得过:函数找不到或参数对不上时 SwiftUI 只会静默不画,这里把它变成红的")
    func glowShaderCompilesAsColorEffect() async throws {
        // 个数与类型有 compile(as:) 守着(2 + 5 + 5 个,对不上 metal 的形参就编不过);顺序全是向量,
        // 编译器看不出错位,arguments 只照形参的顺序来
        #expect(RecordingGlowCanvas.arguments(at: GlowField.restingMoment, energy: 0,
                                              inks: SurfaceColors.recordingGlow, additive: true).count == 12)
        let shader = RecordingGlowCanvas.shader(time: GlowField.restingMoment, energy: 0, additive: true)
        try await shader.compile(as: .colorEffect)
    }

    // MARK: - 只在屏上走

    /// 遮挡状态由测试说了算的窗(照 OnScreenTimelineTests 的 StagedWindow)
    private final class StagedWindow: NSWindow {
        var isSeen = false {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }

        override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }
    }

    @Test("只在屏上走:没装进层级不读电平;装进看得见的窗才读,2 秒内读多次")
    func readsLevelOnlyWhileOnScreen() async throws {
        _ = NSApplication.shared
        var reads = 0
        // 没装进任何层级:节拍器不跑(它要等窗口报「看得见」),电平一次都不读
        let loose = NSHostingView(rootView: RecordingGlow(level: { reads += 1; return 0.4 }).frame(width: 200, height: 60))
        loose.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .seconds(0.3)) // 等待上限:离屏要是也接着走,这 0.3 秒里等得到
        #expect(reads == 0, "没装进层级就读了 \(reads) 次电平")
        // 装进一扇看得见的窗:OnScreenTimeline 一拍一张画布,每拍都要读一次电平
        let host = NSHostingView(rootView: RecordingGlow(level: { reads += 1; return 0.4 }).frame(width: 200, height: 60))
        let window = StagedWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 200, height: 60)),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.close() }
        window.isSeen = true
        #expect(await TestWaits.untilOnMain { reads >= 5 }, "等到上限只读了 \(reads) 次")
    }
}
